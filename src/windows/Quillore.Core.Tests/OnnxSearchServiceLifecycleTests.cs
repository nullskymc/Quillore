using System.Collections.Concurrent;
using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class OnnxSearchServiceLifecycleTests : IDisposable
{
    private readonly string _tempRoot;

    public OnnxSearchServiceLifecycleTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-onnx-lifecycle-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private sealed class FakeTextEmbedder : ITextEmbedder
    {
        private readonly Action? _onEmbed;
        private readonly ConcurrentBag<Exception>? _disposalErrors;
        private int _disposed;

        public FakeTextEmbedder(int dimension = 4, Action? onEmbed = null, ConcurrentBag<Exception>? disposalErrors = null)
        {
            Dimension = dimension;
            _onEmbed = onEmbed;
            _disposalErrors = disposalErrors;
        }

        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "FakeCPU";
        public int Dimension { get; }
        public bool IsDisposed => Volatile.Read(ref _disposed) != 0;
        public int EmbedCallCount;

        public int TokenCount(string text)
        {
            CheckNotDisposed();
            return Math.Max(1, text.Length / 4);
        }

        public float[] Embed(string text, EmbeddingPurpose purpose)
        {
            CheckNotDisposed();
            Interlocked.Increment(ref EmbedCallCount);
            _onEmbed?.Invoke();
            CheckNotDisposed();
            var vec = new float[Dimension];
            vec[0] = 1.0f;
            return vec;
        }

        public void Dispose()
        {
            Interlocked.Exchange(ref _disposed, 1);
        }

        private void CheckNotDisposed()
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                var ex = new ObjectDisposedException(nameof(FakeTextEmbedder));
                _disposalErrors?.Add(ex);
                throw ex;
            }
        }
    }

    private static (string ItemKey, string AttachmentKey) SeedItemWithChunk(
        VaultDatabase db,
        string title,
        string chunkId,
        string chunkText,
        float[] embedding)
    {
        using var itemDoc = JsonDocument.Parse(
            $$"""{"title":{{JsonSerializer.Serialize(title)}},"kind":"journalArticle","year":2024}""");
        var itemObj = db.CreateItem(itemDoc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var pdfPath = Path.Combine(db.VaultRoot, $"{chunkId}.pdf");
        File.WriteAllBytes(pdfPath, "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n"u8.ToArray());
        var attKey = db.ImportLocalPdf(itemKey, pdfPath);

        InsertChunk(db, itemKey, attKey, chunkId, chunkText, embedding);
        return (itemKey, attKey);
    }

    private static void InsertChunk(
        VaultDatabase db,
        string itemKey,
        string attKey,
        string chunkId,
        string chunkText,
        float[] embedding)
    {
        lock (db.SyncRoot)
        {
            var vecBytes = new byte[embedding.Length * sizeof(float)];
            Buffer.BlockCopy(embedding, 0, vecBytes, 0, vecBytes.Length);
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ($cid, $ik, $ak, 'sha', 1, 0, $txt, $emb)";
            cmd.Parameters.AddWithValue("$cid", chunkId);
            cmd.Parameters.AddWithValue("$ik", itemKey);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$txt", chunkText);
            cmd.Parameters.AddWithValue("$emb", vecBytes);
            cmd.ExecuteNonQuery();

            using var fts = db.Connection.CreateCommand();
            fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES (last_insert_rowid(), $cid, $ik, $txt)";
            fts.Parameters.AddWithValue("$cid", chunkId);
            fts.Parameters.AddWithValue("$ik", itemKey);
            fts.Parameters.AddWithValue("$txt", SearchTextTokenizer.TokenizeForIndex(chunkText));
            fts.ExecuteNonQuery();
        }
    }

    [Fact]
    public async Task LeaseDefersEmbedderDisposal_UntilActiveQueryCompletes()
    {
        using var db = new VaultDatabase(_tempRoot);
        SeedItemWithChunk(db, "Neural Scaling Laws", "c1", "scaling laws for neural language models", new[] { 1f, 0f, 0f, 0f });

        using var embedEntered = new ManualResetEventSlim(false);
        using var allowEmbedFinish = new ManualResetEventSlim(false);
        var disposalErrors = new ConcurrentBag<Exception>();
        FakeTextEmbedder? createdEmbedder = null;

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                createdEmbedder = new FakeTextEmbedder(
                    dimension: 4,
                    onEmbed: () =>
                    {
                        embedEntered.Set();
                        allowEmbedFinish.Wait(TimeSpan.FromSeconds(5));
                    },
                    disposalErrors: disposalErrors);
                return createdEmbedder;
            });

        var queryTask = service.QueryAsync(db, new SearchRequest("scaling laws", Mode: "hybrid"));
        Assert.True(embedEntered.Wait(TimeSpan.FromSeconds(5)), "Query did not reach Embed()");
        Assert.NotNull(createdEmbedder);
        Assert.Equal(1, service.ActiveLeaseCount);

        // Trigger both idle unload and explicit embedder invalidation while query holds its lease.
        service.OnIdleTick();
        await service.InvalidateEmbedderAsync();

        // Embedder MUST NOT be disposed while the active query lease is still held.
        Assert.False(createdEmbedder!.IsDisposed);

        allowEmbedFinish.Set();
        var response = await queryTask;

        Assert.Null(response.warning);
        Assert.NotEmpty(response.results);
        Assert.Empty(disposalErrors);
        Assert.Equal(0, service.ActiveLeaseCount);
        // Once the lease is released, the invalidated embedder must be disposed.
        Assert.True(createdEmbedder.IsDisposed);
    }

    [Fact]
    public async Task OverlappingIndexLibraryAsync_CancelsPriorRunAndWaitsBeforeStartingSecondRun()
    {
        using var db = new VaultDatabase(_tempRoot);
        var run1Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run1Cancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run1AllowExit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run2Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run2AllowFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int runCount = 0;
        int run1Exited = 0;
        bool run2SawRun1Exited = false;

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexLibraryAsync: async (database, embedder, rebuild, onProgress, ct) =>
            {
                int id = Interlocked.Increment(ref runCount);
                if (id == 1)
                {
                    run1Entered.TrySetResult();
                    try
                    {
                        await Task.Delay(Timeout.Infinite, ct);
                    }
                    catch (OperationCanceledException)
                    {
                        run1Cancelled.TrySetResult();
                        await run1AllowExit.Task.WaitAsync(TimeSpan.FromSeconds(5));
                        Interlocked.Exchange(ref run1Exited, 1);
                        throw;
                    }
                }
                else
                {
                    run2SawRun1Exited = Volatile.Read(ref run1Exited) == 1;
                    run2Entered.TrySetResult();
                    await run2AllowFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                }

                return new IndexSummary(0, 0, 0, 0, false, LibraryIndexer.GetStats(database, false));
            });

        var run1 = service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        await run1Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(service.IsIndexing);

        // Start Run 2: it must cancel Run 1 and wait for Run 1 to finish before entering indexLibraryAsync.
        var run2 = service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        await run1Cancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(50);
        Assert.False(run2Entered.Task.IsCompleted, "Run 2 must not start before Run 1 finishes cancelling.");

        // Let Run 1 exit; Run 2 should now start and keep IsIndexing true.
        run1AllowExit.TrySetResult();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => run1);
        await run2Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(run2SawRun1Exited);
        Assert.True(service.IsIndexing);

        run2AllowFinish.TrySetResult();
        await run2;
        Assert.False(service.IsIndexing);
    }

    [Fact]
    public async Task TriggerBackgroundIndexIfReady_SerializedAndDoesNotClearIsIndexing_WhenSupersededByExplicitIndex()
    {
        using var db = new VaultDatabase(_tempRoot);
        var bgEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bgCancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bgAllowExit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bgLeaseDisposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var explicitEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var explicitAllowFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int runCount = 0;

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexLibraryAsync: async (database, embedder, rebuild, onProgress, ct) =>
            {
                int id = Interlocked.Increment(ref runCount);
                if (id == 1)
                {
                    bgEntered.TrySetResult();
                    try
                    {
                        await Task.Delay(Timeout.Infinite, ct);
                    }
                    catch (OperationCanceledException)
                    {
                        bgCancelled.TrySetResult();
                        await bgAllowExit.Task.WaitAsync(TimeSpan.FromSeconds(5));
                        throw;
                    }
                }
                else
                {
                    explicitEntered.TrySetResult();
                    await explicitAllowFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                }

                return new IndexSummary(0, 0, 0, 0, false, LibraryIndexer.GetStats(database, false));
            });

        service.TriggerBackgroundIndexIfReady(
            db,
            singleAttachmentKey: null,
            onProgress: null,
            vaultLease: new CallbackDisposable(() => bgLeaseDisposed.TrySetResult()));

        await bgEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(service.IsIndexing);

        // Explicit IndexLibraryAsync cancels background indexing and waits on the index gate.
        var explicitRun = service.IndexLibraryAsync(db, rebuild: true, onProgress: null);
        await bgCancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(50);
        Assert.False(explicitEntered.Task.IsCompleted, "Explicit index must wait for cancelled background index to finish.");

        // Let the cancelled background run finish its finally block (releasing the gate and disposing its vaultLease).
        bgAllowExit.TrySetResult();
        await bgLeaseDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await explicitEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // Explicit run is still active, so IsIndexing MUST remain true.
        Assert.True(service.IsIndexing);

        explicitAllowFinish.TrySetResult();
        await explicitRun;
        Assert.False(service.IsIndexing);
    }

    [Fact]
    public async Task OverlappingInstallModelAsync_CancelsPriorRunAndWaitsBeforeStartingSecondRun()
    {
        var run1Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run1Cancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run1AllowExit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run2Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run2AllowFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int runCount = 0;
        int run1Exited = 0;
        bool run2SawRun1Exited = false;

        ModelStatusDto MakeStatus() => new(
            embedderID: OnnxEmbeddingContract.EmbedderId,
            installed: true,
            isManagedInstall: true,
            neuralEngineAvailable: false,
            acceleratorLabel: "ONNX CPU",
            path: _tempRoot,
            installDirectory: _tempRoot,
            diskBytes: 123,
            downloadURL: "https://example.invalid/model",
            expectedDownloadBytes: 123,
            expectedSHA256: "abc");

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            installModelAsync: async (_, _, _, ct) =>
            {
                int id = Interlocked.Increment(ref runCount);
                if (id == 1)
                {
                    run1Entered.TrySetResult();
                    try
                    {
                        await Task.Delay(Timeout.Infinite, ct);
                    }
                    catch (OperationCanceledException)
                    {
                        run1Cancelled.TrySetResult();
                        await run1AllowExit.Task.WaitAsync(TimeSpan.FromSeconds(5));
                        Interlocked.Exchange(ref run1Exited, 1);
                        throw;
                    }
                }
                else
                {
                    run2SawRun1Exited = Volatile.Read(ref run1Exited) == 1;
                    run2Entered.TrySetResult();
                    await run2AllowFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                }

                return MakeStatus();
            });

        var run1 = service.InstallModelAsync(null, skipVerify: true, (_, _, _) => { });
        await run1Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var run2 = service.InstallModelAsync(null, skipVerify: true, (_, _, _) => { });
        await run1Cancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(50);
        Assert.False(run2Entered.Task.IsCompleted, "Second install must not start before first install finishes cancelling.");

        run1AllowExit.TrySetResult();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => run1);
        await run2Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(run2SawRun1Exited);

        run2AllowFinish.TrySetResult();
        var status = await run2;
        Assert.True(status.installed);
    }

    [Fact]
    public async Task QueryAsync_UnrecoveredInferenceError_InvalidatesEmbedderAndReloadsOnNextQuery()
    {
        using var db = new VaultDatabase(_tempRoot);
        SeedItemWithChunk(db, "Neural Scaling Laws", "c1", "scaling laws for neural language models", new[] { 1f, 0f, 0f, 0f });

        int factoryCalls = 0;
        FakeTextEmbedder? firstEmbedder = null;
        FakeTextEmbedder? secondEmbedder = null;

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                int call = Interlocked.Increment(ref factoryCalls);
                if (call == 1)
                {
                    firstEmbedder = new FakeTextEmbedder(
                        dimension: 4,
                        onEmbed: () => throw new InvalidOperationException("Unrecovered ONNX runtime failure"));
                    return firstEmbedder;
                }

                secondEmbedder = new FakeTextEmbedder(dimension: 4);
                return secondEmbedder;
            });

        // First query hits an unrecovered inference error -> falls back to lexical and invalidates embedder.
        var firstResponse = await service.QueryAsync(db, new SearchRequest("scaling laws", Mode: "hybrid"));
        Assert.NotNull(firstResponse.warning);
        Assert.Contains("本地 ONNX 推理失败", firstResponse.warning, StringComparison.Ordinal);
        Assert.NotNull(firstEmbedder);
        Assert.True(firstEmbedder!.IsDisposed, "Failed embedder must be invalidated and disposed.");
        Assert.Equal(0, service.ActiveLeaseCount);

        // Next query must reload a fresh embedder and succeed without warning.
        var secondResponse = await service.QueryAsync(db, new SearchRequest("scaling laws", Mode: "hybrid"));
        Assert.Null(secondResponse.warning);
        Assert.NotEmpty(secondResponse.results);
        Assert.Equal(2, factoryCalls);
        Assert.NotNull(secondEmbedder);
        Assert.False(secondEmbedder!.IsDisposed);
        Assert.Equal(1, secondEmbedder.EmbedCallCount);
    }

    private sealed class CallbackDisposable(Action onDispose) : IDisposable
    {
        public void Dispose() => onDispose();
    }

    [Fact]
    public async Task StressTest_ConcurrentQueriesIndexingInvalidationIdleTicksAndDispose_ZeroDisposalRaces()
    {
        using var db = new VaultDatabase(_tempRoot);
        SeedItemWithChunk(db, "Attention Mechanisms", "c1", "scaled dot product attention transformer", new[] { 1f, 0f, 0f, 0f });

        var disposalErrors = new ConcurrentBag<Exception>();
        var unexpectedErrors = new ConcurrentBag<Exception>();
        var createdEmbedders = new ConcurrentBag<FakeTextEmbedder>();

        var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                var emb = new FakeTextEmbedder(
                    dimension: 4,
                    onEmbed: () => Thread.SpinWait(200),
                    disposalErrors: disposalErrors);
                createdEmbedders.Add(emb);
                return emb;
            },
            idleTimeout: TimeSpan.FromMilliseconds(5),
            indexLibraryAsync: async (database, embedder, rebuild, onProgress, ct) =>
            {
                embedder.Embed("index chunk", EmbeddingPurpose.Passage);
                await Task.Delay(2, ct);
                embedder.Embed("index chunk 2", EmbeddingPurpose.Passage);
                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            });

        using var stopCts = new CancellationTokenSource(TimeSpan.FromSeconds(1.5));
        var tasks = new List<Task>();

        // 4 concurrent query loops
        for (int i = 0; i < 4; i++)
        {
            tasks.Add(Task.Run(async () =>
            {
                while (!stopCts.IsCancellationRequested)
                {
                    try
                    {
                        await service.QueryAsync(db, new SearchRequest("attention", Mode: "hybrid"), stopCts.Token);
                    }
                    catch (OperationCanceledException) { }
                    catch (Exception ex) { unexpectedErrors.Add(ex); }
                }
            }));
        }

        // 2 concurrent indexing loops
        for (int i = 0; i < 2; i++)
        {
            tasks.Add(Task.Run(async () =>
            {
                while (!stopCts.IsCancellationRequested)
                {
                    try
                    {
                        await service.IndexLibraryAsync(db, rebuild: false, onProgress: null, stopCts.Token);
                    }
                    catch (OperationCanceledException) { }
                    catch (ObjectDisposedException) { }
                    catch (Exception ex) { unexpectedErrors.Add(ex); }
                }
            }));
        }

        // Concurrent invalidation + idle tick + background index loop
        tasks.Add(Task.Run(async () =>
        {
            while (!stopCts.IsCancellationRequested)
            {
                try
                {
                    service.OnIdleTick();
                    service.TriggerBackgroundIndexIfReady(db, null, null);
                    await Task.Delay(3, stopCts.Token);
                    await service.InvalidateEmbedderAsync();
                }
                catch (OperationCanceledException) { }
                catch (Exception ex) { unexpectedErrors.Add(ex); }
            }
        }));

        // Let stress run for ~800ms, then dispose concurrently while workers are still active!
        await Task.Delay(800);
        service.Dispose();
        service.OnIdleTick(); // Must not throw ObjectDisposedException after Dispose().
        service.InvalidateVault();

        await Task.WhenAll(tasks);

        Assert.Empty(disposalErrors);
        Assert.Empty(unexpectedErrors);
        Assert.Equal(0, service.ActiveLeaseCount);
        Assert.All(createdEmbedders, e => Assert.True(e.IsDisposed));
    }

    [Fact]
    public async Task SameConnectionChunkWrite_InvalidatesMatrixCache_OnNextEnsureLoadedAsync()
    {
        using var db = new VaultDatabase(_tempRoot);
        var (itemKey, attKey) = SeedItemWithChunk(
            db,
            "Initial Paper",
            "c1",
            "initial quantum mechanics chunk",
            new[] { 1f, 0f, 0f, 0f });

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4));

        // First load caches a 1-row matrix.
        VectorMatrix matrix1;
        {
            var (lease1, m1) = await service.EnsureLoadedAsync(db);
            using (lease1)
            {
                matrix1 = m1;
                Assert.Equal(1, matrix1.RowCount);
            }
        }

        // Without any writes, EnsureLoadedAsync reuses the exact cached VectorMatrix instance.
        {
            var (lease2, m2) = await service.EnsureLoadedAsync(db);
            using (lease2)
            {
                Assert.Same(matrix1, m2);
            }
        }

        // Insert a second chunk on the SAME VaultDatabase connection.
        InsertChunk(db, itemKey, attKey, "c2", "second tensor network chunk", new[] { 0f, 1f, 0f, 0f });

        // Next EnsureLoadedAsync MUST detect the same-connection write and reload the matrix.
        {
            var (lease3, m3) = await service.EnsureLoadedAsync(db);
            using (lease3)
            {
                Assert.NotSame(matrix1, m3);
                Assert.Equal(2, m3.RowCount);
            }
        }

        // Trashing the item on the SAME connection MUST also invalidate the cache and exclude its rows.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET trashed_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.Parameters.AddWithValue("$k", itemKey);
            cmd.ExecuteNonQuery();
        }

        {
            var (lease4, m4) = await service.EnsureLoadedAsync(db);
            using (lease4)
            {
                Assert.Equal(0, m4.RowCount);
            }
        }
    }

    [Fact]
    public async Task TriggerBackgroundIndexIfReady_RapidMultiKeyCalls_CoalescesAndIndexesAllKeysAndDisposesAllLeases()
    {
        using var db = new VaultDatabase(_tempRoot);
        var firstEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowFirstFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allDone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var indexedKeys = new List<string>();
        var indexedLock = new object();

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexSingleAttachmentAsync: async (database, embedder, attKey, onProgress, ct) =>
            {
                if (attKey == "ATT1")
                {
                    firstEntered.TrySetResult();
                    await allowFirstFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                }

                lock (indexedLock)
                {
                    indexedKeys.Add(attKey);
                    if (indexedKeys.Count == 4)
                    {
                        allDone.TrySetResult();
                    }
                }

                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            });

        int lease1Disposed = 0, lease2Disposed = 0, lease3Disposed = 0, lease4Disposed = 0;
        var lastLeaseDisposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        service.TriggerBackgroundIndexIfReady(db, "ATT1", null, new CallbackDisposable(() => Interlocked.Increment(ref lease1Disposed)));
        await firstEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(service.IsIndexing);

        service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() => Interlocked.Increment(ref lease2Disposed)));
        service.TriggerBackgroundIndexIfReady(db, "ATT3", null, new CallbackDisposable(() => Interlocked.Increment(ref lease3Disposed)));
        service.TriggerBackgroundIndexIfReady(db, "ATT4", null, new CallbackDisposable(() =>
        {
            Interlocked.Increment(ref lease4Disposed);
            lastLeaseDisposed.TrySetResult();
        }));

        // Superseded pending leases must be disposed immediately, while active and latest pending remain held.
        Assert.Equal(0, Volatile.Read(ref lease1Disposed));
        Assert.Equal(1, Volatile.Read(ref lease2Disposed));
        Assert.Equal(1, Volatile.Read(ref lease3Disposed));
        Assert.Equal(0, Volatile.Read(ref lease4Disposed));

        allowFirstFinish.TrySetResult();
        await allDone.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await lastLeaseDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // Wait briefly for worker finally block to clear IsIndexing.
        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(5);
        while (service.IsIndexing && DateTime.UtcNow < deadline)
        {
            await Task.Delay(10);
        }

        Assert.False(service.IsIndexing);
        Assert.Equal(new[] { "ATT1", "ATT2", "ATT3", "ATT4" }, indexedKeys);
        Assert.Equal(1, Volatile.Read(ref lease1Disposed));
        Assert.Equal(1, Volatile.Read(ref lease2Disposed));
        Assert.Equal(1, Volatile.Read(ref lease3Disposed));
        Assert.Equal(1, Volatile.Read(ref lease4Disposed));
    }

    [Fact]
    public async Task TriggerBackgroundIndexIfReady_DuplicatePendingKeys_CoalescesToSinglePassAndDisposesSupersededLeases()
    {
        using var db = new VaultDatabase(_tempRoot);
        var firstEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowFirstFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var indexedKeys = new ConcurrentQueue<string>();

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexSingleAttachmentAsync: async (database, embedder, attKey, onProgress, ct) =>
            {
                if (attKey == "ATT1")
                {
                    firstEntered.TrySetResult();
                    await allowFirstFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                }
                indexedKeys.Enqueue(attKey);
                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            });

        int disposedCount = 0;
        var finalLeaseDisposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        service.TriggerBackgroundIndexIfReady(db, "ATT1", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        await firstEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        service.TriggerBackgroundIndexIfReady(db, "ATT3", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() =>
        {
            Interlocked.Increment(ref disposedCount);
            finalLeaseDisposed.TrySetResult();
        }));

        // 3 superseded pending leases disposed immediately.
        Assert.Equal(3, Volatile.Read(ref disposedCount));

        allowFirstFinish.TrySetResult();
        await finalLeaseDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(5);
        while (service.IsIndexing && DateTime.UtcNow < deadline)
        {
            await Task.Delay(10);
        }

        Assert.False(service.IsIndexing);
        Assert.Equal(new[] { "ATT1", "ATT2", "ATT3" }, indexedKeys.ToArray());
        Assert.Equal(5, Volatile.Read(ref disposedCount));
    }

    [Fact]
    public async Task TriggerBackgroundIndexIfReady_FullLibraryRequestSubsumesPendingSingleKeys()
    {
        using var db = new VaultDatabase(_tempRoot);
        var firstEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowFirstFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var fullLibraryRan = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var singleKeys = new ConcurrentQueue<string>();
        int fullLibraryCalls = 0;

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexLibraryAsync: (database, embedder, rebuild, onProgress, ct) =>
            {
                Interlocked.Increment(ref fullLibraryCalls);
                fullLibraryRan.TrySetResult();
                return Task.FromResult(new IndexSummary(2, 0, 0, 2, false, LibraryIndexer.GetStats(database, false)));
            },
            indexSingleAttachmentAsync: async (database, embedder, attKey, onProgress, ct) =>
            {
                if (attKey == "ATT1")
                {
                    firstEntered.TrySetResult();
                    await allowFirstFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                }
                singleKeys.Enqueue(attKey);
                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            });

        int disposedCount = 0;
        var lastLeaseDisposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        service.TriggerBackgroundIndexIfReady(db, "ATT1", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        await firstEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        service.TriggerBackgroundIndexIfReady(db, "ATT3", null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        service.TriggerBackgroundIndexIfReady(db, null, null, new CallbackDisposable(() => Interlocked.Increment(ref disposedCount)));
        service.TriggerBackgroundIndexIfReady(db, "ATT4", null, new CallbackDisposable(() =>
        {
            Interlocked.Increment(ref disposedCount);
            lastLeaseDisposed.TrySetResult();
        }));

        allowFirstFinish.TrySetResult();
        await fullLibraryRan.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await lastLeaseDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(5);
        while (service.IsIndexing && DateTime.UtcNow < deadline)
        {
            await Task.Delay(10);
        }

        Assert.False(service.IsIndexing);
        Assert.Equal(new[] { "ATT1" }, singleKeys.ToArray());
        Assert.Equal(1, Volatile.Read(ref fullLibraryCalls));
        Assert.Equal(5, Volatile.Read(ref disposedCount));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task TriggerBackgroundIndexIfReady_InvalidateVaultOrDispose_ClearsPendingQueueAndDisposesLeasesImmediately(bool disposeService)
    {
        using var db = new VaultDatabase(_tempRoot);
        var firstEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var firstCancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowFirstExit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var indexedKeys = new ConcurrentQueue<string>();

        var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexSingleAttachmentAsync: async (database, embedder, attKey, onProgress, ct) =>
            {
                indexedKeys.Enqueue(attKey);
                if (attKey == "ATT1")
                {
                    firstEntered.TrySetResult();
                    try
                    {
                        await Task.Delay(Timeout.Infinite, ct);
                    }
                    catch (OperationCanceledException)
                    {
                        firstCancelled.TrySetResult();
                        await allowFirstExit.Task.WaitAsync(TimeSpan.FromSeconds(5));
                        throw;
                    }
                }
                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            });

        try
        {
            var lease1Disposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            int lease2Disposed = 0;
            int lease3Disposed = 0;

            service.TriggerBackgroundIndexIfReady(db, "ATT1", null, new CallbackDisposable(() => lease1Disposed.TrySetResult()));
            await firstEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

            service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() => Interlocked.Increment(ref lease2Disposed)));
            service.TriggerBackgroundIndexIfReady(db, "ATT3", null, new CallbackDisposable(() => Interlocked.Increment(ref lease3Disposed)));

            Assert.Equal(1, Volatile.Read(ref lease2Disposed));
            Assert.Equal(0, Volatile.Read(ref lease3Disposed));

            if (disposeService)
            {
                service.Dispose();
            }
            else
            {
                service.InvalidateVault();
            }

            // Pending lease MUST be disposed synchronously before the active worker even exits.
            Assert.Equal(1, Volatile.Read(ref lease3Disposed));
            await firstCancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));

            allowFirstExit.TrySetResult();
            await lease1Disposed.Task.WaitAsync(TimeSpan.FromSeconds(5));

            var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(5);
            while (service.IsIndexing && DateTime.UtcNow < deadline)
            {
                await Task.Delay(10);
            }

            Assert.False(service.IsIndexing);
            Assert.Equal(new[] { "ATT1" }, indexedKeys.ToArray());
        }
        finally
        {
            service.Dispose();
        }
    }

    [Fact]
    public async Task IndexLibraryAsync_ClearsObsoletePendingKeys_AndDrainsWorkQueuedDuringExplicitPass()
    {
        using var db = new VaultDatabase(_tempRoot);
        var bgEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bgCancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var explicitEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowExplicitFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var postExplicitIndexed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var singleKeys = new ConcurrentQueue<string>();

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FakeTextEmbedder(dimension: 4),
            indexLibraryAsync: async (database, embedder, rebuild, onProgress, ct) =>
            {
                explicitEntered.TrySetResult();
                await allowExplicitFinish.Task.WaitAsync(TimeSpan.FromSeconds(5));
                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            },
            indexSingleAttachmentAsync: async (database, embedder, attKey, onProgress, ct) =>
            {
                singleKeys.Enqueue(attKey);
                if (attKey == "ATT1")
                {
                    bgEntered.TrySetResult();
                    try
                    {
                        await Task.Delay(Timeout.Infinite, ct);
                    }
                    catch (OperationCanceledException)
                    {
                        bgCancelled.TrySetResult();
                        throw;
                    }
                }
                else if (attKey == "ATT3")
                {
                    postExplicitIndexed.TrySetResult();
                }
                return new IndexSummary(1, 0, 0, 1, false, LibraryIndexer.GetStats(database, false));
            });

        var lease1Disposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int lease2Disposed = 0;
        var lease3Disposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        service.TriggerBackgroundIndexIfReady(db, "ATT1", null, new CallbackDisposable(() => lease1Disposed.TrySetResult()));
        await bgEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        service.TriggerBackgroundIndexIfReady(db, "ATT2", null, new CallbackDisposable(() => Interlocked.Increment(ref lease2Disposed)));
        Assert.Equal(0, Volatile.Read(ref lease2Disposed));

        // Explicit IndexLibraryAsync supersedes ATT1 and clears obsolete pending ATT2 (disposing lease2 immediately).
        var explicitTask = service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        Assert.Equal(1, Volatile.Read(ref lease2Disposed));
        await bgCancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await lease1Disposed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await explicitEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // New PDF arrives while explicit IndexLibraryAsync is in-flight.
        service.TriggerBackgroundIndexIfReady(db, "ATT3", null, new CallbackDisposable(() => lease3Disposed.TrySetResult()));

        allowExplicitFinish.TrySetResult();
        await explicitTask;

        // ATT3 must be drained automatically after explicit pass finishes, and lease3 must be disposed.
        await postExplicitIndexed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await lease3Disposed.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(5);
        while (service.IsIndexing && DateTime.UtcNow < deadline)
        {
            await Task.Delay(10);
        }

        Assert.False(service.IsIndexing);
        Assert.Equal(new[] { "ATT1", "ATT3" }, singleKeys.ToArray());
    }
}
