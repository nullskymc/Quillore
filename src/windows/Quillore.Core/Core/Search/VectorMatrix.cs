using System.Runtime.InteropServices;
using Microsoft.Data.Sqlite;
using SQLitePCL;

namespace Quillore.Windows.Core.Search;

public readonly record struct ScoredChunkId(string ChunkId, string ItemKey, float Score);

public sealed record PaperDenseCandidate(
    string ItemKey,
    float BestScore,
    List<ScoredChunkId> Passages);

/// <summary>
/// Contiguous row-major Float32 embedding matrix for SIMD similarity search.
/// Loads only <c>(chunk_id, item_key, embedding)</c> — never <c>text_content</c>.
/// </summary>
public sealed class VectorMatrix
{
    public int RowCount { get; }
    public int Dimension { get; }
    private readonly string[] _chunkIds;
    private readonly string[] _itemKeys;
    private readonly float[] _storage;

    public bool IsEmpty => RowCount == 0;

    private VectorMatrix(string[] chunkIds, string[] itemKeys, int dimension, float[] storage)
    {
        _chunkIds = chunkIds;
        _itemKeys = itemKeys;
        Dimension = dimension;
        _storage = storage;
        RowCount = chunkIds.Length;
    }

    public static VectorMatrix Empty(int dimension = OnnxEmbeddingContract.VectorDimension) =>
        new(Array.Empty<string>(), Array.Empty<string>(), dimension, Array.Empty<float>());

    public static VectorMatrix Load(VaultDatabase db, int dimension = OnnxEmbeddingContract.VectorDimension) =>
        LoadWithGeneration(db, dimension).Matrix;

    internal static (VectorMatrix Matrix, long ChunkGeneration) LoadWithGeneration(
        VaultDatabase db,
        int dimension = OnnxEmbeddingContract.VectorDimension)
    {
        if (dimension <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(dimension), "Dimension must be positive.");
        }

        int expectedBytes = checked(dimension * sizeof(float));

        using var conn = db.OpenReadConnection();
        using var tx = conn.BeginTransaction(deferred: true);

        long chunkGeneration;
        using (var genCmd = conn.CreateCommand())
        {
            genCmd.Transaction = tx;
            genCmd.CommandText = "SELECT generation FROM cache_versions WHERE name = 'chunks'";
            var val = genCmd.ExecuteScalar();
            chunkGeneration = val is long l ? l : Convert.ToInt64(val ?? 0L);
        }

        int count;
        using (var countCmd = conn.CreateCommand())
        {
            countCmd.Transaction = tx;
            countCmd.CommandText = @"
SELECT COUNT(*)
FROM chunks c
JOIN items i ON i.zotero_key = c.item_key
WHERE i.trashed_at IS NULL
  AND c.embedding IS NOT NULL
  AND length(c.embedding) = $expectedBytes";
            countCmd.Parameters.AddWithValue("$expectedBytes", expectedBytes);
            count = Convert.ToInt32(countCmd.ExecuteScalar() ?? 0);
        }

        if (count == 0)
        {
            return (Empty(dimension), chunkGeneration);
        }

        var chunkIds = new string[count];
        var itemKeys = new string[count];
        var storage = new float[checked(count * dimension)];
        int rowIndex = 0;

        const string selectSql = @"
SELECT c.chunk_id, c.item_key, c.embedding
FROM chunks c
JOIN items i ON i.zotero_key = c.item_key
WHERE i.trashed_at IS NULL
  AND c.embedding IS NOT NULL
  AND length(c.embedding) = ?1
ORDER BY c.rowid";

        var dbHandle = conn.Handle
            ?? throw new InvalidOperationException("SQLite connection handle is unavailable.");

        int rc = raw.sqlite3_prepare_v2(dbHandle, selectSql, out var stmt);
        SqliteException.ThrowExceptionForRC(rc, dbHandle);
        using (stmt)
        {
            rc = raw.sqlite3_bind_int(stmt, 1, expectedBytes);
            SqliteException.ThrowExceptionForRC(rc, dbHandle);

            while (rowIndex < count)
            {
                rc = raw.sqlite3_step(stmt);
                if (rc == raw.SQLITE_DONE)
                {
                    break;
                }
                if (rc != raw.SQLITE_ROW)
                {
                    SqliteException.ThrowExceptionForRC(rc, dbHandle);
                }

                if (raw.sqlite3_column_type(stmt, 2) == raw.SQLITE_NULL) continue;
                var blob = raw.sqlite3_column_blob(stmt, 2);
                if (blob.Length != expectedBytes) continue;

                chunkIds[rowIndex] = raw.sqlite3_column_text(stmt, 0).utf8_to_string();
                itemKeys[rowIndex] = raw.sqlite3_column_text(stmt, 1).utf8_to_string();
                blob.CopyTo(MemoryMarshal.AsBytes(storage.AsSpan(rowIndex * dimension, dimension)));
                rowIndex++;
            }
        }

        if (rowIndex == 0)
        {
            return (Empty(dimension), chunkGeneration);
        }

        if (rowIndex != count)
        {
            Array.Resize(ref chunkIds, rowIndex);
            Array.Resize(ref itemKeys, rowIndex);
            Array.Resize(ref storage, checked(rowIndex * dimension));
        }

        return (new VectorMatrix(chunkIds, itemKeys, dimension, storage), chunkGeneration);
    }

    public bool ContainsAnyChunk(HashSet<string>? allowedItemKeys)
    {
        if (RowCount == 0) return false;
        if (allowedItemKeys is null) return true;
        if (allowedItemKeys.Count == 0) return false;
        for (int i = 0; i < RowCount; i++)
        {
            if (allowedItemKeys.Contains(_itemKeys[i])) return true;
        }
        return false;
    }

    public List<PaperDenseCandidate> TopPapers(
        ReadOnlySpan<float> query,
        HashSet<string>? allowedItemKeys = null,
        int paperLimit = 200,
        int maxPassagesPerPaper = 12)
    {
        if (RowCount == 0 || paperLimit <= 0 || maxPassagesPerPaper <= 0)
        {
            return new List<PaperDenseCandidate>();
        }
        if (query.Length != Dimension)
        {
            throw new ArgumentException($"Query dimension {query.Length} does not match matrix dimension {Dimension}.", nameof(query));
        }
        if (allowedItemKeys is not null && allowedItemKeys.Count == 0)
        {
            return new List<PaperDenseCandidate>();
        }

        var perItem = new Dictionary<string, List<ScoredChunkId>>(StringComparer.Ordinal);
        int dim = Dimension;
        var storageSpan = _storage.AsSpan();

        for (int row = 0; row < RowCount; row++)
        {
            var itemKey = _itemKeys[row];
            if (allowedItemKeys is not null && !allowedItemKeys.Contains(itemKey))
            {
                continue;
            }

            float raw = VectorMath.DotProductSimd(storageSpan.Slice(row * dim, dim), query);
            float score = float.IsNaN(raw) ? float.NegativeInfinity : raw;
            var candidate = new ScoredChunkId(_chunkIds[row], itemKey, score);

            if (!perItem.TryGetValue(itemKey, out var list))
            {
                list = new List<ScoredChunkId>(Math.Min(maxPassagesPerPaper, 16));
                perItem[itemKey] = list;
            }
            InsertSorted(list, candidate, maxPassagesPerPaper);
        }

        var papers = new List<PaperDenseCandidate>(perItem.Count);
        foreach (var (itemKey, passages) in perItem)
        {
            if (passages.Count == 0) continue;
            papers.Add(new PaperDenseCandidate(itemKey, passages[0].Score, passages));
        }

        papers.Sort((lhs, rhs) =>
        {
            var cmp = rhs.BestScore.CompareTo(lhs.BestScore);
            return cmp != 0 ? cmp : string.CompareOrdinal(lhs.ItemKey, rhs.ItemKey);
        });

        if (papers.Count > paperLimit)
        {
            papers.RemoveRange(paperLimit, papers.Count - paperLimit);
        }
        return papers;
    }

    private static void InsertSorted(List<ScoredChunkId> list, ScoredChunkId candidate, int cap)
    {
        if (list.Count == cap && !IsBetter(candidate, list[^1]))
        {
            return;
        }
        int insertIndex = list.Count;
        for (int i = 0; i < list.Count; i++)
        {
            if (IsBetter(candidate, list[i]))
            {
                insertIndex = i;
                break;
            }
        }
        list.Insert(insertIndex, candidate);
        if (list.Count > cap)
        {
            list.RemoveAt(list.Count - 1);
        }
    }

    private static bool IsBetter(ScoredChunkId lhs, ScoredChunkId rhs)
    {
        if (lhs.Score != rhs.Score) return lhs.Score > rhs.Score;
        return string.CompareOrdinal(lhs.ChunkId, rhs.ChunkId) < 0;
    }
}
