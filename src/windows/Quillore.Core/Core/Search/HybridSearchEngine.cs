using System.Diagnostics;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;

namespace Quillore.Windows.Core.Search;

public sealed record SearchRequest(
    string Query,
    string Mode = "hybrid",
    int Top = 20,
    string? CollectionKey = null,
    string? Tag = null,
    int? Year = null,
    string? YearSpec = null);

public sealed record SearchPassageDto(
    int? page,
    string text,
    double score);

public sealed record SearchHitDto(
    string itemKey,
    double score,
    int? page,
    string snippet,
    string? attachmentKey,
    List<SearchPassageDto> passages,
    string source,
    double denseScore = 0.0,
    double lexicalScore = 0.0);

public sealed record SearchResponseDto(
    List<SearchHitDto> results,
    string mode,
    long elapsedMs,
    string? warning);

public sealed record RrfConfig(
    double K = 4.0,
    double DenseWeight = 1.0,
    double BodyBm25Weight = 0.18,
    double MetaBm25Weight = 0.10,
    int DenseCandidateLimit = 200,
    int BodyCandidateLimit = 200,
    int MetaCandidateLimit = 50,
    int MaxPassagesPerPaper = 3,
    double MinDenseCosine = 0.42,
    double RelativeDenseFloorRatio = 0.72);

/// <summary>
/// Hybrid search v2 combining 3-way recall (SIMD dense <see cref="VectorMatrix"/>,
/// <c>fts_chunks</c> body BM25, and <c>fts_items</c> metadata BM25 + identifier match)
/// with paper-level Reciprocal Rank Fusion and lazy multi-passage hydration.
/// </summary>
public static class HybridSearchEngine
{
    private const int SqlBatchSize = 400;
    private static readonly Regex YearTokenRegex = new(@"\b(?:19|20)\d{2}\b", RegexOptions.Compiled);

    private sealed record ItemRow(
        string Key,
        string Title,
        int? Year,
        string? CiteKey,
        string ArxivId,
        string? PrimaryAttachmentKey);

    private sealed record DensePassageCandidate(string ChunkId, float DenseScore, int Rank);
    private sealed record BodyPassageCandidate(string ChunkId, double Bm25, int Rank);
    private sealed record BodyChunkMatch(string ChunkId, string ItemKey, double Bm25);
    private sealed record HydratedChunk(string ChunkId, string AttachmentKey, int PageNumber, int ChunkIndex, string Text);
    private sealed record RankedPaper(ItemRow Item, double Score, double DenseScore, double LexicalScore);

    public static SearchResponseDto Search(
        VaultDatabase db,
        SearchRequest request,
        OnnxEmbedder? embedder,
        VectorMatrix? matrix,
        string? warning = null,
        RrfConfig? config = null) =>
        Search(db, request, (ITextEmbedder?)embedder, matrix, warning, config);

    internal static SearchResponseDto Search(
        VaultDatabase db,
        SearchRequest request,
        ITextEmbedder? embedder,
        VectorMatrix? matrix,
        string? warning = null,
        RrfConfig? config = null)
    {
        var cfg = config ?? new RrfConfig();
        var sw = Stopwatch.StartNew();
        var cleaned = (request.Query ?? "").Trim();
        var mode = NormalizeMode(request.Mode);

        if (cleaned.Length == 0)
        {
            return new SearchResponseDto(new List<SearchHitDto>(), mode, 0, warning);
        }

        int limit = Math.Clamp(request.Top <= 0 ? 20 : request.Top, 1, 200);
        var yearRange = ParseYearRange(request.Year, request.YearSpec);

        var ftsMatch = SearchTextTokenizer.BuildFtsMatchQuery(cleaned);
        var fallbackKeywords = SearchTextTokenizer.ExtractQueryKeywords(cleaned);

        using var conn = db.OpenReadConnection();

        var items = FetchFilteredItems(conn, request.CollectionKey, request.Tag, yearRange);
        if (items.Count == 0)
        {
            return new SearchResponseDto(new List<SearchHitDto>(), mode, sw.ElapsedMilliseconds, warning);
        }

        var itemByKey = new Dictionary<string, ItemRow>(items.Count, StringComparer.Ordinal);
        foreach (var item in items) itemByKey[item.Key] = item;
        var allowedKeys = new HashSet<string>(itemByKey.Keys, StringComparer.Ordinal);

        int passagePoolLimit = Math.Max(cfg.MaxPassagesPerPaper * 4, 12);

        // 1. Dense leg (hybrid / semantic)
        var densePaperRank = new Dictionary<string, int>(StringComparer.Ordinal);
        var bestDenseScore = new Dictionary<string, float>(StringComparer.Ordinal);
        var densePassagesByItem = new Dictionary<string, List<DensePassageCandidate>>(StringComparer.Ordinal);

        if (mode != "lexical" && embedder is not null && matrix is not null && matrix.ContainsAnyChunk(allowedKeys))
        {
            var queryVec = embedder.Embed(cleaned, EmbeddingPurpose.Query);
            var topDensePapers = matrix.TopPapers(queryVec, allowedKeys, cfg.DenseCandidateLimit, passagePoolLimit);

            var allPassages = new List<ScoredChunkId>();
            foreach (var paper in topDensePapers) allPassages.AddRange(paper.Passages);
            allPassages.Sort((l, r) =>
            {
                int cmp = r.Score.CompareTo(l.Score);
                return cmp != 0 ? cmp : string.CompareOrdinal(l.ChunkId, r.ChunkId);
            });

            var globalRank = new Dictionary<string, int>(allPassages.Count, StringComparer.Ordinal);
            for (int i = 0; i < allPassages.Count; i++) globalRank[allPassages[i].ChunkId] = i + 1;

            var order = new List<string>(topDensePapers.Count);
            foreach (var paper in topDensePapers)
            {
                if (!itemByKey.ContainsKey(paper.ItemKey)) continue;
                bestDenseScore[paper.ItemKey] = paper.BestScore;
                order.Add(paper.ItemKey);
                densePassagesByItem[paper.ItemKey] = paper.Passages
                    .Select(c => new DensePassageCandidate(c.ChunkId, c.Score, globalRank.GetValueOrDefault(c.ChunkId, 1)))
                    .ToList();
            }

            order.Sort((l, r) =>
            {
                int cmp = bestDenseScore[r].CompareTo(bestDenseScore[l]);
                return cmp != 0 ? cmp : string.CompareOrdinal(l, r);
            });

            int rank = 1;
            for (int i = 0; i < order.Count; i++)
            {
                if (i > 0 && bestDenseScore[order[i - 1]] != bestDenseScore[order[i]]) rank = i + 1;
                densePaperRank[order[i]] = rank;
            }
        }

        // 2. Body BM25 leg (hybrid / lexical)
        var bodyPaperRank = new Dictionary<string, int>(StringComparer.Ordinal);
        var bodyPassagesByItem = new Dictionary<string, List<BodyPassageCandidate>>(StringComparer.Ordinal);

        if (mode != "semantic" && ftsMatch is not null && TableExists(conn, "fts_chunks"))
        {
            var bodyChunks = FetchBodyBm25Chunks(conn, ftsMatch, allowedKeys, cfg.BodyCandidateLimit, passagePoolLimit);
            var bestBody = new Dictionary<string, double>(StringComparer.Ordinal);
            var order = new List<string>();

            for (int i = 0; i < bodyChunks.Count; i++)
            {
                var c = bodyChunks[i];
                if (!itemByKey.ContainsKey(c.ItemKey)) continue;
                if (!bestBody.ContainsKey(c.ItemKey))
                {
                    bestBody[c.ItemKey] = c.Bm25;
                    order.Add(c.ItemKey);
                }
                if (!bodyPassagesByItem.TryGetValue(c.ItemKey, out var list))
                {
                    list = new List<BodyPassageCandidate>();
                    bodyPassagesByItem[c.ItemKey] = list;
                }
                if (list.Count < passagePoolLimit && list.All(x => x.ChunkId != c.ChunkId))
                {
                    list.Add(new BodyPassageCandidate(c.ChunkId, c.Bm25, i + 1));
                }
            }

            order.Sort((l, r) =>
            {
                int cmp = bestBody[l].CompareTo(bestBody[r]);
                return cmp != 0 ? cmp : string.CompareOrdinal(l, r);
            });

            int rank = 1;
            for (int i = 0; i < order.Count; i++)
            {
                if (i > 0 && bestBody[order[i - 1]] != bestBody[order[i]]) rank = i + 1;
                bodyPaperRank[order[i]] = rank;
            }
        }

        // 3. Meta BM25 + identifier leg (hybrid / lexical)
        var metaPaperRank = new Dictionary<string, int>(StringComparer.Ordinal);
        if (mode != "semantic")
        {
            var metaByItem = new Dictionary<string, (double Identifier, double Bm25)>(StringComparer.Ordinal);
            if (ftsMatch is not null)
            {
                foreach (var (itemKey, bm25) in FetchMetaBm25Items(conn, ftsMatch, allowedKeys, cfg.MetaCandidateLimit))
                {
                    metaByItem[itemKey] = (0.0, bm25);
                }
            }
            foreach (var item in items)
            {
                var idScore = IdentifierMatchScore(item, cleaned, fallbackKeywords);
                if (idScore > 0)
                {
                    var existingBm25 = metaByItem.TryGetValue(item.Key, out var prev) ? prev.Bm25 : 0.0;
                    metaByItem[item.Key] = (idScore, existingBm25);
                }
            }

            var combinedMeta = metaByItem.OrderByDescending(kv => kv.Value.Identifier)
                .ThenBy(kv => kv.Value.Bm25)
                .ThenBy(kv => kv.Key, StringComparer.Ordinal)
                .ToList();

            for (int i = 0; i < combinedMeta.Count; i++)
            {
                if (i >= cfg.MetaCandidateLimit && combinedMeta[i].Value.Identifier <= 0) break;
                metaPaperRank[combinedMeta[i].Key] = i + 1;
            }
        }

        // 4. Paper-level RRF fusion
        var candidateKeys = new HashSet<string>(StringComparer.Ordinal);
        if (mode == "semantic")
        {
            candidateKeys.UnionWith(densePaperRank.Keys);
        }
        else if (mode == "lexical")
        {
            candidateKeys.UnionWith(bodyPaperRank.Keys);
            candidateKeys.UnionWith(metaPaperRank.Keys);
        }
        else
        {
            candidateKeys.UnionWith(densePaperRank.Keys);
            candidateKeys.UnionWith(bodyPaperRank.Keys);
            candidateKeys.UnionWith(metaPaperRank.Keys);
        }

        double topDense = bestDenseScore.Count > 0 ? bestDenseScore.Values.Max() : 0.0;
        double denseThreshold = 0.0;
        if (topDense > 0 && (cfg.MinDenseCosine > 0 || cfg.RelativeDenseFloorRatio > 0))
        {
            denseThreshold = topDense >= cfg.MinDenseCosine
                ? Math.Max(cfg.MinDenseCosine, topDense * cfg.RelativeDenseFloorRatio)
                : topDense * cfg.RelativeDenseFloorRatio;
        }

        var ranked = new List<RankedPaper>(candidateKeys.Count);
        foreach (var key in candidateKeys)
        {
            if (!itemByKey.TryGetValue(key, out var item)) continue;
            double denseCosine = bestDenseScore.TryGetValue(key, out var ds) ? ds : 0.0;
            bool hasLexicalMatch = metaPaperRank.ContainsKey(key) || bodyPaperRank.ContainsKey(key);

            if (mode == "semantic" && denseThreshold > 0 && denseCosine < denseThreshold) continue;
            if (mode == "hybrid" && topDense > 0 && denseThreshold > 0 && !hasLexicalMatch && denseCosine < denseThreshold) continue;

            double denseContrib = densePaperRank.TryGetValue(key, out var dr) ? cfg.DenseWeight / (cfg.K + dr) : 0.0;
            double bodyContrib = bodyPaperRank.TryGetValue(key, out var br) ? cfg.BodyBm25Weight / (cfg.K + br) : 0.0;
            double metaContrib = metaPaperRank.TryGetValue(key, out var mr) ? cfg.MetaBm25Weight / (cfg.K + mr) : 0.0;
            double lexicalTotal = bodyContrib + metaContrib;

            double finalScore, reportedDense, reportedLexical;
            switch (mode)
            {
                case "hybrid":
                    finalScore = denseContrib + lexicalTotal;
                    reportedDense = denseCosine;
                    reportedLexical = lexicalTotal;
                    break;
                case "lexical":
                    finalScore = lexicalTotal;
                    reportedDense = 0.0;
                    reportedLexical = lexicalTotal;
                    break;
                default:
                    finalScore = denseCosine;
                    reportedDense = denseCosine;
                    reportedLexical = 0.0;
                    break;
            }

            ranked.Add(new RankedPaper(item, finalScore, reportedDense, reportedLexical));
        }

        ranked.Sort((l, r) =>
        {
            long lq = (long)Math.Round(l.Score * 1_000_000_000);
            long rq = (long)Math.Round(r.Score * 1_000_000_000);
            if (lq != rq) return rq.CompareTo(lq);
            long ld = (long)Math.Round(l.DenseScore * 1_000_000_000);
            long rd = (long)Math.Round(r.DenseScore * 1_000_000_000);
            if (ld != rd) return rd.CompareTo(ld);
            return string.CompareOrdinal(l.Item.Key, r.Item.Key);
        });

        var topPapers = ranked.Count > limit ? ranked.GetRange(0, limit) : ranked;

        // 5. Lazy passage hydration ONLY for final top papers
        var candidatePassagesByItem = new Dictionary<string, List<(string ChunkId, double Score)>>(StringComparer.Ordinal);
        var chunkIdsToHydrate = new HashSet<string>(StringComparer.Ordinal);
        var itemsNeedingFallback = new List<string>();

        foreach (var paper in topPapers)
        {
            var key = paper.Item.Key;
            var candidates = SelectPassageCandidates(
                mode,
                densePassagesByItem.GetValueOrDefault(key),
                bodyPassagesByItem.GetValueOrDefault(key),
                cfg,
                passagePoolLimit);
            if (candidates.Count == 0)
            {
                itemsNeedingFallback.Add(key);
            }
            else
            {
                candidatePassagesByItem[key] = candidates;
                foreach (var c in candidates) chunkIdsToHydrate.Add(c.ChunkId);
            }
        }

        var hydrated = FetchChunkTexts(conn, chunkIdsToHydrate);
        var fallbacks = FetchFallbackChunks(conn, itemsNeedingFallback, fallbackKeywords);

        var preparedHits = new List<(RankedPaper Paper, List<SearchPassageDto> Passages, string? AttachmentKey, string Source)>(topPapers.Count);
        var missingAttachmentKeys = new List<string>();
        var itemsNeedingAbstract = new List<string>();

        foreach (var paper in topPapers)
        {
            var key = paper.Item.Key;
            var passages = new List<SearchPassageDto>();
            string? attachmentKey = paper.Item.PrimaryAttachmentKey;
            string source = "meta";

            if (candidatePassagesByItem.TryGetValue(key, out var candidates) && cfg.MaxPassagesPerPaper > 0)
            {
                var reranked = new List<(HydratedChunk Chunk, double BaseScore, double EffectiveScore)>();
                foreach (var (chunkId, score) in candidates)
                {
                    if (!hydrated.TryGetValue(chunkId, out var ch)) continue;
                    double q = PassageQualityMultiplier(ch.Text, ch.PageNumber);
                    reranked.Add((ch, score, score * q));
                }

                reranked.Sort((l, r) =>
                {
                    long le = (long)Math.Round(l.EffectiveScore * 1_000_000_000);
                    long re = (long)Math.Round(r.EffectiveScore * 1_000_000_000);
                    if (le != re) return re.CompareTo(le);
                    long lb = (long)Math.Round(l.BaseScore * 1_000_000_000);
                    long rb = (long)Math.Round(r.BaseScore * 1_000_000_000);
                    if (lb != rb) return rb.CompareTo(lb);
                    return string.CompareOrdinal(l.Chunk.ChunkId, r.Chunk.ChunkId);
                });

                int take = Math.Min(cfg.MaxPassagesPerPaper, reranked.Count);
                for (int i = 0; i < take; i++)
                {
                    var ch = reranked[i].Chunk;
                    passages.Add(new SearchPassageDto(
                        ch.PageNumber,
                        OnnxEmbeddingContract.SanitizePassage(ch.Text),
                        Round4(reranked[i].BaseScore)));
                }
                if (take > 0)
                {
                    attachmentKey = reranked[0].Chunk.AttachmentKey;
                    source = "pdf";
                }
            }
            else if (fallbacks.TryGetValue(key, out var fb))
            {
                passages.Add(new SearchPassageDto(
                    fb.PageNumber,
                    OnnxEmbeddingContract.SanitizePassage(fb.Text),
                    Round4(paper.Score)));
                attachmentKey = fb.AttachmentKey;
                source = "pdf";
            }

            if (string.IsNullOrEmpty(attachmentKey))
            {
                attachmentKey = paper.Item.PrimaryAttachmentKey;
            }
            if (string.IsNullOrEmpty(attachmentKey))
            {
                missingAttachmentKeys.Add(key);
            }
            if (passages.Count == 0)
            {
                itemsNeedingAbstract.Add(key);
            }

            preparedHits.Add((paper, passages, attachmentKey, source));
        }

        var resolvedAttachments = VaultDatabase.GetPrimaryAttachmentKeys(conn, missingAttachmentKeys);
        var abstractsByKey = FetchAbstracts(conn, itemsNeedingAbstract);

        var hits = new List<SearchHitDto>(preparedHits.Count);
        foreach (var (paper, passages, initialAttachmentKey, source) in preparedHits)
        {
            var key = paper.Item.Key;
            var attachmentKey = initialAttachmentKey;
            if (string.IsNullOrEmpty(attachmentKey) && resolvedAttachments.TryGetValue(key, out var resolvedAtt))
            {
                attachmentKey = resolvedAtt;
            }

            int? topPage = passages.Count > 0 ? passages[0].page : null;
            string topSnippet;
            if (passages.Count > 0)
            {
                topSnippet = passages[0].text;
            }
            else
            {
                abstractsByKey.TryGetValue(key, out var abstractText);
                topSnippet = OnnxEmbeddingContract.SanitizePassage(
                    string.IsNullOrWhiteSpace(abstractText) ? paper.Item.Title : abstractText);
            }

            hits.Add(new SearchHitDto(
                itemKey: key,
                score: Round4(paper.Score),
                page: topPage,
                snippet: topSnippet,
                attachmentKey: attachmentKey,
                passages: passages,
                source: source,
                denseScore: Round4(paper.DenseScore),
                lexicalScore: Round4(paper.LexicalScore)));
        }

        return new SearchResponseDto(hits, mode, sw.ElapsedMilliseconds, warning);
    }

    private static string NormalizeMode(string? mode) => (mode ?? "").Trim().ToLowerInvariant() switch
    {
        "semantic" => "semantic",
        "lexical" or "fts" or "fts5" => "lexical",
        _ => "hybrid",
    };

    private static (int Start, int End)? ParseYearRange(int? year, string? spec)
    {
        if (!string.IsNullOrWhiteSpace(spec))
        {
            var parts = spec.Trim().Split('-', 2, StringSplitOptions.TrimEntries);
            if (parts.Length == 1 && int.TryParse(parts[0], out var single)) return (single, single);
            if (parts.Length == 2 && int.TryParse(parts[0], out var s) && int.TryParse(parts[1], out var e) && s <= e)
                return (s, e);
        }
        if (year.HasValue) return (year.Value, year.Value);
        return null;
    }

    private static List<ItemRow> FetchFilteredItems(
        SqliteConnection conn,
        string? collectionKey,
        string? tag,
        (int Start, int End)? yearRange)
    {
        var items = new List<ItemRow>();
        HashSet<string>? allowedByCollection = null;
        HashSet<string>? allowedByTag = null;

        if (!string.IsNullOrWhiteSpace(collectionKey))
        {
            var subtree = CollectSubtree(conn, collectionKey.Trim());
            allowedByCollection = new HashSet<string>(StringComparer.Ordinal);
            if (subtree.Count > 0)
            {
                var subtreeList = subtree.ToList();
                for (int i = 0; i < subtreeList.Count; i += SqlBatchSize)
                {
                    int count = Math.Min(SqlBatchSize, subtreeList.Count - i);
                    using var cmd = conn.CreateCommand();
                    var placeholders = new string[count];
                    for (int j = 0; j < count; j++)
                    {
                        placeholders[j] = $"$c{j}";
                        cmd.Parameters.AddWithValue(placeholders[j], subtreeList[i + j]);
                    }
                    cmd.CommandText = $@"
SELECT DISTINCT item_key
FROM collection_items
WHERE collection_key IN ({string.Join(", ", placeholders)})";
                    using var r = cmd.ExecuteReader();
                    while (r.Read())
                    {
                        allowedByCollection.Add(r.GetString(0));
                    }
                }
            }
        }

        if (!string.IsNullOrWhiteSpace(tag))
        {
            allowedByTag = new HashSet<string>(StringComparer.Ordinal);
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT item_key FROM item_tags WHERE tag_name = $t COLLATE NOCASE";
            cmd.Parameters.AddWithValue("$t", tag.Trim());
            using var r = cmd.ExecuteReader();
            while (r.Read()) allowedByTag.Add(r.GetString(0));
        }

        using (var cmd = conn.CreateCommand())
        {
            var sql = @"
SELECT zotero_key, title, year, cite_key, IFNULL(arxiv_id, ''), primary_attachment_key
FROM items
WHERE trashed_at IS NULL";
            if (yearRange.HasValue)
            {
                sql += " AND year >= $y1 AND year <= $y2";
                cmd.Parameters.AddWithValue("$y1", yearRange.Value.Start);
                cmd.Parameters.AddWithValue("$y2", yearRange.Value.End);
            }
            sql += " ORDER BY zotero_key";
            cmd.CommandText = sql;

            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var key = r.GetString(0);
                if (allowedByCollection is not null && !allowedByCollection.Contains(key)) continue;
                if (allowedByTag is not null && !allowedByTag.Contains(key)) continue;
                items.Add(new ItemRow(
                    Key: key,
                    Title: r.IsDBNull(1) ? "" : r.GetString(1),
                    Year: r.IsDBNull(2) ? null : r.GetInt32(2),
                    CiteKey: r.IsDBNull(3) ? null : r.GetString(3),
                    ArxivId: r.GetString(4),
                    PrimaryAttachmentKey: r.IsDBNull(5) ? null : r.GetString(5)));
            }
        }
        return items;
    }

    private static HashSet<string> CollectSubtree(SqliteConnection conn, string rootKey)
    {
        var children = new Dictionary<string, List<string>>(StringComparer.Ordinal);
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT zotero_key, parent_key FROM collections";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (r.IsDBNull(1)) continue;
                var parent = r.GetString(1);
                if (!children.TryGetValue(parent, out var list))
                {
                    list = new List<string>();
                    children[parent] = list;
                }
                list.Add(r.GetString(0));
            }
        }

        var result = new HashSet<string>(StringComparer.Ordinal);
        var stack = new Stack<string>();
        stack.Push(rootKey);
        while (stack.Count > 0)
        {
            var cur = stack.Pop();
            if (!result.Add(cur)) continue;
            if (children.TryGetValue(cur, out var kids))
            {
                foreach (var kid in kids) stack.Push(kid);
            }
        }
        return result;
    }

    private static bool TableExists(SqliteConnection conn, string name)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = $n";
        cmd.Parameters.AddWithValue("$n", name);
        return Convert.ToInt32(cmd.ExecuteScalar() ?? 0) > 0;
    }

    private static List<BodyChunkMatch> FetchBodyBm25Chunks(
        SqliteConnection conn,
        string matchExpr,
        HashSet<string>? allowedItemKeys,
        int paperLimit,
        int maxPassagesPerPaper)
    {
        var results = new List<BodyChunkMatch>();
        if (paperLimit <= 0 || maxPassagesPerPaper <= 0) return results;
        if (allowedItemKeys is not null && allowedItemKeys.Count == 0) return results;

        var seenByItem = new Dictionary<string, int>(StringComparer.Ordinal);
        int fullItems = 0;
        int scanned = 0;
        int maxScan = Math.Max(paperLimit * maxPassagesPerPaper * 40, 10_000);

        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT chunk_id, item_key, bm25(fts_chunks) AS rank
FROM fts_chunks
WHERE fts_chunks MATCH $q
ORDER BY rank, chunk_id";
            cmd.Parameters.AddWithValue("$q", matchExpr);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (++scanned > maxScan) break;
                var itemKey = r.GetString(1);
                if (allowedItemKeys is not null && !allowedItemKeys.Contains(itemKey)) continue;

                int existing = seenByItem.GetValueOrDefault(itemKey, 0);
                if (existing == 0 && seenByItem.Count >= paperLimit) continue;
                if (existing >= maxPassagesPerPaper) continue;

                results.Add(new BodyChunkMatch(r.GetString(0), itemKey, r.GetDouble(2)));
                int updated = existing + 1;
                seenByItem[itemKey] = updated;
                if (updated == maxPassagesPerPaper)
                {
                    fullItems++;
                    if (seenByItem.Count >= paperLimit && fullItems >= paperLimit) break;
                }
            }
        }
        return results;
    }

    private static List<(string ItemKey, double Bm25)> FetchMetaBm25Items(
        SqliteConnection conn,
        string matchExpr,
        HashSet<string> allowedItemKeys,
        int limit)
    {
        var best = new Dictionary<string, double>(StringComparer.Ordinal);
        if (limit <= 0 || allowedItemKeys.Count == 0) return new List<(string, double)>();

        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT item_key, bm25(fts_items) AS rank
FROM fts_items
WHERE fts_items MATCH $q
ORDER BY rank, item_key";
            cmd.Parameters.AddWithValue("$q", matchExpr);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var itemKey = r.GetString(0);
                if (!allowedItemKeys.Contains(itemKey)) continue;
                double rank = r.GetDouble(1);
                if (!best.TryGetValue(itemKey, out var cur) || rank < cur)
                {
                    best[itemKey] = rank;
                }
            }
        }

        return best.Select(kv => (kv.Key, kv.Value))
            .OrderBy(x => x.Value)
            .ThenBy(x => x.Key, StringComparer.Ordinal)
            .Take(limit)
            .ToList();
    }

    private static Dictionary<string, HydratedChunk> FetchChunkTexts(SqliteConnection conn, HashSet<string> chunkIds)
    {
        var result = new Dictionary<string, HydratedChunk>(chunkIds.Count, StringComparer.Ordinal);
        if (chunkIds.Count == 0) return result;

        var sorted = chunkIds.OrderBy(x => x, StringComparer.Ordinal).ToList();

        for (int i = 0; i < sorted.Count; i += SqlBatchSize)
        {
            int count = Math.Min(SqlBatchSize, sorted.Count - i);
            using var cmd = conn.CreateCommand();
            var placeholders = new string[count];
            for (int j = 0; j < count; j++)
            {
                placeholders[j] = $"$c{j}";
                cmd.Parameters.AddWithValue(placeholders[j], sorted[i + j]);
            }
            cmd.CommandText = $@"
SELECT chunk_id, attachment_key, page_num, chunk_index, text_content
FROM chunks
WHERE chunk_id IN ({string.Join(", ", placeholders)})";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var id = r.GetString(0);
                result[id] = new HydratedChunk(id, r.GetString(1), r.GetInt32(2), r.GetInt32(3), r.GetString(4));
            }
        }
        return result;
    }

    private static Dictionary<string, HydratedChunk> FetchFallbackChunks(
        SqliteConnection conn,
        List<string> itemKeys,
        List<string> keywords)
    {
        var result = new Dictionary<string, HydratedChunk>(StringComparer.Ordinal);
        if (itemKeys.Count == 0) return result;

        var distinctKeys = itemKeys.Distinct(StringComparer.Ordinal).ToList();

        for (int i = 0; i < distinctKeys.Count; i += SqlBatchSize)
        {
            int count = Math.Min(SqlBatchSize, distinctKeys.Count - i);
            var candidatesByItem = new Dictionary<string, List<HydratedChunk>>(count, StringComparer.Ordinal);

            using (var cmd = conn.CreateCommand())
            {
                var placeholders = new string[count];
                for (int j = 0; j < count; j++)
                {
                    placeholders[j] = $"$ik{j}";
                    cmd.Parameters.AddWithValue(placeholders[j], distinctKeys[i + j]);
                }
                cmd.CommandText = $@"
SELECT item_key, chunk_id, attachment_key, page_num, chunk_index, text_content
FROM (
    SELECT
        item_key,
        chunk_id,
        attachment_key,
        page_num,
        chunk_index,
        text_content,
        ROW_NUMBER() OVER (PARTITION BY item_key ORDER BY page_num, chunk_index, chunk_id) AS rn
    FROM chunks
    WHERE item_key IN ({string.Join(", ", placeholders)})
)
WHERE rn <= 20
ORDER BY item_key, rn";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var itemKey = r.GetString(0);
                    if (!candidatesByItem.TryGetValue(itemKey, out var list))
                    {
                        list = new List<HydratedChunk>();
                        candidatesByItem[itemKey] = list;
                    }
                    list.Add(new HydratedChunk(r.GetString(1), r.GetString(2), r.GetInt32(3), r.GetInt32(4), r.GetString(5)));
                }
            }

            foreach (var (itemKey, list) in candidatesByItem)
            {
                if (list.Count == 0) continue;

                HydratedChunk best = list[0];
                int bestHits = KeywordHits(keywords, best.Text);
                double bestQual = PassageQualityMultiplier(best.Text, best.PageNumber);
                for (int k = 1; k < list.Count; k++)
                {
                    var c = list[k];
                    int hits = KeywordHits(keywords, c.Text);
                    double qual = PassageQualityMultiplier(c.Text, c.PageNumber);
                    if (hits > bestHits || (hits == bestHits && qual > bestQual))
                    {
                        best = c;
                        bestHits = hits;
                        bestQual = qual;
                    }
                }
                result[itemKey] = best;
            }
        }
        return result;
    }

    private static Dictionary<string, string> FetchAbstracts(
        SqliteConnection conn,
        IReadOnlyCollection<string> itemKeys)
    {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        if (itemKeys.Count == 0) return result;

        var distinctKeys = itemKeys.Distinct(StringComparer.Ordinal).ToList();

        for (int i = 0; i < distinctKeys.Count; i += SqlBatchSize)
        {
            int count = Math.Min(SqlBatchSize, distinctKeys.Count - i);
            using var cmd = conn.CreateCommand();
            var placeholders = new string[count];
            for (int j = 0; j < count; j++)
            {
                placeholders[j] = $"$k{j}";
                cmd.Parameters.AddWithValue(placeholders[j], distinctKeys[i + j]);
            }
            cmd.CommandText = $@"
SELECT zotero_key, IFNULL(abstract, '')
FROM items
WHERE zotero_key IN ({string.Join(", ", placeholders)})";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                result[r.GetString(0)] = r.GetString(1);
            }
        }

        return result;
    }

    private static List<(string ChunkId, double Score)> SelectPassageCandidates(
        string mode,
        List<DensePassageCandidate>? dense,
        List<BodyPassageCandidate>? body,
        RrfConfig cfg,
        int poolLimit)
    {
        int cap = Math.Max(0, cfg.MaxPassagesPerPaper);
        if (cap == 0) return new List<(string, double)>();
        int limit = Math.Max(cap, poolLimit);

        if (mode == "semantic")
        {
            return (dense ?? new List<DensePassageCandidate>())
                .Take(limit)
                .Select(d => (d.ChunkId, (double)d.DenseScore))
                .ToList();
        }
        if (mode == "lexical")
        {
            return (body ?? new List<BodyPassageCandidate>())
                .Take(limit)
                .Select(b => (b.ChunkId, cfg.BodyBm25Weight / (cfg.K + b.Rank)))
                .ToList();
        }

        var scores = new Dictionary<string, (double Rrf, double Dense)>(StringComparer.Ordinal);
        if (dense is not null)
        {
            foreach (var d in dense)
            {
                scores[d.ChunkId] = (cfg.DenseWeight / (cfg.K + d.Rank), d.DenseScore);
            }
        }
        if (body is not null)
        {
            foreach (var b in body)
            {
                double contrib = cfg.BodyBm25Weight / (cfg.K + b.Rank);
                if (scores.TryGetValue(b.ChunkId, out var cur))
                {
                    scores[b.ChunkId] = (cur.Rrf + contrib, cur.Dense);
                }
                else
                {
                    scores[b.ChunkId] = (contrib, 0.0);
                }
            }
        }

        return scores
            .OrderByDescending(kv => (long)Math.Round(kv.Value.Rrf * 1_000_000_000))
            .ThenByDescending(kv => kv.Value.Dense)
            .ThenBy(kv => kv.Key, StringComparer.Ordinal)
            .Take(limit)
            .Select(kv => (kv.Key, kv.Value.Rrf))
            .ToList();
    }

    internal static double PassageQualityMultiplier(string text, int pageNumber)
    {
        if (OnnxEmbeddingContract.IsGarbledControlText(text)
            || text.Contains('\0')
            || OnnxEmbeddingContract.ContainsPdfNoise(text))
        {
            return 0.05;
        }
        var trimmed = text.Trim();
        if (trimmed.Length == 0) return 0.1;

        if (LooksLikeSpacedArtifact(trimmed)) return 0.25;
        if (LooksLikeBibliography(trimmed)) return 0.25;
        if (pageNumber == 1 && LooksLikeAuthorHeader(trimmed)) return 0.30;
        if (LooksLikeNumericTable(trimmed)) return 0.35;
        if (LooksLikeAcknowledgment(trimmed)) return 0.40;
        return 1.0;
    }

    private static bool LooksLikeSpacedArtifact(string text)
    {
        var tokens = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (tokens.Length < 10) return false;
        int singleLetters = 0;
        foreach (var tok in tokens)
        {
            if (tok.Length == 1 && char.IsLetter(tok[0]))
            {
                char lower = char.ToLowerInvariant(tok[0]);
                if (lower != 'a' && lower != 'i') singleLetters++;
            }
        }
        return singleLetters >= 6 && (double)singleLetters / tokens.Length >= 0.30;
    }

    private static bool LooksLikeBibliography(string text)
    {
        var lower = text.ToLowerInvariant();
        bool hasUrlCue = lower.Contains("http://arxiv.org", StringComparison.Ordinal)
            || lower.Contains("https://arxiv.org", StringComparison.Ordinal)
            || lower.Contains("openreview.net/forum", StringComparison.Ordinal)
            || lower.Contains("doi.org/", StringComparison.Ordinal)
            || lower.Contains("arxiv:", StringComparison.Ordinal);
        bool hasBibCue = lower.Contains("in proceedings of", StringComparison.Ordinal)
            || lower.Contains("ieee transactions", StringComparison.Ordinal)
            || lower.Contains("neural information processing systems", StringComparison.Ordinal)
            || lower.Contains("international conference on learning representations", StringComparison.Ordinal)
            || lower.Contains("international conference on machine learning", StringComparison.Ordinal);
        if ((hasUrlCue || hasBibCue) && YearTokenRegex.IsMatch(text)) return true;

        var parts = text.Split(',');
        if (parts.Length >= 6)
        {
            int namePairs = 0;
            foreach (var part in parts)
            {
                var words = part.Trim().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
                if (words.Length is >= 2 and <= 4 && words.All(w =>
                    char.IsUpper(w[0])
                    || string.Equals(w, "and", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(w, "van", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(w, "de", StringComparison.OrdinalIgnoreCase)))
                {
                    namePairs++;
                }
            }
            if (namePairs >= 5) return true;
        }
        return false;
    }

    private static bool LooksLikeAuthorHeader(string text)
    {
        var lower = text.ToLowerInvariant();
        if (text.Contains('@') && (lower.Contains(".edu", StringComparison.Ordinal)
            || lower.Contains(".com", StringComparison.Ordinal)
            || lower.Contains(".org", StringComparison.Ordinal)
            || lower.Contains(".cn", StringComparison.Ordinal)
            || lower.Contains(".ac.", StringComparison.Ordinal)))
        {
            return true;
        }
        if (lower.Contains("abstract", StringComparison.Ordinal)
            || lower.Contains("1 introduction", StringComparison.Ordinal)
            || lower.Contains("1. introduction", StringComparison.Ordinal))
        {
            return false;
        }
        bool affiliationCue = lower.Contains("university", StringComparison.Ordinal)
            || lower.Contains("institute", StringComparison.Ordinal)
            || lower.Contains("laboratory", StringComparison.Ordinal)
            || lower.Contains("correspondence", StringComparison.Ordinal);
        int markers = text.Count(c => c is '∗' or '†' or '‡');
        int periods = text.Count(c => c == '.');
        return affiliationCue && markers >= 1 && periods <= 2;
    }

    private static bool LooksLikeNumericTable(string text)
    {
        var tokens = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (tokens.Length < 8) return false;
        int numericLike = 0;
        var realWords = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var tok in tokens)
        {
            var clean = tok.Trim('(', ')', '[', ']', '{', '}', '.', ',', ';', ':', '%', '±', '−', '-', '+', '×', '/', '•');
            if (clean.Length == 0 || clean.All(c => char.IsDigit(c) || c is '.' or ',' or '-' or '−' or '×' or '%'))
            {
                numericLike++;
            }
            else if (clean.Length >= 4 && clean.All(char.IsLetter))
            {
                realWords.Add(clean);
            }
        }
        return (double)numericLike / tokens.Length >= 0.50 && realWords.Count < 5;
    }

    private static bool LooksLikeAcknowledgment(string text)
    {
        var lower = text.ToLowerInvariant();
        bool hasCue = lower.Contains("acknowledgment", StringComparison.Ordinal)
            || lower.Contains("acknowledgement", StringComparison.Ordinal)
            || lower.Contains("thank the reviewers", StringComparison.Ordinal)
            || lower.Contains("thank the area chairs", StringComparison.Ordinal)
            || lower.Contains("supported by grant", StringComparison.Ordinal)
            || lower.Contains("funded by", StringComparison.Ordinal)
            || lower.Contains("program for ", StringComparison.Ordinal)
            || lower.Contains("natural science foundation", StringComparison.Ordinal)
            || lower.Contains("research fund", StringComparison.Ordinal);
        return hasCue && text.Length < 550;
    }

    private static double IdentifierMatchScore(ItemRow item, string query, List<string> keywords)
    {
        var trimmed = query.Trim().ToLowerInvariant();
        if (trimmed.Length == 0) return 0.0;
        var normArxiv = trimmed.StartsWith("arxiv:", StringComparison.Ordinal) ? trimmed[6..] : trimmed;

        var candidates = new List<string>(3);
        if (!string.IsNullOrEmpty(item.CiteKey)) candidates.Add(item.CiteKey.ToLowerInvariant());
        if (!string.IsNullOrEmpty(item.Key)) candidates.Add(item.Key.ToLowerInvariant());
        if (!string.IsNullOrEmpty(item.ArxivId)) candidates.Add(item.ArxivId.ToLowerInvariant());

        foreach (var v in candidates)
        {
            if (v == trimmed || (normArxiv.Length > 0 && v == normArxiv)) return 3.0;
        }
        foreach (var kw in keywords)
        {
            var normKw = kw.StartsWith("arxiv:", StringComparison.Ordinal) ? kw[6..] : kw;
            foreach (var v in candidates)
            {
                if (v == kw || (normKw.Length > 0 && v == normKw)) return 2.0;
            }
        }
        if (trimmed.Length >= 4)
        {
            foreach (var v in candidates)
            {
                if (v.StartsWith(trimmed, StringComparison.Ordinal) || v.Contains(trimmed, StringComparison.Ordinal))
                    return 1.0;
            }
        }
        return 0.0;
    }

    private static int KeywordHits(List<string> keywords, string text)
    {
        if (keywords.Count == 0 || string.IsNullOrEmpty(text)) return 0;
        var lower = text.ToLowerInvariant();
        int count = 0;
        foreach (var kw in keywords)
        {
            if (lower.Contains(kw, StringComparison.Ordinal)) count++;
        }
        return count;
    }

    private static double Round4(double value) => Math.Round(value * 10_000.0) / 10_000.0;
}
