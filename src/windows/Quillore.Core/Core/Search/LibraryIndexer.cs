using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace Quillore.Windows.Core.Search;

public sealed record IndexStats(
    int indexedAttachments,
    int totalLocalPdfs,
    int totalAttachments,
    int totalChunks,
    int staleAttachments,
    bool indexing,
    string embedderId);

public sealed record IndexProgress(
    string state,
    int indexed,
    int skipped,
    int failed,
    int total,
    string? currentTitle,
    string? message);

public sealed record IndexSummary(
    int indexed,
    int skipped,
    int failed,
    int total,
    bool cancelled,
    IndexStats stats);

/// <summary>
/// Incremental PDF text extraction, chunking, embedding, and SQLite persistence
/// for <c>chunks</c>, <c>fts_chunks</c>, and <c>attachment_index</c>.
/// </summary>
public static class LibraryIndexer
{
    private sealed record PdfCandidate(
        string AttachmentKey,
        string ItemKey,
        string Title,
        string RelPath,
        string FullPath,
        string? CachedSha256);

    public static IndexStats GetStats(VaultDatabase db, bool isIndexing)
    {
        var allPdfs = new List<(string AttKey, string RelPath)>();
        var indexedByAtt = new Dictionary<string, string>(StringComparer.Ordinal);
        int totalChunks = 0;

        using (var conn = db.OpenReadConnection())
        {
            using (var cmd = conn.CreateCommand())
            {
                cmd.CommandText = @"
SELECT a.zotero_key, a.rel_path
FROM attachments a
JOIN items i ON i.zotero_key = a.parent_item_key
WHERE i.trashed_at IS NULL
  AND (LOWER(a.content_type) = 'application/pdf' OR LOWER(a.filename) LIKE '%.pdf')";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var key = r.GetString(0);
                    var rel = r.IsDBNull(1) ? "" : r.GetString(1);
                    allPdfs.Add((key, rel));
                }
            }

            using (var cmd = conn.CreateCommand())
            {
                cmd.CommandText = "SELECT attachment_key, embedder_id FROM attachment_index";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    indexedByAtt[r.GetString(0)] = r.GetString(1);
                }
            }

            using (var cmd = conn.CreateCommand())
            {
                cmd.CommandText = "SELECT COUNT(*) FROM chunks";
                totalChunks = Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
            }
        }

        int totalLocal = 0;
        int indexedCurrent = 0;
        int stale = 0;

        foreach (var (attKey, rel) in allPdfs)
        {
            if (string.IsNullOrEmpty(rel)) continue;
            bool exists = false;
            try
            {
                exists = File.Exists(db.ResolveSafePath(rel));
            }
            catch { }

            if (!exists) continue;
            totalLocal++;

            if (indexedByAtt.TryGetValue(attKey, out var embId)
                && string.Equals(embId, OnnxEmbeddingContract.EmbedderId, StringComparison.Ordinal))
            {
                indexedCurrent++;
            }
            else
            {
                stale++;
            }
        }

        return new IndexStats(
            indexedAttachments: indexedCurrent,
            totalLocalPdfs: totalLocal,
            totalAttachments: allPdfs.Count,
            totalChunks: totalChunks,
            staleAttachments: stale,
            indexing: isIndexing,
            embedderId: OnnxEmbeddingContract.EmbedderId);
    }

    public static bool HasChunks(VaultDatabase db)
    {
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT 1 FROM chunks LIMIT 1";
        return cmd.ExecuteScalar() is not null;
    }

    public static Task<IndexSummary> IndexLibraryAsync(
        VaultDatabase db,
        OnnxEmbedder embedder,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct) =>
        IndexLibraryAsync(db, (ITextEmbedder)embedder, rebuild, onProgress, ct);

    internal static Task<IndexSummary> IndexLibraryAsync(
        VaultDatabase db,
        ITextEmbedder embedder,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct)
    {
        return Task.Run(() =>
        {
            var candidates = LoadLocalPdfCandidates(db, singleAttachmentKey: null);
            return RunCandidates(db, embedder, candidates, rebuild, onProgress, ct);
        }, ct);
    }

    public static Task<IndexSummary> IndexSingleAttachmentAsync(
        VaultDatabase db,
        OnnxEmbedder embedder,
        string attachmentKey,
        Action<IndexProgress>? onProgress,
        CancellationToken ct) =>
        IndexSingleAttachmentAsync(db, (ITextEmbedder)embedder, attachmentKey, onProgress, ct);

    internal static Task<IndexSummary> IndexSingleAttachmentAsync(
        VaultDatabase db,
        ITextEmbedder embedder,
        string attachmentKey,
        Action<IndexProgress>? onProgress,
        CancellationToken ct)
    {
        return Task.Run(() =>
        {
            var candidates = LoadLocalPdfCandidates(db, singleAttachmentKey: attachmentKey);
            return RunCandidates(db, embedder, candidates, rebuild: false, onProgress, ct);
        }, ct);
    }

    private static IndexSummary RunCandidates(
        VaultDatabase db,
        ITextEmbedder embedder,
        List<PdfCandidate> candidates,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct)
    {
        int indexed = 0;
        int skipped = 0;
        int failed = 0;
        int total = candidates.Count;
        bool cancelled = false;

        foreach (var candidate in candidates)
        {
            if (ct.IsCancellationRequested)
            {
                cancelled = true;
                break;
            }

            onProgress?.Invoke(new IndexProgress(
                "indexing", indexed, skipped, failed, total, candidate.Title, null));

            try
            {
                var sha = ComputeFileSha256(candidate.FullPath);
                if (!rebuild && IsUpToDate(db, candidate.AttachmentKey, sha, embedder.EmbedderId))
                {
                    skipped++;
                    onProgress?.Invoke(new IndexProgress(
                        "indexing", indexed, skipped, failed, total, candidate.Title, null));
                    continue;
                }

                var pages = PdfTextExtractor.ExtractPages(candidate.FullPath, ct);
                var chunker = new TextChunker(
                    title: candidate.Title,
                    tokenCounter: embedder.TokenCount);
                var chunks = chunker.Chunk(pages, candidate.AttachmentKey);

                var embedded = new List<(TextChunk Chunk, byte[] VectorBytes)>(chunks.Count);
                foreach (var chunk in chunks)
                {
                    ct.ThrowIfCancellationRequested();
                    var vec = embedder.Embed(chunk.EmbedText, EmbeddingPurpose.Passage);
                    var bytes = MemoryMarshal.AsBytes(vec.AsSpan()).ToArray();
                    embedded.Add((chunk, bytes));
                }

                SaveAttachmentChunks(db, candidate, sha, embedder.EmbedderId, embedded);
                indexed++;
            }
            catch (OperationCanceledException)
            {
                cancelled = true;
                break;
            }
            catch (Exception ex)
            {
                failed++;
                onProgress?.Invoke(new IndexProgress(
                    "indexing", indexed, skipped, failed, total, candidate.Title, ex.Message));
            }
        }

        var stats = GetStats(db, isIndexing: false);
        onProgress?.Invoke(new IndexProgress(
            cancelled ? "cancelled" : "done",
            indexed, skipped, failed, total, null, null));
        return new IndexSummary(indexed, skipped, failed, total, cancelled, stats);
    }

    private static List<PdfCandidate> LoadLocalPdfCandidates(VaultDatabase db, string? singleAttachmentKey)
    {
        var rows = new List<(string AttKey, string ItemKey, string Title, string RelPath, string? Sha)>();
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            if (!string.IsNullOrEmpty(singleAttachmentKey))
            {
                cmd.CommandText = @"
SELECT a.zotero_key, a.parent_item_key, i.title, a.rel_path, a.sha256
FROM attachments a
JOIN items i ON i.zotero_key = a.parent_item_key
WHERE a.zotero_key = $ak AND i.trashed_at IS NULL
  AND (LOWER(a.content_type) = 'application/pdf' OR LOWER(a.filename) LIKE '%.pdf')";
                cmd.Parameters.AddWithValue("$ak", singleAttachmentKey);
            }
            else
            {
                cmd.CommandText = @"
SELECT a.zotero_key, a.parent_item_key, i.title, a.rel_path, a.sha256
FROM attachments a
JOIN items i ON i.zotero_key = a.parent_item_key
WHERE i.trashed_at IS NULL
  AND (LOWER(a.content_type) = 'application/pdf' OR LOWER(a.filename) LIKE '%.pdf')
ORDER BY i.updated_at DESC, a.zotero_key";
            }

            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                rows.Add((
                    r.GetString(0),
                    r.GetString(1),
                    r.IsDBNull(2) ? "" : r.GetString(2),
                    r.IsDBNull(3) ? "" : r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4)));
            }
        }

        var list = new List<PdfCandidate>(rows.Count);
        foreach (var row in rows)
        {
            if (string.IsNullOrEmpty(row.RelPath)) continue;
            try
            {
                var full = db.ResolveSafePath(row.RelPath);
                if (File.Exists(full))
                {
                    list.Add(new PdfCandidate(row.AttKey, row.ItemKey, row.Title, row.RelPath, full, row.Sha));
                }
            }
            catch { }
        }
        return list;
    }

    private static bool IsUpToDate(VaultDatabase db, string attachmentKey, string sha256, string embedderId)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
SELECT content_sha256, embedder_id FROM attachment_index WHERE attachment_key = $ak";
            cmd.Parameters.AddWithValue("$ak", attachmentKey);
            using var r = cmd.ExecuteReader();
            if (!r.Read()) return false;
            return string.Equals(r.GetString(0), sha256, StringComparison.OrdinalIgnoreCase)
                && string.Equals(r.GetString(1), embedderId, StringComparison.Ordinal);
        }
    }

    private static void SaveAttachmentChunks(
        VaultDatabase db,
        PdfCandidate candidate,
        string sha256,
        string embedderId,
        List<(TextChunk Chunk, byte[] VectorBytes)> embedded)
    {
        var nowSec = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();

            using (var del = db.Connection.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = "DELETE FROM chunks WHERE attachment_key = $ak";
                del.Parameters.AddWithValue("$ak", candidate.AttachmentKey);
                del.ExecuteNonQuery();
            }

            foreach (var (chunk, vecBytes) in embedded)
            {
                long rowId;
                using (var ins = db.Connection.CreateCommand())
                {
                    ins.Transaction = tx;
                    ins.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ($cid, $ik, $ak, $sh, $pg, $ci, $tx, $em);
SELECT last_insert_rowid();";
                    ins.Parameters.AddWithValue("$cid", chunk.ChunkId);
                    ins.Parameters.AddWithValue("$ik", candidate.ItemKey);
                    ins.Parameters.AddWithValue("$ak", candidate.AttachmentKey);
                    ins.Parameters.AddWithValue("$sh", sha256);
                    ins.Parameters.AddWithValue("$pg", chunk.PageNumber);
                    ins.Parameters.AddWithValue("$ci", chunk.ChunkIndex);
                    ins.Parameters.AddWithValue("$tx", chunk.Text);
                    ins.Parameters.AddWithValue("$em", vecBytes);
                    rowId = Convert.ToInt64(ins.ExecuteScalar() ?? 0L);
                }

                using (var fts = db.Connection.CreateCommand())
                {
                    fts.Transaction = tx;
                    fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES ($rid, $cid, $ik, $ts)";
                    fts.Parameters.AddWithValue("$rid", rowId);
                    fts.Parameters.AddWithValue("$cid", chunk.ChunkId);
                    fts.Parameters.AddWithValue("$ik", candidate.ItemKey);
                    fts.Parameters.AddWithValue("$ts", SearchTextTokenizer.TokenizeForIndex(chunk.Text));
                    fts.ExecuteNonQuery();
                }
            }

            using (var up = db.Connection.CreateCommand())
            {
                up.Transaction = tx;
                up.CommandText = @"
INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at)
VALUES ($ak, $sh, $em, $t)
ON CONFLICT(attachment_key) DO UPDATE SET
  content_sha256 = excluded.content_sha256,
  embedder_id = excluded.embedder_id,
  indexed_at = excluded.indexed_at";
                up.Parameters.AddWithValue("$ak", candidate.AttachmentKey);
                up.Parameters.AddWithValue("$sh", sha256);
                up.Parameters.AddWithValue("$em", embedderId);
                up.Parameters.AddWithValue("$t", nowSec);
                up.ExecuteNonQuery();
            }

            tx.Commit();
        }
    }

    private static string ComputeFileSha256(string filePath)
    {
        using var sha = SHA256.Create();
        using var fs = File.OpenRead(filePath);
        return Convert.ToHexString(sha.ComputeHash(fs)).ToLowerInvariant();
    }
}
