using System.Diagnostics;
using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class HybridSearchRankingTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly ITestOutputHelper _output;

    public HybridSearchRankingTests(ITestOutputHelper output)
    {
        _output = output;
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

    private static string InsertItemDirect(
        VaultDatabase db,
        string itemKey,
        string title,
        string? abstractText = null,
        string? primaryAttachmentKey = null,
        int year = 2024)
    {
        lock (db.SyncRoot)
        {
            long now = VaultDatabase.NowMs();
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = @"
INSERT INTO items (
    zotero_key, item_type, title, creators_json, year, abstract,
    folder_rel_path, raw_zotero_json, primary_attachment_key,
    version, sync_state, created_at, updated_at)
VALUES ($k, 'journalArticle', $t, '[]', $y, $abs, $fp, '{}', $pk, 0, 'synced', $now, $now)";
                cmd.Parameters.AddWithValue("$k", itemKey);
                cmd.Parameters.AddWithValue("$t", title);
                cmd.Parameters.AddWithValue("$y", year);
                cmd.Parameters.AddWithValue("$abs", (object?)abstractText ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$fp", $"library/{itemKey}");
                cmd.Parameters.AddWithValue("$pk", (object?)primaryAttachmentKey ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$now", now);
                cmd.ExecuteNonQuery();
            }
            db.RefreshFtsItem(null, itemKey);
        }
        return itemKey;
    }

    private static void InsertCollectionDirect(VaultDatabase db, string key, string? parentKey, string name)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ($k, $p, $n, 0, 'synced', $t)";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$p", (object?)parentKey ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$n", name);
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.ExecuteNonQuery();
        }
    }

    private static void AddItemToCollectionDirect(VaultDatabase db, string collectionKey, string itemKey)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES ($c, $i)";
            cmd.Parameters.AddWithValue("$c", collectionKey);
            cmd.Parameters.AddWithValue("$i", itemKey);
            cmd.ExecuteNonQuery();
        }
    }

    private static void InsertAttachmentDirect(
        VaultDatabase db,
        string attKey,
        string parentItemKey,
        string filename,
        string contentType)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO attachments (
    zotero_key, parent_item_key, filename, content_type, rel_path,
    local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($k, $pk, $fn, $ct, $rp, 'present', 'imported_file', 0, 'synced', $t)";
            cmd.Parameters.AddWithValue("$k", attKey);
            cmd.Parameters.AddWithValue("$pk", parentItemKey);
            cmd.Parameters.AddWithValue("$fn", filename);
            cmd.Parameters.AddWithValue("$ct", contentType);
            cmd.Parameters.AddWithValue("$rp", $"library/{parentItemKey}/{filename}");
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.ExecuteNonQuery();
        }
    }

    private static void InsertChunkDirect(
        VaultDatabase db,
        string chunkId,
        string itemKey,
        string attKey,
        int pageNum,
        int chunkIndex,
        string textContent,
        bool indexFts = false)
    {
        lock (db.SyncRoot)
        {
            var vecBytes = new byte[4 * sizeof(float)];
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ($cid, $ik, $ak, 'sha', $pg, $ci, $txt, $emb)";
            cmd.Parameters.AddWithValue("$cid", chunkId);
            cmd.Parameters.AddWithValue("$ik", itemKey);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$pg", pageNum);
            cmd.Parameters.AddWithValue("$ci", chunkIndex);
            cmd.Parameters.AddWithValue("$txt", textContent);
            cmd.Parameters.AddWithValue("$emb", vecBytes);
            cmd.ExecuteNonQuery();

            if (indexFts)
            {
                using var fts = db.Connection.CreateCommand();
                fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES (last_insert_rowid(), $cid, $ik, $txt)";
                fts.Parameters.AddWithValue("$cid", chunkId);
                fts.Parameters.AddWithValue("$ik", itemKey);
                fts.Parameters.AddWithValue("$txt", SearchTextTokenizer.TokenizeForIndex(textContent));
                fts.ExecuteNonQuery();
            }
        }
    }

    [Fact]
    public void CollectionSubtreeFiltering_IncludesDescendantsAcrossBatchesAndExcludesOthers()
    {
        using var db = new VaultDatabase(_tempRoot);

        InsertCollectionDirect(db, "COL_ROOT", null, "Root");
        InsertCollectionDirect(db, "COL_CHILD", "COL_ROOT", "Child");
        InsertCollectionDirect(db, "COL_GRAND", "COL_CHILD", "Grandchild");
        InsertCollectionDirect(db, "COL_SIBLING", null, "Sibling");

        var rootItem = InsertItemDirect(db, "ITEM_ROOT", "Holomorphic Root Paper");
        var childItem = InsertItemDirect(db, "ITEM_CHILD", "Holomorphic Child Paper");
        var grandItem = InsertItemDirect(db, "ITEM_GRAND", "Holomorphic Grandchild Paper");
        var siblingItem = InsertItemDirect(db, "ITEM_SIB", "Holomorphic Sibling Paper");
        var uncollectedItem = InsertItemDirect(db, "ITEM_FREE", "Holomorphic Uncollected Paper");

        AddItemToCollectionDirect(db, "COL_ROOT", rootItem);
        AddItemToCollectionDirect(db, "COL_CHILD", childItem);
        AddItemToCollectionDirect(db, "COL_GRAND", grandItem);
        AddItemToCollectionDirect(db, "COL_SIBLING", siblingItem);

        // Also seed >400 child collections under COL_BIG to exercise the 400-key IN (...) batching.
        InsertCollectionDirect(db, "COL_BIG", null, "Big Root");
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            long now = VaultDatabase.NowMs();
            for (int i = 0; i < 420; i++)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ($k, 'COL_BIG', $n, 0, 'synced', $t)";
                cmd.Parameters.AddWithValue("$k", $"COL_B_{i:D3}");
                cmd.Parameters.AddWithValue("$n", $"Sub {i}");
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }
        var deepBatchItem = InsertItemDirect(db, "ITEM_DEEP", "Holomorphic Deep Batch Paper");
        AddItemToCollectionDirect(db, "COL_B_415", deepBatchItem);

        var res = HybridSearchEngine.Search(
            db,
            new SearchRequest("holomorphic", Mode: "lexical", Top: 20, CollectionKey: "COL_ROOT"),
            null,
            null);

        var hitKeys = res.results.Select(r => r.itemKey).ToHashSet(StringComparer.Ordinal);
        Assert.Equal(3, hitKeys.Count);
        Assert.Contains(rootItem, hitKeys);
        Assert.Contains(childItem, hitKeys);
        Assert.Contains(grandItem, hitKeys);
        Assert.DoesNotContain(siblingItem, hitKeys);
        Assert.DoesNotContain(uncollectedItem, hitKeys);
        Assert.DoesNotContain(deepBatchItem, hitKeys);

        var bigRes = HybridSearchEngine.Search(
            db,
            new SearchRequest("holomorphic", Mode: "lexical", Top: 20, CollectionKey: "COL_BIG"),
            null,
            null);

        var bigHit = Assert.Single(bigRes.results);
        Assert.Equal(deepBatchItem, bigHit.itemKey);
    }

    [Fact]
    public void DeferredAbstractFallbackSnippets_UsesAbstractOrTitleForPassagelessHitsOnly()
    {
        using var db = new VaultDatabase(_tempRoot);

        var rawAbstract = "  Detailed   abstract\nwith\tspacing about topological invariants.  ";
        var withAbstract = InsertItemDirect(db, "ABS_HAS", "Topological Invariants One", abstractText: rawAbstract);
        var whitespaceAbstract = InsertItemDirect(db, "ABS_WS", "Topological Spaces Fallback Title", abstractText: "   \n\t  ");
        var nullAbstract = InsertItemDirect(db, "ABS_NULL", "Null Abstract Topological Paper", abstractText: null);

        var withPassage = InsertItemDirect(db, "ABS_PASSAGE", "Topological Chunk Paper", abstractText: "Should not be used as snippet.");
        InsertAttachmentDirect(db, "ATT_PASSAGE", withPassage, "paper.pdf", "application/pdf");
        InsertChunkDirect(
            db,
            "chk_top_1",
            withPassage,
            "ATT_PASSAGE",
            pageNum: 2,
            chunkIndex: 0,
            textContent: "Body passage discussing topological cohomology in detail.",
            indexFts: true);

        var res = HybridSearchEngine.Search(
            db,
            new SearchRequest("topological", Mode: "lexical", Top: 10),
            null,
            null);

        var hitAbstract = Assert.Single(res.results, r => r.itemKey == withAbstract);
        Assert.Empty(hitAbstract.passages);
        Assert.Null(hitAbstract.page);
        Assert.Equal("meta", hitAbstract.source);
        Assert.Equal(OnnxEmbeddingContract.SanitizePassage(rawAbstract), hitAbstract.snippet);

        var hitWhitespace = Assert.Single(res.results, r => r.itemKey == whitespaceAbstract);
        Assert.Empty(hitWhitespace.passages);
        Assert.Null(hitWhitespace.page);
        Assert.Equal("meta", hitWhitespace.source);
        Assert.Equal("Topological Spaces Fallback Title", hitWhitespace.snippet);

        var hitNull = Assert.Single(res.results, r => r.itemKey == nullAbstract);
        Assert.Empty(hitNull.passages);
        Assert.Null(hitNull.page);
        Assert.Equal("meta", hitNull.source);
        Assert.Equal("Null Abstract Topological Paper", hitNull.snippet);

        var hitPassage = Assert.Single(res.results, r => r.itemKey == withPassage);
        Assert.Single(hitPassage.passages);
        Assert.Equal(2, hitPassage.page);
        Assert.Equal("pdf", hitPassage.source);
        Assert.Contains("cohomology", hitPassage.snippet, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void BatchedFallbackChunks_PreservesLimit20AndKeywordQualityOrderTieBreaking()
    {
        using var db = new VaultDatabase(_tempRoot);

        // Paper 1: >20 chunks; chunk #5 (rn=6) has 1 keyword hit; chunk #20 (rn=21, beyond LIMIT 20) has 2 keyword hits.
        // Because rn <= 20 must be preserved, chunk #5 must win over chunk #20.
        var p1 = InsertItemDirect(db, "FB_P1", "Kaleidoscope Prism Optics Study");
        InsertAttachmentDirect(db, "ATT_FB1", p1, "p1.pdf", "application/pdf");
        for (int idx = 0; idx < 22; idx++)
        {
            string txt = idx switch
            {
                5 => "A clean discussion mentioning kaleidoscope geometry on page one.",
                20 => "Chunk beyond limit twenty mentioning both kaleidoscope and prism strongly.",
                _ => $"Generic filler paragraph number {idx} about optical benches and lenses."
            };
            InsertChunkDirect(db, $"fb1_c{idx:D2}", p1, "ATT_FB1", pageNum: 1 + (idx / 10), chunkIndex: idx % 10, textContent: txt, indexFts: false);
        }

        // Paper 2: equal keyword hits (0), chunk 0 is author header (quality 0.30), chunk 1 is clean prose (quality 1.0).
        var p2 = InsertItemDirect(db, "FB_P2", "Kaleidoscope Prism Header Quality Study");
        InsertAttachmentDirect(db, "ATT_FB2", p2, "p2.pdf", "application/pdf");
        InsertChunkDirect(db, "fb2_c0", p2, "ATT_FB2", pageNum: 1, chunkIndex: 0,
            textContent: "Jane Doe∗, John Smith† University of Testing alice@testing.edu", indexFts: false);
        InsertChunkDirect(db, "fb2_c1", p2, "ATT_FB2", pageNum: 1, chunkIndex: 1,
            textContent: "Clean methodological overview of experimental mirror assemblies.", indexFts: false);

        // Paper 3: equal keyword hits (0) and equal quality (1.0) -> earliest (page_num, chunk_index, chunk_id) wins.
        var p3 = InsertItemDirect(db, "FB_P3", "Kaleidoscope Prism Tie Order Study");
        InsertAttachmentDirect(db, "ATT_FB3", p3, "p3.pdf", "application/pdf");
        InsertChunkDirect(db, "fb3_b", p3, "ATT_FB3", pageNum: 1, chunkIndex: 0,
            textContent: "Second tie candidate with larger chunk id on page one.", indexFts: false);
        InsertChunkDirect(db, "fb3_a", p3, "ATT_FB3", pageNum: 1, chunkIndex: 0,
            textContent: "Earliest tie candidate by chunk id ordering on page one.", indexFts: false);
        InsertChunkDirect(db, "fb3_c", p3, "ATT_FB3", pageNum: 2, chunkIndex: 0,
            textContent: "Later page candidate on page two.", indexFts: false);

        var res = HybridSearchEngine.Search(
            db,
            new SearchRequest("kaleidoscope prism", Mode: "lexical", Top: 10),
            null,
            null);

        var hit1 = Assert.Single(res.results, r => r.itemKey == p1);
        Assert.Equal("pdf", hit1.source);
        Assert.Contains("kaleidoscope geometry", hit1.snippet, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("beyond limit twenty", hit1.snippet, StringComparison.OrdinalIgnoreCase);

        var hit2 = Assert.Single(res.results, r => r.itemKey == p2);
        Assert.Equal("pdf", hit2.source);
        Assert.Contains("Clean methodological overview", hit2.snippet, StringComparison.OrdinalIgnoreCase);

        var hit3 = Assert.Single(res.results, r => r.itemKey == p3);
        Assert.Equal("pdf", hit3.source);
        Assert.Contains("Earliest tie candidate", hit3.snippet, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void BatchedPrimaryAttachmentResolution_ResolvesMinPdfKey_WhenMissing()
    {
        using var db = new VaultDatabase(_tempRoot);

        // Item 1: primary_attachment_key NULL, non-PDF has smaller key, two PDFs (by content_type and by .PDF filename).
        var item1 = InsertItemDirect(db, "ATT_I1", "Spectrometer Calibration One", primaryAttachmentKey: null);
        InsertAttachmentDirect(db, "A0000001", item1, "notes.txt", "text/plain");
        InsertAttachmentDirect(db, "B0000002", item1, "document.bin", "application/pdf");
        InsertAttachmentDirect(db, "B0000001", item1, "Scan.PDF", "application/octet-stream");

        // Item 2: primary_attachment_key already populated on items row.
        var item2 = InsertItemDirect(db, "ATT_I2", "Spectrometer Calibration Two", primaryAttachmentKey: "P9999999");
        InsertAttachmentDirect(db, "B0000003", item2, "paper.pdf", "application/pdf");

        // Item 3: primary_attachment_key NULL, only non-PDF attachment -> should remain null.
        var item3 = InsertItemDirect(db, "ATT_I3", "Spectrometer Calibration Three", primaryAttachmentKey: null);
        InsertAttachmentDirect(db, "C0000001", item3, "index.html", "text/html");

        // Item 4: primary_attachment_key NULL, has a fallback chunk referencing D0000002 -> chunk attachment wins.
        var item4 = InsertItemDirect(db, "ATT_I4", "Spectrometer Calibration Four", primaryAttachmentKey: null);
        InsertAttachmentDirect(db, "D0000001", item4, "first.pdf", "application/pdf");
        InsertAttachmentDirect(db, "D0000002", item4, "indexed.pdf", "application/pdf");
        InsertChunkDirect(db, "att_i4_c0", item4, "D0000002", pageNum: 1, chunkIndex: 0, textContent: "Optical grating measurements.", indexFts: false);

        var res = HybridSearchEngine.Search(
            db,
            new SearchRequest("spectrometer", Mode: "lexical", Top: 10),
            null,
            null);

        Assert.Equal("B0000001", Assert.Single(res.results, r => r.itemKey == item1).attachmentKey);
        Assert.Equal("P9999999", Assert.Single(res.results, r => r.itemKey == item2).attachmentKey);
        Assert.Null(Assert.Single(res.results, r => r.itemKey == item3).attachmentKey);
        Assert.Equal("D0000002", Assert.Single(res.results, r => r.itemKey == item4).attachmentKey);
    }

    [Fact]
    public void Regression_SingleConnectionAndBoundedQueries_WithBeforeAfterLatencyBenchmark()
    {
        using var db = new VaultDatabase(_tempRoot);

        const int totalItems = 450;
        const int matchingInSubtree = 120;
        var largeAbstract = string.Concat(Enumerable.Repeat("Quantum decoherence and error mitigation across superconducting qubits. ", 30));

        // Seed nested collections + unrelated collections + 450 items in a single transaction for speed.
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            long now = VaultDatabase.NowMs();

            void Exec(string sql, params (string Name, object Value)[] parameters)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = sql;
                foreach (var (name, value) in parameters) cmd.Parameters.AddWithValue(name, value);
                cmd.ExecuteNonQuery();
            }

            Exec("INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ('ROOT', NULL, 'Root', 0, 'synced', $t)", ("$t", now));
            for (int c = 0; c < 12; c++)
            {
                Exec("INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($k, 'ROOT', $n, 0, 'synced', $t)",
                    ("$k", $"SUB_{c:D2}"), ("$n", $"Sub {c}"), ("$t", now));
            }
            for (int c = 0; c < 12; c++)
            {
                Exec("INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($k, NULL, $n, 0, 'synced', $t)",
                    ("$k", $"OTHER_{c:D2}"), ("$n", $"Other {c}"), ("$t", now));
            }

            var vecBytes = new byte[4 * sizeof(float)];
            for (int i = 0; i < totalItems; i++)
            {
                var itemKey = $"BENCH_{i:D4}";
                bool inSubtree = i < matchingInSubtree;
                string title = inSubtree
                    ? $"Quantum Lattice Dynamics Paper {i}"
                    : $"Classical Fluid Mechanics Study {i}";

                Exec(@"
INSERT INTO items (
    zotero_key, item_type, title, creators_json, year, abstract,
    folder_rel_path, raw_zotero_json, primary_attachment_key,
    version, sync_state, created_at, updated_at)
VALUES ($k, 'journalArticle', $t, '[]', 2024, $abs, $fp, '{}', NULL, 0, 'synced', $now, $now)",
                    ("$k", itemKey), ("$t", title), ("$abs", largeAbstract), ("$fp", $"library/{itemKey}"), ("$now", now));

                Exec(@"
INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
VALUES ($k, $t, '', $abs, '', '')",
                    ("$k", itemKey), ("$t", title), ("$abs", largeAbstract));

                string colKey = inSubtree ? $"SUB_{i % 12:D2}" : $"OTHER_{i % 12:D2}";
                Exec("INSERT INTO collection_items (collection_key, item_key) VALUES ($c, $i)", ("$c", colKey), ("$i", itemKey));

                string attKey1 = $"ATT_{i:D4}_A";
                string attKey2 = $"ATT_{i:D4}_B";
                Exec(@"
INSERT INTO attachments (
    zotero_key, parent_item_key, filename, content_type, rel_path,
    local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($k, $pk, 'paper_a.pdf', 'application/pdf', $rp, 'present', 'imported_file', 0, 'synced', $t)",
                    ("$k", attKey1), ("$pk", itemKey), ("$rp", $"library/{itemKey}/a.pdf"), ("$t", now));
                Exec(@"
INSERT INTO attachments (
    zotero_key, parent_item_key, filename, content_type, rel_path,
    local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($k, $pk, 'paper_b.pdf', 'application/pdf', $rp, 'present', 'imported_file', 0, 'synced', $t)",
                    ("$k", attKey2), ("$pk", itemKey), ("$rp", $"library/{itemKey}/b.pdf"), ("$t", now));

                // Half of the subtree items have fallback chunks (no body FTS match for "lattice");
                // the other half have no chunks so they exercise deferred abstract + batched PDF attachment lookup.
                if (inSubtree && i % 2 == 0)
                {
                    for (int ci = 0; ci < 5; ci++)
                    {
                        Exec(@"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ($cid, $ik, $ak, 'sha', 1, $ci, $txt, $emb)",
                            ("$cid", $"chk_{i:D4}_{ci}"),
                            ("$ik", itemKey),
                            ("$ak", attKey1),
                            ("$ci", ci),
                            ("$txt", $"Experimental measurements for sample {i} section {ci}."),
                            ("$emb", vecBytes));
                    }
                }
            }

            tx.Commit();
        }

        var request = new SearchRequest("lattice", Mode: "lexical", Top: 50, CollectionKey: "ROOT");

        // 1. Regression check: single read connection and bounded SQL query count.
        // Note: sqlite3_trace also fires for SQLite's internal FTS5 shadow-table lookups (fts_items_* / fts_chunks_*)
        // and FTS5 internal PRAGMA 'main'.data_version checks; filter those out so we count top-level application SQL queries.
        static bool IsTopLevelQuery(string sql) =>
            !sql.Contains("fts_items_", StringComparison.Ordinal)
            && !sql.Contains("fts_chunks_", StringComparison.Ordinal)
            && !sql.Contains("PRAGMA 'main'.data_version", StringComparison.Ordinal);

        int afterOpenCount = 0;
        int afterQueryCount = 0;
        var tracedHandles = new List<SQLitePCL.sqlite3>();
        db.OnReadConnectionOpened = conn =>
        {
            Interlocked.Increment(ref afterOpenCount);
            if (conn.Handle is not null)
            {
                lock (tracedHandles) tracedHandles.Add(conn.Handle);
                SQLitePCL.raw.sqlite3_trace(conn.Handle, (SQLitePCL.strdelegate_trace)((_, sql) =>
                {
                    if (IsTopLevelQuery(sql)) Interlocked.Increment(ref afterQueryCount);
                }), null);
            }
        };

        SearchResponseDto optimizedRes;
        try
        {
            optimizedRes = HybridSearchEngine.Search(db, request, null, null);
        }
        finally
        {
            db.OnReadConnectionOpened = null;
            foreach (var h in tracedHandles) SQLitePCL.raw.sqlite3_trace(h, (SQLitePCL.strdelegate_trace?)null, null);
            tracedHandles.Clear();
        }

        Assert.Equal(50, optimizedRes.results.Count);
        Assert.Equal(1, afterOpenCount);
        Assert.InRange(afterQueryCount, 1, 10);
        Assert.All(optimizedRes.results, hit =>
        {
            Assert.False(string.IsNullOrWhiteSpace(hit.snippet));
            Assert.False(string.IsNullOrWhiteSpace(hit.attachmentKey));
        });

        // 2. Measure legacy (before) connection/query counts and apples-to-apples before-vs-after latency.
        int beforeOpenCount = 0;
        int beforeQueryCount = 0;

        void RunLegacyUnbatchedPattern(bool trace)
        {
            var legacyHandles = new List<SQLitePCL.sqlite3>();
            if (trace)
            {
                db.OnReadConnectionOpened = conn =>
                {
                    Interlocked.Increment(ref beforeOpenCount);
                    if (conn.Handle is not null)
                    {
                        lock (legacyHandles) legacyHandles.Add(conn.Handle);
                        SQLitePCL.raw.sqlite3_trace(conn.Handle, (SQLitePCL.strdelegate_trace)((_, sql) =>
                        {
                            if (IsTopLevelQuery(sql)) Interlocked.Increment(ref beforeQueryCount);
                        }), null);
                    }
                };
            }
            try
            {
                // Legacy FetchFilteredItems: unfiltered collection_items scan + full abstract load.
                var allowed = new HashSet<string>(StringComparer.Ordinal);
                var abstractsByItem = new Dictionary<string, string>(StringComparer.Ordinal);
                using (var c = db.OpenReadConnection())
                {
                    var subtree = new HashSet<string>(StringComparer.Ordinal) { "ROOT" };
                    using (var cmd = c.CreateCommand())
                    {
                        cmd.CommandText = "SELECT zotero_key, parent_key FROM collections";
                        using var r = cmd.ExecuteReader();
                        while (r.Read())
                        {
                            if (!r.IsDBNull(1) && r.GetString(1) == "ROOT") subtree.Add(r.GetString(0));
                        }
                    }
                    using (var cmd = c.CreateCommand())
                    {
                        cmd.CommandText = "SELECT collection_key, item_key FROM collection_items";
                        using var r = cmd.ExecuteReader();
                        while (r.Read())
                        {
                            if (subtree.Contains(r.GetString(0))) allowed.Add(r.GetString(1));
                        }
                    }
                    using (var cmd = c.CreateCommand())
                    {
                        cmd.CommandText = "SELECT zotero_key, title, year, cite_key, IFNULL(arxiv_id, ''), IFNULL(abstract, ''), primary_attachment_key FROM items WHERE trashed_at IS NULL ORDER BY zotero_key";
                        using var r = cmd.ExecuteReader();
                        while (r.Read())
                        {
                            var k = r.GetString(0);
                            if (allowed.Contains(k)) abstractsByItem[k] = r.GetString(5);
                        }
                    }
                }

                // Legacy TableExists + FetchBodyBm25Chunks + FetchMetaBm25Items (separate connections).
                using (var c = db.OpenReadConnection())
                {
                    using var cmd = c.CreateCommand();
                    cmd.CommandText = "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'fts_chunks'";
                    _ = cmd.ExecuteScalar();
                }
                using (var c = db.OpenReadConnection())
                {
                    using var cmd = c.CreateCommand();
                    cmd.CommandText = "SELECT chunk_id, item_key, bm25(fts_chunks) AS rank FROM fts_chunks WHERE fts_chunks MATCH '\"lattice\"' ORDER BY rank, chunk_id";
                    using var r = cmd.ExecuteReader();
                    while (r.Read()) { }
                }
                var topKeys = new List<string>(50);
                using (var c = db.OpenReadConnection())
                {
                    using var cmd = c.CreateCommand();
                    cmd.CommandText = "SELECT item_key, bm25(fts_items) AS rank FROM fts_items WHERE fts_items MATCH '\"lattice\"' ORDER BY rank, item_key";
                    using var r = cmd.ExecuteReader();
                    while (r.Read())
                    {
                        var k = r.GetString(0);
                        if (allowed.Contains(k) && topKeys.Count < 50) topKeys.Add(k);
                    }
                }

                // Legacy FetchFallbackChunks: one query per item, reading all <=20 chunks and scoring quality.
                var fallbackTexts = new Dictionary<string, string>(StringComparer.Ordinal);
                using (var c = db.OpenReadConnection())
                {
                    foreach (var key in topKeys)
                    {
                        using var cmd = c.CreateCommand();
                        cmd.CommandText = "SELECT chunk_id, attachment_key, page_num, chunk_index, text_content FROM chunks WHERE item_key = $ik ORDER BY page_num, chunk_index, chunk_id LIMIT 20";
                        cmd.Parameters.AddWithValue("$ik", key);
                        using var r = cmd.ExecuteReader();
                        string? bestText = null;
                        double bestQual = -1;
                        while (r.Read())
                        {
                            var txt = r.GetString(4);
                            double q = HybridSearchEngine.PassageQualityMultiplier(txt, r.GetInt32(2));
                            if (bestText is null || q > bestQual)
                            {
                                bestText = txt;
                                bestQual = q;
                            }
                        }
                        if (bestText is not null) fallbackTexts[key] = bestText;
                    }
                }

                // Legacy per-hit GetPrimaryAttachmentKey + snippet sanitization.
                foreach (var key in topKeys)
                {
                    if (fallbackTexts.TryGetValue(key, out var fbText))
                    {
                        _ = OnnxEmbeddingContract.SanitizePassage(fbText);
                    }
                    else
                    {
                        _ = db.GetPrimaryAttachmentKey(key);
                        _ = OnnxEmbeddingContract.SanitizePassage(abstractsByItem[key]);
                    }
                }
            }
            finally
            {
                db.OnReadConnectionOpened = null;
                foreach (var h in legacyHandles) SQLitePCL.raw.sqlite3_trace(h, (SQLitePCL.strdelegate_trace?)null, null);
            }
        }

        RunLegacyUnbatchedPattern(trace: true);

        Assert.True(beforeOpenCount > 20, $"Expected legacy pattern to open >20 connections, got {beforeOpenCount}");
        Assert.True(beforeQueryCount > 80, $"Expected legacy pattern to run >80 queries, got {beforeQueryCount}");
        Assert.True(afterOpenCount < beforeOpenCount);
        Assert.True(afterQueryCount < beforeQueryCount);

        const int warmup = 3;
        const int iterations = 15;
        for (int i = 0; i < warmup; i++)
        {
            RunLegacyUnbatchedPattern(trace: false);
            _ = HybridSearchEngine.Search(db, request, null, null);
        }

        var beforeSamples = new List<double>(iterations);
        var afterSamples = new List<double>(iterations);
        for (int i = 0; i < iterations; i++)
        {
            var swBefore = Stopwatch.StartNew();
            RunLegacyUnbatchedPattern(trace: false);
            swBefore.Stop();
            beforeSamples.Add(swBefore.Elapsed.TotalMilliseconds);

            var swAfter = Stopwatch.StartNew();
            _ = HybridSearchEngine.Search(db, request, null, null);
            swAfter.Stop();
            afterSamples.Add(swAfter.Elapsed.TotalMilliseconds);
        }

        beforeSamples.Sort();
        afterSamples.Sort();
        double beforeMedian = beforeSamples[beforeSamples.Count / 2];
        double afterMedian = afterSamples[afterSamples.Count / 2];

        _output.WriteLine(
            $"HybridSearchEngine benchmark ({totalItems} items, Top=50, CollectionKey=ROOT): " +
            $"connections {beforeOpenCount} -> {afterOpenCount}, " +
            $"queries {beforeQueryCount} -> {afterQueryCount}, " +
            $"median latency {beforeMedian:F2} ms -> {afterMedian:F2} ms " +
            $"({beforeMedian / Math.Max(afterMedian, 0.001):F2}x speedup)");
    }
}
