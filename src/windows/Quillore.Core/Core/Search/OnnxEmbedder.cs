using System.Collections.Concurrent;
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

    float[][] EmbedBatch(
        IReadOnlyList<string> texts,
        EmbeddingPurpose purpose,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(texts);
        var results = new float[texts.Count][];
        for (int i = 0; i < texts.Count; i++)
        {
            ct.ThrowIfCancellationRequested();
            results[i] = Embed(texts[i], purpose);
        }
        return results;
    }
}

internal interface IOnnxInferenceRunner : IDisposable
{
    float[] RunAndExtract(
        IReadOnlyCollection<NamedOnnxValue> inputs,
        IReadOnlyCollection<string> outputNames,
        string outputName,
        int lastTokenIndex);

    float[][] RunAndExtractBatch(
        IReadOnlyCollection<NamedOnnxValue> inputs,
        IReadOnlyCollection<string> outputNames,
        string outputName,
        IReadOnlyList<int> lastTokenIndices)
    {
        var results = new float[lastTokenIndices.Count][];
        for (int i = 0; i < lastTokenIndices.Count; i++)
        {
            results[i] = RunAndExtract(inputs, outputNames, outputName, lastTokenIndices[i]);
        }
        return results;
    }
}

internal readonly record struct PastKvInputSpec(
    string Name,
    int NumKvHeads,
    int HeadDim,
    bool IsFloat16);

/// <summary>
/// On-demand Qwen3-Embedding ONNX Runtime runner with DirectML GPU acceleration and automatic CPU fallback.
/// Serializes <see cref="InferenceSession.Run"/> calls for DirectML thread safety.
/// </summary>
public sealed class OnnxEmbedder : ITextEmbedder
{
    internal const int DefaultDirectMlBatchSize = 16;
    internal const int DefaultCpuBatchSize = 8;

    public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
    public string ExecutionProvider => _executionProvider;
    public int Dimension { get; }
    public bool IsPoisoned => _poisoned;
    internal bool SupportsDynamicBatch => _supportsDynamicBatch;

    private readonly object _inferLock = new();
    private readonly string _modelPath;
    private readonly QwenBpeTokenizer _tokenizer;
    private readonly bool _inputsAreInt32;
    private readonly int? _fixedSequenceLength;
    private readonly bool _supportsDynamicBatch;
    private readonly bool _hasPositionIds;
    private readonly string _outputName;
    private readonly string[] _outputNames;
    private readonly IReadOnlyList<PastKvInputSpec> _pastKvSpecs;
    private readonly IReadOnlyList<NamedOnnxValue>? _legacyEmptyPastKvInputs;
    private readonly ConcurrentDictionary<int, IReadOnlyList<NamedOnnxValue>> _emptyPastKvCache = new();
    private readonly int _directMlBatchSize;
    private readonly int _cpuBatchSize;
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
        Func<string, IOnnxInferenceRunner>? cpuSessionFactory = null,
        bool supportsDynamicBatch = true,
        IReadOnlyList<PastKvInputSpec>? pastKvSpecs = null,
        int directMlBatchSize = DefaultDirectMlBatchSize,
        int cpuBatchSize = DefaultCpuBatchSize)
    {
        _session = session;
        _modelPath = modelPath;
        _tokenizer = tokenizer;
        _executionProvider = executionProvider;
        Dimension = dimension;
        _inputsAreInt32 = inputsAreInt32;
        _fixedSequenceLength = fixedSequenceLength;
        _supportsDynamicBatch = supportsDynamicBatch;
        _hasPositionIds = hasPositionIds;
        _outputName = outputName;
        _outputNames = new[] { outputName };
        _pastKvSpecs = pastKvSpecs ?? Array.Empty<PastKvInputSpec>();
        _legacyEmptyPastKvInputs = _pastKvSpecs.Count == 0 && emptyPastKvInputs.Count > 0
            ? emptyPastKvInputs
            : null;
        _directMlBatchSize = Math.Max(1, directMlBatchSize);
        _cpuBatchSize = Math.Max(1, cpuBatchSize);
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
            bool supportsDynamicBatch = false;
            if (inputMeta.TryGetValue("input_ids", out var idMeta))
            {
                inputsAreInt32 = idMeta.ElementType == typeof(int);
                var dims = idMeta.Dimensions;
                if (dims.Length >= 1 && dims[0] <= 0)
                {
                    supportsDynamicBatch = true;
                }
                if (dims.Length >= 2 && dims[1] > 0)
                {
                    fixedSeqLen = dims[1];
                }
            }

            bool hasPositionIds = inputMeta.ContainsKey("position_ids");
            var pastKvSpecs = ExtractPastKvSpecs(inputMeta, out bool pastKvFixesBatchSize);
            if (pastKvFixesBatchSize)
            {
                supportsDynamicBatch = false;
            }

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
                emptyPastKvInputs: new List<NamedOnnxValue>(),
                supportsDynamicBatch: supportsDynamicBatch,
                pastKvSpecs: pastKvSpecs);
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

        var emptyPastKv = GetEmptyPastKvInputs(batchSize: 1);
        var inputs = new List<NamedOnnxValue>(3 + emptyPastKv.Count);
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

        if (emptyPastKv.Count > 0)
        {
            inputs.AddRange(emptyPastKv);
        }

        var vector = ExecuteWithFallback(session =>
            session.RunAndExtract(inputs, _outputNames, _outputName, prepared.LastTokenIndex));
        return VectorMath.L2Normalize(vector);
    }

    public float[][] EmbedBatch(
        IReadOnlyList<string> texts,
        EmbeddingPurpose purpose,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(texts);
        ct.ThrowIfCancellationRequested();

        int count = texts.Count;
        if (count == 0)
        {
            return Array.Empty<float[]>();
        }

        if (count == 1)
        {
            return new[] { Embed(texts[0], purpose) };
        }

        if (!_supportsDynamicBatch)
        {
            var serialResults = new float[count][];
            for (int i = 0; i < count; i++)
            {
                ct.ThrowIfCancellationRequested();
                serialResults[i] = Embed(texts[i], purpose);
            }
            return serialResults;
        }

        var prepared = new PreparedTokens[count];
        var sortedIndices = new int[count];
        for (int i = 0; i < count; i++)
        {
            ct.ThrowIfCancellationRequested();
            prepared[i] = _tokenizer.Prepare(texts[i], purpose, _fixedSequenceLength);
            sortedIndices[i] = i;
        }

        Array.Sort(sortedIndices, (a, b) =>
        {
            int lenCmp = prepared[a].InputIds.Length.CompareTo(prepared[b].InputIds.Length);
            return lenCmp != 0 ? lenCmp : a.CompareTo(b);
        });

        var results = new float[count][];
        int offset = 0;
        while (offset < count)
        {
            ct.ThrowIfCancellationRequested();

            int maxBatchSize = string.Equals(_executionProvider, "DirectML", StringComparison.Ordinal)
                ? _directMlBatchSize
                : _cpuBatchSize;
            int batchSize = Math.Min(maxBatchSize, count - offset);

            var (inputs, lastTokenIndices) = BuildBatchInputs(prepared, sortedIndices, offset, batchSize);
            var rawVectors = ExecuteWithFallback(session =>
                session.RunAndExtractBatch(inputs, _outputNames, _outputName, lastTokenIndices));

            if (rawVectors.Length != batchSize)
            {
                throw new InvalidOperationException(
                    $"ONNX batch inference returned {rawVectors.Length} vectors for batch size {batchSize}.");
            }

            for (int row = 0; row < batchSize; row++)
            {
                results[sortedIndices[offset + row]] = VectorMath.L2Normalize(rawVectors[row]);
            }

            offset += batchSize;
        }

        return results;
    }

    private (List<NamedOnnxValue> Inputs, int[] LastTokenIndices) BuildBatchInputs(
        PreparedTokens[] prepared,
        int[] sortedIndices,
        int offset,
        int batchSize)
    {
        int maxSeqLen = 0;
        for (int row = 0; row < batchSize; row++)
        {
            int len = prepared[sortedIndices[offset + row]].InputIds.Length;
            if (len > maxSeqLen) maxSeqLen = len;
        }

        var shape = new[] { batchSize, maxSeqLen };
        var lastTokenIndices = new int[batchSize];
        var emptyPastKv = GetEmptyPastKvInputs(batchSize);
        var inputs = new List<NamedOnnxValue>(3 + emptyPastKv.Count);

        if (_inputsAreInt32)
        {
            var ids = new int[batchSize * maxSeqLen];
            var mask = new int[batchSize * maxSeqLen];
            var pos = _hasPositionIds ? new int[batchSize * maxSeqLen] : null;

            for (int row = 0; row < batchSize; row++)
            {
                var item = prepared[sortedIndices[offset + row]];
                int seqLen = item.InputIds.Length;
                int padLen = maxSeqLen - seqLen;
                int rowBase = row * maxSeqLen;

                for (int j = 0; j < padLen; j++)
                {
                    ids[rowBase + j] = OnnxEmbeddingContract.PadTokenId;
                    mask[rowBase + j] = 0;
                    if (pos is not null) pos[rowBase + j] = 0;
                }
                for (int j = 0; j < seqLen; j++)
                {
                    ids[rowBase + padLen + j] = (int)item.InputIds[j];
                    mask[rowBase + padLen + j] = (int)item.AttentionMask[j];
                    if (pos is not null) pos[rowBase + padLen + j] = (int)item.PositionIds[j];
                }

                lastTokenIndices[row] = padLen + item.LastTokenIndex;
            }

            inputs.Add(NamedOnnxValue.CreateFromTensor("input_ids", new DenseTensor<int>(ids, shape)));
            inputs.Add(NamedOnnxValue.CreateFromTensor("attention_mask", new DenseTensor<int>(mask, shape)));
            if (pos is not null)
            {
                inputs.Add(NamedOnnxValue.CreateFromTensor("position_ids", new DenseTensor<int>(pos, shape)));
            }
        }
        else
        {
            var ids = new long[batchSize * maxSeqLen];
            var mask = new long[batchSize * maxSeqLen];
            var pos = _hasPositionIds ? new long[batchSize * maxSeqLen] : null;

            for (int row = 0; row < batchSize; row++)
            {
                var item = prepared[sortedIndices[offset + row]];
                int seqLen = item.InputIds.Length;
                int padLen = maxSeqLen - seqLen;
                int rowBase = row * maxSeqLen;

                for (int j = 0; j < padLen; j++)
                {
                    ids[rowBase + j] = OnnxEmbeddingContract.PadTokenId;
                    mask[rowBase + j] = 0;
                    if (pos is not null) pos[rowBase + j] = 0;
                }
                for (int j = 0; j < seqLen; j++)
                {
                    ids[rowBase + padLen + j] = item.InputIds[j];
                    mask[rowBase + padLen + j] = item.AttentionMask[j];
                    if (pos is not null) pos[rowBase + padLen + j] = item.PositionIds[j];
                }

                lastTokenIndices[row] = padLen + item.LastTokenIndex;
            }

            inputs.Add(NamedOnnxValue.CreateFromTensor("input_ids", new DenseTensor<long>(ids, shape)));
            inputs.Add(NamedOnnxValue.CreateFromTensor("attention_mask", new DenseTensor<long>(mask, shape)));
            if (pos is not null)
            {
                inputs.Add(NamedOnnxValue.CreateFromTensor("position_ids", new DenseTensor<long>(pos, shape)));
            }
        }

        if (emptyPastKv.Count > 0)
        {
            inputs.AddRange(emptyPastKv);
        }

        return (inputs, lastTokenIndices);
    }

    private IReadOnlyList<NamedOnnxValue> GetEmptyPastKvInputs(int batchSize)
    {
        if (_pastKvSpecs.Count == 0)
        {
            return _legacyEmptyPastKvInputs ?? Array.Empty<NamedOnnxValue>();
        }
        return _emptyPastKvCache.GetOrAdd(batchSize, bs => BuildEmptyPastKvInputs(_pastKvSpecs, bs));
    }

    private T ExecuteWithFallback<T>(Func<IOnnxInferenceRunner, T> run)
    {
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
                return run(_session);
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
                    return run(_session);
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

        public float[][] RunAndExtractBatch(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            IReadOnlyList<int> lastTokenIndices)
        {
            using var results = _session.Run(inputs, outputNames);
            var outputValue = results.FirstOrDefault(r => r.Name == outputName)
                ?? results.FirstOrDefault()
                ?? throw new InvalidOperationException("ONNX model returned no output tensor.");
            return ExtractPooledVectors(outputValue, lastTokenIndices);
        }

        public void Dispose() => _session.Dispose();
    }

    internal static IReadOnlyList<PastKvInputSpec> ExtractPastKvSpecs(
        IReadOnlyDictionary<string, NodeMetadata> inputMeta,
        out bool fixesBatchSize)
    {
        var list = new List<PastKvInputSpec>();
        fixesBatchSize = false;
        foreach (var (name, meta) in inputMeta)
        {
            if (!name.StartsWith("past_key_values.", StringComparison.Ordinal))
            {
                continue;
            }
            var dims = meta.Dimensions;
            if (dims.Length >= 1 && dims[0] > 0)
            {
                fixesBatchSize = true;
            }
            int numKvHeads = dims.Length > 1 && dims[1] > 0 ? dims[1] : 8;
            int headDim = dims.Length > 3 && dims[3] > 0 ? dims[3] : 128;
            list.Add(new PastKvInputSpec(name, numKvHeads, headDim, meta.ElementType == typeof(Float16)));
        }
        return list;
    }

    internal static List<NamedOnnxValue> BuildEmptyPastKvInputs(
        IReadOnlyList<PastKvInputSpec> specs,
        int batchSize)
    {
        var list = new List<NamedOnnxValue>(specs.Count);
        foreach (var spec in specs)
        {
            var emptyShape = new[] { batchSize, spec.NumKvHeads, 0, spec.HeadDim };
            if (spec.IsFloat16)
            {
                list.Add(NamedOnnxValue.CreateFromTensor(
                    spec.Name,
                    new DenseTensor<Float16>(Array.Empty<Float16>(), emptyShape)));
            }
            else
            {
                list.Add(NamedOnnxValue.CreateFromTensor(
                    spec.Name,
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

    internal static float[][] PoolTensorBatch(Tensor<Float16> tensor, IReadOnlyList<int> lastTokenIndices)
    {
        var dims = tensor.Dimensions;
        if (dims.Length == 3)
        {
            int batch = dims[0];
            int seqLen = dims[1];
            int hidden = dims[2];
            if (batch < lastTokenIndices.Count)
            {
                throw new InvalidOperationException(
                    $"Float16 output batch size {batch} is smaller than requested batch size {lastTokenIndices.Count}.");
            }
            var results = new float[lastTokenIndices.Count][];
            for (int b = 0; b < lastTokenIndices.Count; b++)
            {
                int tokIdx = Math.Clamp(lastTokenIndices[b], 0, Math.Max(0, seqLen - 1));
                var vec = new float[hidden];
                for (int i = 0; i < hidden; i++)
                {
                    vec[i] = (float)tensor[b, tokIdx, i];
                }
                results[b] = vec;
            }
            return results;
        }
        if (dims.Length == 2)
        {
            int batch = dims[0];
            int hidden = dims[1];
            if (batch < lastTokenIndices.Count)
            {
                throw new InvalidOperationException(
                    $"Float16 output batch size {batch} is smaller than requested batch size {lastTokenIndices.Count}.");
            }
            var results = new float[lastTokenIndices.Count][];
            for (int b = 0; b < lastTokenIndices.Count; b++)
            {
                var vec = new float[hidden];
                for (int i = 0; i < hidden; i++)
                {
                    vec[i] = (float)tensor[b, i];
                }
                results[b] = vec;
            }
            return results;
        }
        throw new InvalidOperationException($"Unsupported Float16 output rank: {dims.Length}");
    }

    internal static float[][] PoolTensorBatch(Tensor<float> tensor, IReadOnlyList<int> lastTokenIndices)
    {
        var dims = tensor.Dimensions;
        if (dims.Length == 3)
        {
            int batch = dims[0];
            int seqLen = dims[1];
            int hidden = dims[2];
            if (batch < lastTokenIndices.Count)
            {
                throw new InvalidOperationException(
                    $"Float32 output batch size {batch} is smaller than requested batch size {lastTokenIndices.Count}.");
            }
            var results = new float[lastTokenIndices.Count][];
            for (int b = 0; b < lastTokenIndices.Count; b++)
            {
                int tokIdx = Math.Clamp(lastTokenIndices[b], 0, Math.Max(0, seqLen - 1));
                var vec = new float[hidden];
                for (int i = 0; i < hidden; i++)
                {
                    vec[i] = tensor[b, tokIdx, i];
                }
                results[b] = vec;
            }
            return results;
        }
        if (dims.Length == 2)
        {
            int batch = dims[0];
            int hidden = dims[1];
            if (batch < lastTokenIndices.Count)
            {
                throw new InvalidOperationException(
                    $"Float32 output batch size {batch} is smaller than requested batch size {lastTokenIndices.Count}.");
            }
            var results = new float[lastTokenIndices.Count][];
            for (int b = 0; b < lastTokenIndices.Count; b++)
            {
                var vec = new float[hidden];
                for (int i = 0; i < hidden; i++)
                {
                    vec[i] = tensor[b, i];
                }
                results[b] = vec;
            }
            return results;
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

    private static float[][] ExtractPooledVectors(DisposableNamedOnnxValue outputValue, IReadOnlyList<int> lastTokenIndices)
    {
        if (outputValue.ElementType == TensorElementType.Float16)
        {
            return PoolTensorBatch(outputValue.AsTensor<Float16>(), lastTokenIndices);
        }
        else
        {
            return PoolTensorBatch(outputValue.AsTensor<float>(), lastTokenIndices);
        }
    }
}
