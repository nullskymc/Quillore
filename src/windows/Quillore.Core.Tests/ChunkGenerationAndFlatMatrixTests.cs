using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class ChunkGenerationAndFlatMatrixTests : IDisposable
{
    private readonly string _tempRoot;

    public ChunkGenerationAndFlatMatrixTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-chunk-gen-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private sealed class FixedVectorEmbedder : ITextEmbedder
    {
        private readonly float[] _vector;

        public FixedVectorEmbedder(float[] vector) => _vector = vector;

        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "FakeCPU";
        public int Dimension => _vector.Length;
        public int TokenCount(string text) => Math.Max(1, text.Length / 4);
        public float[] Embed(string text, EmbeddingPurpose purpose) => _vector;
        public void Dispose() { }
    }

    private static (string ItemKey, string AttachmentKey) SeedPaperWithChunk(
        VaultDatabase db,
        string title,
        string chunkId,
        string chunkText,
        float[] embedding)
    {
        using var doc = JsonDocument.Parse(
            $$"""{"title":{{JsonSerializer.Serialize(title)}},"kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(doc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var pdfPath = Path.Combine(db.VaultRoot, $"{chunkId}.pdf");
        File.WriteAllBytes(pdfPath, "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n"u8.ToArray());
        var attKey = db.ImportLocalPdf(itemKey, pdfPath);

        InsertChunk(db, itemKey, attKey, chunkId, chunkText, embedding);
        return (itemKey, attKey);
    }

    private static void InsertChunk(
        VaultDatabase db,
        string itemKey,
        string attKey,
        string chunkId,
        string chunkText,
        float[] embedding)
    {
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

    [Fact]
    public async Task RoutineWrites_OnSameAndSecondConnection_DoNotReloadVectorMatrix()
    {
        using var db = new VaultDatabase(_tempRoot);
        var (itemKey, attKey) = SeedPaperWithChunk(
            db,
            "Attention Is All You Need",
            "c1",
            "self attention transformer architecture",
            new[] { 1f, 0f, 0f, 0f });

        int matrixLoads = 0;
        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FixedVectorEmbedder(new[] { 1f, 0f, 0f, 0f }),
            onMatrixLoad: () => Interlocked.Increment(ref matrixLoads));

        // First semantic query loads the matrix once.
        var first = await service.QueryAsync(db, new SearchRequest("attention", Mode: "semantic"));
        Assert.NotEmpty(first.results);
        Assert.Equal(1, Volatile.Read(ref matrixLoads));

        VectorMatrix warmMatrix;
        {
            var (lease, m) = await service.EnsureLoadedAsync(db);
            using (lease) { warmMatrix = m; }
        }
        Assert.Equal(1, Volatile.Read(ref matrixLoads));

        long genBefore = db.GetChunkGeneration();
        long dataVerBefore = db.GetDataVersion();

        // Routine writes on the SAME connection: sync_state, notes, annotations, items.starred,
        // items.read_status, and attachments.last_read_page.
        db.SetSyncState("last_sync_cursor", "seq-100");
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, updated_at)
VALUES ('NOTE0001', $ik, 'Reading Note', 'Important theorem on page 3', $t);
INSERT INTO annotations (zotero_key, attachment_key, parent_item_key, annotation_type, page_index, text, comment, position_json, updated_at)
VALUES ('ANN00001', $ak, $ik, 'highlight', 2, 'self attention', 'key idea', '{}', $t);
UPDATE items SET starred = 1, read_status = 'reading', updated_at = $t WHERE zotero_key = $ik;
UPDATE attachments SET last_read_page = 4, updated_at = $t WHERE zotero_key = $ak;";
            cmd.Parameters.AddWithValue("$ik", itemKey);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.ExecuteNonQuery();
        }

        // Data version DID change, proving the old cache key would have falsely invalidated.
        Assert.NotEqual(dataVerBefore, db.GetDataVersion());
        Assert.Equal(genBefore, db.GetChunkGeneration());

        // Routine writes from a SECOND independent SQLite connection (simulating sync / secondary reader).
        var secondCs = new SqliteConnectionStringBuilder
        {
            DataSource = db.DbPath,
            Mode = SqliteOpenMode.ReadWrite,
            Cache = SqliteCacheMode.Default,
        }.ToString();
        using (var secondConn = new SqliteConnection(secondCs))
        {
            secondConn.Open();
            using var cmd = secondConn.CreateCommand();
            cmd.CommandText = @"
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
INSERT INTO sync_state (key, value, updated_at) VALUES ('external_cursor', 'seq-200', $t)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;
UPDATE notes SET markdown = 'Updated note from second connection', updated_at = $t WHERE zotero_key = 'NOTE0001';
UPDATE annotations SET comment = 'Updated comment', updated_at = $t WHERE zotero_key = 'ANN00001';
UPDATE items SET starred = 0, read_status = 'read', updated_at = $t WHERE zotero_key = $ik;
UPDATE attachments SET last_read_page = 9, updated_at = $t WHERE zotero_key = $ak;";
            cmd.Parameters.AddWithValue("$ik", itemKey);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.ExecuteNonQuery();
            SqliteConnection.ClearPool(secondConn);
        }

        Assert.Equal(genBefore, db.GetChunkGeneration());

        // Subsequent semantic and hybrid queries must reuse the warm matrix with zero reloads.
        var afterSemantic = await service.QueryAsync(db, new SearchRequest("attention", Mode: "semantic"));
        Assert.NotEmpty(afterSemantic.results);
        var afterHybrid = await service.QueryAsync(db, new SearchRequest("attention", Mode: "hybrid"));
        Assert.NotEmpty(afterHybrid.results);
        Assert.Equal(1, Volatile.Read(ref matrixLoads));

        {
            var (lease, m) = await service.EnsureLoadedAsync(db);
            using (lease)
            {
                Assert.Same(warmMatrix, m);
            }
        }
    }

    [Fact]
    public async Task ChunkMutationsCascadeDeleteAndTrashToggle_IncrementGenerationAndReloadVectorMatrix()
    {
        using var db = new VaultDatabase(_tempRoot);
        var (item1, att1) = SeedPaperWithChunk(db, "Paper One", "c1", "quantum mechanics", new[] { 1f, 0f, 0f, 0f });
        var (item2, att2) = SeedPaperWithChunk(db, "Paper Two", "c2", "statistical physics", new[] { 0.9f, 0.43f, 0f, 0f });

        int matrixLoads = 0;
        using var service = new OnnxSearchService(
            isInstalled: () => true,
            embedderFactory: () => new FixedVectorEmbedder(new[] { 1f, 0f, 0f, 0f }),
            onMatrixLoad: () => Interlocked.Increment(ref matrixLoads));

        // 1. Cold load -> 2 rows.
        var (l1, m1) = await service.EnsureLoadedAsync(db);
        using (l1) { Assert.Equal(2, m1.RowCount); }
        Assert.Equal(1, Volatile.Read(ref matrixLoads));

        // 2. Insert a chunk -> generation increments, matrix reloads (3 rows).
        long gen = db.GetChunkGeneration();
        InsertChunk(db, item1, att1, "c3", "entanglement entropy", new[] { 0.8f, 0.6f, 0f, 0f });
        Assert.True(db.GetChunkGeneration() > gen);
        gen = db.GetChunkGeneration();

        var (l2, m2) = await service.EnsureLoadedAsync(db);
        using (l2)
        {
            Assert.NotSame(m1, m2);
            Assert.Equal(3, m2.RowCount);
        }
        Assert.Equal(2, Volatile.Read(ref matrixLoads));

        // 3. Update a chunk -> generation increments, matrix reloads.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE chunks SET text_content = 'updated text' WHERE chunk_id = 'c3'";
            cmd.ExecuteNonQuery();
        }
        Assert.True(db.GetChunkGeneration() > gen);
        gen = db.GetChunkGeneration();

        var (l3, m3) = await service.EnsureLoadedAsync(db);
        using (l3) { Assert.NotSame(m2, m3); }
        Assert.Equal(3, Volatile.Read(ref matrixLoads));

        // 4. Delete a chunk -> generation increments, matrix reloads (2 rows).
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "DELETE FROM chunks WHERE chunk_id = 'c3'";
            cmd.ExecuteNonQuery();
        }
        Assert.True(db.GetChunkGeneration() > gen);
        gen = db.GetChunkGeneration();

        var (l4, m4) = await service.EnsureLoadedAsync(db);
        using (l4) { Assert.Equal(2, m4.RowCount); }
        Assert.Equal(4, Volatile.Read(ref matrixLoads));

        // 5. Trash item2 (NULL -> non-NULL) -> generation increments, matrix reloads (1 row).
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET trashed_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.Parameters.AddWithValue("$k", item2);
            cmd.ExecuteNonQuery();
        }
        Assert.True(db.GetChunkGeneration() > gen);
        gen = db.GetChunkGeneration();

        var (l5, m5) = await service.EnsureLoadedAsync(db);
        using (l5) { Assert.Equal(1, m5.RowCount); }
        Assert.Equal(5, Volatile.Read(ref matrixLoads));

        // Updating trashed_at from non-NULL to another non-NULL must NOT trigger a reload.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET trashed_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs() + 1000);
            cmd.Parameters.AddWithValue("$k", item2);
            cmd.ExecuteNonQuery();
        }
        Assert.Equal(gen, db.GetChunkGeneration());
        var (l5b, m5b) = await service.EnsureLoadedAsync(db);
        using (l5b) { Assert.Same(m5, m5b); }
        Assert.Equal(5, Volatile.Read(ref matrixLoads));

        // 6. Restore item2 (non-NULL -> NULL) -> generation increments, matrix reloads (2 rows).
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET trashed_at = NULL WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", item2);
            cmd.ExecuteNonQuery();
        }
        Assert.True(db.GetChunkGeneration() > gen);
        gen = db.GetChunkGeneration();

        var (l6, m6) = await service.EnsureLoadedAsync(db);
        using (l6) { Assert.Equal(2, m6.RowCount); }
        Assert.Equal(6, Volatile.Read(ref matrixLoads));

        // 7. Delete parent item2 (ON DELETE CASCADE -> chunks) -> generation increments, matrix reloads (1 row).
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "DELETE FROM items WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", item2);
            cmd.ExecuteNonQuery();
        }
        Assert.True(db.GetChunkGeneration() > gen);
        gen = db.GetChunkGeneration();

        var (l7, m7) = await service.EnsureLoadedAsync(db);
        using (l7) { Assert.Equal(1, m7.RowCount); }
        Assert.Equal(7, Volatile.Read(ref matrixLoads));

        // 8. Chunk insert from a second SQLite connection -> generation increments, matrix reloads (2 rows).
        var secondCs = new SqliteConnectionStringBuilder
        {
            DataSource = db.DbPath,
            Mode = SqliteOpenMode.ReadWrite,
            Cache = SqliteCacheMode.Default,
        }.ToString();
        using (var secondConn = new SqliteConnection(secondCs))
        {
            secondConn.Open();
            var vecBytes = new byte[4 * sizeof(float)];
            Buffer.BlockCopy(new[] { 0.7f, 0.7f, 0f, 0f }, 0, vecBytes, 0, vecBytes.Length);
            using var cmd = secondConn.CreateCommand();
            cmd.CommandText = @"
PRAGMA foreign_keys = ON;
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ('c_ext', $ik, $ak, 'sha', 2, 0, 'external chunk', $emb);";
            cmd.Parameters.AddWithValue("$ik", item1);
            cmd.Parameters.AddWithValue("$ak", att1);
            cmd.Parameters.AddWithValue("$emb", vecBytes);
            cmd.ExecuteNonQuery();
            SqliteConnection.ClearPool(secondConn);
        }

        Assert.True(db.GetChunkGeneration() > gen);
        var (l8, m8) = await service.EnsureLoadedAsync(db);
        using (l8) { Assert.Equal(2, m8.RowCount); }
        Assert.Equal(8, Volatile.Read(ref matrixLoads));
    }

    [Fact]
    public async Task IndexingAttachment_WithChunkGenerationTriggerActive_PreservesFtsChunksRowids()
    {
        using var db = new VaultDatabase(_tempRoot);

        using var doc = JsonDocument.Parse("""{"title":"Rowid Alignment Paper","kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(doc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var srcPdf = Path.Combine(_tempRoot, "rowid-check.pdf");
        TestPdfBuilder.CreatePdf(srcPdf, new[]
        {
            "First page explains renormalization group flow in quantum field theory.",
            "Second page derives critical exponents near the Wilson-Fisher fixed point.",
            "Third page compares Monte Carlo simulations with epsilon expansion predictions.",
        });
        db.ImportLocalPdf(itemKey, srcPdf);
        File.Delete(srcPdf);

        long genBefore = db.GetChunkGeneration();
        using var embedder = new FixedVectorEmbedder(new[] { 1f, 0f, 0f, 0f });
        var summary = await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, onProgress: null, CancellationToken.None);

        Assert.Equal(1, summary.indexed);
        Assert.True(summary.stats.totalChunks >= 1);
        Assert.True(db.GetChunkGeneration() > genBefore);

        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT c.rowid, c.chunk_id, f.rowid, f.chunk_id
FROM chunks c
LEFT JOIN fts_chunks f ON f.rowid = c.rowid
ORDER BY c.rowid";
        int verified = 0;
        using (var r = cmd.ExecuteReader())
        {
            while (r.Read())
            {
                long chunkRowId = r.GetInt64(0);
                string chunkId = r.GetString(1);
                Assert.False(r.IsDBNull(2), $"Missing fts_chunks row for chunks.rowid={chunkRowId}");
                Assert.Equal(chunkRowId, r.GetInt64(2));
                Assert.Equal(chunkId, r.GetString(3));
                verified++;
            }
        }
        Assert.Equal(summary.stats.totalChunks, verified);
    }

    [Fact]
    public void VectorMatrixLoad_MultiThousandChunkVault_MatchesReferenceTopPapersAndAllocatesOneXMatrixSize()
    {
        const int dimension = OnnxEmbeddingContract.VectorDimension; // 1024
        const int paperCount = 100;
        const int chunksPerPaper = 30;
        const int totalActiveChunks = paperCount * chunksPerPaper; // 3,000 chunks (~12.29 MB flat float[])

        using var db = new VaultDatabase(_tempRoot);
        var rng = new Random(20261224);
        var query = new float[dimension];
        for (int d = 0; d < dimension; d++)
        {
            query[d] = (float)(rng.NextDouble() * 2.0 - 1.0);
        }
        query = VectorMath.L2Normalize(query);

        // Track expected per-paper top passages to verify exact TopPapers parity.
        var expectedByPaper = new Dictionary<string, List<ScoredChunkId>>(StringComparer.Ordinal);
        var vec = new float[dimension];
        var vecBytes = new byte[dimension * sizeof(float)];

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            long now = VaultDatabase.NowMs();

            for (int p = 0; p < paperCount + 5; p++)
            {
                bool isTrashed = p >= paperCount;
                string itemKey = $"ITEM{p:D4}";
                string attKey = $"ATT{p:D4}";

                using (var itemCmd = db.Connection.CreateCommand())
                {
                    itemCmd.Transaction = tx;
                    itemCmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, folder_rel_path, trashed_at, created_at, updated_at)
VALUES ($ik, 'journalArticle', $t, $fp, $tr, $now, $now)";
                    itemCmd.Parameters.AddWithValue("$ik", itemKey);
                    itemCmd.Parameters.AddWithValue("$t", $"Paper {p}");
                    itemCmd.Parameters.AddWithValue("$fp", $"library/{itemKey}");
                    itemCmd.Parameters.AddWithValue("$tr", isTrashed ? now : DBNull.Value);
                    itemCmd.Parameters.AddWithValue("$now", now);
                    itemCmd.ExecuteNonQuery();
                }

                using (var attCmd = db.Connection.CreateCommand())
                {
                    attCmd.Transaction = tx;
                    attCmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, updated_at)
VALUES ($ak, $ik, 'paper.pdf', $rp, $now)";
                    attCmd.Parameters.AddWithValue("$ak", attKey);
                    attCmd.Parameters.AddWithValue("$ik", itemKey);
                    attCmd.Parameters.AddWithValue("$rp", $"library/{itemKey}/paper.pdf");
                    attCmd.Parameters.AddWithValue("$now", now);
                    attCmd.ExecuteNonQuery();
                }

                int chunkCount = isTrashed ? 4 : chunksPerPaper;
                using var chunkCmd = db.Connection.CreateCommand();
                chunkCmd.Transaction = tx;
                chunkCmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ($cid, $ik, $ak, 'sha', 1, $idx, 'passage', $emb)";
                var pCid = chunkCmd.Parameters.Add("$cid", SqliteType.Text);
                var pIk = chunkCmd.Parameters.Add("$ik", SqliteType.Text);
                var pAk = chunkCmd.Parameters.Add("$ak", SqliteType.Text);
                var pIdx = chunkCmd.Parameters.Add("$idx", SqliteType.Integer);
                var pEmb = chunkCmd.Parameters.Add("$emb", SqliteType.Blob);

                for (int c = 0; c < chunkCount; c++)
                {
                    for (int d = 0; d < dimension; d++)
                    {
                        vec[d] = (float)(rng.NextDouble() * 2.0 - 1.0);
                    }
                    var normalized = VectorMath.L2Normalize(vec);
                    Buffer.BlockCopy(normalized, 0, vecBytes, 0, vecBytes.Length);

                    string chunkId = $"{itemKey}_c{c:D3}";
                    pCid.Value = chunkId;
                    pIk.Value = itemKey;
                    pAk.Value = attKey;
                    pIdx.Value = c;
                    pEmb.Value = vecBytes;
                    chunkCmd.ExecuteNonQuery();

                    if (!isTrashed)
                    {
                        float dot = VectorMath.DotProductSimd(normalized, query);
                        if (!expectedByPaper.TryGetValue(itemKey, out var list))
                        {
                            list = new List<ScoredChunkId>(chunksPerPaper);
                            expectedByPaper[itemKey] = list;
                        }
                        list.Add(new ScoredChunkId(chunkId, itemKey, dot));
                    }
                }
            }

            // Also insert 2 malformed-length chunks on an active paper to verify length filtering.
            using (var badCmd = db.Connection.CreateCommand())
            {
                badCmd.Transaction = tx;
                badCmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ('BAD_SHORT', 'ITEM0000', 'ATT0000', 'sha', 1, 999, 'bad', X'01020304')";
                badCmd.ExecuteNonQuery();
            }

            tx.Commit();
        }

        // Warm up JIT and SQLite connection pool before measuring allocations.
        var warmup = VectorMatrix.Load(db, dimension);
        Assert.Equal(totalActiveChunks, warmup.RowCount);

        long allocBefore = GC.GetAllocatedBytesForCurrentThread();
        var loaded = VectorMatrix.Load(db, dimension);
        long allocatedBytes = GC.GetAllocatedBytesForCurrentThread() - allocBefore;

        Assert.Equal(totalActiveChunks, loaded.RowCount);
        Assert.Equal(dimension, loaded.Dimension);

        // Matrix float[] buffer is totalActiveChunks * dimension * 4 bytes (~12.29 MB).
        // Old implementation allocated ~3x (~36.9 MB: byte[] per row + float[] per row + flat float[]).
        // Single-pass flat loading allocates ~1x (+ small string/SQLite overhead), well under 1.5x.
        long matrixPayloadBytes = (long)totalActiveChunks * dimension * sizeof(float);
        Assert.True(
            allocatedBytes < (long)(matrixPayloadBytes * 1.5),
            $"Expected VectorMatrix.Load allocations (~1x of {matrixPayloadBytes:N0} B) to stay below 1.5x, but allocated {allocatedBytes:N0} B ({(double)allocatedBytes / matrixPayloadBytes:F2}x).");

        // Verify TopPapers matches the reference scores and tie-breaking exactly.
        const int paperLimit = 25;
        const int maxPassages = 5;
        var actual = loaded.TopPapers(query, paperLimit: paperLimit, maxPassagesPerPaper: maxPassages);

        var expectedPapers = expectedByPaper
            .Select(kvp =>
            {
                var passages = kvp.Value
                    .OrderByDescending(x => x.Score)
                    .ThenBy(x => x.ChunkId, StringComparer.Ordinal)
                    .Take(maxPassages)
                    .ToList();
                return new PaperDenseCandidate(kvp.Key, passages[0].Score, passages);
            })
            .OrderByDescending(p => p.BestScore)
            .ThenBy(p => p.ItemKey, StringComparer.Ordinal)
            .Take(paperLimit)
            .ToList();

        Assert.Equal(expectedPapers.Count, actual.Count);
        for (int i = 0; i < expectedPapers.Count; i++)
        {
            Assert.Equal(expectedPapers[i].ItemKey, actual[i].ItemKey);
            Assert.Equal(expectedPapers[i].BestScore, actual[i].BestScore, precision: 5);
            Assert.Equal(expectedPapers[i].Passages.Count, actual[i].Passages.Count);
            for (int j = 0; j < expectedPapers[i].Passages.Count; j++)
            {
                Assert.Equal(expectedPapers[i].Passages[j].ChunkId, actual[i].Passages[j].ChunkId);
                Assert.Equal(expectedPapers[i].Passages[j].Score, actual[i].Passages[j].Score, precision: 5);
            }
        }
    }

    [Fact]
    public void LegacyVaultUpgrade_InstallsCacheVersionsAndTriggers_WithoutDowngradingUserVersion()
    {
        var vaultDir = Path.Combine(_tempRoot, "legacy-v2");
        var metaDir = Path.Combine(vaultDir, ".quillore");
        Directory.CreateDirectory(metaDir);
        var dbPath = Path.Combine(metaDir, "library.sqlite");

        var cs = new SqliteConnectionStringBuilder
        {
            DataSource = dbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        // Simulate a vault created by older macOS (user_version = 2) before cache_versions existed
        // and without trashed_at on items initially.
        using (var legacy = new SqliteConnection(cs))
        {
            legacy.Open();
            using var cmd = legacy.CreateCommand();
            cmd.CommandText = @"
CREATE TABLE items (
    zotero_key TEXT PRIMARY KEY,
    item_type TEXT NOT NULL,
    title TEXT NOT NULL,
    folder_rel_path TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
PRAGMA user_version = 2;";
            cmd.ExecuteNonQuery();
            SqliteConnection.ClearPool(legacy);
        }

        using var db = new VaultDatabase(vaultDir);
        Assert.Equal(0L, db.GetChunkGeneration());

        lock (db.SyncRoot)
        {
            using var verCmd = db.Connection.CreateCommand();
            verCmd.CommandText = "PRAGMA user_version;";
            Assert.Equal(2L, Convert.ToInt64(verCmd.ExecuteScalar()));

            using var trgCmd = db.Connection.CreateCommand();
            trgCmd.CommandText = "SELECT name FROM sqlite_master WHERE type = 'trigger';";
            var triggers = new HashSet<string>(StringComparer.Ordinal);
            using (var r = trgCmd.ExecuteReader())
            {
                while (r.Read()) triggers.Add(r.GetString(0));
            }

            Assert.Contains("trg_chunks_gen_insert", triggers);
            Assert.Contains("trg_chunks_gen_update", triggers);
            Assert.Contains("trg_chunks_gen_delete", triggers);
            Assert.Contains("trg_items_trash_chunks_gen", triggers);
        }
    }
}
