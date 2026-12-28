using System.Diagnostics;
using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class LibraryIndexerTests : IDisposable
{
    private readonly string _vaultRoot;
    private readonly ITestOutputHelper _output;

    public LibraryIndexerTests(ITestOutputHelper output)
    {
        _output = output;
        _vaultRoot = Path.Combine(Path.GetTempPath(), $"quillore-indexer-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_vaultRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_vaultRoot, recursive: true); } catch { }
    }

    private sealed class DeterministicFakeEmbedder : ITextEmbedder
    {
        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "FakeCPU";
        public int Dimension => 4;
        public int EmbedCalls { get; private set; }

        public int TokenCount(string text) =>
            string.IsNullOrWhiteSpace(text) ? 0 : text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;

        public float[] Embed(string text, EmbeddingPurpose purpose)
        {
            EmbedCalls++;
            return VectorMath.L2Normalize(new[] { 1f, 2f, 3f, 4f });
        }

        public void Dispose() { }
    }

    private static (string ItemKey, string AttachmentKey) AddPdfItem(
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
        var attKey = db.ImportLocalPdf(itemKey, srcPdf);
        File.Delete(srcPdf);
        return (itemKey, attKey);
    }

    [Fact]
    public async Task IndexLibraryAsync_IndexesPdfPersistsChunksAndSkipsWhenUnchanged()
    {
        using var db = new VaultDatabase(_vaultRoot);
        Assert.False(LibraryIndexer.HasChunks(db));

        var initialStats = LibraryIndexer.GetStats(db, isIndexing: false);
        Assert.Equal(0, initialStats.totalLocalPdfs);
        Assert.Equal(0, initialStats.indexedAttachments);

        AddPdfItem(db, "Transformer Architectures", "paper1.pdf", new[]
        {
            "Self-attention enables parallel sequence modeling across long contexts.",
            "Multi-head attention attends to information from different representation subspaces.",
        });

        var preStats = LibraryIndexer.GetStats(db, isIndexing: false);
        Assert.Equal(1, preStats.totalLocalPdfs);
        Assert.Equal(1, preStats.staleAttachments);
        Assert.Equal(0, preStats.indexedAttachments);

        using var embedder = new DeterministicFakeEmbedder();
        var progressEvents = new List<IndexProgress>();
        var first = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, p => progressEvents.Add(p), CancellationToken.None);

        Assert.Equal(1, first.indexed);
        Assert.Equal(0, first.skipped);
        Assert.Equal(0, first.failed);
        Assert.False(first.cancelled);
        Assert.True(first.stats.totalChunks >= 1);
        Assert.Equal(1, first.stats.indexedAttachments);
        Assert.Equal(0, first.stats.staleAttachments);
        Assert.True(LibraryIndexer.HasChunks(db));
        Assert.Contains(progressEvents, p => p.state == "done");
        Assert.True(embedder.EmbedCalls >= 1);

        // Verify fts_chunks was populated alongside chunks
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT COUNT(*) FROM fts_chunks";
            Assert.Equal(first.stats.totalChunks, Convert.ToInt32(cmd.ExecuteScalar()));
        }

        // Second run without rebuild should skip the unchanged attachment
        int callsAfterFirst = embedder.EmbedCalls;
        var second = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, onProgress: null, CancellationToken.None);

        Assert.Equal(0, second.indexed);
        Assert.Equal(1, second.skipped);
        Assert.Equal(0, second.failed);
        Assert.Equal(callsAfterFirst, embedder.EmbedCalls);

        // Rebuild forces re-indexing without duplicating chunk count
        var rebuilt = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: true, onProgress: null, CancellationToken.None);

        Assert.Equal(1, rebuilt.indexed);
        Assert.Equal(0, rebuilt.skipped);
        Assert.Equal(first.stats.totalChunks, rebuilt.stats.totalChunks);
    }

    [Fact]
    public async Task IndexSingleAttachmentAsync_OnlyIndexesTargetedAttachment()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var (_, att1) = AddPdfItem(db, "Paper One", "one.pdf", new[] { "Content for paper one." });
        AddPdfItem(db, "Paper Two", "two.pdf", new[] { "Content for paper two." });

        using var embedder = new DeterministicFakeEmbedder();
        var summary = await LibraryIndexer.IndexSingleAttachmentAsync(
            db, embedder, att1, onProgress: null, CancellationToken.None);

        Assert.Equal(1, summary.total);
        Assert.Equal(1, summary.indexed);
        Assert.Equal(1, summary.stats.indexedAttachments);
        Assert.Equal(1, summary.stats.staleAttachments);
    }

    [Fact]
    public async Task IndexLibraryAsync_IsolatesCorruptPdfFailuresAndRespectsCancellation()
    {
        using var db = new VaultDatabase(_vaultRoot);
        AddPdfItem(db, "Valid Paper", "valid.pdf", new[] { "Valid scientific paper text for indexing." });

        // Add a corrupt PDF attachment
        using var doc = JsonDocument.Parse("""{"title":"Corrupt Paper","kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(doc.RootElement);
        var corruptItemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;
        var corruptPath = Path.Combine(db.VaultRoot, "corrupt.pdf");
        File.WriteAllText(corruptPath, "%PDF-1.4\nnot a valid pdf body");
        db.ImportLocalPdf(corruptItemKey, corruptPath);
        File.Delete(corruptPath);

        using var embedder = new DeterministicFakeEmbedder();
        var summary = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, onProgress: null, CancellationToken.None);

        Assert.Equal(2, summary.total);
        Assert.Equal(1, summary.indexed);
        Assert.Equal(1, summary.failed);
        Assert.False(summary.cancelled);

        // Pre-cancelled token should cancel immediately without indexing
        using var cts = new CancellationTokenSource();
        cts.Cancel();
        var progress = new List<IndexProgress>();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: true, p => progress.Add(p), cts.Token));
    }

    [Fact]
    public async Task IndexLibraryAsync_MultiHundredChunkPdf_ReducesRunnerCallsAndMatchesBatch1Vectors()
    {
        var tokPath = Path.Combine(_vaultRoot, OnnxEmbeddingContract.TokenizerFileName);
        WriteMinimalByteTokenizer(tokPath);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        // Build a 60-page PDF with enough distinct sentences per page to produce 200+ chunks.
        var pages = new List<string>(60);
        for (int p = 1; p <= 60; p++)
        {
            var sb = new System.Text.StringBuilder();
            for (int s = 1; s <= 18; s++)
            {
                sb.Append($"Page {p} sentence {s} discusses transformer attention, retrieval indexing, and ONNX batching performance. ");
            }
            pages.Add(sb.ToString());
        }

        // Vault 1: batch-1 baseline (supportsDynamicBatch: false)
        var vault1 = Path.Combine(_vaultRoot, "v-batch1");
        Directory.CreateDirectory(vault1);
        using var db1 = new VaultDatabase(vault1);
        AddPdfItem(db1, "Large Benchmark Paper", "large.pdf", pages);

        var serialRunner = new CountingBatchRunner(dimension: 8, simulatedPerDispatchOverhead: TimeSpan.FromMilliseconds(1));
        using var serialEmbedder = new OnnxEmbedder(
            session: serialRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: tokenizer,
            executionProvider: "DirectML",
            dimension: 8,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: true,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<Microsoft.ML.OnnxRuntime.NamedOnnxValue>(),
            supportsDynamicBatch: false);

        var swSerial = Stopwatch.StartNew();
        var summary1 = await LibraryIndexer.IndexLibraryAsync(
            db1, serialEmbedder, rebuild: false, onProgress: null, CancellationToken.None);
        swSerial.Stop();

        // Vault 2: dynamic mini-batch (DirectML batch size 16)
        var vault2 = Path.Combine(_vaultRoot, "v-batch16");
        Directory.CreateDirectory(vault2);
        using var db2 = new VaultDatabase(vault2);
        AddPdfItem(db2, "Large Benchmark Paper", "large.pdf", pages);

        var batchedRunner = new CountingBatchRunner(dimension: 8, simulatedPerDispatchOverhead: TimeSpan.FromMilliseconds(1));
        using var batchedEmbedder = new OnnxEmbedder(
            session: batchedRunner,
            modelPath: "/fake/model.onnx",
            tokenizer: tokenizer,
            executionProvider: "DirectML",
            dimension: 8,
            inputsAreInt32: false,
            fixedSequenceLength: null,
            hasPositionIds: true,
            outputName: "last_hidden_state",
            emptyPastKvInputs: new List<Microsoft.ML.OnnxRuntime.NamedOnnxValue>(),
            supportsDynamicBatch: true);

        var swBatched = Stopwatch.StartNew();
        var summary2 = await LibraryIndexer.IndexLibraryAsync(
            db2, batchedEmbedder, rebuild: false, onProgress: null, CancellationToken.None);
        swBatched.Stop();

        int totalChunks = summary1.stats.totalChunks;
        Assert.True(totalChunks >= 200, $"Expected >= 200 chunks, got {totalChunks}");
        Assert.Equal(totalChunks, summary2.stats.totalChunks);

        // Batch-1 calls the runner once per chunk; mini-batch (16) cuts runner calls by ~16x.
        Assert.Equal(totalChunks, serialRunner.SingleCalls);
        Assert.Equal(0, serialRunner.BatchCalls);
        int expectedBatches = (totalChunks + OnnxEmbedder.DefaultDirectMlBatchSize - 1) / OnnxEmbedder.DefaultDirectMlBatchSize;
        Assert.Equal(0, batchedRunner.SingleCalls);
        Assert.Equal(expectedBatches, batchedRunner.BatchCalls);
        Assert.True(batchedRunner.BatchCalls * 10 <= serialRunner.SingleCalls);

        // Verify persisted vectors match batch-1 outputs (cosine similarity == 1.0 for every chunk).
        var vecs1 = ReadAllChunkVectors(db1);
        var vecs2 = ReadAllChunkVectors(db2);
        Assert.Equal(vecs1.Count, vecs2.Count);
        float minCosine = float.MaxValue;
        foreach (var (chunkIndex, v1) in vecs1)
        {
            Assert.True(vecs2.TryGetValue(chunkIndex, out var v2));
            float cosine = VectorMath.DotProductSimd(v1, v2!);
            if (cosine < minCosine) minCosine = cosine;
            Assert.InRange(cosine, 0.99999f, 1.00001f);
        }

        _output.WriteLine(
            $"Multi-hundred-chunk PDF benchmark ({totalChunks} chunks): " +
            $"batch-1={serialRunner.SingleCalls} runner calls in {swSerial.ElapsedMilliseconds}ms, " +
            $"mini-batch(16)={batchedRunner.BatchCalls} runner calls in {swBatched.ElapsedMilliseconds}ms " +
            $"({(double)serialRunner.SingleCalls / batchedRunner.BatchCalls:F1}x fewer dispatches, min cosine={minCosine:F6}).");
    }

    [Fact]
    public async Task IndexLibraryAsync_CancellationMidBatch_CancelsBetweenMiniBatches()
    {
        var tokPath = Path.Combine(_vaultRoot, OnnxEmbeddingContract.TokenizerFileName);
        WriteMinimalByteTokenizer(tokPath);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokPath);

        var pages = Enumerable.Range(1, 10)
            .Select(p => string.Join(" ", Enumerable.Range(1, 25).Select(s => $"Page {p} sentence {s} content for cancellation testing.")))
            .ToArray();

        using var db = new VaultDatabase(_vaultRoot);
        AddPdfItem(db, "Cancel Paper", "cancel.pdf", pages);

        using var cts = new CancellationTokenSource();
        var runner = new CountingBatchRunner(dimension: 4, onBatchRun: () => cts.Cancel());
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
            emptyPastKvInputs: new List<Microsoft.ML.OnnxRuntime.NamedOnnxValue>(),
            supportsDynamicBatch: true,
            cpuBatchSize: 2);

        var summary = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, onProgress: null, cts.Token);

        Assert.True(summary.cancelled);
        Assert.Equal(0, summary.indexed);
        Assert.Equal(1, runner.BatchCalls);
    }

    private static Dictionary<(int PageNum, int ChunkIndex), float[]> ReadAllChunkVectors(VaultDatabase db)
    {
        var map = new Dictionary<(int, int), float[]>();
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT page_num, chunk_index, embedding FROM chunks";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            var bytes = (byte[])r[2];
            var vec = new float[bytes.Length / sizeof(float)];
            Buffer.BlockCopy(bytes, 0, vec, 0, bytes.Length);
            map[(r.GetInt32(0), r.GetInt32(1))] = vec;
        }
        return map;
    }

    private static void WriteMinimalByteTokenizer(string path)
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

    private sealed class CountingBatchRunner(
        int dimension,
        Action? onBatchRun = null,
        TimeSpan? simulatedPerDispatchOverhead = null) : IOnnxInferenceRunner
    {
        public int SingleCalls { get; private set; }
        public int BatchCalls { get; private set; }

        public float[] RunAndExtract(
            IReadOnlyCollection<Microsoft.ML.OnnxRuntime.NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            int lastTokenIndex)
        {
            SingleCalls++;
            if (simulatedPerDispatchOverhead is TimeSpan delay && delay > TimeSpan.Zero)
            {
                Thread.Sleep(delay);
            }
            var ids = inputs.First(i => i.Name == "input_ids").AsTensor<long>();
            var mask = inputs.First(i => i.Name == "attention_mask").AsTensor<long>();
            return ComputeRowVector(ids, mask, row: 0, dimension);
        }

        public float[][] RunAndExtractBatch(
            IReadOnlyCollection<Microsoft.ML.OnnxRuntime.NamedOnnxValue> inputs,
            IReadOnlyCollection<string> outputNames,
            string outputName,
            IReadOnlyList<int> lastTokenIndices)
        {
            BatchCalls++;
            onBatchRun?.Invoke();
            if (simulatedPerDispatchOverhead is TimeSpan delay && delay > TimeSpan.Zero)
            {
                Thread.Sleep(delay);
            }
            var ids = inputs.First(i => i.Name == "input_ids").AsTensor<long>();
            var mask = inputs.First(i => i.Name == "attention_mask").AsTensor<long>();
            var results = new float[lastTokenIndices.Count][];
            for (int row = 0; row < lastTokenIndices.Count; row++)
            {
                results[row] = ComputeRowVector(ids, mask, row, dimension);
            }
            return results;
        }

        private static float[] ComputeRowVector(
            Microsoft.ML.OnnxRuntime.Tensors.Tensor<long> ids,
            Microsoft.ML.OnnxRuntime.Tensors.Tensor<long> mask,
            int row,
            int dim)
        {
            // Masked sum over non-padded tokens: invariant to left-padding, mirroring causal attention with mask=0.
            var vec = new float[dim];
            int seqLen = ids.Dimensions[1];
            int pos = 0;
            for (int j = 0; j < seqLen; j++)
            {
                if (mask[row, j] == 0) continue;
                long tok = ids[row, j];
                vec[pos % dim] += (tok % 997) * 0.01f + (pos + 1) * 0.001f;
                pos++;
            }
            return vec;
        }

        public void Dispose() { }
    }
}
