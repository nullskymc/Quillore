namespace Quillore.Windows.Core.Search;

/// <summary>
/// Manages the lifecycle of the local ONNX embedding model, cached <see cref="VectorMatrix"/>,
/// idle unloading (60s), model installation/removal, and background incremental PDF indexing.
/// </summary>
public sealed class OnnxSearchService : IDisposable
{
    private static readonly TimeSpan DefaultIdleTimeout = TimeSpan.FromSeconds(60);

    internal sealed class RefCountedEmbedder
    {
        private readonly object _lock = new();
        private int _refCount = 1; // 1 = owned by OnnxSearchService._embedderHolder
        private bool _disposed;

        public ITextEmbedder Embedder { get; }

        public RefCountedEmbedder(ITextEmbedder embedder)
        {
            Embedder = embedder;
        }

        public bool TryAddRef()
        {
            lock (_lock)
            {
                if (_disposed || _refCount <= 0) return false;
                _refCount++;
                return true;
            }
        }

        public void Release()
        {
            bool shouldDispose = false;
            lock (_lock)
            {
                if (_disposed) return;
                _refCount--;
                if (_refCount <= 0)
                {
                    _disposed = true;
                    shouldDispose = true;
                }
            }

            if (shouldDispose)
            {
                Embedder.Dispose();
            }
        }
    }

    internal sealed class EmbedderLease : IDisposable
    {
        private readonly OnnxSearchService _owner;
        private RefCountedEmbedder? _holder;
        private IDisposable? _readLockReleaser;

        internal EmbedderLease(
            OnnxSearchService owner,
            RefCountedEmbedder holder,
            IDisposable readLockReleaser)
        {
            _owner = owner;
            _holder = holder;
            _readLockReleaser = readLockReleaser;
        }

        public ITextEmbedder Embedder =>
            _holder?.Embedder ?? throw new ObjectDisposedException(nameof(EmbedderLease));

        public void Dispose()
        {
            var holder = Interlocked.Exchange(ref _holder, null);
            var readLock = Interlocked.Exchange(ref _readLockReleaser, null);
            if (holder is null)
            {
                readLock?.Dispose();
                return;
            }

            try
            {
                holder.Release();
            }
            finally
            {
                Interlocked.Decrement(ref _owner._activeLeaseCount);
                readLock?.Dispose();
            }
        }
    }

    private readonly OnnxModelInstaller _installer;
    private readonly AsyncReaderWriterLock _lifecycleLock = new();
    private readonly SemaphoreSlim _stateLock = new(1, 1);
    private readonly SemaphoreSlim _installGate = new(1, 1);
    private readonly SemaphoreSlim _indexGate = new(1, 1);
    private readonly object _installCtsLock = new();
    private readonly object _indexCtsLock = new();
    private readonly object _idleTimerLock = new();
    private readonly Func<bool> _isInstalled;
    private readonly Func<ITextEmbedder> _embedderFactory;
    private readonly Func<VaultDatabase, ITextEmbedder, bool, Action<IndexProgress>?, CancellationToken, Task<IndexSummary>> _indexLibraryAsync;
    private readonly Func<VaultDatabase, ITextEmbedder, string, Action<IndexProgress>?, CancellationToken, Task<IndexSummary>> _indexSingleAttachmentAsync;
    private readonly Func<string?, bool, Action<string, long, long>, CancellationToken, Func<CancellationToken, Task<IDisposable>>, Task<ModelStatusDto>> _installModelAsync;
    private readonly Func<ModelStatusDto> _uninstallModel;
    private readonly Action? _onMatrixLoad;
    private readonly TimeSpan _idleTimeout;

    private readonly Queue<string> _pendingAttachmentKeys = new();
    private readonly HashSet<string> _pendingAttachmentKeySet = new(StringComparer.Ordinal);
    private RefCountedEmbedder? _embedderHolder;
    private (string VaultRoot, long ChunkGeneration, VectorMatrix Matrix)? _matrixCache;
    private Timer? _idleTimer;
    private CancellationTokenSource? _installCts;
    private CancellationTokenSource? _indexCts;
    private bool _isIndexing;
    private bool _pendingFullLibraryIndex;
    private VaultDatabase? _pendingDb;
    private Action<IndexProgress>? _pendingOnProgress;
    private IDisposable? _pendingVaultLease;
    private int _activeLeaseCount;
    private long _lastActivityUtcTicks;
    private int _disposed;

    private readonly record struct PendingIndexWork(
        VaultDatabase Db,
        string? SingleAttachmentKey,
        Action<IndexProgress>? OnProgress,
        IDisposable? VaultLease);

    public OnnxSearchService()
        : this(
            isInstalled: null,
            embedderFactory: null,
            idleTimeout: null,
            indexLibraryAsync: null,
            indexSingleAttachmentAsync: null,
            installModelAsync: null,
            uninstallModel: null,
            installer: null)
    {
    }

    public OnnxSearchService(TimeSpan idleTimeout)
        : this(
            isInstalled: null,
            embedderFactory: null,
            idleTimeout: idleTimeout > TimeSpan.Zero ? idleTimeout : DefaultIdleTimeout,
            indexLibraryAsync: null,
            indexSingleAttachmentAsync: null,
            installModelAsync: null,
            uninstallModel: null)
    {
    }

    internal OnnxSearchService(
        Func<bool>? isInstalled = null,
        Func<ITextEmbedder>? embedderFactory = null,
        TimeSpan? idleTimeout = null,
        Func<VaultDatabase, ITextEmbedder, bool, Action<IndexProgress>?, CancellationToken, Task<IndexSummary>>? indexLibraryAsync = null,
        Func<VaultDatabase, ITextEmbedder, string, Action<IndexProgress>?, CancellationToken, Task<IndexSummary>>? indexSingleAttachmentAsync = null,
        Func<string?, bool, Action<string, long, long>, CancellationToken, Task<ModelStatusDto>>? installModelAsync = null,
        Func<ModelStatusDto>? uninstallModel = null,
        OnnxModelInstaller? installer = null,
        Action? onMatrixLoad = null)
    {
        _installer = installer ?? new OnnxModelInstaller();
        _isInstalled = isInstalled ?? (() => _installer.IsInstalled());
        _embedderFactory = embedderFactory ?? (() => OnnxEmbedder.Load(OnnxEmbeddingContract.ResolvedModelDirectory()));
        _idleTimeout = idleTimeout ?? DefaultIdleTimeout;
        _indexLibraryAsync = indexLibraryAsync ?? LibraryIndexer.IndexLibraryAsync;
        _indexSingleAttachmentAsync = indexSingleAttachmentAsync ?? LibraryIndexer.IndexSingleAttachmentAsync;
        _installModelAsync = installModelAsync is not null
            ? async (url, skipVerify, onProgress, ct, acquireSwapGate) =>
            {
                using (await acquireSwapGate(ct).ConfigureAwait(false))
                {
                    return await installModelAsync(url, skipVerify, onProgress, ct).ConfigureAwait(false);
                }
            }
            : (url, skipVerify, onProgress, ct, acquireSwapGate) =>
                _installer.InstallAsync(url, skipVerify, onProgress, ct, acquireSwapGate);
        _uninstallModel = uninstallModel ?? _installer.Uninstall;
        _onMatrixLoad = onMatrixLoad;
    }

    internal bool IsIndexing
    {
        get
        {
            lock (_indexCtsLock)
            {
                return _isIndexing;
            }
        }
    }

    internal int ActiveLeaseCount => Volatile.Read(ref _activeLeaseCount);

    public ModelStatusDto GetModelStatus() =>
        _installer.GetStatus(Volatile.Read(ref _embedderHolder)?.Embedder.ExecutionProvider);

    public IndexStats GetIndexStatus(VaultDatabase db) =>
        LibraryIndexer.GetStats(db, IsIndexing);

    public (bool ModelLoaded, bool MatrixLoaded, int IdleSeconds) GetServerStatus()
    {
        bool modelLoaded = Volatile.Read(ref _embedderHolder) is not null;
        bool matrixLoaded = _matrixCache.HasValue;
        long lastTicks = Interlocked.Read(ref _lastActivityUtcTicks);
        int idleSeconds = lastTicks == 0
            ? 0
            : Math.Max(0, (int)(DateTime.UtcNow - new DateTime(lastTicks, DateTimeKind.Utc)).TotalSeconds);
        return (modelLoaded, matrixLoaded, idleSeconds);
    }

    public Task UnloadAsync() => InvalidateEmbedderAsync();

    public async Task<SearchResponseDto> QueryAsync(
        VaultDatabase db,
        SearchRequest request,
        CancellationToken ct = default)
    {
        var normalizedMode = (request.Mode ?? "hybrid").Trim().ToLowerInvariant();
        if (normalizedMode is "lexical" or "fts" or "fts5")
        {
            return await Task.Run(() => HybridSearchEngine.Search(db, request with { Mode = "lexical" }, (ITextEmbedder?)null, null), ct);
        }

        if (!_isInstalled())
        {
            return await Task.Run(() => HybridSearchEngine.Search(
                db,
                request with { Mode = "lexical" },
                (ITextEmbedder?)null,
                null,
                warning: "未安装本地 ONNX 语义模型，已自动使用关键词检索（可在「设置 → 语义检索」中下载）"), ct);
        }

        if (!await Task.Run(() => LibraryIndexer.HasChunks(db), ct))
        {
            return await Task.Run(() => HybridSearchEngine.Search(
                db,
                request with { Mode = "lexical" },
                (ITextEmbedder?)null,
                null,
                warning: "当前文献库尚未建立向量索引，已自动使用关键词检索（可在「设置 → 语义检索」中更新索引）"), ct);
        }

        bool isEmbedderFault = false;
        try
        {
            var (lease, matrix) = await EnsureLoadedAsync(db, ct);
            SearchResponseDto result;
            using (lease)
            {
                try
                {
                    result = await Task.Run(
                        () => HybridSearchEngine.Search(db, request, lease.Embedder, matrix),
                        ct);
                }
                catch (Exception ex) when (ex is not OperationCanceledException && (ex is EmbedderFaultException || lease.Embedder.IsPoisoned))
                {
                    isEmbedderFault = true;
                    throw;
                }
            }
            TouchIdleTimer();
            return result;
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            bool shouldEvictEmbedder = isEmbedderFault || ex is EmbedderFaultException;
            if (shouldEvictEmbedder)
            {
                await EvictEmbedderAsync();
            }

            string warning = shouldEvictEmbedder
                ? $"本地 ONNX 推理失败，已降级为关键词检索：{ex.Message}"
                : $"语义检索失败，已降级为关键词检索：{ex.Message}";

            return await Task.Run(() => HybridSearchEngine.Search(
                db,
                request with { Mode = "lexical" },
                (ITextEmbedder?)null,
                null,
                warning: warning), ct);
        }
    }

    public async Task<ModelStatusDto> InstallModelAsync(
        string? customUrl,
        bool skipVerify,
        Action<string, long, long> onProgress,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

        var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        lock (_installCtsLock)
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                cts.Dispose();
                throw new ObjectDisposedException(nameof(OnnxSearchService));
            }
            var prev = _installCts;
            _installCts = cts;
            SafeCancel(prev);
        }

        bool gateAcquired = false;
        try
        {
            await _installGate.WaitAsync(cts.Token);
            gateAcquired = true;
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

            return await _installModelAsync(customUrl, skipVerify, onProgress, cts.Token, AcquireExclusiveSwapGateAsync);
        }
        finally
        {
            if (gateAcquired)
            {
                SafeReleaseSemaphore(_installGate);
            }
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
            SafeCancel(_installCts);
        }
    }

    public async Task<ModelStatusDto> UninstallModelAsync()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

        CancelModelInstall();
        bool gateAcquired = false;
        try
        {
            await _installGate.WaitAsync();
            gateAcquired = true;
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

            using (await AcquireExclusiveSwapGateAsync(CancellationToken.None))
            {
                return _uninstallModel();
            }
        }
        finally
        {
            if (gateAcquired)
            {
                SafeReleaseSemaphore(_installGate);
            }
        }
    }

    public async Task<IndexSummary> IndexLibraryAsync(
        VaultDatabase db,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct = default)
    {
        if (!_isInstalled())
        {
            throw new InvalidOperationException("请先在「设置 → 语义检索」中下载本地 ONNX 模型。");
        }

        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

        IDisposable? supersededPendingLease = null;
        var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        lock (_indexCtsLock)
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                cts.Dispose();
                throw new ObjectDisposedException(nameof(OnnxSearchService));
            }
            var prev = _indexCts;
            _indexCts = cts;
            _isIndexing = true;
            supersededPendingLease = ClearPendingWorkLocked();
            SafeCancel(prev);
        }
        supersededPendingLease?.Dispose();

        bool gateAcquired = false;
        bool shouldInvalidateEmbedder = false;
        bool completedNormally = false;
        try
        {
            await _indexGate.WaitAsync(cts.Token);
            gateAcquired = true;
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

            IndexSummary summary;
            using (var lease = await EnsureEmbedderAsync(cts.Token))
            {
                StopIdleTimer();
                try
                {
                    summary = await _indexLibraryAsync(db, lease.Embedder, rebuild, onProgress, cts.Token);
                }
                catch (Exception ex) when (ex is not OperationCanceledException && (ex is EmbedderFaultException || lease.Embedder.IsPoisoned))
                {
                    shouldInvalidateEmbedder = true;
                    throw;
                }
            }
            await InvalidateMatrixOnlyAsync();
            completedNormally = true;
            return summary;
        }
        finally
        {
            if (shouldInvalidateEmbedder)
            {
                await EvictEmbedderAsync();
            }
            if (gateAcquired)
            {
                SafeReleaseSemaphore(_indexGate);
            }
            PendingIndexWork? followUpWork = null;
            CancellationTokenSource? followUpCts = null;
            IDisposable? pendingLeaseToDispose = null;
            lock (_indexCtsLock)
            {
                if (ReferenceEquals(_indexCts, cts))
                {
                    if (completedNormally
                        && Volatile.Read(ref _disposed) == 0
                        && !cts.IsCancellationRequested
                        && TryDequeuePendingWorkLocked(out var nextDb, out var nextKey, out var nextOnProgress, out var nextLease))
                    {
                        followUpCts = new CancellationTokenSource();
                        _indexCts = followUpCts;
                        _isIndexing = true;
                        followUpWork = new PendingIndexWork(nextDb, nextKey, nextOnProgress, nextLease);
                    }
                    else
                    {
                        _indexCts = null;
                        _isIndexing = false;
                        pendingLeaseToDispose = ClearPendingWorkLocked();
                    }
                }
            }
            cts.Dispose();
            pendingLeaseToDispose?.Dispose();
            if (followUpWork is { } work && followUpCts is not null)
            {
                StartBackgroundWorkerTask(followUpCts, work.Db, work.SingleAttachmentKey, work.OnProgress, work.VaultLease);
            }
            else
            {
                TouchIdleTimer();
            }
        }
    }

    public void TriggerBackgroundIndexIfReady(
        VaultDatabase db,
        string? singleAttachmentKey,
        Action<IndexProgress>? onProgress,
        IDisposable? vaultLease = null)
    {
        if (Volatile.Read(ref _disposed) != 0 || !_isInstalled())
        {
            vaultLease?.Dispose();
            return;
        }

        CancellationTokenSource? cts = null;
        IDisposable? leaseToDispose = null;
        lock (_indexCtsLock)
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                leaseToDispose = vaultLease;
            }
            else if (_isIndexing)
            {
                leaseToDispose = EnqueuePendingWorkLocked(db, singleAttachmentKey, onProgress, vaultLease);
            }
            else
            {
                cts = new CancellationTokenSource();
                _indexCts = cts;
                _isIndexing = true;
            }
        }

        leaseToDispose?.Dispose();
        if (cts is not null)
        {
            StartBackgroundWorkerTask(cts, db, singleAttachmentKey, onProgress, vaultLease);
        }
    }

    private void StartBackgroundWorkerTask(
        CancellationTokenSource cts,
        VaultDatabase initialDb,
        string? initialSingleAttachmentKey,
        Action<IndexProgress>? initialOnProgress,
        IDisposable? initialVaultLease)
    {
        _ = Task.Run(async () =>
        {
            bool gateAcquired = false;
            bool shouldInvalidateEmbedder = false;
            bool completedNormally = false;
            var currentDb = initialDb;
            var currentKey = initialSingleAttachmentKey;
            var currentOnProgress = initialOnProgress;
            var activeLease = initialVaultLease;
            try
            {
                await _indexGate.WaitAsync(cts.Token);
                gateAcquired = true;
                if (Volatile.Read(ref _disposed) != 0) return;

                using (var lease = await EnsureEmbedderAsync(cts.Token))
                {
                    StopIdleTimer();

                    while (true)
                    {
                        cts.Token.ThrowIfCancellationRequested();
                        if (Volatile.Read(ref _disposed) != 0) break;

                        try
                        {
                            if (!string.IsNullOrEmpty(currentKey))
                            {
                                await _indexSingleAttachmentAsync(currentDb, lease.Embedder, currentKey, currentOnProgress, cts.Token);
                            }
                            else
                            {
                                await _indexLibraryAsync(currentDb, lease.Embedder, false, currentOnProgress, cts.Token);
                            }
                            await InvalidateMatrixOnlyAsync();
                        }
                        catch (OperationCanceledException)
                        {
                            throw;
                        }
                        catch (Exception ex) when (ex is EmbedderFaultException || lease.Embedder.IsPoisoned)
                        {
                            shouldInvalidateEmbedder = true;
                            throw;
                        }
                        catch (ObjectDisposedException)
                        {
                            throw;
                        }
                        catch
                        {
                            // Background indexing is best-effort; continue draining queued items.
                        }

                        IDisposable? leaseToDispose = null;
                        bool hasNext = false;
                        lock (_indexCtsLock)
                        {
                            if (Volatile.Read(ref _disposed) == 0
                                && !cts.IsCancellationRequested
                                && ReferenceEquals(_indexCts, cts)
                                && TryDequeuePendingWorkLocked(out var nextDb, out var nextKey, out var nextOnProgress, out var nextLease))
                            {
                                hasNext = true;
                                bool sameDb = ReferenceEquals(currentDb, nextDb);
                                currentDb = nextDb;
                                currentKey = nextKey;
                                currentOnProgress = nextOnProgress;
                                if (!sameDb || nextLease is not null)
                                {
                                    leaseToDispose = activeLease;
                                    activeLease = nextLease;
                                }
                            }
                        }

                        leaseToDispose?.Dispose();
                        if (!hasNext)
                        {
                            completedNormally = true;
                            break;
                        }
                    }
                }
            }
            catch
            {
                // Background indexing is best-effort; explicit reindex surfaces errors.
            }
            finally
            {
                if (shouldInvalidateEmbedder)
                {
                    await EvictEmbedderAsync();
                }
                if (gateAcquired)
                {
                    SafeReleaseSemaphore(_indexGate);
                }
                PendingIndexWork? followUpWork = null;
                CancellationTokenSource? followUpCts = null;
                IDisposable? pendingLeaseToDispose = null;
                lock (_indexCtsLock)
                {
                    if (ReferenceEquals(_indexCts, cts))
                    {
                        if (completedNormally
                            && Volatile.Read(ref _disposed) == 0
                            && !cts.IsCancellationRequested
                            && TryDequeuePendingWorkLocked(out var nextDb, out var nextKey, out var nextOnProgress, out var nextLease))
                        {
                            followUpCts = new CancellationTokenSource();
                            _indexCts = followUpCts;
                            _isIndexing = true;
                            followUpWork = new PendingIndexWork(nextDb, nextKey, nextOnProgress, nextLease);
                        }
                        else
                        {
                            _indexCts = null;
                            _isIndexing = false;
                            pendingLeaseToDispose = ClearPendingWorkLocked();
                        }
                    }
                }
                cts.Dispose();
                activeLease?.Dispose();
                pendingLeaseToDispose?.Dispose();
                if (followUpWork is { } work && followUpCts is not null)
                {
                    StartBackgroundWorkerTask(followUpCts, work.Db, work.SingleAttachmentKey, work.OnProgress, work.VaultLease);
                }
                else
                {
                    TouchIdleTimer();
                }
            }
        });
    }

    private IDisposable? EnqueuePendingWorkLocked(
        VaultDatabase db,
        string? singleAttachmentKey,
        Action<IndexProgress>? onProgress,
        IDisposable? vaultLease)
    {
        IDisposable? leaseToDispose = null;
        bool sameDb = ReferenceEquals(_pendingDb, db);
        if (!sameDb)
        {
            leaseToDispose = ClearPendingWorkLocked();
            _pendingVaultLease = vaultLease;
            _pendingDb = db;
            _pendingOnProgress = onProgress;
        }
        else
        {
            if (vaultLease is not null)
            {
                leaseToDispose = _pendingVaultLease;
                _pendingVaultLease = vaultLease;
            }
            if (onProgress is not null)
            {
                _pendingOnProgress = onProgress;
            }
        }

        if (string.IsNullOrEmpty(singleAttachmentKey))
        {
            _pendingFullLibraryIndex = true;
            _pendingAttachmentKeys.Clear();
            _pendingAttachmentKeySet.Clear();
        }
        else if (!_pendingFullLibraryIndex && _pendingAttachmentKeySet.Add(singleAttachmentKey))
        {
            _pendingAttachmentKeys.Enqueue(singleAttachmentKey);
        }

        return leaseToDispose;
    }

    private bool TryDequeuePendingWorkLocked(
        out VaultDatabase db,
        out string? singleAttachmentKey,
        out Action<IndexProgress>? onProgress,
        out IDisposable? vaultLease)
    {
        if (_pendingDb is null)
        {
            db = null!;
            singleAttachmentKey = null;
            onProgress = null;
            vaultLease = null;
            return false;
        }

        if (_pendingFullLibraryIndex)
        {
            db = _pendingDb;
            singleAttachmentKey = null;
            onProgress = _pendingOnProgress;
            vaultLease = _pendingVaultLease;
            _pendingFullLibraryIndex = false;
            _pendingAttachmentKeys.Clear();
            _pendingAttachmentKeySet.Clear();
            _pendingDb = null;
            _pendingOnProgress = null;
            _pendingVaultLease = null;
            return true;
        }

        if (_pendingAttachmentKeys.Count > 0)
        {
            var key = _pendingAttachmentKeys.Dequeue();
            _pendingAttachmentKeySet.Remove(key);
            db = _pendingDb;
            singleAttachmentKey = key;
            onProgress = _pendingOnProgress;
            vaultLease = _pendingVaultLease;
            _pendingVaultLease = null;
            if (_pendingAttachmentKeys.Count == 0)
            {
                _pendingDb = null;
                _pendingOnProgress = null;
            }
            return true;
        }

        db = null!;
        singleAttachmentKey = null;
        onProgress = null;
        vaultLease = null;
        return false;
    }

    private IDisposable? ClearPendingWorkLocked()
    {
        _pendingAttachmentKeys.Clear();
        _pendingAttachmentKeySet.Clear();
        _pendingFullLibraryIndex = false;
        _pendingDb = null;
        _pendingOnProgress = null;
        var lease = _pendingVaultLease;
        _pendingVaultLease = null;
        return lease;
    }

    public void CancelIndexing()
    {
        IDisposable? pendingLeaseToDispose;
        lock (_indexCtsLock)
        {
            pendingLeaseToDispose = ClearPendingWorkLocked();
            SafeCancel(_indexCts);
        }
        pendingLeaseToDispose?.Dispose();
    }

    public void InvalidateVault()
    {
        CancelIndexing();
        InvalidateMatrixOnly();
    }

    public async Task InvalidateEmbedderAsync()
    {
        CancelIndexing();
        await EvictEmbedderAsync().ConfigureAwait(false);
    }

    private async Task EvictEmbedderAsync()
    {
        StopIdleTimer();
        if (Volatile.Read(ref _disposed) != 0) return;
        await DetachAndReleaseEmbedderCoreAsync().ConfigureAwait(false);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        CancelModelInstall();
        CancelIndexing();

        Timer? timerToDispose;
        lock (_idleTimerLock)
        {
            timerToDispose = _idleTimer;
            _idleTimer = null;
        }
        timerToDispose?.Dispose();

        RefCountedEmbedder? toRelease = null;
        _stateLock.Wait();
        try
        {
            toRelease = _embedderHolder;
            _embedderHolder = null;
            _matrixCache = null;
        }
        finally
        {
            _stateLock.Release();
            _stateLock.Dispose();
        }

        toRelease?.Release();
        _lifecycleLock.Dispose();
        _installGate.Dispose();
        _indexGate.Dispose();
    }

    private async Task<IDisposable> AcquireExclusiveSwapGateAsync(CancellationToken ct)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        var writeLock = await _lifecycleLock.EnterWriteLockAsync(
            ct,
            onWriterQueued: () =>
            {
                CancelIndexing();
                StopIdleTimer();
            }).ConfigureAwait(false);

        try
        {
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
            await DetachAndReleaseEmbedderCoreAsync().ConfigureAwait(false);
            return writeLock;
        }
        catch
        {
            writeLock.Dispose();
            throw;
        }
    }

    private async Task DetachAndReleaseEmbedderCoreAsync()
    {
        RefCountedEmbedder? toRelease = null;
        bool acquired = false;
        try
        {
            await _stateLock.WaitAsync().ConfigureAwait(false);
            acquired = true;
            if (Volatile.Read(ref _disposed) != 0) return;
            toRelease = _embedderHolder;
            _embedderHolder = null;
            _matrixCache = null;
        }
        catch (ObjectDisposedException)
        {
            return;
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseStateLock();
            }
        }

        toRelease?.Release();
    }

    private EmbedderLease AcquireLeaseLocked(RefCountedEmbedder holder, IDisposable readLockReleaser)
    {
        if (!holder.TryAddRef())
        {
            throw new ObjectDisposedException(nameof(OnnxSearchService));
        }
        Interlocked.Increment(ref _activeLeaseCount);
        return new EmbedderLease(this, holder, readLockReleaser);
    }

    private async Task<EmbedderLease> EnsureEmbedderAsync(CancellationToken ct)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        var readLock = await _lifecycleLock.EnterReadLockAsync(ct).ConfigureAwait(false);
        bool ownershipTransferred = false;
        bool acquired = false;
        try
        {
            await _stateLock.WaitAsync(ct).ConfigureAwait(false);
            acquired = true;
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

            if (_embedderHolder is null)
            {
                if (!_isInstalled())
                {
                    throw new FileNotFoundException("Local ONNX embedding model is not installed.");
                }
                var loaded = await Task.Run(_embedderFactory, ct).ConfigureAwait(false);
                if (Volatile.Read(ref _disposed) != 0)
                {
                    loaded.Dispose();
                    throw new ObjectDisposedException(nameof(OnnxSearchService));
                }
                _embedderHolder = new RefCountedEmbedder(loaded);
            }

            var lease = AcquireLeaseLocked(_embedderHolder, readLock);
            ownershipTransferred = true;
            return lease;
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseStateLock();
            }
            if (!ownershipTransferred)
            {
                readLock.Dispose();
            }
        }
    }

    internal async Task<(EmbedderLease Lease, VectorMatrix Matrix)> EnsureLoadedAsync(VaultDatabase db, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        var readLock = await _lifecycleLock.EnterReadLockAsync(ct).ConfigureAwait(false);
        bool ownershipTransferred = false;
        bool acquired = false;
        try
        {
            await _stateLock.WaitAsync(ct).ConfigureAwait(false);
            acquired = true;
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

            if (_embedderHolder is null)
            {
                if (!_isInstalled())
                {
                    throw new FileNotFoundException("Local ONNX embedding model is not installed.");
                }
                var loaded = await Task.Run(_embedderFactory, ct).ConfigureAwait(false);
                if (Volatile.Read(ref _disposed) != 0)
                {
                    loaded.Dispose();
                    throw new ObjectDisposedException(nameof(OnnxSearchService));
                }
                _embedderHolder = new RefCountedEmbedder(loaded);
            }

            var chunkGeneration = db.GetChunkGeneration();
            if (_matrixCache is { } cached
                && string.Equals(cached.VaultRoot, db.VaultRoot, StringComparison.OrdinalIgnoreCase)
                && cached.ChunkGeneration == chunkGeneration)
            {
                var cachedLease = AcquireLeaseLocked(_embedderHolder, readLock);
                ownershipTransferred = true;
                return (cachedLease, cached.Matrix);
            }

            var dim = _embedderHolder.Embedder.Dimension;
            var (matrix, loadedGeneration) = await Task.Run(() => VectorMatrix.LoadWithGeneration(db, dim), ct).ConfigureAwait(false);
            if (Volatile.Read(ref _disposed) != 0)
            {
                throw new ObjectDisposedException(nameof(OnnxSearchService));
            }
            _matrixCache = (db.VaultRoot, loadedGeneration, matrix);
            _onMatrixLoad?.Invoke();
            var lease = AcquireLeaseLocked(_embedderHolder, readLock);
            ownershipTransferred = true;
            return (lease, matrix);
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseStateLock();
            }
            if (!ownershipTransferred)
            {
                readLock.Dispose();
            }
        }
    }

    private async Task InvalidateMatrixOnlyAsync()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        bool acquired = false;
        try
        {
            await _stateLock.WaitAsync();
            acquired = true;
            _matrixCache = null;
        }
        catch (ObjectDisposedException)
        {
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseStateLock();
            }
        }
    }

    private void InvalidateMatrixOnly()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        bool acquired = false;
        try
        {
            acquired = _stateLock.Wait(0);
            if (acquired)
            {
                _matrixCache = null;
                return;
            }
        }
        catch (ObjectDisposedException)
        {
            return;
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseStateLock();
            }
        }

        _ = InvalidateMatrixOnlyAsync();
    }

    private void TouchIdleTimer()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        Interlocked.Exchange(ref _lastActivityUtcTicks, DateTime.UtcNow.Ticks);
        lock (_indexCtsLock)
        {
            if (_isIndexing) return;
        }
        lock (_idleTimerLock)
        {
            if (Volatile.Read(ref _disposed) != 0) return;
            if (_idleTimer is null)
            {
                _idleTimer = new Timer(_ => OnIdleTick(), null, _idleTimeout, Timeout.InfiniteTimeSpan);
            }
            else
            {
                try { _idleTimer.Change(_idleTimeout, Timeout.InfiniteTimeSpan); }
                catch (ObjectDisposedException) { }
            }
        }
    }

    private void StopIdleTimer()
    {
        lock (_idleTimerLock)
        {
            try { _idleTimer?.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan); }
            catch (ObjectDisposedException) { }
        }
    }

    internal void OnIdleTick()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        if (Volatile.Read(ref _activeLeaseCount) > 0) return;
        lock (_indexCtsLock)
        {
            if (_isIndexing) return;
        }

        RefCountedEmbedder? toRelease = null;
        bool acquired = false;
        try
        {
            acquired = _stateLock.Wait(0);
            if (!acquired) return;
            if (Volatile.Read(ref _disposed) != 0) return;
            if (Volatile.Read(ref _activeLeaseCount) > 0) return;
            lock (_indexCtsLock)
            {
                if (_isIndexing) return;
            }

            toRelease = _embedderHolder;
            _embedderHolder = null;
            _matrixCache = null;
        }
        catch (ObjectDisposedException)
        {
            return;
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseStateLock();
            }
        }

        toRelease?.Release();
    }

    private void SafeReleaseStateLock() => SafeReleaseSemaphore(_stateLock);

    private static void SafeReleaseSemaphore(SemaphoreSlim semaphore)
    {
        try
        {
            semaphore.Release();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private static void SafeCancel(CancellationTokenSource? cts)
    {
        if (cts is null) return;
        try
        {
            cts.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }
    }
}
