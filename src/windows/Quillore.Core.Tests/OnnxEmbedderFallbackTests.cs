using Microsoft.ML.OnnxRuntime;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class OnnxEmbedderFallbackTests : IDisposable
{
    private readonly string _tempDir;
    private readonly QwenBpeTokenizer _tokenizer;

    public OnnxEmbedderFallbackTests()
    {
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

        var ex = Assert.Throws<InvalidOperationException>(() => embedder.Embed("hello", EmbeddingPurpose.Query));
        Assert.Contains("CPU runtime fault", ex.Message, StringComparison.Ordinal);
        Assert.Equal(0, fallbackFactoryCalls);
        Assert.Equal("CPU", embedder.ExecutionProvider);
    }

    private sealed class StubInferenceRunner(Func<IReadOnlyCollection<NamedOnnxValue>, float[]> onRun) : IOnnxInferenceRunner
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

        public void Dispose() => IsDisposed = true;
    }
}
