using System.Text;
using System.Text.Json;
using Microsoft.ML.OnnxRuntime;
using Microsoft.ML.OnnxRuntime.Tensors;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class OnnxEmbedderTests : IDisposable
{
    private readonly string _tempDir;

    public OnnxEmbedderTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-onnx-embedder-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void Load_MissingModelFile_ThrowsFileNotFoundException()
    {
        Assert.Throws<FileNotFoundException>(() => OnnxEmbedder.Load(_tempDir));
    }

    [Fact]
    public void Load_MissingTokenizerFile_ThrowsFileNotFoundException()
    {
        File.WriteAllBytes(Path.Combine(_tempDir, "model.onnx"), Array.Empty<byte>());

        var ex = Assert.Throws<FileNotFoundException>(() => OnnxEmbedder.Load(_tempDir));
        Assert.Contains("tokenizer.json", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void SelectOutputName_PrefersStandardEmbeddingOutputsInPriorityOrder()
    {
        Assert.Equal(
            "last_hidden_state",
            OnnxEmbedder.SelectOutputName(new[] { "sentence_embedding", "embedding", "last_hidden_state" }));
        Assert.Equal(
            "embedding",
            OnnxEmbedder.SelectOutputName(new[] { "sentence_embedding", "embedding" }));
        Assert.Equal(
            "sentence_embedding",
            OnnxEmbedder.SelectOutputName(new[] { "logits", "sentence_embedding" }));
        Assert.Equal(
            "custom_out",
            OnnxEmbedder.SelectOutputName(new[] { "custom_out", "other" }));
        Assert.Throws<InvalidDataException>(() => OnnxEmbedder.SelectOutputName(Array.Empty<string>()));
    }

    [Fact]
    public void PoolTensor_Float32_HandlesRank3LastTokenAndRank2AndRejectsInvalidRank()
    {
        // Rank-3 tensor: [batch=1, seq=3, hidden=4]
        var data = new float[]
        {
            1f, 2f, 3f, 4f,
            5f, 6f, 7f, 8f,
            9f, 10f, 11f, 12f,
        };
        var rank3 = new DenseTensor<float>(data, new[] { 1, 3, 4 });

        Assert.Equal(new[] { 5f, 6f, 7f, 8f }, OnnxEmbedder.PoolTensor(rank3, lastTokenIndex: 1));
        Assert.Equal(new[] { 1f, 2f, 3f, 4f }, OnnxEmbedder.PoolTensor(rank3, lastTokenIndex: -5));
        Assert.Equal(new[] { 9f, 10f, 11f, 12f }, OnnxEmbedder.PoolTensor(rank3, lastTokenIndex: 99));

        // Rank-2 tensor: [batch=1, hidden=3]
        var rank2 = new DenseTensor<float>(new[] { 0.5f, -1.5f, 2.0f }, new[] { 1, 3 });
        Assert.Equal(new[] { 0.5f, -1.5f, 2.0f }, OnnxEmbedder.PoolTensor(rank2, lastTokenIndex: 0));

        // Rank-1 tensor is unsupported
        var rank1 = new DenseTensor<float>(new[] { 1f, 2f }, new[] { 2 });
        Assert.Throws<InvalidOperationException>(() => OnnxEmbedder.PoolTensor(rank1, lastTokenIndex: 0));
    }

    [Fact]
    public void PoolTensor_Float16_HandlesRank3AndRank2AndRejectsInvalidRank()
    {
        var data = new Float16[]
        {
            (Float16)1.0f, (Float16)2.0f,
            (Float16)3.0f, (Float16)4.0f,
        };
        var rank3 = new DenseTensor<Float16>(data, new[] { 1, 2, 2 });
        var pooled3 = OnnxEmbedder.PoolTensor(rank3, lastTokenIndex: 1);
        Assert.Equal(3.0f, pooled3[0], precision: 2);
        Assert.Equal(4.0f, pooled3[1], precision: 2);

        var rank2 = new DenseTensor<Float16>(new[] { (Float16)2.5f, (Float16)(-0.5f) }, new[] { 1, 2 });
        var pooled2 = OnnxEmbedder.PoolTensor(rank2, lastTokenIndex: 0);
        Assert.Equal(2.5f, pooled2[0], precision: 2);
        Assert.Equal(-0.5f, pooled2[1], precision: 2);

        var rank1 = new DenseTensor<Float16>(new[] { (Float16)1.0f }, new[] { 1 });
        Assert.Throws<InvalidOperationException>(() => OnnxEmbedder.PoolTensor(rank1, lastTokenIndex: 0));
    }

    [Fact]
    public void PoolTensorBatch_Float32_ExtractsPerRowLastTokenRank2AndRejectsInvalidShape()
    {
        // Rank-3 tensor: [batch=2, seq=3, hidden=2]
        var data = new float[]
        {
            // row 0
            1f, 2f,
            3f, 4f,
            5f, 6f,
            // row 1
            10f, 20f,
            30f, 40f,
            50f, 60f,
        };
        var rank3 = new DenseTensor<float>(data, new[] { 2, 3, 2 });
        var pooled3 = OnnxEmbedder.PoolTensorBatch(rank3, new[] { 1, 2 });
        Assert.Equal(2, pooled3.Length);
        Assert.Equal(new[] { 3f, 4f }, pooled3[0]);
        Assert.Equal(new[] { 50f, 60f }, pooled3[1]);

        // Clamping out-of-range indices
        var clamped = OnnxEmbedder.PoolTensorBatch(rank3, new[] { -3, 99 });
        Assert.Equal(new[] { 1f, 2f }, clamped[0]);
        Assert.Equal(new[] { 50f, 60f }, clamped[1]);

        // Undersized batch dimension throws
        Assert.Throws<InvalidOperationException>(() => OnnxEmbedder.PoolTensorBatch(rank3, new[] { 0, 1, 2 }));

        // Rank-2 tensor: [batch=2, hidden=3]
        var rank2 = new DenseTensor<float>(new[] { 1f, 2f, 3f, 4f, 5f, 6f }, new[] { 2, 3 });
        var pooled2 = OnnxEmbedder.PoolTensorBatch(rank2, new[] { 0, 0 });
        Assert.Equal(new[] { 1f, 2f, 3f }, pooled2[0]);
        Assert.Equal(new[] { 4f, 5f, 6f }, pooled2[1]);

        // Rank-1 tensor is unsupported
        var rank1 = new DenseTensor<float>(new[] { 1f, 2f }, new[] { 2 });
        Assert.Throws<InvalidOperationException>(() => OnnxEmbedder.PoolTensorBatch(rank1, new[] { 0 }));
    }

    [Fact]
    public void PoolTensorBatch_Float16_ExtractsPerRowLastTokenRank2AndRejectsInvalidShape()
    {
        // Rank-3 tensor: [batch=2, seq=2, hidden=2]
        var data = new Float16[]
        {
            (Float16)1.0f, (Float16)2.0f,
            (Float16)3.0f, (Float16)4.0f,
            (Float16)5.0f, (Float16)6.0f,
            (Float16)7.0f, (Float16)8.0f,
        };
        var rank3 = new DenseTensor<Float16>(data, new[] { 2, 2, 2 });
        var pooled3 = OnnxEmbedder.PoolTensorBatch(rank3, new[] { 0, 1 });
        Assert.Equal(2, pooled3.Length);
        Assert.Equal(1.0f, pooled3[0][0], precision: 2);
        Assert.Equal(2.0f, pooled3[0][1], precision: 2);
        Assert.Equal(7.0f, pooled3[1][0], precision: 2);
        Assert.Equal(8.0f, pooled3[1][1], precision: 2);

        // Undersized batch dimension throws
        Assert.Throws<InvalidOperationException>(() => OnnxEmbedder.PoolTensorBatch(rank3, new[] { 0, 1, 0 }));

        // Rank-2 tensor: [batch=2, hidden=2]
        var rank2 = new DenseTensor<Float16>(
            new[] { (Float16)1.5f, (Float16)(-2.5f), (Float16)3.5f, (Float16)4.5f },
            new[] { 2, 2 });
        var pooled2 = OnnxEmbedder.PoolTensorBatch(rank2, new[] { 0, 0 });
        Assert.Equal(1.5f, pooled2[0][0], precision: 2);
        Assert.Equal(-2.5f, pooled2[0][1], precision: 2);
        Assert.Equal(3.5f, pooled2[1][0], precision: 2);
        Assert.Equal(4.5f, pooled2[1][1], precision: 2);

        var rank1 = new DenseTensor<Float16>(new[] { (Float16)1.0f }, new[] { 1 });
        Assert.Throws<InvalidOperationException>(() => OnnxEmbedder.PoolTensorBatch(rank1, new[] { 0 }));
    }

    [Fact]
    public void EmbedBatch_LengthBucketsLeftPadsCachesPastKvAndMatchesBatch1Vectors()
    {
        var tokPath = Path.Combine(_tempDir, OnnxEmbeddingContract.TokenizerFileName);
        WriteMinimalTokenizer(tokPath);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        var pastKvSpecs = new[]
        {
            new PastKvInputSpec("past_key_values.0.key", NumKvHeads: 4, HeadDim: 16, IsFloat16: true),
            new PastKvInputSpec("past_key_values.0.value", NumKvHeads: 4, HeadDim: 16, IsFloat16: false),
        };

        var runner = new DeterministicTensorRunner(dimension: 4, isInt32: false);
        using var embedder = new OnnxEmbedder(
            session: runner,
            modelPath: "/fake/model.onnx",
            tokenizer: tokenizer,
            executionProvider: "CPU",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: true,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            supportsDynamicBatch: true,
            pastKvSpecs: pastKvSpecs,
            directMlBatchSize: 16,
            cpuBatchSize: 3);

        // Deliberately unsorted lengths: long, short, medium, very long, tiny
        var texts = new[]
        {
            "transformers attention mechanism",
            "hi",
            "neural search",
            "length bucketed mini batch onnx embedding inference test",
            "a",
        };

        var singleVectors = texts.Select(t => embedder.Embed(t, EmbeddingPurpose.Passage)).ToArray();
        int singleCallsAfterBaseline = runner.SingleCallCount;
        Assert.Equal(texts.Length, singleCallsAfterBaseline);

        var batchVectors = embedder.EmbedBatch(texts, EmbeddingPurpose.Passage);

        // 5 items with CPU batch size 3 -> 2 batch calls (sizes 3 and 2), 0 extra single calls
        Assert.Equal(singleCallsAfterBaseline, runner.SingleCallCount);
        Assert.Equal(2, runner.BatchCallCount);
        Assert.Equal(new[] { 3, 2 }, runner.ObservedBatchSizes);

        // First bucket should have smaller max sequence length than second bucket due to length sorting
        Assert.True(runner.ObservedMaxSeqLens[0] < runner.ObservedMaxSeqLens[1]);

        // Verify left-padding, attention mask, position_ids, and batch-sized past_key_values.* tensors
        Assert.True(runner.SawLeftPaddingWithPadTokenId);
        Assert.Equal(new[] { 3, 2 }, runner.ObservedPastKvBatchSizes);

        // Verify exact order restoration and cosine similarity == 1.0 against batch-1 Embed
        Assert.Equal(texts.Length, batchVectors.Length);
        for (int i = 0; i < texts.Length; i++)
        {
            float cosine = VectorMath.DotProductSimd(singleVectors[i], batchVectors[i]);
            Assert.InRange(cosine, 0.99999f, 1.00001f);
        }
    }

    [Fact]
    public void EmbedBatch_Int32Inputs_LeftPadsAndMatchesBatch1Vectors()
    {
        var tokPath = Path.Combine(_tempDir, OnnxEmbeddingContract.TokenizerFileName);
        WriteMinimalTokenizer(tokPath);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        var runner = new DeterministicTensorRunner(dimension: 4, isInt32: true);
        using var embedder = new OnnxEmbedder(
            session: runner,
            modelPath: "/fake/model.onnx",
            tokenizer: tokenizer,
            executionProvider: "DirectML",
            dimension: 4,
            inputsAreInt32: true,
            fixedSequenceLength: null,
            hasPositionIds: true,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            supportsDynamicBatch: true);

        var texts = new[] { "short", "a somewhat longer passage", "mid" };
        var singleVectors = texts.Select(t => embedder.Embed(t, EmbeddingPurpose.Passage)).ToArray();
        var batchVectors = embedder.EmbedBatch(texts, EmbeddingPurpose.Passage);

        Assert.Equal(1, runner.BatchCallCount);
        Assert.True(runner.SawLeftPaddingWithPadTokenId);
        for (int i = 0; i < texts.Length; i++)
        {
            Assert.InRange(VectorMath.DotProductSimd(singleVectors[i], batchVectors[i]), 0.99999f, 1.00001f);
        }
    }

    [Fact]
    public void EmbedBatch_FixedBatchOneModel_FallsBackToSingleSequenceCalls()
    {
        var tokPath = Path.Combine(_tempDir, OnnxEmbeddingContract.TokenizerFileName);
        WriteMinimalTokenizer(tokPath);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        var runner = new DeterministicTensorRunner(dimension: 4, isInt32: false);
        using var embedder = new OnnxEmbedder(
            session: runner,
            modelPath: "/fake/model.onnx",
            tokenizer: tokenizer,
            executionProvider: "DirectML",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: 8,
            hasPositionIds: false,
            outputName: "embedding",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            supportsDynamicBatch: false);

        var texts = new[] { "one", "two", "three", "four" };
        var batchVectors = embedder.EmbedBatch(texts, EmbeddingPurpose.Passage);

        Assert.False(embedder.SupportsDynamicBatch);
        Assert.Equal(0, runner.BatchCallCount);
        Assert.Equal(4, runner.SingleCallCount);
        Assert.Equal(4, batchVectors.Length);
    }

    [Fact]
    public void EmbedBatch_ChecksCancellationBetweenMiniBatches()
    {
        var tokPath = Path.Combine(_tempDir, OnnxEmbeddingContract.TokenizerFileName);
        WriteMinimalTokenizer(tokPath);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        using var cts = new CancellationTokenSource();
        var runner = new DeterministicTensorRunner(
            dimension: 4,
            isInt32: false,
            onBatchRun: () => cts.Cancel());

        using var embedder = new OnnxEmbedder(
            session: runner,
            modelPath: "/fake/model.onnx",
            tokenizer: tokenizer,
            executionProvider: "CPU",
            dimension: 4,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: false,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<NamedOnnxValue>(),
            supportsDynamicBatch: true,
            cpuBatchSize: 2);

        var texts = new[] { "chunk one", "chunk two", "chunk three", "chunk four", "chunk five" };
        Assert.Throws<OperationCanceledException>(() =>
            embedder.EmbedBatch(texts, EmbeddingPurpose.Passage, cts.Token));

        // Only the first mini-batch ran before cancellation stopped the loop.
        Assert.Equal(1, runner.BatchCallCount);
    }

    [Fact]
    public void LoadAndEmbed_WithOfflineSyntheticOnnxModel_ProducesNormalizedVectorAndRespectsDispose()
    {
        // Microsoft.ML.OnnxRuntime.DirectML ships Windows-only native binaries (onnxruntime.dll).
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        WriteMinimalTokenizer(Path.Combine(_tempDir, OnnxEmbeddingContract.TokenizerFileName));
        File.WriteAllBytes(Path.Combine(_tempDir, OnnxEmbeddingContract.ModelFileName), BuildMinimalIdentityOnnxModel());

        using var embedder = OnnxEmbedder.Load(_tempDir);
        Assert.Equal(OnnxEmbeddingContract.EmbedderId, embedder.EmbedderId);
        Assert.Equal(4, embedder.Dimension);
        Assert.True(embedder.TokenCount("hello") > 0);

        var vec = embedder.Embed("hello", EmbeddingPurpose.Passage);
        Assert.Equal(4, vec.Length);

        float norm = MathF.Sqrt(vec.Sum(v => v * v));
        Assert.InRange(norm, 0.999f, 1.001f);

        embedder.Dispose();
        Assert.Throws<ObjectDisposedException>(() => embedder.Embed("hello", EmbeddingPurpose.Query));
    }

    [Fact]
    public void LoadAndEmbedBatch_DynamicVsFixedSyntheticOnnxModels_DetectsDynamicBatchAndMatchesBatch1()
    {
        // Microsoft.ML.OnnxRuntime.DirectML ships Windows-only native binaries (onnxruntime.dll).
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        // Fixed batch-1 model ([1, 4]): SupportsDynamicBatch must be false, EmbedBatch still matches Embed.
        var fixedDir = Path.Combine(_tempDir, "fixed");
        Directory.CreateDirectory(fixedDir);
        WriteMinimalTokenizer(Path.Combine(fixedDir, OnnxEmbeddingContract.TokenizerFileName));
        File.WriteAllBytes(Path.Combine(fixedDir, OnnxEmbeddingContract.ModelFileName), BuildMinimalIdentityOnnxModel());

        using (var fixedEmbedder = OnnxEmbedder.Load(fixedDir))
        {
            Assert.False(fixedEmbedder.SupportsDynamicBatch);
            var texts = new[] { "hi", "hello" };
            var single = texts.Select(t => fixedEmbedder.Embed(t, EmbeddingPurpose.Passage)).ToArray();
            var batched = fixedEmbedder.EmbedBatch(texts, EmbeddingPurpose.Passage);
            for (int i = 0; i < texts.Length; i++)
            {
                Assert.InRange(VectorMath.DotProductSimd(single[i], batched[i]), 0.99999f, 1.00001f);
            }
        }

        // Dynamic batch model (["batch", 4]): SupportsDynamicBatch must be true, EmbedBatch matches Embed.
        var dynDir = Path.Combine(_tempDir, "dynamic");
        Directory.CreateDirectory(dynDir);
        WriteMinimalTokenizer(Path.Combine(dynDir, OnnxEmbeddingContract.TokenizerFileName));
        File.WriteAllBytes(Path.Combine(dynDir, OnnxEmbeddingContract.ModelFileName), BuildMinimalDynamicBatchOnnxModel());

        using (var dynEmbedder = OnnxEmbedder.Load(dynDir))
        {
            Assert.True(dynEmbedder.SupportsDynamicBatch);
            var texts = new[] { "hi", "hello", "test" };
            var single = texts.Select(t => dynEmbedder.Embed(t, EmbeddingPurpose.Passage)).ToArray();
            var batched = dynEmbedder.EmbedBatch(texts, EmbeddingPurpose.Passage);
            for (int i = 0; i < texts.Length; i++)
            {
                Assert.InRange(VectorMath.DotProductSimd(single[i], batched[i]), 0.99999f, 1.00001f);
            }
        }
    }

    private static void WriteMinimalTokenizer(string path)
    {
        var present = new bool[256];
        var table = new char[256];
        for (int b = '!'; b <= '~'; b++) { present[b] = true; table[b] = (char)b; }
        for (int b = 0xA1; b <= 0xAC; b++) { present[b] = true; table[b] = (char)b; }
        for (int b = 0xAE; b <= 0xFF; b++) { present[b] = true; table[b] = (char)b; }
        int next = 256;
        for (int b = 0; b < 256; b++) if (!present[b]) table[b] = (char)next++;

        var vocab = new Dictionary<string, int>(StringComparer.Ordinal);
        for (int b = 0; b < 256; b++) vocab[table[b].ToString()] = b;

        File.WriteAllText(path, JsonSerializer.Serialize(new
        {
            model = new { type = "BPE", vocab, merges = Array.Empty<string>() },
        }));
    }

    /// <summary>
    /// Builds a valid minimal ONNX IR v7 / opset 11 model protobuf completely offline:
    ///   inputs:  input_ids [1, 4] (int64), attention_mask [1, 4] (int64)
    ///   node:    Add(input_ids, attention_mask) -> sum_i64
    ///   node:    Cast(sum_i64, to=FLOAT) -> embedding [1, 4] (float32)
    /// </summary>
    private static byte[] BuildMinimalIdentityOnnxModel()
    {
        // TensorProto.DataType: FLOAT = 1, INT64 = 7
        var inputIds = MakeValueInfo("input_ids", elemType: 7, dims: new[] { 1L, 4L });
        var attnMask = MakeValueInfo("attention_mask", elemType: 7, dims: new[] { 1L, 4L });
        var outputEmb = MakeValueInfo("embedding", elemType: 1, dims: new[] { 1L, 4L });

        var addNode = MakeNode("Add", new[] { "input_ids", "attention_mask" }, new[] { "sum_i64" });
        var castAttr = MakeIntAttribute("to", 1); // FLOAT
        var castNode = MakeNode("Cast", new[] { "sum_i64" }, new[] { "embedding" }, new[] { castAttr });

        var graph = new MemoryStream();
        WriteFieldBytes(graph, 1, addNode);   // GraphProto.node
        WriteFieldBytes(graph, 1, castNode);  // GraphProto.node
        WriteFieldString(graph, 2, "tiny_embedder"); // GraphProto.name
        WriteFieldBytes(graph, 11, inputIds); // GraphProto.input
        WriteFieldBytes(graph, 11, attnMask); // GraphProto.input
        WriteFieldBytes(graph, 12, outputEmb);// GraphProto.output

        var opset = new MemoryStream();
        WriteFieldVarint(opset, 2, 11); // OperatorSetIdProto.version = 11

        var model = new MemoryStream();
        WriteFieldVarint(model, 1, 7); // ModelProto.ir_version = 7
        WriteFieldBytes(model, 7, graph.ToArray()); // ModelProto.graph
        WriteFieldBytes(model, 8, opset.ToArray()); // ModelProto.opset_import
        return model.ToArray();
    }

    private static byte[] MakeNode(string opType, string[] inputs, string[] outputs, byte[][]? attributes = null)
    {
        var ms = new MemoryStream();
        foreach (var i in inputs) WriteFieldString(ms, 1, i);
        foreach (var o in outputs) WriteFieldString(ms, 2, o);
        WriteFieldString(ms, 4, opType);
        if (attributes is not null)
        {
            foreach (var attr in attributes) WriteFieldBytes(ms, 5, attr);
        }
        return ms.ToArray();
    }

    private static byte[] MakeIntAttribute(string name, long value)
    {
        var ms = new MemoryStream();
        WriteFieldString(ms, 1, name);
        WriteFieldVarint(ms, 3, value); // AttributeProto.i
        WriteFieldVarint(ms, 20, 2);    // AttributeProto.type = INT (2)
        return ms.ToArray();
    }

    private static byte[] MakeValueInfo(string name, int elemType, long[] dims)
    {
        var shape = new MemoryStream();
        foreach (var d in dims)
        {
            var dim = new MemoryStream();
            WriteFieldVarint(dim, 1, d); // Dimension.dim_value
            WriteFieldBytes(shape, 1, dim.ToArray()); // TensorShapeProto.dim
        }

        var tensorType = new MemoryStream();
        WriteFieldVarint(tensorType, 1, elemType); // TypeProto.Tensor.elem_type
        WriteFieldBytes(tensorType, 2, shape.ToArray()); // TypeProto.Tensor.shape

        var typeProto = new MemoryStream();
        WriteFieldBytes(typeProto, 1, tensorType.ToArray()); // TypeProto.tensor_type

        var valueInfo = new MemoryStream();
        WriteFieldString(valueInfo, 1, name);
        WriteFieldBytes(valueInfo, 2, typeProto.ToArray());
        return valueInfo.ToArray();
    }

    private static void WriteFieldVarint(Stream ms, int fieldNumber, long value)
    {
        WriteVarint(ms, (ulong)((fieldNumber << 3) | 0));
        WriteVarint(ms, (ulong)value);
    }

    private static void WriteFieldString(Stream ms, int fieldNumber, string value)
    {
        WriteFieldBytes(ms, fieldNumber, Encoding.UTF8.GetBytes(value));
    }

    private static void WriteFieldBytes(Stream ms, int fieldNumber, byte[] data)
    {
        WriteVarint(ms, (ulong)((fieldNumber << 3) | 2));
        WriteVarint(ms, (ulong)data.Length);
        ms.Write(data, 0, data.Length);
    }

    private static void WriteVarint(Stream ms, ulong value)
    {
        while (value >= 0x80)
        {
            ms.WriteByte((byte)((value & 0x7F) | 0x80));
            value >>= 7;
        }
        ms.WriteByte((byte)value);
    }

    private static byte[] BuildMinimalDynamicBatchOnnxModel()
    {
        var inputIds = MakeDynamicBatchValueInfo("input_ids", elemType: 7, batchDimParam: "batch", seqLen: 4L);
        var attnMask = MakeDynamicBatchValueInfo("attention_mask", elemType: 7, batchDimParam: "batch", seqLen: 4L);
        var outputEmb = MakeDynamicBatchValueInfo("embedding", elemType: 1, batchDimParam: "batch", seqLen: 4L);

        var addNode = MakeNode("Add", new[] { "input_ids", "attention_mask" }, new[] { "sum_i64" });
        var castAttr = MakeIntAttribute("to", 1); // FLOAT
        var castNode = MakeNode("Cast", new[] { "sum_i64" }, new[] { "embedding" }, new[] { castAttr });

        var graph = new MemoryStream();
        WriteFieldBytes(graph, 1, addNode);
        WriteFieldBytes(graph, 1, castNode);
        WriteFieldString(graph, 2, "tiny_dynamic_embedder");
        WriteFieldBytes(graph, 11, inputIds);
        WriteFieldBytes(graph, 11, attnMask);
        WriteFieldBytes(graph, 12, outputEmb);

        var opset = new MemoryStream();
        WriteFieldVarint(opset, 2, 11);

        var model = new MemoryStream();
        WriteFieldVarint(model, 1, 7);
        WriteFieldBytes(model, 7, graph.ToArray());
        WriteFieldBytes(model, 8, opset.ToArray());
        return model.ToArray();
    }

    private static byte[] MakeDynamicBatchValueInfo(string name, int elemType, string batchDimParam, long seqLen)
    {
        var shape = new MemoryStream();
        var batchDim = new MemoryStream();
        WriteFieldString(batchDim, 2, batchDimParam); // Dimension.dim_param
        WriteFieldBytes(shape, 1, batchDim.ToArray());

        var seqDim = new MemoryStream();
        WriteFieldVarint(seqDim, 1, seqLen); // Dimension.dim_value
        WriteFieldBytes(shape, 1, seqDim.ToArray());

        var tensorType = new MemoryStream();
        WriteFieldVarint(tensorType, 1, elemType);
        WriteFieldBytes(tensorType, 2, shape.ToArray());

        var typeProto = new MemoryStream();
        WriteFieldBytes(typeProto, 1, tensorType.ToArray());

        var valueInfo = new MemoryStream();
        WriteFieldString(valueInfo, 1, name);
        WriteFieldBytes(valueInfo, 2, typeProto.ToArray());
        return valueInfo.ToArray();
    }

    private sealed class DeterministicTensorRunner(int dimension, bool isInt32, Action? onBatchRun = null) : IOnnxInferenceRunner
    {
        public int SingleCallCount { get; private set; }
        public int BatchCallCount { get; private set; }
        public List<int> ObservedBatchSizes { get; } = new();
        public List<int> ObservedMaxSeqLens { get; } = new();
        public List<int> ObservedPastKvBatchSizes { get; } = new();
        public bool SawLeftPaddingWithPadTokenId { get; private set; }

        public float[] RunAndExtract(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            int lastTokenIndex)
        {
            SingleCallCount++;
            return ComputeRow(inputs, row: 0, lastTokenIndex);
        }

        public float[][] RunAndExtractBatch(
            IReadOnlyCollection<NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            IReadOnlyList<int> lastTokenIndices)
        {
            BatchCallCount++;
            onBatchRun?.Invoke();

            var idsInput = inputs.First(i => i.Name == "input_ids");
            var dims = isInt32 ? idsInput.AsTensor<int>().Dimensions : idsInput.AsTensor<long>().Dimensions;
            ObservedBatchSizes.Add(dims[0]);
            ObservedMaxSeqLens.Add(dims[1]);

            var kvInput = inputs.FirstOrDefault(i => i.Name.StartsWith("past_key_values.", StringComparison.Ordinal));
            if (kvInput is not null)
            {
                int kvBatch = kvInput.Value is Tensor<Float16> fp16
                    ? fp16.Dimensions[0]
                    : kvInput.AsTensor<float>().Dimensions[0];
                ObservedPastKvBatchSizes.Add(kvBatch);
            }

            var results = new float[lastTokenIndices.Count][];
            for (int row = 0; row < lastTokenIndices.Count; row++)
            {
                results[row] = ComputeRow(inputs, row, lastTokenIndices[row]);
            }
            return results;
        }

        private float[] ComputeRow(IReadOnlyCollection<NamedOnnxValue> inputs, int row, int lastTokenIndex)
        {
            var idsVal = inputs.First(i => i.Name == "input_ids");
            var maskVal = inputs.First(i => i.Name == "attention_mask");
            var posVal = inputs.FirstOrDefault(i => i.Name == "position_ids");

            int seqLen = isInt32 ? idsVal.AsTensor<int>().Dimensions[1] : idsVal.AsTensor<long>().Dimensions[1];
            Assert.Equal(seqLen - 1, lastTokenIndex);

            var vec = new float[dimension];
            int contentPos = 0;
            for (int j = 0; j < seqLen; j++)
            {
                long tok = isInt32 ? idsVal.AsTensor<int>()[row, j] : idsVal.AsTensor<long>()[row, j];
                long m = isInt32 ? maskVal.AsTensor<int>()[row, j] : maskVal.AsTensor<long>()[row, j];
                long? p = posVal is null
                    ? null
                    : (isInt32 ? posVal.AsTensor<int>()[row, j] : posVal.AsTensor<long>()[row, j]);

                if (m == 0)
                {
                    Assert.Equal(OnnxEmbeddingContract.PadTokenId, tok);
                    if (p.HasValue) Assert.Equal(0L, p.Value);
                    SawLeftPaddingWithPadTokenId = true;
                    continue;
                }

                if (p.HasValue) Assert.Equal(contentPos, p.Value);
                vec[contentPos % dimension] += (tok % 512) * 0.01f + (contentPos + 1) * 0.003f;
                contentPos++;
            }

            return vec;
        }

        public void Dispose() { }
    }
}
