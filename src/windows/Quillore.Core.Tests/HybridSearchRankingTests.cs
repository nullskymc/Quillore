using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class HybridSearchRankingTests : IDisposable
{
    private readonly string _tempRoot;

    public HybridSearchRankingTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-ranking-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private sealed class ConstantVectorEmbedder : ITextEmbedder
    {
        private readonly float[] _queryVec;

        public ConstantVectorEmbedder(float[] queryVec)
        {
            _queryVec = queryVec;
        }

        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "TestCPU";
        public int Dimension => _queryVec.Length;
        public int TokenCount(string text) => Math.Max(1, text.Length / 4);
        public float[] Embed(string text, EmbeddingPurpose purpose) => _queryVec;
        public void Dispose() { }
    }

    private static string SeedPaper(
        VaultDatabase db,
        string title,
        string chunkId,
        string bodyText,
        float[] embedding,
        bool trashed = false)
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
            cmd.Parameters.AddWithValue("$txt", bodyText);
            cmd.Parameters.AddWithValue("$emb", vecBytes);
            cmd.ExecuteNonQuery();

            using var fts = db.Connection.CreateCommand();
            fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES (last_insert_rowid(), $cid, $ik, $txt)";
            fts.Parameters.AddWithValue("$cid", chunkId);
            fts.Parameters.AddWithValue("$ik", itemKey);
            fts.Parameters.AddWithValue("$txt", SearchTextTokenizer.TokenizeForIndex(bodyText));
            fts.ExecuteNonQuery();

            if (trashed)
            {
                using var trashCmd = db.Connection.CreateCommand();
                trashCmd.CommandText = "UPDATE items SET trashed_at = $t WHERE zotero_key = $k";
                trashCmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                trashCmd.Parameters.AddWithValue("$k", itemKey);
                trashCmd.ExecuteNonQuery();
            }
        }

        return itemKey;
    }

    [Fact]
    public void UnfilteredHybridSearch_ExcludesTrashedItemsBeforeCandidateCaps()
    {
        using var db = new VaultDatabase(_tempRoot);

        // Seed 3 papers that will be trashed AFTER loading a matrix (and also verify VectorMatrix.Load).
        var trashed1 = SeedPaper(db, "Trashed 1", "t1", "quasiconformal quasiconformal quasiconformal", new[] { 1.0f, 0f, 0f, 0f });
        var trashed2 = SeedPaper(db, "Trashed 2", "t2", "quasiconformal quasiconformal quasiconformal", new[] { 0.99f, 0.14f, 0f, 0f });
        var trashed3 = SeedPaper(db, "Trashed 3", "t3", "quasiconformal quasiconformal quasiconformal", new[] { 0.98f, 0.19f, 0f, 0f });

        // Seed 2 active papers with slightly lower dense/BM25 scores than the trashed ones.
        var active1 = SeedPaper(db, "Active Paper One", "a1", "quasiconformal mapping analysis", new[] { 0.85f, 0.52f, 0f, 0f });
        var active2 = SeedPaper(db, "Active Paper Two", "a2", "quasiconformal boundary value", new[] { 0.80f, 0.60f, 0f, 0f });

        // Load a matrix BEFORE trashing so it contains all 5 items (tests HybridSearchEngine's allowedKeys guard).
        var staleMatrix = VectorMatrix.Load(db, dimension: 4);
        Assert.Equal(5, staleMatrix.RowCount);

        // Now move the 3 highest-scoring papers to trash.
        lock (db.SyncRoot)
        {
            foreach (var key in new[] { trashed1, trashed2, trashed3 })
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.CommandText = "UPDATE items SET trashed_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
        }

        // Fresh VectorMatrix.Load must exclude trashed items directly.
        var freshMatrix = VectorMatrix.Load(db, dimension: 4);
        Assert.Equal(2, freshMatrix.RowCount);

        // Even with staleMatrix and tight candidate caps (limit=2), unfiltered hybrid & semantic search
        // MUST exclude trashed items BEFORE applying DenseCandidateLimit / BodyCandidateLimit.
        var embedder = new ConstantVectorEmbedder(new[] { 1.0f, 0f, 0f, 0f });
        var tightCfg = new RrfConfig(DenseCandidateLimit: 2, BodyCandidateLimit: 2, MetaCandidateLimit: 2);

        var hybridRes = HybridSearchEngine.Search(
            db,
            new SearchRequest("quasiconformal", Mode: "hybrid", Top: 10),
            embedder,
            staleMatrix,
            config: tightCfg);

        Assert.Equal(2, hybridRes.results.Count);
        Assert.Contains(hybridRes.results, r => r.itemKey == active1);
        Assert.Contains(hybridRes.results, r => r.itemKey == active2);
        Assert.DoesNotContain(hybridRes.results, r => r.itemKey == trashed1 || r.itemKey == trashed2 || r.itemKey == trashed3);

        var semanticRes = HybridSearchEngine.Search(
            db,
            new SearchRequest("quasiconformal", Mode: "semantic", Top: 10),
            embedder,
            staleMatrix,
            config: tightCfg);

        Assert.Equal(2, semanticRes.results.Count);
        Assert.Contains(semanticRes.results, r => r.itemKey == active1);
        Assert.Contains(semanticRes.results, r => r.itemKey == active2);
    }

    [Fact]
    public void HybridSearch_RetainsBodyOnlyBm25Hits_WhenDenseCosineBelowThreshold()
    {
        using var db = new VaultDatabase(_tempRoot);

        // Paper A: strong dense match (cosine = 1.0), no lexical match for "eigenstate".
        var denseOnlyKey = SeedPaper(
            db,
            "General Quantum Survey",
            "c_dense",
            "overview of many body quantum physics",
            new[] { 1.0f, 0f, 0f, 0f });

        // Paper B: exact body-only BM25 hit ("eigenstate" appears ONLY in PDF body, NOT in title/abstract),
        // and orthogonal dense vector (cosine = 0.0 < MinDenseCosine 0.42).
        var bodyBm25Key = SeedPaper(
            db,
            "Unrelated Generic Title",
            "c_body",
            "the eigenstate thermalization hypothesis governs isolated systems",
            new[] { 0.0f, 1.0f, 0f, 0f });

        // Paper C: low dense cosine (0.1 < 0.42) and NO lexical match -> should still be filtered out.
        var lowDenseNoiseKey = SeedPaper(
            db,
            "Another Unrelated Paper",
            "c_noise",
            "classical thermodynamics and statistical ensembles",
            new[] { 0.1f, 0.99f, 0f, 0f });

        var matrix = VectorMatrix.Load(db, dimension: 4);
        var embedder = new ConstantVectorEmbedder(new[] { 1.0f, 0f, 0f, 0f });

        var res = HybridSearchEngine.Search(
            db,
            new SearchRequest("eigenstate", Mode: "hybrid", Top: 10),
            embedder,
            matrix);

        Assert.Contains(res.results, r => r.itemKey == denseOnlyKey);
        var bodyHit = Assert.Single(res.results, r => r.itemKey == bodyBm25Key);
        Assert.Equal("pdf", bodyHit.source);
        Assert.True(bodyHit.lexicalScore > 0);
        Assert.Contains("eigenstate", bodyHit.snippet, StringComparison.OrdinalIgnoreCase);

        // Pure low-dense noise without any lexical match must still be excluded.
        Assert.DoesNotContain(res.results, r => r.itemKey == lowDenseNoiseKey);
    }
}
