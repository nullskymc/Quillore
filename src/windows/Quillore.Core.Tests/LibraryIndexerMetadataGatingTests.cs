using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class LibraryIndexerMetadataGatingTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly ITestOutputHelper _output;

    public LibraryIndexerMetadataGatingTests(ITestOutputHelper output)
    {
        _output = output;
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-indexer-gate-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private sealed class CountingFakeEmbedder : ITextEmbedder
    {
        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "FakeCPU";
        public int Dimension => 4;
        public int EmbedCallCount;

        public int TokenCount(string text) => Math.Max(1, text.Length / 4);

        public float[] Embed(string text, EmbeddingPurpose purpose)
        {
            Interlocked.Increment(ref EmbedCallCount);
            return new[] { 1.0f, 0.0f, 0.0f, 0.0f };
        }

        public void Dispose() { }
    }

    /// <summary>
    /// Generates a minimal valid single-page PDF readable by PdfPig, optionally padded with PDF comment bytes.
    /// </summary>
    private static byte[] BuildMinimalPdf(string text, int minTotalBytes = 0)
    {
        var escaped = text
            .Replace("\\", "\\\\", StringComparison.Ordinal)
            .Replace("(", "\\(", StringComparison.Ordinal)
            .Replace(")", "\\)", StringComparison.Ordinal);
        var stream = $"BT /F1 12 Tf 72 720 Td ({escaped}) Tj ET\n";
        var streamBytes = Encoding.ASCII.GetBytes(stream);

        using var ms = new MemoryStream();
        void WriteAscii(string s)
        {
            var b = Encoding.ASCII.GetBytes(s);
            ms.Write(b, 0, b.Length);
        }

        WriteAscii("%PDF-1.4\n");
        var offsets = new List<long> { 0 };

        void WriteObj(int num, string body)
        {
            offsets.Add(ms.Position);
            WriteAscii($"{num} 0 obj\n{body}\nendobj\n");
        }

        WriteObj(1, "<< /Type /Catalog /Pages 2 0 R >>");
        WriteObj(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
        WriteObj(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>");
        WriteObj(4, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
        WriteObj(5, $"<< /Length {streamBytes.Length} >>\nstream\n{stream}endstream");

        if (minTotalBytes > 0)
        {
            const int trailerReserve = 256;
            long remaining = minTotalBytes - ms.Position - trailerReserve;
            if (remaining > 0)
            {
                var line = Encoding.ASCII.GetBytes("% " + new string('A', 76) + "\n");
                while (remaining >= line.Length)
                {
                    ms.Write(line, 0, line.Length);
                    remaining -= line.Length;
                }
            }
        }

        long xrefPos = ms.Position;
        WriteAscii($"xref\n0 {offsets.Count}\n");
        WriteAscii("0000000000 65535 f \n");
        for (int i = 1; i < offsets.Count; i++)
        {
            WriteAscii($"{offsets[i]:D10} 00000 n \n");
        }

        WriteAscii($"trailer\n<< /Size {offsets.Count} /Root 1 0 R >>\nstartxref\n{xrefPos}\n%%EOF\n");
        return ms.ToArray();
    }

    private static (string ItemKey, string AttachmentKey, string FullPath) SeedPdfAttachment(
        VaultDatabase db,
        string title,
        string filename,
        string pdfText,
        int minTotalBytes = 0)
    {
        using var itemDoc = JsonDocument.Parse(
            $$"""{"title":{{JsonSerializer.Serialize(title)}},"kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(itemDoc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var sourcePath = Path.Combine(db.VaultRoot, $"src-{Guid.NewGuid():N}-{filename}");
        File.WriteAllBytes(sourcePath, BuildMinimalPdf(pdfText, minTotalBytes));
        var attKey = db.ImportLocalPdf(itemKey, sourcePath);
        try { File.Delete(sourcePath); } catch { }

        var relPath = db.GetAttachmentRelPath(attKey);
        Assert.False(string.IsNullOrEmpty(relPath));
        var fullPath = db.ResolveSafePath(relPath!);
        return (itemKey, attKey, fullPath);
    }

    private static (string Sha, string EmbedderId, long? FileSizeBytes, long? FileMtimeMs)? ReadAttachmentIndexRow(
        VaultDatabase db,
        string attachmentKey)
    {
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT content_sha256, embedder_id, file_size_bytes, file_mtime_ms
FROM attachment_index
WHERE attachment_key = $ak";
        cmd.Parameters.AddWithValue("$ak", attachmentKey);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return null;
        return (
            r.GetString(0),
            r.GetString(1),
            r.IsDBNull(2) ? null : r.GetInt64(2),
            r.IsDBNull(3) ? null : r.GetInt64(3));
    }

    [Fact]
    public void SchemaMigration_LegacyAttachmentIndexWithoutMetadataColumns_AddsNullableColumnsIdempotently()
    {
        var vaultDir = Path.Combine(_tempRoot, "legacy-vault");
        var metaDir = Path.Combine(vaultDir, ".quillore");
        Directory.CreateDirectory(metaDir);
        var dbPath = Path.Combine(metaDir, "library.sqlite");

        var cs = new SqliteConnectionStringBuilder
        {
            DataSource = dbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        // Create a pre-upgrade vault at user_version = 1 with legacy 4-column attachment_index.
        using (var legacyConn = new SqliteConnection(cs))
        {
            legacyConn.Open();
            using var cmd = legacyConn.CreateCommand();
            cmd.CommandText = @"
CREATE TABLE items (
    zotero_key TEXT PRIMARY KEY,
    item_type TEXT NOT NULL,
    title TEXT NOT NULL,
    creators_json TEXT NOT NULL DEFAULT '[]',
    year INTEGER,
    date_raw TEXT,
    venue TEXT,
    doi TEXT,
    arxiv_id TEXT,
    url TEXT,
    abstract TEXT,
    cite_key TEXT,
    folder_rel_path TEXT NOT NULL,
    extra TEXT,
    raw_zotero_json TEXT NOT NULL DEFAULT '{}',
    starred INTEGER NOT NULL DEFAULT 0,
    read_status TEXT,
    trashed_at INTEGER,
    cover_annotation_key TEXT,
    primary_attachment_key TEXT,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE attachments (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    filename TEXT NOT NULL,
    content_type TEXT NOT NULL DEFAULT 'application/pdf',
    rel_path TEXT NOT NULL,
    sha256 TEXT,
    size_bytes INTEGER,
    page_count INTEGER,
    local_state TEXT NOT NULL DEFAULT 'present',
    remote_backend TEXT,
    remote_object_key TEXT,
    remote_provider_id TEXT,
    remote_etag TEXT,
    zotero_link_mode TEXT NOT NULL DEFAULT 'imported_file',
    title TEXT,
    url TEXT,
    linked_path TEXT,
    last_read_page INTEGER,
    last_read_scale REAL,
    last_read_zoom_mode TEXT,
    last_read_dest_y REAL,
    auto_crop INTEGER,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_accessed_at INTEGER,
    updated_at INTEGER NOT NULL
);
CREATE TABLE attachment_index (
    attachment_key TEXT PRIMARY KEY REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    content_sha256 TEXT NOT NULL,
    embedder_id TEXT NOT NULL,
    indexed_at INTEGER NOT NULL
);
INSERT INTO items (zotero_key, item_type, title, folder_rel_path, created_at, updated_at)
VALUES ('ITEM0001', 'journalArticle', 'Legacy Paper', 'library/ITEM0001', 1000, 1000);
INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, updated_at)
VALUES ('ATT00001', 'ITEM0001', 'legacy.pdf', 'library/ITEM0001/legacy.pdf', 1000);
INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at)
VALUES ('ATT00001', 'abc123', 'qwen3-embedding-0.6b', 1000);
PRAGMA user_version = 1;
";
            cmd.ExecuteNonQuery();
            SqliteConnection.ClearPool(legacyConn);
        }

        using (var db = new VaultDatabase(vaultDir))
        {
            var row = ReadAttachmentIndexRow(db, "ATT00001");
            Assert.NotNull(row);
            Assert.Equal("abc123", row!.Value.Sha);
            Assert.Equal("qwen3-embedding-0.6b", row.Value.EmbedderId);
            Assert.Null(row.Value.FileSizeBytes);
            Assert.Null(row.Value.FileMtimeMs);
        }

        // Re-opening must be idempotent.
        using (var reopened = new VaultDatabase(vaultDir))
        {
            var row = ReadAttachmentIndexRow(reopened, "ATT00001");
            Assert.NotNull(row);
            Assert.Equal("abc123", row!.Value.Sha);
            Assert.Null(row.Value.FileSizeBytes);
            Assert.Null(row.Value.FileMtimeMs);
        }
    }

    [Fact]
    public async Task NoOpIncrementalIndex_SkipsAllUnchangedPdfs_WithZeroHashingAndZeroSyncRootLocks()
    {
        using var db = new VaultDatabase(Path.Combine(_tempRoot, "noop-vault"));
        const int pdfCount = 5;
        var seeded = new List<(string ItemKey, string AttKey, string FullPath)>();
        for (int i = 0; i < pdfCount; i++)
        {
            seeded.Add(SeedPdfAttachment(
                db,
                $"Paper {i}",
                $"paper-{i}.pdf",
                $"Attention mechanisms and neural scaling laws in paper number {i}."));
        }

        using var embedder = new CountingFakeEmbedder();
        int initialHashCalls = 0;
        var first = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            onProgress: null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref initialHashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(pdfCount, first.indexed);
        Assert.Equal(0, first.skipped);
        Assert.Equal(0, first.failed);
        Assert.Equal(pdfCount, initialHashCalls);
        Assert.True(embedder.EmbedCallCount > 0);

        // Verify metadata was persisted in attachment_index.
        foreach (var (_, attKey, fullPath) in seeded)
        {
            var info = new FileInfo(fullPath);
            var expectedMtime = new DateTimeOffset(DateTime.SpecifyKind(info.LastWriteTimeUtc, DateTimeKind.Utc))
                .ToUnixTimeMilliseconds();
            var row = ReadAttachmentIndexRow(db, attKey);
            Assert.NotNull(row);
            Assert.Equal(info.Length, row!.Value.FileSizeBytes);
            Assert.Equal(expectedMtime, row.Value.FileMtimeMs);
        }

        // Hold VaultDatabase.SyncRoot on a background thread while running the no-op incremental pass.
        // If LibraryIndexer attempts to acquire SyncRoot even once, it will block and fail the timeout.
        embedder.EmbedCallCount = 0;
        int secondHashCalls = 0;
        var progressEvents = new List<IndexProgress>();
        using var lockAcquired = new ManualResetEventSlim(false);
        using var releaseLock = new ManualResetEventSlim(false);

        var lockHolder = Task.Factory.StartNew(() =>
        {
            lock (db.SyncRoot)
            {
                lockAcquired.Set();
                releaseLock.Wait(TimeSpan.FromSeconds(10));
            }
        }, TaskCreationOptions.LongRunning);

        Assert.True(lockAcquired.Wait(TimeSpan.FromSeconds(5)));

        try
        {
            var indexTask = LibraryIndexer.IndexLibraryAsync(
                db,
                embedder,
                rebuild: false,
                onProgress: p => { lock (progressEvents) progressEvents.Add(p); },
                CancellationToken.None,
                computeSha256: path =>
                {
                    Interlocked.Increment(ref secondHashCalls);
                    return LibraryIndexer.ComputeFileSha256(path);
                });

            var completed = await Task.WhenAny(indexTask, Task.Delay(TimeSpan.FromSeconds(3)));
            Assert.Same(indexTask, completed);

            var second = await indexTask;
            Assert.Equal(0, secondHashCalls);
            Assert.Equal(0, embedder.EmbedCallCount);
            Assert.Equal(0, second.indexed);
            Assert.Equal(pdfCount, second.skipped);
            Assert.Equal(0, second.failed);
            Assert.Equal(pdfCount, second.total);
            Assert.False(second.cancelled);
            Assert.Equal("done", progressEvents[^1].state);
            Assert.Equal(pdfCount, progressEvents[^1].skipped);
        }
        finally
        {
            releaseLock.Set();
            await lockHolder;
        }
    }

    [Fact]
    public async Task ModifiedPdf_SizeContentAndMtimeChanges_RehashesAndReindexesOnlyChangedPdf()
    {
        using var db = new VaultDatabase(Path.Combine(_tempRoot, "modified-vault"));
        var pdf1 = SeedPdfAttachment(db, "Paper 1", "p1.pdf", "Original alpha text content for paper one with enough characters for chunking.");
        var pdf2 = SeedPdfAttachment(db, "Paper 2", "p2.pdf", "Original beta text content for paper two with enough characters for chunking.");
        var pdf3 = SeedPdfAttachment(db, "Paper 3", "p3.pdf", "Original gamma text content for paper three with enough characters for chunking.");

        using var embedder = new CountingFakeEmbedder();
        var initial = await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, null, CancellationToken.None);
        Assert.Equal(3, initial.indexed);

        // 1) Modify pdf1 with different size and content.
        var pdf1UpdatedBytes = BuildMinimalPdf("Updated alpha content with significantly longer text payload for semantic indexing.");
        File.WriteAllBytes(pdf1.FullPath, pdf1UpdatedBytes);
        embedder.EmbedCallCount = 0;
        int hashCalls = 0;

        var pass2 = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(1, hashCalls);
        Assert.Equal(1, pass2.indexed);
        Assert.Equal(2, pass2.skipped);
        Assert.True(embedder.EmbedCallCount > 0);

        // Keep attachments.sha256 aligned with the new file on disk (as sync/import does) before testing pdf2.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET sha256 = $sha WHERE zotero_key = $ak";
            cmd.Parameters.AddWithValue("$sha", LibraryIndexer.ComputeFileSha256(pdf1.FullPath));
            cmd.Parameters.AddWithValue("$ak", pdf1.AttachmentKey);
            cmd.ExecuteNonQuery();
        }

        // 2) Modify pdf2 with the SAME byte size but different content and bumped mtime.
        var originalBytes = File.ReadAllBytes(pdf2.FullPath);
        var updatedBytes = BuildMinimalPdf("Modified beta text content for paper two with enough characters for chunking.");
        Assert.Equal(originalBytes.Length, updatedBytes.Length);
        File.WriteAllBytes(pdf2.FullPath, updatedBytes);
        File.SetLastWriteTimeUtc(pdf2.FullPath, DateTime.UtcNow.AddSeconds(5));

        embedder.EmbedCallCount = 0;
        hashCalls = 0;

        var pass3 = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(1, hashCalls);
        Assert.Equal(1, pass3.indexed);
        Assert.Equal(2, pass3.skipped);
        Assert.True(embedder.EmbedCallCount > 0);

        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET sha256 = $sha WHERE zotero_key = $ak";
            cmd.Parameters.AddWithValue("$sha", LibraryIndexer.ComputeFileSha256(pdf2.FullPath));
            cmd.Parameters.AddWithValue("$ak", pdf2.AttachmentKey);
            cmd.ExecuteNonQuery();
        }

        // Verify pdf2 chunks were updated.
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT text_content FROM chunks WHERE attachment_key = $ak";
            cmd.Parameters.AddWithValue("$ak", pdf2.AttachmentKey);
            var text = cmd.ExecuteScalar() as string;
            Assert.Contains("Modified beta", text);
        }

        // 3) Touch pdf3 mtime without changing content: hashes once, skips re-embedding, backfills new mtime.
        var newMtimeUtc = DateTime.UtcNow.AddSeconds(10);
        File.SetLastWriteTimeUtc(pdf3.FullPath, newMtimeUtc);
        embedder.EmbedCallCount = 0;
        hashCalls = 0;

        var pass4 = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(1, hashCalls);
        Assert.Equal(0, embedder.EmbedCallCount);
        Assert.Equal(0, pass4.indexed);
        Assert.Equal(3, pass4.skipped);

        // Next pass skips all 3 with 0 hashes because pdf3's new mtime was backfilled.
        hashCalls = 0;
        var pass5 = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(0, hashCalls);
        Assert.Equal(3, pass5.skipped);
    }

    [Fact]
    public async Task CachedSha256Mismatch_DoesNotSkipHashing_EvenWhenFileMetadataMatches()
    {
        using var db = new VaultDatabase(Path.Combine(_tempRoot, "cached-sha-vault"));
        var pdf = SeedPdfAttachment(db, "Cached SHA Paper", "cached.pdf", "Consistent PDF content for cached sha test.");

        using var embedder = new CountingFakeEmbedder();
        var initial = await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, null, CancellationToken.None);
        Assert.Equal(1, initial.indexed);

        // Corrupt attachments.sha256 so it disagrees with attachment_index.content_sha256 while size & mtime still match.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET sha256 = '0000000000000000000000000000000000000000000000000000000000000000' WHERE zotero_key = $ak";
            cmd.Parameters.AddWithValue("$ak", pdf.AttachmentKey);
            cmd.ExecuteNonQuery();
        }

        embedder.EmbedCallCount = 0;
        int hashCalls = 0;
        var summary = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        // Must compute SHA-256 instead of fast-skipping, then skip re-embedding because on-disk content still matches content_sha256.
        Assert.Equal(1, hashCalls);
        Assert.Equal(0, embedder.EmbedCallCount);
        Assert.Equal(0, summary.indexed);
        Assert.Equal(1, summary.skipped);
    }

    [Fact]
    public async Task UpgradedVaultWithNullMetadata_VerifiesHashesOnceWithoutReembedding_AndBackfillsForSubsequentPasses()
    {
        using var db = new VaultDatabase(Path.Combine(_tempRoot, "upgrade-backfill-vault"));
        const int pdfCount = 4;
        var seeded = new List<(string ItemKey, string AttKey, string FullPath)>();
        for (int i = 0; i < pdfCount; i++)
        {
            seeded.Add(SeedPdfAttachment(db, $"Upgrade Paper {i}", $"up-{i}.pdf", $"Upgrade vault content {i}."));
        }

        using var embedder = new CountingFakeEmbedder();
        var initial = await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, null, CancellationToken.None);
        Assert.Equal(pdfCount, initial.indexed);

        // Simulate an upgraded vault whose attachment_index rows have NULL file_size_bytes and file_mtime_ms.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE attachment_index SET file_size_bytes = NULL, file_mtime_ms = NULL";
            cmd.ExecuteNonQuery();
        }

        embedder.EmbedCallCount = 0;
        int upgradePassHashes = 0;
        var upgradePass = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref upgradePassHashes);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(pdfCount, upgradePassHashes);
        Assert.Equal(0, embedder.EmbedCallCount);
        Assert.Equal(0, upgradePass.indexed);
        Assert.Equal(pdfCount, upgradePass.skipped);

        // Metadata must now be backfilled for all rows.
        foreach (var (_, attKey, fullPath) in seeded)
        {
            var info = new FileInfo(fullPath);
            var expectedMtime = new DateTimeOffset(DateTime.SpecifyKind(info.LastWriteTimeUtc, DateTimeKind.Utc))
                .ToUnixTimeMilliseconds();
            var row = ReadAttachmentIndexRow(db, attKey);
            Assert.NotNull(row);
            Assert.Equal(info.Length, row!.Value.FileSizeBytes);
            Assert.Equal(expectedMtime, row.Value.FileMtimeMs);
        }

        // Subsequent pass must skip all files with zero hashing.
        int nextPassHashes = 0;
        var nextPass = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref nextPassHashes);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(0, nextPassHashes);
        Assert.Equal(0, embedder.EmbedCallCount);
        Assert.Equal(0, nextPass.indexed);
        Assert.Equal(pdfCount, nextPass.skipped);
    }

    [Fact]
    public async Task RebuildTrue_ReindexesEveryLocalPdf_RegardlessOfCachedMetadata()
    {
        using var db = new VaultDatabase(Path.Combine(_tempRoot, "rebuild-vault"));
        var pdf1 = SeedPdfAttachment(db, "Rebuild 1", "r1.pdf", "First rebuild document text with sufficient length to produce an indexed chunk.");
        var pdf2 = SeedPdfAttachment(db, "Rebuild 2", "r2.pdf", "Second rebuild document text with sufficient length to produce an indexed chunk.");

        using var embedder = new CountingFakeEmbedder();
        var initial = await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, null, CancellationToken.None);
        Assert.Equal(2, initial.indexed);

        embedder.EmbedCallCount = 0;
        int hashCalls = 0;
        var rebuilt = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: true,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(2, hashCalls);
        Assert.Equal(2, rebuilt.indexed);
        Assert.Equal(0, rebuilt.skipped);
        Assert.True(embedder.EmbedCallCount >= 2);
        Assert.NotNull(ReadAttachmentIndexRow(db, pdf1.AttachmentKey)?.FileSizeBytes);
        Assert.NotNull(ReadAttachmentIndexRow(db, pdf2.AttachmentKey)?.FileMtimeMs);
    }

    [Fact]
    public async Task IndexSingleAttachmentAsync_SkipsUnchangedAndReindexesWhenModified()
    {
        using var db = new VaultDatabase(Path.Combine(_tempRoot, "single-att-vault"));
        var pdf1 = SeedPdfAttachment(db, "Single 1", "s1.pdf", "Single attachment one text with sufficient length to produce an indexed chunk.");
        _ = SeedPdfAttachment(db, "Single 2", "s2.pdf", "Single attachment two text with sufficient length to produce an indexed chunk.");

        using var embedder = new CountingFakeEmbedder();
        await LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: false, null, CancellationToken.None);

        embedder.EmbedCallCount = 0;
        int hashCalls = 0;
        var unchanged = await LibraryIndexer.IndexSingleAttachmentAsync(
            db,
            embedder,
            pdf1.AttachmentKey,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(0, hashCalls);
        Assert.Equal(0, embedder.EmbedCallCount);
        Assert.Equal(0, unchanged.indexed);
        Assert.Equal(1, unchanged.skipped);

        File.WriteAllBytes(pdf1.FullPath, BuildMinimalPdf("Updated single attachment one text with new content."));
        var updated = await LibraryIndexer.IndexSingleAttachmentAsync(
            db,
            embedder,
            pdf1.AttachmentKey,
            null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref hashCalls);
                return LibraryIndexer.ComputeFileSha256(path);
            });

        Assert.Equal(1, hashCalls);
        Assert.True(embedder.EmbedCallCount > 0);
        Assert.Equal(1, updated.indexed);
        Assert.Equal(0, updated.skipped);
    }

    [Fact]
    public async Task Benchmark_BeforeVsAfter_NoOpIncrementalPass_OverMultiHundredPdfFixture()
    {
        const int pdfCount = 240;
        const int minPdfBytes = 256 * 1024; // ~256 KB per PDF => ~60 MB total vault fixture

        using var db = new VaultDatabase(Path.Combine(_tempRoot, "bench-vault"));
        var basePdfBytes = BuildMinimalPdf("Benchmark fixture paper on incremental PDF indexing.", minPdfBytes);
        var baseSha = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(basePdfBytes)).ToLowerInvariant();
        var nowMs = VaultDatabase.NowMs();
        var nowSec = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var diskPaths = new List<(string AttKey, string FullPath)>(pdfCount);

        // Seed 240 indexed local PDFs directly in one transaction so fixture creation stays fast.
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            for (int i = 0; i < pdfCount; i++)
            {
                var itemKey = $"ITEM{i:D4}";
                var attKey = $"ATT{i:D5}";
                var relPath = $"library/{itemKey}/paper-{i:D4}.pdf";
                var fullPath = db.ResolveSafePath(relPath);
                Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
                File.WriteAllBytes(fullPath, basePdfBytes);

                var info = new FileInfo(fullPath);
                var mtimeMs = new DateTimeOffset(DateTime.SpecifyKind(info.LastWriteTimeUtc, DateTimeKind.Utc))
                    .ToUnixTimeMilliseconds();
                diskPaths.Add((attKey, fullPath));

                using (var itemCmd = db.Connection.CreateCommand())
                {
                    itemCmd.Transaction = tx;
                    itemCmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, folder_rel_path, created_at, updated_at)
VALUES ($ik, 'journalArticle', $title, $folder, $t, $t)";
                    itemCmd.Parameters.AddWithValue("$ik", itemKey);
                    itemCmd.Parameters.AddWithValue("$title", $"Benchmark Paper {i}");
                    itemCmd.Parameters.AddWithValue("$folder", $"library/{itemKey}");
                    itemCmd.Parameters.AddWithValue("$t", nowMs);
                    itemCmd.ExecuteNonQuery();
                }

                using (var attCmd = db.Connection.CreateCommand())
                {
                    attCmd.Transaction = tx;
                    attCmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($ak, $ik, $fn, 'application/pdf', $rp, $sha, $sz, 'present', 'imported_file', 0, 'synced', $t)";
                    attCmd.Parameters.AddWithValue("$ak", attKey);
                    attCmd.Parameters.AddWithValue("$ik", itemKey);
                    attCmd.Parameters.AddWithValue("$fn", $"paper-{i:D4}.pdf");
                    attCmd.Parameters.AddWithValue("$rp", relPath);
                    attCmd.Parameters.AddWithValue("$sha", baseSha);
                    attCmd.Parameters.AddWithValue("$sz", info.Length);
                    attCmd.Parameters.AddWithValue("$t", nowMs);
                    attCmd.ExecuteNonQuery();
                }

                using (var idxCmd = db.Connection.CreateCommand())
                {
                    idxCmd.Transaction = tx;
                    idxCmd.CommandText = @"
INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at, file_size_bytes, file_mtime_ms)
VALUES ($ak, $sha, $emb, $t, $sz, $mt)";
                    idxCmd.Parameters.AddWithValue("$ak", attKey);
                    idxCmd.Parameters.AddWithValue("$sha", baseSha);
                    idxCmd.Parameters.AddWithValue("$emb", OnnxEmbeddingContract.EmbedderId);
                    idxCmd.Parameters.AddWithValue("$t", nowSec);
                    idxCmd.Parameters.AddWithValue("$sz", info.Length);
                    idxCmd.Parameters.AddWithValue("$mt", mtimeMs);
                    idxCmd.ExecuteNonQuery();
                }
            }
            tx.Commit();
        }

        // BEFORE (legacy behavior): SyncRoot candidate load + unconditional SHA-256 read + per-PDF SyncRoot IsUpToDate query.
        long beforeHashedBytes = 0;
        int beforeHashedFiles = 0;
        int beforeSyncRootLocks = 0;
        int beforeSkipped = 0;
        var beforeSw = Stopwatch.StartNew();
        {
            var legacyCandidates = new List<(string AttKey, string FullPath)>(pdfCount);
            lock (db.SyncRoot)
            {
                beforeSyncRootLocks++;
                using var cmd = db.Connection.CreateCommand();
                cmd.CommandText = @"
SELECT a.zotero_key, a.rel_path
FROM attachments a
JOIN items i ON i.zotero_key = a.parent_item_key
WHERE i.trashed_at IS NULL
  AND (LOWER(a.content_type) = 'application/pdf' OR LOWER(a.filename) LIKE '%.pdf')
ORDER BY i.updated_at DESC, a.zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var full = db.ResolveSafePath(r.GetString(1));
                    if (File.Exists(full))
                    {
                        legacyCandidates.Add((r.GetString(0), full));
                    }
                }
            }

            foreach (var (attKey, fullPath) in legacyCandidates)
            {
                var sha = LibraryIndexer.ComputeFileSha256(fullPath);
                beforeHashedFiles++;
                beforeHashedBytes += new FileInfo(fullPath).Length;

                lock (db.SyncRoot)
                {
                    beforeSyncRootLocks++;
                    using var cmd = db.Connection.CreateCommand();
                    cmd.CommandText = "SELECT content_sha256, embedder_id FROM attachment_index WHERE attachment_key = $ak";
                    cmd.Parameters.AddWithValue("$ak", attKey);
                    using var r = cmd.ExecuteReader();
                    if (r.Read()
                        && string.Equals(r.GetString(0), sha, StringComparison.OrdinalIgnoreCase)
                        && string.Equals(r.GetString(1), OnnxEmbeddingContract.EmbedderId, StringComparison.Ordinal))
                    {
                        beforeSkipped++;
                    }
                }
            }
        }
        beforeSw.Stop();

        // AFTER (batched WAL prefetch + metadata-gated hashing):
        using var embedder = new CountingFakeEmbedder();
        long afterHashedBytes = 0;
        int afterHashedFiles = 0;
        var afterSw = Stopwatch.StartNew();
        var afterSummary = await LibraryIndexer.IndexLibraryAsync(
            db,
            embedder,
            rebuild: false,
            onProgress: null,
            CancellationToken.None,
            computeSha256: path =>
            {
                Interlocked.Increment(ref afterHashedFiles);
                Interlocked.Add(ref afterHashedBytes, new FileInfo(path).Length);
                return LibraryIndexer.ComputeFileSha256(path);
            });
        afterSw.Stop();

        _output.WriteLine($"=== LibraryIndexer No-Op Benchmark ({pdfCount} PDFs, {beforeHashedBytes / (1024.0 * 1024.0):F1} MB total) ===");
        _output.WriteLine($"BEFORE (unconditional SHA-256 + per-PDF SyncRoot): {beforeSw.Elapsed.TotalMilliseconds:F2} ms | hashedFiles={beforeHashedFiles} | hashedBytes={beforeHashedBytes:N0} B | syncRootLocks={beforeSyncRootLocks}");
        _output.WriteLine($"AFTER  (batched WAL metadata gate)               : {afterSw.Elapsed.TotalMilliseconds:F2} ms | hashedFiles={afterHashedFiles} | hashedBytes={afterHashedBytes:N0} B | syncRootLocks=0");

        Assert.Equal(pdfCount, beforeSkipped);
        Assert.Equal(pdfCount, beforeHashedFiles);
        Assert.Equal((long)pdfCount * basePdfBytes.Length, beforeHashedBytes);
        Assert.True(beforeHashedBytes >= 50L * 1024 * 1024);
        Assert.Equal(pdfCount + 1, beforeSyncRootLocks);

        // Assert deterministic work-avoidance guarantees (0 SHA-256 reads, 0 embeds, all PDFs skipped).
        // Wall-clock timings are logged above for diagnostic comparison rather than asserted, because
        // IndexLibraryAsync schedules via Task.Run and is subject to threadpool/I/O contention from
        // parallel xUnit tests on shared CI runners (see HostIoBenchmarkTests).
        Assert.Equal(0, afterHashedFiles);
        Assert.Equal(0, afterHashedBytes);
        Assert.Equal(0, embedder.EmbedCallCount);
        Assert.Equal(0, afterSummary.indexed);
        Assert.Equal(pdfCount, afterSummary.skipped);
        Assert.Equal(0, afterSummary.failed);
        Assert.Equal(pdfCount, afterSummary.total);
        Assert.False(afterSummary.cancelled);
    }
}
