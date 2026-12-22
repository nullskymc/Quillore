namespace Quillore.Windows.Core.Search;

/// <summary>
/// Manages the lifecycle of the local ONNX embedding model, cached <see cref="VectorMatrix"/>,
/// idle unloading (60s), model installation/removal, and background incremental PDF indexing.
/// </summary>
public sealed class OnnxSearchService : IDisposable
{
    private static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(60);

    private readonly OnnxModelInstaller _installer = new();
    private readonly SemaphoreSlim _stateLock = new(1, 1);
    private readonly object _installCtsLock = new();
    private readonly object _indexCtsLock = new();

    private OnnxEmbedder? _embedder;
    private (string VaultRoot, long DataVersion, VectorMatrix Matrix)? _matrixCache;
    private Timer? _idleTimer;
    private CancellationTokenSource? _installCts;
    private CancellationTokenSource? _indexCts;
    private bool _isIndexing;
    private bool _disposed;

    public ModelStatusDto GetModelStatus() =>
        _installer.GetStatus(_embedder?.ExecutionProvider);

    public IndexStats GetIndexStatus(VaultDatabase db) =>
        LibraryIndexer.GetStats(db, _isIndexing);

    public async Task<SearchResponseDto> QueryAsync(
        VaultDatabase db,
        SearchRequest request,
        CancellationToken ct = default)
    {
        var normalizedMode = (request.Mode ?? "hybrid").Trim().ToLowerInvariant();
        if (normalizedMode is "lexical" or "fts" or "fts5")
        {
            return await Task.Run(() => HybridSearchEngine.Search(db, request with { Mode = "lexical" }, null, null), ct);
        }

        if (!_installer.IsInstalled())
        {
            return await Task.Run(() => HybridSearchEngine.Search(
                db,
                request with { Mode = "lexical" },
                null,
                null,
                warning: "未安装本地 ONNX 语义模型，已自动使用关键词检索（可在「设置 → 语义检索」中下载）"), ct);
        }

        if (!await Task.Run(() => LibraryIndexer.HasChunks(db), ct))
        {
            return await Task.Run(() => HybridSearchEngine.Search(
                db,
                request with { Mode = "lexical" },
                null,
                null,
                warning: "当前文献库尚未建立向量索引，已自动使用关键词检索（可在「设置 → 语义检索」中更新索引）"), ct);
        }

        try
        {
            var (embedder, matrix) = await EnsureLoadedAsync(db, ct);
            TouchIdleTimer();
            return await Task.Run(
                () => HybridSearchEngine.Search(db, request, embedder, matrix),
                ct);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            return await Task.Run(() => HybridSearchEngine.Search(
                db,
                request with { Mode = "lexical" },
                null,
                null,
                warning: $"本地 ONNX 推理失败，已降级为关键词检索：{ex.Message}"), ct);
        }
    }

    public async Task<ModelStatusDto> InstallModelAsync(
        string? customUrl,
        bool skipVerify,
        Action<string, long, long> onProgress,
        CancellationToken ct = default)
    {
        CancelModelInstall();
        await InvalidateEmbedderAsync();

        var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        lock (_installCtsLock)
        {
            _installCts = cts;
        }

        try
        {
            return await _installer.InstallAsync(customUrl, skipVerify, onProgress, cts.Token);
        }
        finally
        {
            lock (_installCtsLock)
            {
                if (ReferenceEquals(_installCts, cts))
                {
                    _installCts = null;
                }
            }
            cts.Dispose();
        }
    }

    public void CancelModelInstall()
    {
        lock (_installCtsLock)
        {
            _installCts?.Cancel();
        }
    }

    public async Task<ModelStatusDto> UninstallModelAsync()
    {
        CancelModelInstall();
        await InvalidateEmbedderAsync();
        return _installer.Uninstall();
    }

    public async Task<IndexSummary> IndexLibraryAsync(
        VaultDatabase db,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct = default)
    {
        if (!_installer.IsInstalled())
        {
            throw new InvalidOperationException("请先在「设置 → 语义检索」中下载本地 ONNX 模型。");
        }

        CancelIndexing();
        var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        lock (_indexCtsLock)
        {
            _indexCts = cts;
            _isIndexing = true;
        }

        try
        {
            var embedder = await EnsureEmbedderAsync(cts.Token);
            StopIdleTimer();
            var summary = await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild, onProgress, cts.Token);
            await InvalidateMatrixOnlyAsync();
            TouchIdleTimer();
            return summary;
        }
        finally
        {
            lock (_indexCtsLock)
            {
                if (ReferenceEquals(_indexCts, cts))
                {
                    _indexCts = null;
                }
                _isIndexing = false;
            }
            cts.Dispose();
            TouchIdleTimer();
        }
    }

    public void TriggerBackgroundIndexIfReady(
        VaultDatabase db,
        string? singleAttachmentKey,
        Action<IndexProgress>? onProgress,
        IDisposable? vaultLease = null)
    {
        if (_disposed || !_installer.IsInstalled())
        {
            vaultLease?.Dispose();
            return;
        }

        CancellationTokenSource cts;
        lock (_indexCtsLock)
        {
            if (_isIndexing)
            {
                vaultLease?.Dispose();
                return;
            }
            cts = new CancellationTokenSource();
            _indexCts = cts;
            _isIndexing = true;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                var embedder = await EnsureEmbedderAsync(cts.Token);
                StopIdleTimer();
                if (!string.IsNullOrEmpty(singleAttachmentKey))
                {
                    await LibraryIndexer.IndexSingleAttachmentAsync(db, embedder, singleAttachmentKey, onProgress, cts.Token);
                }
                else
                {
                    await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, onProgress, cts.Token);
                }
                await InvalidateMatrixOnlyAsync();
            }
            catch
            {
                // Background indexing is best-effort; explicit reindex surfaces errors.
            }
            finally
            {
                lock (_indexCtsLock)
                {
                    if (ReferenceEquals(_indexCts, cts))
                    {
                        _indexCts = null;
                    }
                    _isIndexing = false;
                }
                cts.Dispose();
                vaultLease?.Dispose();
                TouchIdleTimer();
            }
        });
    }

    public void CancelIndexing()
    {
        lock (_indexCtsLock)
        {
            _indexCts?.Cancel();
        }
    }

    public void InvalidateVault()
    {
        CancelIndexing();
        InvalidateMatrixOnly();
    }

    public async Task InvalidateEmbedderAsync()
    {
        CancelIndexing();
        StopIdleTimer();
        await _stateLock.WaitAsync();
        try
        {
            _embedder?.Dispose();
            _embedder = null;
            _matrixCache = null;
        }
        finally
        {
            _stateLock.Release();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        CancelModelInstall();
        CancelIndexing();
        StopIdleTimer();
        _idleTimer?.Dispose();
        _idleTimer = null;
        _stateLock.Wait();
        try
        {
            _embedder?.Dispose();
            _embedder = null;
            _matrixCache = null;
        }
        finally
        {
            _stateLock.Release();
            _stateLock.Dispose();
        }
    }

    private async Task<OnnxEmbedder> EnsureEmbedderAsync(CancellationToken ct)
    {
        await _stateLock.WaitAsync(ct);
        try
        {
            if (_embedder is not null) return _embedder;
            var modelDir = OnnxEmbeddingContract.ResolvedModelDirectory();
            var loaded = await Task.Run(() => OnnxEmbedder.Load(modelDir), ct);
            _embedder = loaded;
            return loaded;
        }
        finally
        {
            _stateLock.Release();
        }
    }

    private async Task<(OnnxEmbedder Embedder, VectorMatrix Matrix)> EnsureLoadedAsync(VaultDatabase db, CancellationToken ct)
    {
        await _stateLock.WaitAsync(ct);
        try
        {
            if (_embedder is null)
            {
                var modelDir = OnnxEmbeddingContract.ResolvedModelDirectory();
                _embedder = await Task.Run(() => OnnxEmbedder.Load(modelDir), ct);
            }

            var dataVersion = db.GetDataVersion();
            if (_matrixCache is { } cached
                && string.Equals(cached.VaultRoot, db.VaultRoot, StringComparison.OrdinalIgnoreCase)
                && cached.DataVersion == dataVersion)
            {
                return (_embedder, cached.Matrix);
            }

            var matrix = await Task.Run(() => VectorMatrix.Load(db, _embedder.Dimension), ct);
            _matrixCache = (db.VaultRoot, dataVersion, matrix);
            return (_embedder, matrix);
        }
        finally
        {
            _stateLock.Release();
        }
    }

    private async Task InvalidateMatrixOnlyAsync()
    {
        await _stateLock.WaitAsync();
        try { _matrixCache = null; }
        finally { _stateLock.Release(); }
    }

    private void InvalidateMatrixOnly()
    {
        if (_stateLock.Wait(0))
        {
            try { _matrixCache = null; }
            finally { _stateLock.Release(); }
        }
        else
        {
            _ = InvalidateMatrixOnlyAsync();
        }
    }

    private void TouchIdleTimer()
    {
        if (_disposed) return;
        lock (_indexCtsLock)
        {
            if (_isIndexing) return;
        }
        if (_idleTimer is null)
        {
            _idleTimer = new Timer(_ => OnIdleTick(), null, IdleTimeout, Timeout.InfiniteTimeSpan);
        }
        else
        {
            try { _idleTimer.Change(IdleTimeout, Timeout.InfiniteTimeSpan); } catch { }
        }
    }

    private void StopIdleTimer()
    {
        try { _idleTimer?.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan); } catch { }
    }

    private void OnIdleTick()
    {
        if (_disposed) return;
        lock (_indexCtsLock)
        {
            if (_isIndexing) return;
        }
        if (!_stateLock.Wait(0)) return;
        try
        {
            _embedder?.Dispose();
            _embedder = null;
            _matrixCache = null;
        }
        finally
        {
            _stateLock.Release();
        }
    }
}
