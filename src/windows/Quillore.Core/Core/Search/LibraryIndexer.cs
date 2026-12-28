using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Data.Sqlite;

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

    private sealed record IndexedAttachmentState(
        string ContentSha256,
        string EmbedderId,
        long? FileSizeBytes,
        long? FileMtimeMs);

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
        CancellationToken ct) =>
        IndexLibraryAsync(db, embedder, rebuild, onProgress, ct, computeSha256: null);

    internal static Task<IndexSummary> IndexLibraryAsync(
        VaultDatabase db,
        ITextEmbedder embedder,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct,
        Func<string, string>? computeSha256)
    {
        return Task.Run(() =>
        {
            var (candidates, indexedByAtt) = LoadIndexingInputs(db, singleAttachmentKey: null);
            return RunCandidates(db, embedder, candidates, indexedByAtt, rebuild, onProgress, ct, computeSha256);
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
        CancellationToken ct) =>
        IndexSingleAttachmentAsync(db, embedder, attachmentKey, onProgress, ct, computeSha256: null);

    internal static Task<IndexSummary> IndexSingleAttachmentAsync(
        VaultDatabase db,
        ITextEmbedder embedder,
        string attachmentKey,
        Action<IndexProgress>? onProgress,
        CancellationToken ct,
        Func<string, string>? computeSha256)
    {
        return Task.Run(() =>
        {
            var (candidates, indexedByAtt) = LoadIndexingInputs(db, singleAttachmentKey: attachmentKey);
            return RunCandidates(db, embedder, candidates, indexedByAtt, rebuild: false, onProgress, ct, computeSha256);
        }, ct);
    }

    private static IndexSummary RunCandidates(
        VaultDatabase db,
        ITextEmbedder embedder,
        List<PdfCandidate> candidates,
        Dictionary<string, IndexedAttachmentState> indexedByAtt,
        bool rebuild,
        Action<IndexProgress>? onProgress,
        CancellationToken ct,
        Func<string, string>? computeSha256)
    {
        var hashFile = computeSha256 ?? ComputeFileSha256;
        var pendingMetadataBackfills = new List<(string AttachmentKey, long FileSizeBytes, long FileMtimeMs)>();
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
                bool hasFileMetadata = TryGetFileMetadata(
                    candidate.FullPath,
                    out long fileSizeBytes,
                    out long fileMtimeMs);

                indexedByAtt.TryGetValue(candidate.AttachmentKey, out var indexedState);
                bool embedderMatches = indexedState is not null
                    && string.Equals(indexedState.EmbedderId, embedder.EmbedderId, StringComparison.Ordinal);
                bool cachedShaCompatible = indexedState is not null
                    && (string.IsNullOrWhiteSpace(candidate.CachedSha256)
                        || string.Equals(candidate.CachedSha256, indexedState.ContentSha256, StringComparison.OrdinalIgnoreCase));

                if (!rebuild
                    && hasFileMetadata
                    && indexedState is not null
                    && embedderMatches
                    && cachedShaCompatible
                    && indexedState.FileSizeBytes.HasValue
                    && indexedState.FileMtimeMs.HasValue
                    && indexedState.FileSizeBytes.Value == fileSizeBytes
                    && indexedState.FileMtimeMs.Value == fileMtimeMs)
                {
                    skipped++;
                    onProgress?.Invoke(new IndexProgress(
                        "indexing", indexed, skipped, failed, total, candidate.Title, null));
                    continue;
                }

                var sha = hashFile(candidate.FullPath);
                if (!rebuild
                    && indexedState is not null
                    && embedderMatches
                    && string.Equals(indexedState.ContentSha256, sha, StringComparison.OrdinalIgnoreCase))
                {
                    if (hasFileMetadata
                        && (indexedState.FileSizeBytes != fileSizeBytes
                            || indexedState.FileMtimeMs != fileMtimeMs))
                    {
                        pendingMetadataBackfills.Add((candidate.AttachmentKey, fileSizeBytes, fileMtimeMs));
                    }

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
                if (chunks.Count > 0)
                {
                    ct.ThrowIfCancellationRequested();
                    var texts = new string[chunks.Count];
                    for (int i = 0; i < chunks.Count; i++)
                    {
                        texts[i] = chunks[i].EmbedText;
                    }

                    var vectors = embedder.EmbedBatch(texts, EmbeddingPurpose.Passage, ct);
                    for (int i = 0; i < chunks.Count; i++)
                    {
                        var bytes = MemoryMarshal.AsBytes(vectors[i].AsSpan()).ToArray();
                        embedded.Add((chunks[i], bytes));
                    }
                }

                SaveAttachmentChunks(
                    db,
                    candidate,
                    sha,
                    embedder.EmbedderId,
                    hasFileMetadata ? fileSizeBytes : null,
                    hasFileMetadata ? fileMtimeMs : null,
                    embedded);
                indexed++;
            }
            catch (OperationCanceledException)
            {
                cancelled = true;
                break;
            }
            catch (EmbedderFaultException)
            {
                throw;
            }
            catch (Exception ex) when (embedder.IsPoisoned)
            {
                throw new EmbedderFaultException(
                    $"Embedder entered a faulted state during indexing: {ex.Message}",
                    ex);
            }
            catch (Exception ex)
            {
                failed++;
                onProgress?.Invoke(new IndexProgress(
                    "indexing", indexed, skipped, failed, total, candidate.Title, ex.Message));
            }
        }

        if (pendingMetadataBackfills.Count > 0)
        {
            FlushMetadataBackfills(db, pendingMetadataBackfills);
        }

        var stats = GetStats(db, isIndexing: false);
        onProgress?.Invoke(new IndexProgress(
            cancelled ? "cancelled" : "done",
            indexed, skipped, failed, total, null, null));
        return new IndexSummary(indexed, skipped, failed, total, cancelled, stats);
    }

    private static (List<PdfCandidate> Candidates, Dictionary<string, IndexedAttachmentState> IndexedByAtt) LoadIndexingInputs(
        VaultDatabase db,
        string? singleAttachmentKey)
    {
        var rows = new List<(string AttKey, string ItemKey, string Title, string RelPath, string? Sha)>();
        var indexedByAtt = new Dictionary<string, IndexedAttachmentState>(StringComparer.Ordinal);

        using (var conn = db.OpenReadConnection())
        using (var tx = conn.BeginTransaction(deferred: true))
        {
            using (var cmd = conn.CreateCommand())
            {
                cmd.Transaction = tx;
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

            using (var idxCmd = conn.CreateCommand())
            {
                idxCmd.Transaction = tx;
                if (!string.IsNullOrEmpty(singleAttachmentKey))
                {
                    idxCmd.CommandText = @"
SELECT attachment_key, content_sha256, embedder_id, file_size_bytes, file_mtime_ms
FROM attachment_index
WHERE attachment_key = $ak";
                    idxCmd.Parameters.AddWithValue("$ak", singleAttachmentKey);
                }
                else
                {
                    idxCmd.CommandText = @"
SELECT attachment_key, content_sha256, embedder_id, file_size_bytes, file_mtime_ms
FROM attachment_index";
                }

                using var r = idxCmd.ExecuteReader();
                while (r.Read())
                {
                    indexedByAtt[r.GetString(0)] = new IndexedAttachmentState(
                        ContentSha256: r.GetString(1),
                        EmbedderId: r.GetString(2),
                        FileSizeBytes: r.IsDBNull(3) ? null : r.GetInt64(3),
                        FileMtimeMs: r.IsDBNull(4) ? null : r.GetInt64(4));
                }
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
        return (list, indexedByAtt);
    }

    private static bool TryGetFileMetadata(string filePath, out long fileSizeBytes, out long fileMtimeMs)
    {
        try
        {
            var info = new FileInfo(filePath);
            if (!info.Exists)
            {
                fileSizeBytes = 0;
                fileMtimeMs = 0;
                return false;
            }
            fileSizeBytes = info.Length;
            fileMtimeMs = new DateTimeOffset(DateTime.SpecifyKind(info.LastWriteTimeUtc, DateTimeKind.Utc))
                .ToUnixTimeMilliseconds();
            return true;
        }
        catch
        {
            fileSizeBytes = 0;
            fileMtimeMs = 0;
            return false;
        }
    }

    private static void FlushMetadataBackfills(
        VaultDatabase db,
        List<(string AttachmentKey, long FileSizeBytes, long FileMtimeMs)> backfills)
    {
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            using var cmd = db.Connection.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = @"
UPDATE attachment_index
SET file_size_bytes = $sz,
    file_mtime_ms = $mt
WHERE attachment_key = $ak";
            var pSz = cmd.Parameters.Add("$sz", SqliteType.Integer);
            var pMt = cmd.Parameters.Add("$mt", SqliteType.Integer);
            var pAk = cmd.Parameters.Add("$ak", SqliteType.Text);

            foreach (var (attachmentKey, fileSizeBytes, fileMtimeMs) in backfills)
            {
                pSz.Value = fileSizeBytes;
                pMt.Value = fileMtimeMs;
                pAk.Value = attachmentKey;
                cmd.ExecuteNonQuery();
            }

            tx.Commit();
        }
    }

    private static void SaveAttachmentChunks(
        VaultDatabase db,
        PdfCandidate candidate,
        string sha256,
        string embedderId,
        long? fileSizeBytes,
        long? fileMtimeMs,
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
INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at, file_size_bytes, file_mtime_ms)
VALUES ($ak, $sh, $em, $t, $sz, $mt)
ON CONFLICT(attachment_key) DO UPDATE SET
  content_sha256 = excluded.content_sha256,
  embedder_id = excluded.embedder_id,
  indexed_at = excluded.indexed_at,
  file_size_bytes = excluded.file_size_bytes,
  file_mtime_ms = excluded.file_mtime_ms";
                up.Parameters.AddWithValue("$ak", candidate.AttachmentKey);
                up.Parameters.AddWithValue("$sh", sha256);
                up.Parameters.AddWithValue("$em", embedderId);
                up.Parameters.AddWithValue("$t", nowSec);
                up.Parameters.AddWithValue("$sz", (object?)fileSizeBytes ?? DBNull.Value);
                up.Parameters.AddWithValue("$mt", (object?)fileMtimeMs ?? DBNull.Value);
                up.ExecuteNonQuery();
            }

            tx.Commit();
        }
    }

    internal static string ComputeFileSha256(string filePath)
    {
        using var sha = SHA256.Create();
        using var fs = File.OpenRead(filePath);
        return Convert.ToHexString(sha.ComputeHash(fs)).ToLowerInvariant();
    }
}
