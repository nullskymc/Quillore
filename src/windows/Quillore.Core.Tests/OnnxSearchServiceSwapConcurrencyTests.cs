using System.Collections.Concurrent;
using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.ML.OnnxRuntime;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

[Collection("OnnxModelInstallerEnvTests")]
public sealed class OnnxSearchServiceSwapConcurrencyTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _modelDir;
    private readonly string? _origModelDir;
    private readonly string? _origForceCpu;

    public OnnxSearchServiceSwapConcurrencyTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-onnx-swap-{Guid.NewGuid():N}");
        _modelDir = Path.Combine(_tempRoot, "models", "qwen3_onnx");
        Directory.CreateDirectory(_tempRoot);

        _origModelDir = Environment.GetEnvironmentVariable("QUILLORE_MODEL_DIR");
        _origForceCpu = Environment.GetEnvironmentVariable("QUILLORE_ONNX_CPU");
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_DIR", _modelDir);
        Environment.SetEnvironmentVariable("QUILLORE_ONNX_CPU", null);
        OnnxModelInstaller.DirectMlProbeOverride = null;
        OnnxModelInstaller.ResetDirectMlCircuitBreakerForTests();
    }

    public void Dispose()
    {
        OnnxModelInstaller.DirectMlProbeOverride = null;
        OnnxModelInstaller.ResetDirectMlCircuitBreakerForTests();
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_DIR", _origModelDir);
        Environment.SetEnvironmentVariable("QUILLORE_ONNX_CPU", _origForceCpu);
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public async Task InstallModelAsync_AllowsSearchDuringDownload_AndDrainsAllLeasesBeforeDirectoryMove()
    {
        SeedModelDirectory(_modelDir, "model-v1", """{"model":{"vocab":{"hello":1,"<|endoftext|>":151643},"merges":[]}}""");

        var vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);
        SeedItemWithChunk(db, "Swap Paper", "c1", "concurrent swap query test", new[] { 1f, 0f, 0f, 0f });

        var downloadStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowDownloadFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var swapEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowSwapFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var httpHandler = new AsyncStubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (path.EndsWith(".onnx", StringComparison.OrdinalIgnoreCase))
            {
                downloadStarted.TrySetResult();
                await allowDownloadFinish.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Encoding.UTF8.GetBytes("model-v2")),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(Encoding.UTF8.GetBytes("""{"model":{"vocab":{"hello":1,"<|endoftext|>":151643},"merges":[]}}""")),
            };
        });

        using var httpClient = new HttpClient(httpHandler);
        var installer = new OnnxModelInstaller(httpClient);

        var createdEmbedders = new ConcurrentBag<TrackedFakeEmbedder>();
        int factoryCalls = 0;
        using var activeQueryEntered = new ManualResetEventSlim(false);
        using var allowActiveQueryFinish = new ManualResetEventSlim(false);
        int blockFirstQuery = 1;

        var indexEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var indexCancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowIndexExit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        int leaseCountAtMove = -1;
        bool allPriorDisposedAtMove = false;
        int factoryCallsAtMoveStart = -1;
        int factoryCallsAtMoveEnd = -1;

        using var service = new OnnxSearchService(
            installer: installer,
            embedderFactory: () =>
            {
                Interlocked.Increment(ref factoryCalls);
                var emb = new TrackedFakeEmbedder(() =>
                {
                    if (Interlocked.Exchange(ref blockFirstQuery, 0) == 1)
                    {
                        activeQueryEntered.Set();
                        allowActiveQueryFinish.Wait(TimeSpan.FromSeconds(10));
                    }
                });
                createdEmbedders.Add(emb);
                return emb;
            },
            indexLibraryAsync: async (database, embedder, rebuild, onProgress, ct) =>
            {
                indexEntered.TrySetResult();
                try
                {
                    await Task.Delay(Timeout.Infinite, ct);
                }
                catch (OperationCanceledException)
                {
                    indexCancelled.TrySetResult();
                    await allowIndexExit.Task.WaitAsync(TimeSpan.FromSeconds(10));
                    throw;
                }
                return new IndexSummary(0, 0, 0, 0, false, LibraryIndexer.GetStats(database, false));
            });

        installer.OnBeforeDirectoryMutation = op =>
        {
            if (op == "move")
            {
                leaseCountAtMove = service.ActiveLeaseCount;
                allPriorDisposedAtMove = createdEmbedders.All(e => e.IsDisposed);
                factoryCallsAtMoveStart = Volatile.Read(ref factoryCalls);
                swapEntered.TrySetResult();
                allowSwapFinish.Task.Wait(TimeSpan.FromSeconds(10));
                factoryCallsAtMoveEnd = Volatile.Read(ref factoryCalls);
            }
        };

        // Start an active query and active indexing pass holding leases on the v1 embedder.
        var activeQuery = service.QueryAsync(db, new SearchRequest("concurrent swap", Mode: "hybrid"));
        Assert.True(activeQueryEntered.Wait(TimeSpan.FromSeconds(5)));

        var activeIndex = service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        await indexEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(2, service.ActiveLeaseCount);

        // Start reinstall; download pauses on allowDownloadFinish.
        var installTask = service.InstallModelAsync(
            "https://mirror.example.invalid/repo",
            skipVerify: true,
            (_, _, _) => { });
        var completedFirst = await Task.WhenAny(downloadStarted.Task, installTask, Task.Delay(TimeSpan.FromSeconds(5)));
        if (ReferenceEquals(completedFirst, installTask))
        {
            await installTask; // rethrow any fault immediately
            Assert.Fail("InstallModelAsync completed without reaching download.");
        }
        Assert.True(downloadStarted.Task.IsCompleted, $"downloadStarted did not fire; installTask.Status={installTask.Status}");

        // During the download phase (outside swap window), concurrent searches MUST still succeed immediately.
        var queryDuringDownload = await service.QueryAsync(db, new SearchRequest("concurrent swap", Mode: "hybrid"));
        Assert.Null(queryDuringDownload.warning);
        Assert.NotEmpty(queryDuringDownload.results);
        Assert.False(indexCancelled.Task.IsCompleted, "Indexing should not be cancelled until the swap window.");

        // Finish download -> enters swap window -> cancels indexing and waits for active leases to drain.
        allowDownloadFinish.TrySetResult();
        await indexCancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(50);
        Assert.False(swapEntered.Task.IsCompleted, "Directory.Move must not run while active leases are still held.");

        // Release both active query and cancelled indexing leases.
        allowActiveQueryFinish.Set();
        allowIndexExit.TrySetResult();
        var activeQueryResp = await activeQuery;
        Assert.Null(activeQueryResp.warning);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => activeIndex);

        // Now Directory.Move executes inside the exclusive swap gate.
        await swapEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(0, leaseCountAtMove);
        Assert.True(allPriorDisposedAtMove, "All prior embedder instances must be disposed before Directory.Move.");

        // Start a query while the swap gate is held; it must block and NOT reload model.onnx during swap.
        var queryDuringSwap = service.QueryAsync(db, new SearchRequest("concurrent swap", Mode: "hybrid"));
        await Task.Delay(50);
        Assert.False(queryDuringSwap.IsCompleted, "Query must wait for exclusive swap gate to finish.");

        // Complete the swap.
        allowSwapFinish.TrySetResult();
        var status = await installTask;
        Assert.True(status.installed);
        Assert.Equal(factoryCallsAtMoveStart, factoryCallsAtMoveEnd);
        Assert.Equal("model-v2", File.ReadAllText(Path.Combine(_modelDir, OnnxEmbeddingContract.ModelFileName)));

        // Query that waited on swap now reloads a fresh embedder and succeeds.
        var postSwapResp = await queryDuringSwap;
        Assert.Null(postSwapResp.warning);
        Assert.NotEmpty(postSwapResp.results);
        Assert.Equal(2, Volatile.Read(ref factoryCalls));
    }

    [Fact]
    public async Task UninstallModelAsync_DrainsActiveLeasesBeforeDirectoryDelete_AndConcurrentQueryDegradesToLexical()
    {
        SeedModelDirectory(_modelDir, "model-v1", """{"model":{"vocab":{"hello":1,"<|endoftext|>":151643},"merges":[]}}""");

        var vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);
        SeedItemWithChunk(db, "Uninstall Paper", "c1", "uninstall concurrent query test", new[] { 1f, 0f, 0f, 0f });

        var installer = new OnnxModelInstaller();
        var createdEmbedders = new ConcurrentBag<TrackedFakeEmbedder>();
        int factoryCalls = 0;

        using var activeQueryEntered = new ManualResetEventSlim(false);
        using var allowActiveQueryFinish = new ManualResetEventSlim(false);
        int blockFirstQuery = 1;

        var indexEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var indexCancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowIndexExit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var deleteEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var allowDeleteFinish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        int leaseCountAtDelete = -1;
        bool allPriorDisposedAtDelete = false;
        int factoryCallsAtDeleteStart = -1;
        int factoryCallsAtDeleteEnd = -1;

        using var service = new OnnxSearchService(
            installer: installer,
            embedderFactory: () =>
            {
                Interlocked.Increment(ref factoryCalls);
                var emb = new TrackedFakeEmbedder(() =>
                {
                    if (Interlocked.Exchange(ref blockFirstQuery, 0) == 1)
                    {
                        activeQueryEntered.Set();
                        allowActiveQueryFinish.Wait(TimeSpan.FromSeconds(10));
                    }
                });
                createdEmbedders.Add(emb);
                return emb;
            },
            indexLibraryAsync: async (database, embedder, rebuild, onProgress, ct) =>
            {
                indexEntered.TrySetResult();
                try
                {
                    await Task.Delay(Timeout.Infinite, ct);
                }
                catch (OperationCanceledException)
                {
                    indexCancelled.TrySetResult();
                    await allowIndexExit.Task.WaitAsync(TimeSpan.FromSeconds(10));
                    throw;
                }
                return new IndexSummary(0, 0, 0, 0, false, LibraryIndexer.GetStats(database, false));
            });

        installer.OnBeforeDirectoryMutation = op =>
        {
            if (op == "delete")
            {
                leaseCountAtDelete = service.ActiveLeaseCount;
                allPriorDisposedAtDelete = createdEmbedders.All(e => e.IsDisposed);
                factoryCallsAtDeleteStart = Volatile.Read(ref factoryCalls);
                deleteEntered.TrySetResult();
                allowDeleteFinish.Task.Wait(TimeSpan.FromSeconds(10));
                factoryCallsAtDeleteEnd = Volatile.Read(ref factoryCalls);
            }
        };

        var activeQuery = service.QueryAsync(db, new SearchRequest("uninstall concurrent", Mode: "hybrid"));
        Assert.True(activeQueryEntered.Wait(TimeSpan.FromSeconds(5)));

        var activeIndex = service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        await indexEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(2, service.ActiveLeaseCount);

        var uninstallTask = service.UninstallModelAsync();
        await indexCancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(50);
        Assert.False(deleteEntered.Task.IsCompleted, "Directory.Delete must not run while active leases are held.");

        allowActiveQueryFinish.Set();
        allowIndexExit.TrySetResult();
        await activeQuery;
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => activeIndex);

        await deleteEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(0, leaseCountAtDelete);
        Assert.True(allPriorDisposedAtDelete, "All prior embedder instances must be disposed before Directory.Delete.");

        // Start a query while Directory.Delete is executing; it must not reload model.onnx and must degrade cleanly to lexical.
        var queryDuringDelete = service.QueryAsync(db, new SearchRequest("uninstall concurrent", Mode: "hybrid"));
        await Task.Delay(50);
        Assert.False(queryDuringDelete.IsCompleted);

        allowDeleteFinish.TrySetResult();
        var uninstallStatus = await uninstallTask;
        Assert.False(uninstallStatus.installed);
        Assert.False(Directory.Exists(_modelDir));
        Assert.Equal(factoryCallsAtDeleteStart, factoryCallsAtDeleteEnd);

        var degradedResp = await queryDuringDelete;
        Assert.NotNull(degradedResp.warning);
        Assert.NotEmpty(degradedResp.results);
        Assert.Equal(1, Volatile.Read(ref factoryCalls));
    }

    [Fact]
    public async Task IndexLibraryAsync_CpuFallbackThrowsOnFirstPdf_EvictsPoisonedEmbedderInsteadOfCascadingObjectDisposedException()
    {
        var vaultDir = Path.Combine(_tempRoot, "vault-poison");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);

        AddPdfItem(db, "Paper One", "p1.pdf", new[] { "First scientific paper about neural retrieval and semantic search architectures across large corpora." });
        AddPdfItem(db, "Paper Two", "p2.pdf", new[] { "Second scientific paper about vector search and approximate nearest neighbor indexing methods." });
        AddPdfItem(db, "Paper Three", "p3.pdf", new[] { "Third scientific paper about semantic embeddings and transformer pooling strategies for documents." });

        var tokPath = Path.Combine(_tempRoot, OnnxEmbeddingContract.TokenizerFileName);
        File.WriteAllText(
            tokPath,
            """{"model":{"vocab":{"paper":1,"first":2,"second":3,"third":4,"<|endoftext|>":151643},"merges":[]}}""");
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        int factoryCalls = 0;
        int dmlRunCalls = 0;
        OnnxEmbedder? poisonedEmbedder = null;
        var healthyRunner = new StubRunner(_ => new[] { 1f, 0f, 0f, 0f });

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                int call = Interlocked.Increment(ref factoryCalls);
                if (call == 1)
                {
                    var failingDml = new StubRunner(_ =>
                    {
                        Interlocked.Increment(ref dmlRunCalls);
                        throw new InvalidOperationException("DirectML DXGI_ERROR_DEVICE_REMOVED");
                    });
                    poisonedEmbedder = new OnnxEmbedder(
                        session: failingDml,
                        modelPath: "/fake/model.onnx",
                        tokenizer: tokenizer,
                        executionProvider: "DirectML",
                        dimension: 4,
                        inputsAreInt32: false,
                        fixedSequenceLength: null,
                        hasPositionIds: false,
                        outputName: "last_hidden_state",
                        emptyPastKvInputs: new List<NamedOnnxValue>(),
                        cpuSessionFactory: _ => throw new InvalidOperationException("CPU fallback session failed to initialize"));
                    return poisonedEmbedder;
                }

                return new OnnxEmbedder(
                    session: healthyRunner,
                    modelPath: "/fake/model.onnx",
                    tokenizer: tokenizer,
                    executionProvider: "CPU",
                    dimension: 4,
                    inputsAreInt32: false,
                    fixedSequenceLength: null,
                    hasPositionIds: false,
                    outputName: "last_hidden_state",
                    emptyPastKvInputs: new List<NamedOnnxValue>());
            });

        // First indexing pass must abort on the first PDF with EmbedderFaultException, NOT cascade across all 3 PDFs.
        var ex = await Assert.ThrowsAsync<EmbedderFaultException>(() =>
            service.IndexLibraryAsync(db, rebuild: false, onProgress: null));
        Assert.Contains("CPU fallback session failed to initialize", ex.Message, StringComparison.Ordinal);
        Assert.Equal(1, dmlRunCalls);
        Assert.NotNull(poisonedEmbedder);
        Assert.True(poisonedEmbedder!.IsPoisoned);
        Assert.Equal(0, service.ActiveLeaseCount);

        // Next indexing pass must reload a fresh embedder (proving the poisoned one was evicted) and index all 3 PDFs.
        var summary = await service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        Assert.Equal(2, factoryCalls);
        Assert.Equal(3, summary.indexed);
        Assert.Equal(0, summary.failed);
        Assert.False(summary.cancelled);
    }

    [Fact]
    public async Task TriggerBackgroundIndexIfReady_PoisonedEmbedder_EvictsCacheSoNextQueryReloads()
    {
        var vaultDir = Path.Combine(_tempRoot, "vault-bg-poison");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);
        AddPdfItem(db, "Paper One", "p1.pdf", new[] { "Background indexing fault paper with enough characters to pass the minimum page length threshold." });

        var tokPath = Path.Combine(_tempRoot, OnnxEmbeddingContract.TokenizerFileName);
        File.WriteAllText(
            tokPath,
            """{"model":{"vocab":{"paper":1,"background":2,"<|endoftext|>":151643},"merges":[]}}""");
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        int factoryCalls = 0;
        var bgDone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                int call = Interlocked.Increment(ref factoryCalls);
                if (call == 1)
                {
                    var failingDml = new StubRunner(_ => throw new InvalidOperationException("DirectML fault"));
                    return new OnnxEmbedder(
                        session: failingDml,
                        modelPath: "/fake/model.onnx",
                        tokenizer: tokenizer,
                        executionProvider: "DirectML",
                        dimension: 4,
                        inputsAreInt32: false,
                        fixedSequenceLength: null,
                        hasPositionIds: false,
                        outputName: "last_hidden_state",
                        emptyPastKvInputs: new List<NamedOnnxValue>(),
                        cpuSessionFactory: _ => throw new InvalidOperationException("CPU init fault"));
                }
                return new TrackedFakeEmbedder();
            });

        service.TriggerBackgroundIndexIfReady(
            db,
            singleAttachmentKey: null,
            onProgress: null,
            vaultLease: new CallbackDisposable(() => bgDone.TrySetResult()));

        await bgDone.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(1, factoryCalls);
        Assert.Equal(0, service.ActiveLeaseCount);

        // EnsureLoadedAsync must reload a fresh embedder instead of returning the poisoned one.
        var (lease, _) = await service.EnsureLoadedAsync(db);
        using (lease)
        {
            Assert.Equal(2, factoryCalls);
            Assert.False(lease.Embedder.IsPoisoned);
        }
    }

    [Fact]
    public async Task QueryAsync_CpuRuntimeFault_EvictsPoisonedEmbedderAndNextQueryReloads()
    {
        var vaultDir = Path.Combine(_tempRoot, "vault-cpu-query-poison");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);
        SeedItemWithChunk(db, "CPU Query Paper", "c-cpu-q1", "semantic query cpu fault recovery test", new[] { 1f, 0f, 0f, 0f });

        var tokPath = Path.Combine(_tempRoot, OnnxEmbeddingContract.TokenizerFileName);
        File.WriteAllText(
            tokPath,
            """{"model":{"vocab":{"semantic":1,"query":2,"cpu":3,"<|endoftext|>":151643},"merges":[]}}""");
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        int factoryCalls = 0;
        OnnxEmbedder? faultedEmbedder = null;
        StubRunner? failingCpuRunner = null;
        var healthyRunner = new StubRunner(_ => new[] { 1f, 0f, 0f, 0f });

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                int call = Interlocked.Increment(ref factoryCalls);
                if (call == 1)
                {
                    failingCpuRunner = new StubRunner(_ => throw new InvalidOperationException("CPU query runtime fault"));
                    faultedEmbedder = new OnnxEmbedder(
                        session: failingCpuRunner,
                        modelPath: "/fake/model.onnx",
                        tokenizer: tokenizer,
                        executionProvider: "CPU",
                        dimension: 4,
                        inputsAreInt32: false,
                        fixedSequenceLength: null,
                        hasPositionIds: false,
                        outputName: "last_hidden_state",
                        emptyPastKvInputs: new List<NamedOnnxValue>());
                    return faultedEmbedder;
                }

                return new OnnxEmbedder(
                    session: healthyRunner,
                    modelPath: "/fake/model.onnx",
                    tokenizer: tokenizer,
                    executionProvider: "CPU",
                    dimension: 4,
                    inputsAreInt32: false,
                    fixedSequenceLength: null,
                    hasPositionIds: false,
                    outputName: "last_hidden_state",
                    emptyPastKvInputs: new List<NamedOnnxValue>());
            });

        // First query hits a CPU inference fault, degrades to lexical with an ONNX warning, and evicts the poisoned embedder.
        var firstResp = await service.QueryAsync(db, new SearchRequest("semantic query", Mode: "hybrid"));
        Assert.NotNull(firstResp.warning);
        Assert.Contains("ONNX", firstResp.warning, StringComparison.Ordinal);
        Assert.Contains("CPU query runtime fault", firstResp.warning, StringComparison.Ordinal);
        Assert.NotEmpty(firstResp.results);
        Assert.NotNull(faultedEmbedder);
        Assert.True(faultedEmbedder!.IsPoisoned);
        Assert.NotNull(failingCpuRunner);
        Assert.True(failingCpuRunner!.IsDisposed);
        Assert.Equal(0, service.ActiveLeaseCount);
        Assert.False(service.GetServerStatus().ModelLoaded);

        // Next query reloads a fresh healthy CPU embedder and succeeds without warning.
        var secondResp = await service.QueryAsync(db, new SearchRequest("semantic query", Mode: "hybrid"));
        Assert.Null(secondResp.warning);
        Assert.NotEmpty(secondResp.results);
        Assert.Equal(2, factoryCalls);
        Assert.True(service.GetServerStatus().ModelLoaded);
    }

    [Fact]
    public async Task IndexLibraryAsync_CpuRuntimeFaultOnFirstPdf_AbortsEarlyEvictsEmbedderAndReloadsCleanly()
    {
        var vaultDir = Path.Combine(_tempRoot, "vault-cpu-index-poison");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);

        AddPdfItem(db, "CPU Paper One", "c1.pdf", new[] { "First CPU indexing paper about neural retrieval and semantic search architectures across corpora." });
        AddPdfItem(db, "CPU Paper Two", "c2.pdf", new[] { "Second CPU indexing paper about vector search and approximate nearest neighbor indexing methods." });
        AddPdfItem(db, "CPU Paper Three", "c3.pdf", new[] { "Third CPU indexing paper about semantic embeddings and transformer pooling strategies for documents." });

        var tokPath = Path.Combine(_tempRoot, OnnxEmbeddingContract.TokenizerFileName);
        File.WriteAllText(
            tokPath,
            """{"model":{"vocab":{"paper":1,"first":2,"second":3,"third":4,"<|endoftext|>":151643},"merges":[]}}""");
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        int factoryCalls = 0;
        int cpuRunCalls = 0;
        OnnxEmbedder? faultedEmbedder = null;
        StubRunner? failingCpuRunner = null;
        var healthyRunner = new StubRunner(_ => new[] { 1f, 0f, 0f, 0f });

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                int call = Interlocked.Increment(ref factoryCalls);
                if (call == 1)
                {
                    failingCpuRunner = new StubRunner(_ =>
                    {
                        Interlocked.Increment(ref cpuRunCalls);
                        throw new InvalidOperationException("CPU indexing runtime fault");
                    });
                    faultedEmbedder = new OnnxEmbedder(
                        session: failingCpuRunner,
                        modelPath: "/fake/model.onnx",
                        tokenizer: tokenizer,
                        executionProvider: "CPU",
                        dimension: 4,
                        inputsAreInt32: false,
                        fixedSequenceLength: null,
                        hasPositionIds: false,
                        outputName: "last_hidden_state",
                        emptyPastKvInputs: new List<NamedOnnxValue>());
                    return faultedEmbedder;
                }

                return new OnnxEmbedder(
                    session: healthyRunner,
                    modelPath: "/fake/model.onnx",
                    tokenizer: tokenizer,
                    executionProvider: "CPU",
                    dimension: 4,
                    inputsAreInt32: false,
                    fixedSequenceLength: null,
                    hasPositionIds: false,
                    outputName: "last_hidden_state",
                    emptyPastKvInputs: new List<NamedOnnxValue>());
            });

        // First indexing pass must abort on the first PDF with EmbedderFaultException instead of retrying remaining PDFs.
        var ex = await Assert.ThrowsAsync<EmbedderFaultException>(() =>
            service.IndexLibraryAsync(db, rebuild: false, onProgress: null));
        Assert.Contains("CPU indexing runtime fault", ex.Message, StringComparison.Ordinal);
        Assert.Equal(1, cpuRunCalls);
        Assert.NotNull(faultedEmbedder);
        Assert.True(faultedEmbedder!.IsPoisoned);
        Assert.NotNull(failingCpuRunner);
        Assert.True(failingCpuRunner!.IsDisposed);
        Assert.Equal(0, service.ActiveLeaseCount);
        Assert.False(service.GetServerStatus().ModelLoaded);

        // Next indexing pass reloads a fresh embedder and indexes all 3 PDFs cleanly.
        var summary = await service.IndexLibraryAsync(db, rebuild: false, onProgress: null);
        Assert.Equal(2, factoryCalls);
        Assert.Equal(3, summary.indexed);
        Assert.Equal(0, summary.failed);
        Assert.False(summary.cancelled);
    }

    [Fact]
    public async Task TriggerBackgroundIndexIfReady_CpuRuntimeFault_EvictsCacheSoNextQueryReloads()
    {
        var vaultDir = Path.Combine(_tempRoot, "vault-cpu-bg-poison");
        Directory.CreateDirectory(vaultDir);
        using var db = new VaultDatabase(vaultDir);
        AddPdfItem(db, "CPU BG Paper", "cbg1.pdf", new[] { "Background CPU indexing fault paper with enough characters to pass the minimum page length threshold." });

        var tokPath = Path.Combine(_tempRoot, OnnxEmbeddingContract.TokenizerFileName);
        File.WriteAllText(
            tokPath,
            """{"model":{"vocab":{"paper":1,"background":2,"<|endoftext|>":151643},"merges":[]}}""");
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        int factoryCalls = 0;
        OnnxEmbedder? faultedEmbedder = null;
        StubRunner? failingCpuRunner = null;
        var bgDone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                int call = Interlocked.Increment(ref factoryCalls);
                if (call == 1)
                {
                    failingCpuRunner = new StubRunner(_ => throw new InvalidOperationException("CPU background runtime fault"));
                    faultedEmbedder = new OnnxEmbedder(
                        session: failingCpuRunner,
                        modelPath: "/fake/model.onnx",
                        tokenizer: tokenizer,
                        executionProvider: "CPU",
                        dimension: 4,
                        inputsAreInt32: false,
                        fixedSequenceLength: null,
                        hasPositionIds: false,
                        outputName: "last_hidden_state",
                        emptyPastKvInputs: new List<NamedOnnxValue>());
                    return faultedEmbedder;
                }
                return new TrackedFakeEmbedder();
            });

        service.TriggerBackgroundIndexIfReady(
            db,
            singleAttachmentKey: null,
            onProgress: null,
            vaultLease: new CallbackDisposable(() => bgDone.TrySetResult()));

        await bgDone.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(1, factoryCalls);
        Assert.NotNull(faultedEmbedder);
        Assert.True(faultedEmbedder!.IsPoisoned);
        Assert.NotNull(failingCpuRunner);
        Assert.True(failingCpuRunner!.IsDisposed);
        Assert.Equal(0, service.ActiveLeaseCount);
        Assert.False(service.GetServerStatus().ModelLoaded);

        // Next load must create a fresh embedder instead of returning the poisoned CPU session.
        var (lease, _) = await service.EnsureLoadedAsync(db);
        using (lease)
        {
            Assert.Equal(2, factoryCalls);
            Assert.False(lease.Embedder.IsPoisoned);
        }
    }

    private static void SeedModelDirectory(string dir, string modelText, string tokenizerJson)
    {
        Directory.CreateDirectory(dir);
        File.WriteAllText(Path.Combine(dir, OnnxEmbeddingContract.ModelFileName), modelText);
        File.WriteAllText(Path.Combine(dir, OnnxEmbeddingContract.TokenizerFileName), tokenizerJson);
    }

    private static void SeedItemWithChunk(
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

    private static void AddPdfItem(
        VaultDatabase db,
        string title,
        string fileName,
        IReadOnlyList<string> pageTexts)
    {
        using var doc = JsonDocument.Parse(
            $$"""{"title":{{JsonSerializer.Serialize(title)}},"kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(doc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var srcPdf = Path.Combine(db.VaultRoot, fileName);
        TestPdfBuilder.CreatePdf(srcPdf, pageTexts);
        db.ImportLocalPdf(itemKey, srcPdf);
        File.Delete(srcPdf);
    }

    private sealed class TrackedFakeEmbedder(Action? onEmbed = null) : ITextEmbedder
    {
        private int _disposed;
        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "CPU";
        public int Dimension => 4;
        public bool IsDisposed => Volatile.Read(ref _disposed) != 0;

        public int TokenCount(string text) => Math.Max(1, text.Length / 4);

        public float[] Embed(string text, EmbeddingPurpose purpose)
        {
            ObjectDisposedException.ThrowIf(IsDisposed, this);
            onEmbed?.Invoke();
            ObjectDisposedException.ThrowIf(IsDisposed, this);
            return new[] { 1f, 0f, 0f, 0f };
        }

        public void Dispose() => Interlocked.Exchange(ref _disposed, 1);
    }

    private sealed class StubRunner(Func<IReadOnlyCollection<NamedOnnxValue>, float[]> onRun) : IOnnxInferenceRunner
    {
        public bool IsDisposed { get; private set; }

        public float[] RunAndExtract(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            int lastTokenIndex) => onRun(inputs);

        public void Dispose() => IsDisposed = true;
    }

    private sealed class AsyncStubHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private sealed class CallbackDisposable(Action onDispose) : IDisposable
    {
        public void Dispose() => onDispose();
    }
}
