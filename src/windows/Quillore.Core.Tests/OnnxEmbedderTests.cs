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
}
