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

    public static VectorMatrix Load(VaultDatabase db, int dimension = OnnxEmbeddingContract.VectorDimension)
    {
        if (dimension <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(dimension), "Dimension must be positive.");
        }

        int expectedBytes = dimension * sizeof(float);
        var chunkIds = new List<string>();
        var itemKeys = new List<string>();
        var storageList = new List<float[]>();

        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT c.chunk_id, c.item_key, c.embedding
FROM chunks c
JOIN items i ON i.zotero_key = c.item_key
WHERE i.trashed_at IS NULL
ORDER BY c.rowid";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (r.IsDBNull(2)) continue;
                var blob = (byte[])r.GetValue(2);
                if (blob.Length != expectedBytes) continue;

                var rowVec = new float[dimension];
                Buffer.BlockCopy(blob, 0, rowVec, 0, expectedBytes);
                chunkIds.Add(r.GetString(0));
                itemKeys.Add(r.GetString(1));
                storageList.Add(rowVec);
            }
        }

        int count = chunkIds.Count;
        if (count == 0) return Empty(dimension);

        var storage = new float[count * dimension];
        for (int i = 0; i < count; i++)
        {
            Array.Copy(storageList[i], 0, storage, i * dimension, dimension);
        }

        return new VectorMatrix(chunkIds.ToArray(), itemKeys.ToArray(), dimension, storage);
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
