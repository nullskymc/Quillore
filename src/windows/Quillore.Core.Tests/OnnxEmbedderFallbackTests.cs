using System.Text.Json;
using Microsoft.ML.OnnxRuntime;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

[Collection("OnnxModelInstallerEnvTests")]
public sealed class OnnxEmbedderFallbackTests : IDisposable
{
    private readonly string _tempDir;
    private readonly QwenBpeTokenizer _tokenizer;
    private readonly string? _origForceCpu;

    public OnnxEmbedderFallbackTests()
    {
        _origForceCpu = Environment.GetEnvironmentVariable("QUILLORE_ONNX_CPU");
        Environment.SetEnvironmentVariable("QUILLORE_ONNX_CPU", null);
        OnnxModelInstaller.DirectMlProbeOverride = null;
        OnnxModelInstaller.ResetDirectMlCircuitBreakerForTests();

        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-embedder-fallback-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
        var tokPath = Path.Combine(_tempDir, OnnxEmbeddingContract.TokenizerFileName);
        File.WriteAllText(
            tokPath,
            """{"model":{"vocab":{"hello":1,"world":2,"<|endoftext|>":151643},"merges":[]}}""");
        _tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);
    }

    public void Dispose()
    {
        OnnxModelInstaller.DirectMlProbeOverride = null;
        OnnxModelInstaller.ResetDirectMlCircuitBreakerForTests();
        Environment.SetEnvironmentVariable("QUILLORE_ONNX_CPU", _origForceCpu);
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void Embed_RuntimeDirectMlFailure_DisposesFailedSessionFallsBackToCpuAndReturnsNormalizedVector()
    {
        const string expectedModelPath = "/fake/models/qwen3_onnx/model.onnx";
        var failedDmlRunner = new StubInferenceRunner(_ => throw new InvalidOperationException("DirectML DXGI_ERROR_DEVICE_REMOVED"));
        var cpuRunner = new StubInferenceRunner(_ => new[] { 3f, 4f, 0f, 0f });

        string? capturedFallbackPath = null;
        int cpuFactoryCalls = 0;

        using var embedder = new OnnxEmbedder(
            session: failedDmlRunner,
            modelPath: expectedModelPath,
            tokenizer: _tokenizer,
            executionProvider: "DirectML",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            cpuSessionFactory: path =>
            {
                cpuFactoryCalls++;
                capturedFallbackPath = path;
                return cpuRunner;
            });

        Assert.Equal("DirectML", embedder.ExecutionProvider);

        var vector = embedder.Embed("hello world", EmbeddingPurpose.Query);

        Assert.Equal("CPU", embedder.ExecutionProvider);
        Assert.True(failedDmlRunner.IsDisposed);
        Assert.Equal(1, failedDmlRunner.RunCount);
        Assert.Equal(1, cpuFactoryCalls);
        Assert.Equal(expectedModelPath, capturedFallbackPath);
        Assert.Equal(1, cpuRunner.RunCount);
        Assert.Equal(4, vector.Length);
        Assert.Equal(0.6f, vector[0], precision: 4);
        Assert.Equal(0.8f, vector[1], precision: 4);
        Assert.Equal(0f, vector[2], precision: 4);
        Assert.Equal(0f, vector[3], precision: 4);

        // Subsequent calls run directly on the CPU session without recreating it.
        var secondVector = embedder.Embed("hello", EmbeddingPurpose.Passage);
        Assert.Equal("CPU", embedder.ExecutionProvider);
        Assert.Equal(1, cpuFactoryCalls);
        Assert.Equal(2, cpuRunner.RunCount);
        Assert.Equal(0.6f, secondVector[0], precision: 4);
    }

    [Fact]
    public void Embed_RuntimeCpuFailure_DoesNotRetryFallbackAndThrows()
    {
        var failingCpuRunner = new StubInferenceRunner(_ => throw new InvalidOperationException("CPU runtime fault"));
        int fallbackFactoryCalls = 0;

        using var embedder = new OnnxEmbedder(
            session: failingCpuRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: _tokenizer,
            executionProvider: "CPU",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            cpuSessionFactory: _ =>
            {
                fallbackFactoryCalls++;
                return new StubInferenceRunner(_ => new[] { 1f, 0f, 0f, 0f });
            });

        var ex = Assert.Throws<EmbedderFaultException>(() => embedder.Embed("hello", EmbeddingPurpose.Query));
        Assert.Contains("CPU runtime fault", ex.Message, StringComparison.Ordinal);
        Assert.IsType<InvalidOperationException>(ex.InnerException);
        Assert.Equal("CPU runtime fault", ex.InnerException!.Message);
        Assert.True(embedder.IsPoisoned);
        Assert.True(failingCpuRunner.IsDisposed);
        Assert.Equal(0, fallbackFactoryCalls);
        Assert.Equal("CPU", embedder.ExecutionProvider);
        Assert.False(OnnxModelInstaller.IsDirectMlCircuitBroken);

        // Subsequent calls throw EmbedderFaultException (never ObjectDisposedException).
        Assert.Throws<EmbedderFaultException>(() => embedder.Embed("world", EmbeddingPurpose.Passage));
    }

    [Fact]
    public void Embed_RuntimeCpuFailure_SwallowsDisposeExceptionAndPreservesOriginalError()
    {
        var failingCpuRunner = new StubInferenceRunner(
            _ => throw new InvalidOperationException("CPU OOM"),
            onDispose: () => throw new IOException("dispose failed"));

        using var embedder = new OnnxEmbedder(
            session: failingCpuRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: _tokenizer,
            executionProvider: "CPU",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>());

        var ex = Assert.Throws<EmbedderFaultException>(() => embedder.Embed("hello", EmbeddingPurpose.Query));
        Assert.Contains("CPU OOM", ex.Message, StringComparison.Ordinal);
        Assert.IsType<InvalidOperationException>(ex.InnerException);
        Assert.Equal("CPU OOM", ex.InnerException!.Message);
        Assert.True(embedder.IsPoisoned);
        Assert.True(failingCpuRunner.IsDisposed);
    }

    [Fact]
    public void Embed_RuntimeCpuOperationCanceled_DoesNotPoisonOrWrap()
    {
        var cancelingCpuRunner = new StubInferenceRunner(_ => throw new OperationCanceledException("cancelled"));

        using var embedder = new OnnxEmbedder(
            session: cancelingCpuRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: _tokenizer,
            executionProvider: "CPU",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>());

        Assert.Throws<OperationCanceledException>(() => embedder.Embed("hello", EmbeddingPurpose.Query));
        Assert.False(embedder.IsPoisoned);
        Assert.False(cancelingCpuRunner.IsDisposed);
    }

    [Fact]
    public void Embed_DirectMlFallbackCpuFactoryThrows_MarksPoisonedTripsCircuitBreakerAndThrowsEmbedderFaultException()
    {
        OnnxModelInstaller.DirectMlProbeOverride = () => true;
        var failedDmlRunner = new StubInferenceRunner(_ => throw new InvalidOperationException("DirectML DXGI_ERROR_DEVICE_HUNG"));

        using var embedder = new OnnxEmbedder(
            session: failedDmlRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: _tokenizer,
            executionProvider: "DirectML",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            cpuSessionFactory: _ => throw new InvalidOperationException("CPU fallback init failed"));

        var firstEx = Assert.Throws<EmbedderFaultException>(() => embedder.Embed("hello", EmbeddingPurpose.Passage));
        Assert.Contains("CPU fallback init failed", firstEx.Message, StringComparison.Ordinal);
        Assert.True(embedder.IsPoisoned);
        Assert.True(failedDmlRunner.IsDisposed);
        Assert.True(OnnxModelInstaller.IsDirectMlCircuitBroken);
        Assert.False(OnnxModelInstaller.IsDirectMlAvailable());

        // Subsequent calls throw EmbedderFaultException (never ObjectDisposedException).
        Assert.Throws<EmbedderFaultException>(() => embedder.Embed("world", EmbeddingPurpose.Passage));
    }

    [Fact]
    public void EmbedBatch_RuntimeDirectMlFailure_TripsCircuitBreakerFallsBackToCpuRetriesAndSwitchesBatchSize()
    {
        OnnxModelInstaller.DirectMlProbeOverride = () => true;
        const string expectedModelPath = "/fake/models/qwen3_onnx/model.onnx";

        var failedDmlRunner = new BatchStubInferenceRunner(
            onRunBatch: (_, _) => throw new InvalidOperationException("DirectML DXGI_ERROR_DEVICE_REMOVED"));
        var observedCpuBatchSizes = new List<int>();
        var cpuRunner = new BatchStubInferenceRunner(
            onRunBatch: (inputs, lastTokenIndices) =>
            {
                observedCpuBatchSizes.Add(lastTokenIndices.Count);
                var results = new float[lastTokenIndices.Count][];
                for (int i = 0; i < lastTokenIndices.Count; i++)
                {
                    results[i] = new[] { 3f, 4f, 0f, 0f };
                }
                return results;
            });

        int cpuFactoryCalls = 0;
        using var embedder = new OnnxEmbedder(
            session: failedDmlRunner,
            modelPath: expectedModelPath,
            tokenizer: _tokenizer,
            executionProvider: "DirectML",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            cpuSessionFactory: _ =>
            {
                cpuFactoryCalls++;
                return cpuRunner;
            },
            supportsDynamicBatch: true,
            directMlBatchSize: 4,
            cpuBatchSize: 2);

        // 7 items: first DirectML mini-batch has size 4 (fails on DML, retried on CPU),
        // then remaining 3 items run on CPU with cpuBatchSize=2 -> batches of 2 and 1.
        var texts = Enumerable.Range(0, 7).Select(i => i % 2 == 0 ? "hello" : "hello world").ToArray();
        var vectors = embedder.EmbedBatch(texts, EmbeddingPurpose.Passage);

        Assert.Equal("CPU", embedder.ExecutionProvider);
        Assert.True(failedDmlRunner.IsDisposed);
        Assert.Equal(1, failedDmlRunner.BatchRunCount);
        Assert.Equal(1, cpuFactoryCalls);
        Assert.True(OnnxModelInstaller.IsDirectMlCircuitBroken);
        Assert.Equal(new[] { 4, 2, 1 }, observedCpuBatchSizes);
        Assert.Equal(7, vectors.Length);
        foreach (var v in vectors)
        {
            Assert.Equal(0.6f, v[0], precision: 4);
            Assert.Equal(0.8f, v[1], precision: 4);
        }
    }

    [Fact]
    public void EmbedBatch_DirectMlFallbackCpuRetryThrows_MarksPoisonedDisposesCpuSessionAndThrowsEmbedderFaultException()
    {
        OnnxModelInstaller.DirectMlProbeOverride = () => true;
        var failedDmlRunner = new BatchStubInferenceRunner(
            onRunBatch: (_, _) => throw new InvalidOperationException("DirectML TDR"));
        var failedCpuRunner = new BatchStubInferenceRunner(
            onRunBatch: (_, _) => throw new InvalidOperationException("CPU batch retry fault"));

        using var embedder = new OnnxEmbedder(
            session: failedDmlRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: _tokenizer,
            executionProvider: "DirectML",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            cpuSessionFactory: _ => failedCpuRunner,
            supportsDynamicBatch: true);

        var ex = Assert.Throws<EmbedderFaultException>(() =>
            embedder.EmbedBatch(new[] { "hello", "world", "hello world" }, EmbeddingPurpose.Passage));

        Assert.Contains("CPU batch retry fault", ex.Message, StringComparison.Ordinal);
        Assert.True(embedder.IsPoisoned);
        Assert.True(failedDmlRunner.IsDisposed);
        Assert.True(failedCpuRunner.IsDisposed);
        Assert.True(OnnxModelInstaller.IsDirectMlCircuitBroken);
        Assert.Equal(1, failedDmlRunner.BatchRunCount);
        Assert.Equal(1, failedCpuRunner.BatchRunCount);

        // Subsequent batch calls immediately throw EmbedderFaultException.
        Assert.Throws<EmbedderFaultException>(() =>
            embedder.EmbedBatch(new[] { "hello", "world" }, EmbeddingPurpose.Passage));
    }

    [Fact]
    public async Task DirectMlCircuitBreaker_TripsOnRuntimeFailure_StaysOnCpuAfterIdleUnloadAndReload()
    {
        OnnxModelInstaller.DirectMlProbeOverride = () => true;
        var vaultRoot = Path.Combine(_tempDir, "vault");
        Directory.CreateDirectory(vaultRoot);
        using var db = new VaultDatabase(vaultRoot);
        SeedSingleChunk(db);

        int dmlFactoryCalls = 0;
        int cpuFactoryCalls = 0;
        var createdEmbedders = new List<OnnxEmbedder>();

        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () =>
            {
                var (runner, provider) = OnnxEmbedder.CreateSessionWithFallback<IOnnxInferenceRunner>(
                    "/fake/model.onnx",
                    directMlFactory: _ =>
                    {
                        dmlFactoryCalls++;
                        return new StubInferenceRunner(_ => throw new InvalidOperationException("DirectML TDR timeout"));
                    },
                    cpuFactory: _ =>
                    {
                        cpuFactoryCalls++;
                        return new StubInferenceRunner(_ => new[] { 1f, 0f, 0f, 0f });
                    });

                var emb = new OnnxEmbedder(
                    session: runner,
                    modelPath: "/fake/model.onnx",
                    tokenizer: _tokenizer,
                    executionProvider: provider,
                    dimension: 4,
                    inputsAreInt32: false,
                    fixedSequenceLength: null,
                    hasPositionIds: false,
                    outputName: "last_hidden_state",
                    emptyPastKvInputs: new List<NamedOnnxValue>(),
                    cpuSessionFactory: _ =>
                    {
                        cpuFactoryCalls++;
                        return new StubInferenceRunner(_ => new[] { 1f, 0f, 0f, 0f });
                    });
                createdEmbedders.Add(emb);
                return emb;
            });

        // Before failure, DirectML is reported as available.
        var initialStatus = service.GetModelStatus();
        Assert.Equal("DirectML GPU", initialStatus.acceleratorLabel);
        Assert.True(initialStatus.neuralEngineAvailable);

        // First query starts on DirectML, faults at runtime, falls back to CPU, and trips the circuit breaker.
        var firstResp = await service.QueryAsync(db, new SearchRequest("hello", Mode: "hybrid"));
        Assert.Null(firstResp.warning);
        Assert.NotEmpty(firstResp.results);
        Assert.Equal(1, dmlFactoryCalls);
        Assert.Equal(1, cpuFactoryCalls);
        Assert.Single(createdEmbedders);
        Assert.Equal("CPU", createdEmbedders[0].ExecutionProvider);
        Assert.True(OnnxModelInstaller.IsDirectMlCircuitBroken);

        // Trigger 60-second idle unload; embedder is now unloaded.
        service.OnIdleTick();

        // Even while unloaded, GetModelStatus must report ONNX CPU and neuralEngineAvailable=false.
        var unloadedStatus = service.GetModelStatus();
        Assert.Equal("ONNX CPU", unloadedStatus.acceleratorLabel);
        Assert.False(unloadedStatus.neuralEngineAvailable);

        // Next query reloads the embedder; it must start directly on CPU without calling DirectML again.
        var secondResp = await service.QueryAsync(db, new SearchRequest("hello", Mode: "hybrid"));
        Assert.Null(secondResp.warning);
        Assert.NotEmpty(secondResp.results);
        Assert.Equal(1, dmlFactoryCalls);
        Assert.Equal(2, cpuFactoryCalls);
        Assert.Equal(2, createdEmbedders.Count);
        Assert.Equal("CPU", createdEmbedders[1].ExecutionProvider);
        Assert.Equal("ONNX CPU", service.GetModelStatus().acceleratorLabel);
    }

    [Fact]
    public void IsDirectMlAvailable_PreservesQuilloreOnnxCpuOverride()
    {
        OnnxModelInstaller.DirectMlProbeOverride = () => true;
        Assert.True(OnnxModelInstaller.IsDirectMlAvailable());

        Environment.SetEnvironmentVariable("QUILLORE_ONNX_CPU", "1");
        Assert.False(OnnxModelInstaller.IsDirectMlAvailable());
        Assert.Equal("ONNX CPU", new OnnxModelInstaller().GetStatus().acceleratorLabel);

        Environment.SetEnvironmentVariable("QUILLORE_ONNX_CPU", null);
        Assert.True(OnnxModelInstaller.IsDirectMlAvailable());
    }

    private static void SeedSingleChunk(VaultDatabase db)
    {
        using var itemDoc = JsonDocument.Parse("""{"title":"Hello Paper","kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(itemDoc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var pdfPath = Path.Combine(db.VaultRoot, "hello.pdf");
        File.WriteAllBytes(pdfPath, "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n"u8.ToArray());
        var attKey = db.ImportLocalPdf(itemKey, pdfPath);

        lock (db.SyncRoot)
        {
            var vec = new[] { 1f, 0f, 0f, 0f };
            var vecBytes = new byte[vec.Length * sizeof(float)];
            Buffer.BlockCopy(vec, 0, vecBytes, 0, vecBytes.Length);
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ('c1', $ik, $ak, 'sha', 1, 0, 'hello world semantic test', $emb)";
            cmd.Parameters.AddWithValue("$ik", itemKey);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$emb", vecBytes);
            cmd.ExecuteNonQuery();

            using var fts = db.Connection.CreateCommand();
            fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES (last_insert_rowid(), 'c1', $ik, $txt)";
            fts.Parameters.AddWithValue("$ik", itemKey);
            fts.Parameters.AddWithValue("$txt", SearchTextTokenizer.TokenizeForIndex("hello world semantic test"));
            fts.ExecuteNonQuery();
        }
    }

    private sealed class StubInferenceRunner(
        Func<IReadOnlyCollection<NamedOnnxValue>, float[]> onRun,
        Action? onDispose = null) : IOnnxInferenceRunner
    {
        public int RunCount { get; private set; }
        public bool IsDisposed { get; private set; }

        public float[] RunAndExtract(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            int lastTokenIndex)
        {
            RunCount++;
            return onRun(inputs);
        }

        public void Dispose()
        {
            IsDisposed = true;
            onDispose?.Invoke();
        }
    }

    private sealed class BatchStubInferenceRunner(
        Func<IReadOnlyCollection<NamedOnnxValue>, IReadOnlyList<int>, float[][]> onRunBatch) : IOnnxInferenceRunner
    {
        public int SingleRunCount { get; private set; }
        public int BatchRunCount { get; private set; }
        public bool IsDisposed { get; private set; }

        public float[] RunAndExtract(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            int lastTokenIndex)
        {
            SingleRunCount++;
            return onRunBatch(inputs, new[] { lastTokenIndex })[0];
        }

        public float[][] RunAndExtractBatch(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            IReadOnlyList<int> lastTokenIndices)
        {
            BatchRunCount++;
            return onRunBatch(inputs, lastTokenIndices);
        }

        public void Dispose() => IsDisposed = true;
    }
}
