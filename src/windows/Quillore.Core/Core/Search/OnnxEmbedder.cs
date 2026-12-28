using Microsoft.ML.OnnxRuntime;
using Microsoft.ML.OnnxRuntime.Tensors;

namespace Quillore.Windows.Core.Search;

/// <summary>
/// Thrown when the underlying ONNX embedding session enters an unrecoverable or poisoned state
/// (for example, DirectML fallback to CPU fails or the session can no longer serve inference).
/// </summary>
public sealed class EmbedderFaultException : Exception
{
    public EmbedderFaultException(string message, Exception? innerException = null)
        : base(message, innerException)
    {
    }
}

internal interface ITextEmbedder : IDisposable
{
    string EmbedderId { get; }
    string ExecutionProvider { get; }
    int Dimension { get; }
    bool IsPoisoned => false;
    int TokenCount(string text);
    float[] Embed(string text, EmbeddingPurpose purpose);
}

internal interface IOnnxInferenceRunner : IDisposable
{
    float[] RunAndExtract(
        IReadOnlyCollection<NamedOnnxValue> inputs,
        IReadOnlyCollection<string> outputNames,
        string outputName,
        int lastTokenIndex);
}

/// <summary>
/// On-demand Qwen3-Embedding ONNX Runtime runner with DirectML GPU acceleration and automatic CPU fallback.
/// Serializes <see cref="InferenceSession.Run"/> calls for DirectML thread safety.
/// </summary>
public sealed class OnnxEmbedder : ITextEmbedder
{
    public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
    public string ExecutionProvider => _executionProvider;
    public int Dimension { get; }
    public bool IsPoisoned => _poisoned;

    private readonly object _inferLock = new();
    private readonly string _modelPath;
    private readonly QwenBpeTokenizer _tokenizer;
    private readonly bool _inputsAreInt32;
    private readonly int? _fixedSequenceLength;
    private readonly bool _hasPositionIds;
    private readonly string _outputName;
    private readonly string[] _outputNames;
    private readonly List<NamedOnnxValue> _emptyPastKvInputs;
    private readonly Func<string, IOnnxInferenceRunner> _cpuSessionFactory;
    private IOnnxInferenceRunner? _session;
    private volatile string _executionProvider;
    private volatile bool _poisoned;
    private bool _disposed;

    internal OnnxEmbedder(
        IOnnxInferenceRunner session,
        string modelPath,
        QwenBpeTokenizer tokenizer,
        string executionProvider,
        int dimension,
        bool inputsAreInt32,
        int? fixedSequenceLength,
        bool hasPositionIds,
        string outputName,
        List<NamedOnnxValue> emptyPastKvInputs,
        Func<string, IOnnxInferenceRunner>? cpuSessionFactory = null)
    {
        _session = session;
        _modelPath = modelPath;
        _tokenizer = tokenizer;
        _executionProvider = executionProvider;
        Dimension = dimension;
        _inputsAreInt32 = inputsAreInt32;
        _fixedSequenceLength = fixedSequenceLength;
        _hasPositionIds = hasPositionIds;
        _outputName = outputName;
        _outputNames = new[] { outputName };
        _emptyPastKvInputs = emptyPastKvInputs;
        _cpuSessionFactory = cpuSessionFactory ?? (path => new InferenceSessionRunner(CreateCpuSession(path)));
    }

    public static OnnxEmbedder Load(string modelDir)
    {
        var modelPath = OnnxEmbeddingContract.FindModelFile(modelDir)
            ?? throw new FileNotFoundException($"No ONNX model file found in: {modelDir}");
        var tokenizerPath = Path.Combine(modelDir, OnnxEmbeddingContract.TokenizerFileName);
        if (!File.Exists(tokenizerPath))
        {
            throw new FileNotFoundException($"Tokenizer file not found: {tokenizerPath}", tokenizerPath);
        }

        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokenizerPath);
        var (session, ep) = CreateSessionWithFallback(modelPath);

        try
        {
            var inputMeta = session.InputMetadata;
            var outputMeta = session.OutputMetadata;

            bool inputsAreInt32 = false;
            int? fixedSeqLen = null;
            if (inputMeta.TryGetValue("input_ids", out var idMeta))
            {
                inputsAreInt32 = idMeta.ElementType == typeof(int);
                var dims = idMeta.Dimensions;
                if (dims.Length >= 2 && dims[1] > 0)
                {
                    fixedSeqLen = dims[1];
                }
            }

            bool hasPositionIds = inputMeta.ContainsKey("position_ids");
            var emptyPastKv = BuildEmptyPastKvInputs(inputMeta);

            string outputName = SelectOutputName(outputMeta.Keys);

            int dimension = OnnxEmbeddingContract.VectorDimension;
            if (outputMeta.TryGetValue(outputName, out var outMeta))
            {
                var outDims = outMeta.Dimensions;
                if (outDims.Length >= 2 && outDims[^1] > 0)
                {
                    dimension = outDims[^1];
                }
            }

            return new OnnxEmbedder(
                new InferenceSessionRunner(session),
                modelPath,
                tokenizer,
                ep,
                dimension,
                inputsAreInt32,
                fixedSeqLen,
                hasPositionIds,
                outputName,
                emptyPastKv);
        }
        catch
        {
            session.Dispose();
            throw;
        }
    }

    public int TokenCount(string text) => _tokenizer.TokenCount(text);

    public float[] Embed(string text, EmbeddingPurpose purpose)
    {
        var prepared = _tokenizer.Prepare(text, purpose, _fixedSequenceLength);
        var seqLen = prepared.InputIds.Length;
        var shape = new[] { 1, seqLen };

        var inputs = new List<NamedOnnxValue>(3 + _emptyPastKvInputs.Count);
        if (_inputsAreInt32)
        {
            var ids = new int[seqLen];
            var mask = new int[seqLen];
            for (int i = 0; i < seqLen; i++)
            {
                ids[i] = (int)prepared.InputIds[i];
                mask[i] = (int)prepared.AttentionMask[i];
            }
            inputs.Add(NamedOnnxValue.CreateFromTensor("input_ids", new DenseTensor<int>(ids, shape)));
            inputs.Add(NamedOnnxValue.CreateFromTensor("attention_mask", new DenseTensor<int>(mask, shape)));
            if (_hasPositionIds)
            {
                var pos = new int[seqLen];
                for (int i = 0; i < seqLen; i++) pos[i] = (int)prepared.PositionIds[i];
                inputs.Add(NamedOnnxValue.CreateFromTensor("position_ids", new DenseTensor<int>(pos, shape)));
            }
        }
        else
        {
            inputs.Add(NamedOnnxValue.CreateFromTensor("input_ids", new DenseTensor<long>(prepared.InputIds, shape)));
            inputs.Add(NamedOnnxValue.CreateFromTensor("attention_mask", new DenseTensor<long>(prepared.AttentionMask, shape)));
            if (_hasPositionIds)
            {
                inputs.Add(NamedOnnxValue.CreateFromTensor("position_ids", new DenseTensor<long>(prepared.PositionIds, shape)));
            }
        }

        if (_emptyPastKvInputs.Count > 0)
        {
            inputs.AddRange(_emptyPastKvInputs);
        }

        float[] vector;
        lock (_inferLock)
        {
            if (_poisoned)
            {
                throw new EmbedderFaultException("ONNX embedder session is in a faulted state and must be reloaded.");
            }
            if (_disposed || _session is null)
            {
                throw new ObjectDisposedException(nameof(OnnxEmbedder));
            }
            try
            {
                vector = _session.RunAndExtract(inputs, _outputNames, _outputName, prepared.LastTokenIndex);
            }
            catch (Exception dmlEx) when (string.Equals(_executionProvider, "DirectML", StringComparison.Ordinal))
            {
                // Trip the process-wide DirectML circuit breaker so subsequent reloads
                // after idle unloads stay on CPU without retrying DirectML.
                OnnxModelInstaller.TripDirectMlCircuitBreaker();

                // Runtime DirectML failure (e.g. GPU driver reset, TDR, or VRAM exhaustion):
                // dispose the failed session, rebuild on CPU, and retry inference once.
                var failedSession = _session;
                _session = null;
                try { failedSession.Dispose(); } catch { }

                IOnnxInferenceRunner cpuSession;
                try
                {
                    cpuSession = _cpuSessionFactory(_modelPath);
                }
                catch (Exception cpuEx)
                {
                    _poisoned = true;
                    throw new EmbedderFaultException(
                        $"DirectML inference failed ({dmlEx.Message}) and CPU fallback initialization failed ({cpuEx.Message}).",
                        cpuEx);
                }

                _session = cpuSession;
                _executionProvider = "CPU";

                try
                {
                    vector = _session.RunAndExtract(inputs, _outputNames, _outputName, prepared.LastTokenIndex);
                }
                catch (Exception cpuRunEx)
                {
                    _poisoned = true;
                    var failedCpuSession = _session;
                    _session = null;
                    try { failedCpuSession.Dispose(); } catch { }
                    throw new EmbedderFaultException(
                        $"CPU fallback inference failed after DirectML fault: {cpuRunEx.Message}",
                        cpuRunEx);
                }
            }
            catch (Exception cpuRunEx) when (cpuRunEx is not OperationCanceledException and not EmbedderFaultException)
            {
                // Runtime non-DirectML (CPU) inference failure: poison and dispose the failed
                // session so OnnxSearchService evicts it and LibraryIndexer aborts early.
                _poisoned = true;
                var failedSession = _session;
                _session = null;
                try { failedSession?.Dispose(); } catch { }
                throw new EmbedderFaultException(
                    $"ONNX {_executionProvider} inference failed: {cpuRunEx.Message}",
                    cpuRunEx);
            }
        }

        return VectorMath.L2Normalize(vector);
    }

    public void Dispose()
    {
        lock (_inferLock)
        {
            if (_disposed) return;
            _disposed = true;
            _session?.Dispose();
            _session = null;
        }
    }

    private static (InferenceSession Session, string Provider) CreateSessionWithFallback(string modelPath) =>
        CreateSessionWithFallback(modelPath, CreateDirectMlSession, CreateCpuSession);

    internal static (T Session, string Provider) CreateSessionWithFallback<T>(
        string modelPath,
        Func<string, T> directMlFactory,
        Func<string, T> cpuFactory)
    {
        if (OnnxModelInstaller.IsDirectMlAvailable())
        {
            try
            {
                return (directMlFactory(modelPath), "DirectML");
            }
            catch
            {
                OnnxModelInstaller.TripDirectMlCircuitBreaker();
            }
        }

        return (cpuFactory(modelPath), "CPU");
    }

    private static InferenceSession CreateDirectMlSession(string modelPath)
    {
        SessionOptions? dmlOptions = null;
        try
        {
            dmlOptions = new SessionOptions
            {
                GraphOptimizationLevel = GraphOptimizationLevel.ORT_ENABLE_ALL,
                EnableMemoryPattern = false,
                ExecutionMode = ExecutionMode.ORT_SEQUENTIAL,
            };
            dmlOptions.AppendExecutionProvider_DML(0);
            var session = new InferenceSession(modelPath, dmlOptions);
            dmlOptions.Dispose();
            return session;
        }
        catch
        {
            dmlOptions?.Dispose();
            throw;
        }
    }

    private static InferenceSession CreateCpuSession(string modelPath)
    {
        using var cpuOptions = new SessionOptions
        {
            GraphOptimizationLevel = GraphOptimizationLevel.ORT_ENABLE_ALL,
            EnableMemoryPattern = true,
            IntraOpNumThreads = Math.Clamp(Environment.ProcessorCount / 2, 1, 8),
        };
        return new InferenceSession(modelPath, cpuOptions);
    }

    private sealed class InferenceSessionRunner : IOnnxInferenceRunner
    {
        private readonly InferenceSession _session;

        public InferenceSessionRunner(InferenceSession session)
        {
            _session = session;
        }

        public float[] RunAndExtract(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            int lastTokenIndex)
        {
            using var results = _session.Run(inputs, outputNames);
            var outputValue = results.FirstOrDefault(r => r.Name == outputName)
                ?? results.FirstOrDefault()
                ?? throw new InvalidOperationException("ONNX model returned no output tensor.");
            return ExtractPooledVector(outputValue, lastTokenIndex);
        }

        public void Dispose() => _session.Dispose();
    }

    private static List<NamedOnnxValue> BuildEmptyPastKvInputs(IReadOnlyDictionary<string, NodeMetadata> inputMeta)
    {
        var list = new List<NamedOnnxValue>();
        foreach (var (name, meta) in inputMeta)
        {
            if (!name.StartsWith("past_key_values.", StringComparison.Ordinal))
            {
                continue;
            }
            var dims = meta.Dimensions;
            int numKvHeads = dims.Length > 1 && dims[1] > 0 ? dims[1] : 8;
            int headDim = dims.Length > 3 && dims[3] > 0 ? dims[3] : 128;
            var emptyShape = new[] { 1, numKvHeads, 0, headDim };

            if (meta.ElementType == typeof(Float16))
            {
                list.Add(NamedOnnxValue.CreateFromTensor(
                    name,
                    new DenseTensor<Float16>(Array.Empty<Float16>(), emptyShape)));
            }
            else
            {
                list.Add(NamedOnnxValue.CreateFromTensor(
                    name,
                    new DenseTensor<float>(Array.Empty<float>(), emptyShape)));
            }
        }
        return list;
    }

    internal static string SelectOutputName(IEnumerable<string> availableOutputNames)
    {
        string? first = null;
        bool hasEmbedding = false;
        bool hasSentenceEmbedding = false;

        foreach (var name in availableOutputNames)
        {
            first ??= name;
            if (string.Equals(name, "last_hidden_state", StringComparison.Ordinal))
            {
                return "last_hidden_state";
            }
            if (string.Equals(name, "embedding", StringComparison.Ordinal))
            {
                hasEmbedding = true;
            }
            else if (string.Equals(name, "sentence_embedding", StringComparison.Ordinal))
            {
                hasSentenceEmbedding = true;
            }
        }

        if (hasEmbedding) return "embedding";
        if (hasSentenceEmbedding) return "sentence_embedding";
        return first ?? throw new InvalidDataException("ONNX model exposes no output tensors.");
    }

    internal static float[] PoolTensor(Tensor<Float16> tensor, int lastTokenIndex)
    {
        var dims = tensor.Dimensions;
        if (dims.Length == 3)
        {
            int seqLen = dims[1];
            int hidden = dims[2];
            int tokIdx = Math.Clamp(lastTokenIndex, 0, Math.Max(0, seqLen - 1));
            var vec = new float[hidden];
            for (int i = 0; i < hidden; i++)
            {
                vec[i] = (float)tensor[0, tokIdx, i];
            }
            return vec;
        }
        if (dims.Length == 2)
        {
            int hidden = dims[1];
            var vec = new float[hidden];
            for (int i = 0; i < hidden; i++)
            {
                vec[i] = (float)tensor[0, i];
            }
            return vec;
        }
        throw new InvalidOperationException($"Unsupported Float16 output rank: {dims.Length}");
    }

    internal static float[] PoolTensor(Tensor<float> tensor, int lastTokenIndex)
    {
        var dims = tensor.Dimensions;
        if (dims.Length == 3)
        {
            int seqLen = dims[1];
            int hidden = dims[2];
            int tokIdx = Math.Clamp(lastTokenIndex, 0, Math.Max(0, seqLen - 1));
            var vec = new float[hidden];
            for (int i = 0; i < hidden; i++)
            {
                vec[i] = tensor[0, tokIdx, i];
            }
            return vec;
        }
        if (dims.Length == 2)
        {
            int hidden = dims[1];
            var vec = new float[hidden];
            for (int i = 0; i < hidden; i++)
            {
                vec[i] = tensor[0, i];
            }
            return vec;
        }
        throw new InvalidOperationException($"Unsupported Float32 output rank: {dims.Length}");
    }

    private static float[] ExtractPooledVector(DisposableNamedOnnxValue outputValue, int lastTokenIndex)
    {
        if (outputValue.ElementType == TensorElementType.Float16)
        {
            return PoolTensor(outputValue.AsTensor<Float16>(), lastTokenIndex);
        }
        else
        {
            return PoolTensor(outputValue.AsTensor<float>(), lastTokenIndex);
        }
    }
}
