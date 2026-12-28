using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Core;

public sealed class CliErrorException : Exception
{
    public int ExitCode { get; }

    public CliErrorException(int exitCode, string message, Exception? inner = null)
        : base(message, inner)
    {
        ExitCode = exitCode;
    }
}

public sealed record DoctorAttachmentsDto(
    int total,
    int local_pdfs,
    int indexed,
    int stale,
    int total_chunks);

public sealed record DoctorModelDto(
    bool installed,
    string embedder_id,
    string accelerator,
    string path);

public sealed record DoctorReportDto(
    bool ok,
    string vault_root,
    string db_path,
    string sqlite_integrity,
    int item_count,
    DoctorAttachmentsDto attachments,
    DoctorModelDto model,
    List<string> issues);

public sealed record SearchHitMetadata(
    string? CiteKey,
    string Title,
    int? Year,
    string FolderPath);

public sealed record ItemDetailDto(
    string item_key,
    string? cite_key,
    string title,
    string item_type,
    int? year,
    string? date_raw,
    string? venue,
    string? doi,
    string? arxiv_id,
    string? url,
    string? @abstract,
    List<string> creators,
    string folder_path,
    string? pdf_path,
    string deep_link,
    bool starred,
    string? read_status,
    List<string> collections,
    List<string> tags,
    int note_count,
    int annotation_count,
    List<object> attachments,
    string sync_state,
    string? publisher = null,
    string? pages = null,
    string? volume = null,
    string? issue = null,
    string? place = null);

public sealed class IngestSyncResultDto
{
    [JsonPropertyName("ran")]
    public bool Ran { get; init; }

    [JsonPropertyName("pushed")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? Pushed { get; init; }

    [JsonPropertyName("message")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Message { get; init; }

    [JsonPropertyName("warnings")]
    public List<string> Warnings { get; init; } = new();
}

public sealed class IngestResultDto
{
    [JsonPropertyName("item_key")]
    public string item_key { get; init; } = "";

    [JsonPropertyName("attachment_key")]
    public string? attachment_key { get; init; }

    [JsonPropertyName("title")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? title { get; init; }

    [JsonPropertyName("deduplicated")]
    public bool deduplicated { get; init; }

    [JsonPropertyName("arxiv_id")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? arxiv_id { get; init; }

    [JsonPropertyName("doi")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? doi { get; init; }

    [JsonPropertyName("url")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? url { get; init; }

    [JsonPropertyName("warning")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? warning => warnings.Count > 0 ? warnings[0] : null;

    [JsonPropertyName("indexed_chunks")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? indexed_chunks { get; set; }

    [JsonPropertyName("sync")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IngestSyncResultDto? sync { get; set; }

    [JsonPropertyName("warnings")]
    public List<string> warnings { get; init; } = new();
}

/// <summary>
/// High-level library operations backing the Windows <c>quillore.exe</c> CLI,
/// matching the JSON schemas and exit codes defined in <c>skills/quillore/SKILL.md</c>.
/// </summary>
public static class LibraryCliService
{
    public const long MaxIngestPdfBytes = 300L * 1024 * 1024;
    public const long MaxIngestHtmlBytes = 5L * 1024 * 1024;
    private const int MaxIngestRedirects = 5;

    private static readonly Regex HtmlTitleRegex = new(
        @"<title\b[^>]*>(.*?)</title>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);

    private static readonly Regex HtmlMetaTagRegex = new(
        @"<meta\b[^>]*>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);

    private static readonly Regex HtmlAttrRegex = new(
        @"([:\w.-]+)\s*=\s*(?:""([^""]*)""|'([^']*)'|([^\s""'=<>`]+))",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex YearRegex = new(
        @"\b(1[5-9]\d{2}|20\d{2}|21\d{2})\b",
        RegexOptions.Compiled);
    private static readonly Regex ArxivIdRegex = new(
        @"^(\d{4}\.\d{4,5})(?:v\d+)?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex OldArxivIdRegex = new(
        @"^([a-z][a-z0-9-]*(?:\.[a-z][a-z0-9-]*)?/\d{7})(?:v\d+)?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex DataCiteArxivDoiRegex = new(
        @"^10\.48550/arxiv\.(.+)$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex NonArxivDoiPrefixRegex = new(
        @"^10\.\d{4,9}/",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex DoiRegex = new(
        @"(10\.\d{4,9}/[^\s]+)",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static string MakeDeepLink(
        string itemKey,
        int? page = null,
        string? tab = null,
        string? noteKey = null,
        string? annotationKey = null,
        bool newWindow = false)
    {
        var query = new List<string> { $"item={Uri.EscapeDataString(itemKey)}" };
        if (page.HasValue) query.Add($"page={page.Value}");
        if (!string.IsNullOrEmpty(tab)) query.Add($"tab={Uri.EscapeDataString(tab)}");
        if (!string.IsNullOrEmpty(noteKey)) query.Add($"note={Uri.EscapeDataString(noteKey)}");
        if (!string.IsNullOrEmpty(annotationKey)) query.Add($"annotation={Uri.EscapeDataString(annotationKey)}");
        if (newWindow) query.Add("window=new");
        return "quillore://open?" + string.Join('&', query);
    }

    public static string? NormalizeArxivId(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Trim();

        if (s.StartsWith("arxiv:", StringComparison.OrdinalIgnoreCase))
        {
            return MatchArxivToken(s["arxiv:".Length..], allowPdfSuffix: false);
        }

        if (s.StartsWith("doi:", StringComparison.OrdinalIgnoreCase))
        {
            return TryParseDataCiteArxivDoi(s["doi:".Length..]);
        }

        Uri? uri = null;
        if (Uri.TryCreate(s, UriKind.Absolute, out var parsedUri)
            && (parsedUri.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase)
                || parsedUri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)))
        {
            uri = parsedUri;
        }
        else if (LooksLikeBareHost(s) && Uri.TryCreate("https://" + s, UriKind.Absolute, out var bareUri))
        {
            uri = bareUri;
        }

        if (uri is not null)
        {
            var host = uri.Host;
            if (host.Equals("arxiv.org", StringComparison.OrdinalIgnoreCase)
                || host.EndsWith(".arxiv.org", StringComparison.OrdinalIgnoreCase))
            {
                var parts = Uri.UnescapeDataString(uri.AbsolutePath)
                    .Split('/', StringSplitOptions.RemoveEmptyEntries);
                var marker = Array.FindIndex(parts, p =>
                    p.Equals("abs", StringComparison.OrdinalIgnoreCase)
                    || p.Equals("pdf", StringComparison.OrdinalIgnoreCase)
                    || p.Equals("html", StringComparison.OrdinalIgnoreCase));
                if (marker < 0 || marker + 1 >= parts.Length)
                {
                    return null;
                }

                var rest = string.Join('/', parts[(marker + 1)..]);
                if (rest.StartsWith("arxiv:", StringComparison.OrdinalIgnoreCase))
                {
                    rest = rest["arxiv:".Length..].Trim();
                }

                return MatchArxivToken(rest, allowPdfSuffix: true);
            }

            if (host.Equals("doi.org", StringComparison.OrdinalIgnoreCase)
                || host.Equals("www.doi.org", StringComparison.OrdinalIgnoreCase)
                || host.Equals("dx.doi.org", StringComparison.OrdinalIgnoreCase))
            {
                var path = Uri.UnescapeDataString(uri.AbsolutePath).Trim('/');
                if (path.StartsWith("doi/", StringComparison.OrdinalIgnoreCase))
                {
                    path = path["doi/".Length..];
                }

                return TryParseDataCiteArxivDoi(path);
            }

            return null;
        }

        var dataCiteArxiv = TryParseDataCiteArxivDoi(s);
        if (dataCiteArxiv is not null)
        {
            return dataCiteArxiv;
        }

        if (NonArxivDoiPrefixRegex.IsMatch(s))
        {
            return null;
        }

        return MatchArxivToken(s, allowPdfSuffix: false);
    }

    private static string? MatchArxivToken(string token, bool allowPdfSuffix)
    {
        var s = token.Trim();
        if (allowPdfSuffix && s.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
        {
            s = s[..^4];
        }

        var m = ArxivIdRegex.Match(s);
        if (m.Success) return m.Groups[1].Value;
        var old = OldArxivIdRegex.Match(s);
        if (old.Success) return old.Groups[1].Value;
        return null;
    }

    private static string? TryParseDataCiteArxivDoi(string raw)
    {
        var trimmed = raw.Trim().TrimEnd('.', ',', ';', ')');
        var m = DataCiteArxivDoiRegex.Match(trimmed);
        if (!m.Success) return null;
        return MatchArxivToken(m.Groups[1].Value, allowPdfSuffix: false);
    }

    private static bool LooksLikeBareHost(string s) =>
        s.StartsWith("arxiv.org/", StringComparison.OrdinalIgnoreCase)
        || s.StartsWith("www.arxiv.org/", StringComparison.OrdinalIgnoreCase)
        || s.StartsWith("export.arxiv.org/", StringComparison.OrdinalIgnoreCase)
        || s.StartsWith("doi.org/", StringComparison.OrdinalIgnoreCase)
        || s.StartsWith("www.doi.org/", StringComparison.OrdinalIgnoreCase)
        || s.StartsWith("dx.doi.org/", StringComparison.OrdinalIgnoreCase);

    public static string? NormalizeDoi(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Trim();
        var m = DoiRegex.Match(s);
        if (!m.Success) return null;
        return m.Groups[1].Value.TrimEnd('.', ',', ';', ')').ToLowerInvariant();
    }

    public static string ResolveItemKey(VaultDatabase db, string id)
    {
        using var conn = db.OpenReadConnection();
        return ResolveItemKey(conn, id);
    }

    private static string ResolveItemKey(SqliteConnection conn, string id)
    {
        var trimmed = (id ?? "").Trim();
        if (trimmed.Length == 0)
        {
            throw new CliErrorException(2, "Item id must not be empty.");
        }

        // 1. Exact or upper-case zotero_key
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT zotero_key FROM items
WHERE trashed_at IS NULL AND (zotero_key = $exact OR zotero_key = $upper)
LIMIT 1";
            cmd.Parameters.AddWithValue("$exact", trimmed);
            cmd.Parameters.AddWithValue("$upper", trimmed.ToUpperInvariant());
            if (cmd.ExecuteScalar() is string key && key.Length > 0) return key;
        }

        // 2. Exact case-sensitive cite_key (matches SKILL.md contract)
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT zotero_key FROM items
WHERE trashed_at IS NULL AND cite_key = $ck
LIMIT 1";
            cmd.Parameters.AddWithValue("$ck", trimmed);
            if (cmd.ExecuteScalar() is string key && key.Length > 0) return key;
        }

        // 3. Normalized arXiv ID
        var arxiv = NormalizeArxivId(trimmed);
        if (arxiv is not null)
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = @"
SELECT zotero_key, arxiv_id FROM items
WHERE trashed_at IS NULL AND arxiv_id IS NOT NULL AND arxiv_id != ''";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (string.Equals(NormalizeArxivId(r.GetString(1)), arxiv, StringComparison.OrdinalIgnoreCase))
                {
                    return r.GetString(0);
                }
            }
        }

        throw new CliErrorException(4, $"Item not found: {id}");
    }

    public static string ResolveCollectionKey(VaultDatabase db, string spec)
    {
        using var conn = db.OpenReadConnection();
        return ResolveCollectionKey(conn, spec);
    }

    private static string ResolveCollectionKey(SqliteConnection conn, string spec)
    {
        var trimmed = (spec ?? "").Trim();
        if (trimmed.Length == 0)
        {
            throw new CliErrorException(2, "Collection specifier must not be empty.");
        }

        var (byKey, fullPaths) = LoadCollectionIndex(conn);
        if (byKey.ContainsKey(trimmed)) return trimmed;
        var upper = trimmed.ToUpperInvariant();
        if (byKey.ContainsKey(upper)) return upper;

        var normalizedSpec = trimmed.Replace('\\', '/').Trim('/');
        // Match full path case-insensitively
        var pathMatches = fullPaths
            .Where(kv => string.Equals(kv.Value, normalizedSpec, StringComparison.OrdinalIgnoreCase))
            .Select(kv => kv.Key)
            .ToList();
        if (pathMatches.Count == 1) return pathMatches[0];
        if (pathMatches.Count > 1)
        {
            throw new CliErrorException(2, $"Ambiguous collection path: {spec}");
        }

        // Match unique collection name case-insensitively
        var nameMatches = byKey.Values
            .Where(c => string.Equals(c.Name, trimmed, StringComparison.OrdinalIgnoreCase))
            .Select(c => c.Key)
            .ToList();
        if (nameMatches.Count == 1) return nameMatches[0];
        if (nameMatches.Count > 1)
        {
            throw new CliErrorException(2, $"Ambiguous collection name '{spec}'. Use key or slash-separated path.");
        }

        throw new CliErrorException(4, $"Collection not found: {spec}");
    }

    public static object ListTree(VaultDatabase db)
    {
        var (byKey, fullPaths) = LoadCollectionIndex(db);
        var directItems = new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
        int unfiled = 0;

        lock (db.SyncRoot)
        {
            var liveItems = new HashSet<string>(StringComparer.Ordinal);
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT zotero_key FROM items WHERE trashed_at IS NULL";
                using var r = cmd.ExecuteReader();
                while (r.Read()) liveItems.Add(r.GetString(0));
            }

            var filedItems = new HashSet<string>(StringComparer.Ordinal);
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT collection_key, item_key FROM collection_items";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var ck = r.GetString(0);
                    var ik = r.GetString(1);
                    if (!liveItems.Contains(ik) || !byKey.ContainsKey(ck)) continue;
                    filedItems.Add(ik);
                    if (!directItems.TryGetValue(ck, out var set))
                    {
                        set = new HashSet<string>(StringComparer.Ordinal);
                        directItems[ck] = set;
                    }
                    set.Add(ik);
                }
            }
            unfiled = liveItems.Count - filedItems.Count;
        }

        var childrenMap = new Dictionary<string, List<CollectionRow>>(StringComparer.Ordinal);
        var roots = new List<CollectionRow>();
        foreach (var col in byKey.Values.OrderBy(c => c.Name, StringComparer.OrdinalIgnoreCase).ThenBy(c => c.Key, StringComparer.Ordinal))
        {
            if (col.ParentKey is not null && byKey.ContainsKey(col.ParentKey))
            {
                if (!childrenMap.TryGetValue(col.ParentKey, out var kids))
                {
                    kids = new List<CollectionRow>();
                    childrenMap[col.ParentKey] = kids;
                }
                kids.Add(col);
            }
            else
            {
                roots.Add(col);
            }
        }

        (object Node, HashSet<string> AllItems) BuildNode(CollectionRow col)
        {
            var all = new HashSet<string>(StringComparer.Ordinal);
            if (directItems.TryGetValue(col.Key, out var own)) all.UnionWith(own);

            var childNodes = new List<object>();
            if (childrenMap.TryGetValue(col.Key, out var kids))
            {
                foreach (var kid in kids)
                {
                    var (childNode, kidItems) = BuildNode(kid);
                    childNodes.Add(childNode);
                    all.UnionWith(kidItems);
                }
            }

            var node = new
            {
                key = col.Key,
                name = col.Name,
                path = fullPaths[col.Key],
                direct_count = own?.Count ?? 0,
                descendant_count = all.Count,
                children = childNodes,
            };
            return (node, all);
        }

        var tree = roots.Select(r => BuildNode(r).Node).ToList();
        return new { collections = tree, unfiled };
    }

    public static object ListItems(VaultDatabase db, string? col, bool unfiled, string? tag, int? recent)
    {
        HashSet<string>? colMembers = null;
        if (!string.IsNullOrWhiteSpace(col))
        {
            var rootKey = ResolveCollectionKey(db, col);
            colMembers = CollectCollectionItemKeys(db, rootKey);
        }

        var (_, fullPaths) = LoadCollectionIndex(db);
        var items = new List<object>();

        lock (db.SyncRoot)
        {
            var colByItem = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT collection_key, item_key FROM collection_items";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var ck = r.GetString(0);
                    var ik = r.GetString(1);
                    if (!fullPaths.TryGetValue(ck, out var path)) continue;
                    if (!colByItem.TryGetValue(ik, out var list))
                    {
                        list = new List<string>();
                        colByItem[ik] = list;
                    }
                    list.Add(path);
                }
            }

            var tagsByItem = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT item_key, tag_name FROM item_tags ORDER BY tag_name";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var ik = r.GetString(0);
                    if (!tagsByItem.TryGetValue(ik, out var list))
                    {
                        list = new List<string>();
                        tagsByItem[ik] = list;
                    }
                    list.Add(r.GetString(1));
                }
            }

            var pdfItems = new HashSet<string>(StringComparer.Ordinal);
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT parent_item_key FROM attachments WHERE LOWER(content_type) = 'application/pdf' OR LOWER(filename) LIKE '%.pdf'";
                using var r = cmd.ExecuteReader();
                while (r.Read()) pdfItems.Add(r.GetString(0));
            }

            HashSet<string>? tagMembers = null;
            if (!string.IsNullOrWhiteSpace(tag))
            {
                tagMembers = new HashSet<string>(StringComparer.Ordinal);
                using var cmd = db.Connection.CreateCommand();
                cmd.CommandText = "SELECT item_key FROM item_tags WHERE tag_name = $t COLLATE NOCASE";
                cmd.Parameters.AddWithValue("$t", tag.Trim());
                using var r = cmd.ExecuteReader();
                while (r.Read()) tagMembers.Add(r.GetString(0));
            }

            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = @"
SELECT zotero_key, cite_key, title, year, creators_json, venue, item_type, read_status, starred, folder_rel_path
FROM items
WHERE trashed_at IS NULL
ORDER BY created_at DESC, zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var key = r.GetString(0);
                    if (colMembers is not null && !colMembers.Contains(key)) continue;
                    if (unfiled && colByItem.ContainsKey(key)) continue;
                    if (tagMembers is not null && !tagMembers.Contains(key)) continue;

                    var creators = ExtractCreatorNames(r.IsDBNull(4) ? "[]" : r.GetString(4));
                    var firstAuthor = creators.Count > 0 ? creators[0] : null;
                    items.Add(new
                    {
                        item_key = key,
                        cite_key = r.IsDBNull(1) ? null : r.GetString(1),
                        title = r.IsDBNull(2) ? "" : r.GetString(2),
                        year = r.IsDBNull(3) ? (int?)null : r.GetInt32(3),
                        first_author = firstAuthor,
                        venue = r.IsDBNull(5) ? null : r.GetString(5),
                        item_type = r.IsDBNull(6) ? "journalArticle" : r.GetString(6),
                        read_status = r.IsDBNull(7) ? null : r.GetString(7),
                        starred = !r.IsDBNull(8) && r.GetInt32(8) != 0,
                        has_pdf = pdfItems.Contains(key),
                        collections = colByItem.GetValueOrDefault(key) ?? new List<string>(),
                        tags = tagsByItem.GetValueOrDefault(key) ?? new List<string>(),
                    });

                    if (recent.HasValue && items.Count >= recent.Value) break;
                }
            }
        }

        return new { count = items.Count, items };
    }

    public static Dictionary<string, SearchHitMetadata> LoadSearchHitMetadata(
        VaultDatabase db,
        IReadOnlyCollection<string> itemKeys)
    {
        ArgumentNullException.ThrowIfNull(db);
        ArgumentNullException.ThrowIfNull(itemKeys);

        var result = new Dictionary<string, SearchHitMetadata>(StringComparer.Ordinal);
        if (itemKeys.Count == 0)
        {
            return result;
        }

        var uniqueKeys = new List<string>(itemKeys.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var key in itemKeys)
        {
            if (!string.IsNullOrEmpty(key) && seen.Add(key))
            {
                uniqueKeys.Add(key);
            }
        }

        if (uniqueKeys.Count == 0)
        {
            return result;
        }

        using var conn = db.OpenReadConnection();
        for (int offset = 0; offset < uniqueKeys.Count; offset += VaultDatabase.SqliteInChunkSize)
        {
            int chunkCount = Math.Min(VaultDatabase.SqliteInChunkSize, uniqueKeys.Count - offset);
            var inClause = string.Join(", ", Enumerable.Range(0, chunkCount).Select(i => $"$k{i}"));

            using var cmd = conn.CreateCommand();
            cmd.CommandText = $@"
SELECT zotero_key, cite_key, title, year, folder_rel_path
FROM items
WHERE zotero_key IN ({inClause})";
            for (int i = 0; i < chunkCount; i++)
            {
                cmd.Parameters.AddWithValue($"$k{i}", uniqueKeys[offset + i]);
            }

            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var key = r.GetString(0);
                var citeKey = r.IsDBNull(1) ? null : r.GetString(1);
                var title = r.IsDBNull(2) ? "" : r.GetString(2);
                int? year = r.IsDBNull(3) ? null : r.GetInt32(3);
                var folderRel = r.IsDBNull(4) ? "" : r.GetString(4);
                var folderPath = folderRel.Length > 0 ? SafeResolve(db, folderRel) ?? db.VaultRoot : db.VaultRoot;
                result[key] = new SearchHitMetadata(citeKey, title, year, folderPath);
            }
        }

        return result;
    }

    public static ItemDetailDto ShowItem(VaultDatabase db, string id)
    {
        var itemKey = ResolveItemKey(db, id);
        var (_, fullPaths) = LoadCollectionIndex(db);

        lock (db.SyncRoot)
        {
            string title = "", itemType = "journalArticle", creatorsJson = "[]", folderRel = "", syncState = "synced";
            string? citeKey = null, venue = null, doi = null, arxivId = null, url = null, abs = null, dateRaw = null, readStatus = null, primaryAtt = null, rawZoteroJson = null;
            int? year = null;
            bool starred = false;

            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = @"
SELECT item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url, abstract, cite_key, folder_rel_path, starred, read_status, primary_attachment_key, sync_state, raw_zotero_json
FROM items WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$k", itemKey);
                using var r = cmd.ExecuteReader();
                if (!r.Read()) throw new CliErrorException(4, $"Item not found: {id}");
                itemType = r.GetString(0);
                title = r.GetString(1);
                creatorsJson = r.IsDBNull(2) ? "[]" : r.GetString(2);
                year = r.IsDBNull(3) ? null : r.GetInt32(3);
                dateRaw = r.IsDBNull(4) ? null : r.GetString(4);
                venue = r.IsDBNull(5) ? null : r.GetString(5);
                doi = r.IsDBNull(6) ? null : r.GetString(6);
                arxivId = r.IsDBNull(7) ? null : r.GetString(7);
                url = r.IsDBNull(8) ? null : r.GetString(8);
                abs = r.IsDBNull(9) ? null : r.GetString(9);
                citeKey = r.IsDBNull(10) ? null : r.GetString(10);
                folderRel = r.IsDBNull(11) ? "" : r.GetString(11);
                starred = !r.IsDBNull(12) && r.GetInt32(12) != 0;
                readStatus = r.IsDBNull(13) ? null : r.GetString(13);
                primaryAtt = r.IsDBNull(14) ? null : r.GetString(14);
                syncState = r.IsDBNull(15) ? "synced" : r.GetString(15);
                rawZoteroJson = r.IsDBNull(16) ? null : r.GetString(16);
            }

            var collections = new List<string>();
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT collection_key FROM collection_items WHERE item_key = $k";
                cmd.Parameters.AddWithValue("$k", itemKey);
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    if (fullPaths.TryGetValue(r.GetString(0), out var p)) collections.Add(p);
                }
            }

            var tags = new List<string>();
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT tag_name FROM item_tags WHERE item_key = $k ORDER BY tag_name";
                cmd.Parameters.AddWithValue("$k", itemKey);
                using var r = cmd.ExecuteReader();
                while (r.Read()) tags.Add(r.GetString(0));
            }

            var attachments = new List<object>();
            string? pdfPath = null;
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = @"
SELECT zotero_key, filename, content_type, rel_path, size_bytes, page_count, local_state, title, url
FROM attachments WHERE parent_item_key = $k ORDER BY zotero_key";
                cmd.Parameters.AddWithValue("$k", itemKey);
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var ak = r.GetString(0);
                    var fn = r.IsDBNull(1) ? "" : r.GetString(1);
                    var ct = r.IsDBNull(2) ? "application/pdf" : r.GetString(2);
                    var rel = r.IsDBNull(3) ? "" : r.GetString(3);
                    string? absPath = null;
                    bool exists = false;
                    if (rel.Length > 0)
                    {
                        try
                        {
                            absPath = db.ResolveSafePath(rel);
                            exists = File.Exists(absPath);
                        }
                        catch { }
                    }
                    bool isPdf = string.Equals(ct, "application/pdf", StringComparison.OrdinalIgnoreCase)
                        || fn.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);
                    if (isPdf && exists && (pdfPath is null || ak == primaryAtt))
                    {
                        pdfPath = absPath;
                    }
                    attachments.Add(new
                    {
                        key = ak,
                        filename = fn,
                        content_type = ct,
                        path = absPath,
                        size_bytes = r.IsDBNull(4) ? (long?)null : r.GetInt64(4),
                        page_count = r.IsDBNull(5) ? (int?)null : r.GetInt32(5),
                        local_state = exists ? "present" : (r.IsDBNull(6) ? "missing" : r.GetString(6)),
                        title = r.IsDBNull(7) ? null : r.GetString(7),
                        url = r.IsDBNull(8) ? null : r.GetString(8),
                    });
                }
            }

            int noteCount = 0, annCount = 0;
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT COUNT(*) FROM notes WHERE parent_item_key = $k";
                cmd.Parameters.AddWithValue("$k", itemKey);
                noteCount = Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
            }
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT COUNT(*) FROM annotations WHERE parent_item_key = $k";
                cmd.Parameters.AddWithValue("$k", itemKey);
                annCount = Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
            }

            string? publisher = null, pages = null, volume = null, issue = null, place = null;
            if (!string.IsNullOrWhiteSpace(rawZoteroJson))
            {
                try
                {
                    using var rawDoc = JsonDocument.Parse(rawZoteroJson);
                    if (rawDoc.RootElement.ValueKind == JsonValueKind.Object)
                    {
                        static string? ReadRawField(JsonElement root, string name) =>
                            root.TryGetProperty(name, out var el) && el.ValueKind == JsonValueKind.String
                                ? NullIfBlank(el.GetString())
                                : null;

                        publisher = ReadRawField(rawDoc.RootElement, "publisher");
                        pages = ReadRawField(rawDoc.RootElement, "pages");
                        volume = ReadRawField(rawDoc.RootElement, "volume");
                        issue = ReadRawField(rawDoc.RootElement, "issue");
                        place = ReadRawField(rawDoc.RootElement, "place");
                    }
                }
                catch { }
            }

            var folderPath = folderRel.Length > 0 ? SafeResolve(db, folderRel) ?? db.VaultRoot : db.VaultRoot;
            return new ItemDetailDto(
                item_key: itemKey,
                cite_key: citeKey,
                title: title,
                item_type: itemType,
                year: year,
                date_raw: dateRaw,
                venue: venue,
                doi: doi,
                arxiv_id: arxivId,
                url: url,
                @abstract: abs,
                creators: ExtractCreatorNames(creatorsJson),
                folder_path: folderPath,
                pdf_path: pdfPath,
                deep_link: MakeDeepLink(itemKey, page: pdfPath is not null ? 1 : null, tab: pdfPath is not null ? "read" : null),
                starred: starred,
                read_status: readStatus,
                collections: collections,
                tags: tags,
                note_count: noteCount,
                annotation_count: annCount,
                attachments: attachments,
                sync_state: syncState,
                publisher: publisher,
                pages: pages,
                volume: volume,
                issue: issue,
                place: place);
        }
    }

    public static object ReadItem(
        VaultDatabase db,
        string idOrPath,
        string? pagesSpec,
        bool includeOutline,
        bool includeNotes,
        bool includeAnnotations,
        int maxChars)
    {
        string? itemKey = null;
        string? pdfPath = null;
        string? attKey = null;

        var expandedPath = VaultConfigStore.ExpandHome(idOrPath);
        bool looksLikePath = idOrPath.Contains('/') || idOrPath.Contains('\\')
            || idOrPath.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);
        if (looksLikePath && File.Exists(expandedPath))
        {
            pdfPath = Path.GetFullPath(expandedPath);
        }
        else if (idOrPath.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
        {
            throw new CliErrorException(4, $"PDF not found: {idOrPath}");
        }
        else
        {
            try
            {
                itemKey = ResolveItemKey(db, idOrPath);
            }
            catch (CliErrorException) when (looksLikePath && NormalizeArxivId(idOrPath) is null)
            {
                throw new CliErrorException(4, $"PDF not found: {idOrPath}");
            }

            attKey = db.GetPrimaryAttachmentKey(itemKey);
            if (!string.IsNullOrEmpty(attKey))
            {
                var rel = db.GetAttachmentRelPath(attKey);
                if (!string.IsNullOrEmpty(rel))
                {
                    var candidate = SafeResolve(db, rel)
                        ?? throw new CliErrorException(1, $"Attachment path for item {itemKey} escapes vault root: {rel}");
                    if (File.Exists(candidate)) pdfPath = candidate;
                }
            }
            if (pdfPath is null && !includeNotes && !includeAnnotations)
            {
                throw new CliErrorException(4, $"No local PDF found for item {itemKey}.");
            }
        }

        var resultPages = new List<object>();
        bool truncated = false;
        List<OutlineEntry>? outline = null;
        string? outlineSource = null;

        if (pdfPath is not null)
        {
            var allPages = PdfTextExtractor.ExtractPages(pdfPath);
            var selected = ParsePageRangeSpec(pagesSpec, allPages.Count);
            int remaining = maxChars > 0 ? maxChars : int.MaxValue;

            foreach (var pNum in selected)
            {
                if (remaining <= 0)
                {
                    truncated = true;
                    break;
                }
                var text = allPages[pNum - 1];
                if (text.Length > remaining)
                {
                    text = text[..remaining];
                    truncated = true;
                    remaining = 0;
                }
                else
                {
                    remaining -= text.Length;
                }
                resultPages.Add(new { page = pNum, text });
            }

            if (includeOutline)
            {
                var (entries, src) = PdfTextExtractor.ExtractOutline(pdfPath, allPages);
                outline = entries;
                outlineSource = src;
            }
        }

        var payload = new Dictionary<string, object?>
        {
            ["pages"] = resultPages,
            ["path"] = pdfPath,
            ["truncated"] = truncated,
        };
        if (itemKey is not null)
        {
            payload["deep_link"] = MakeDeepLink(itemKey, page: resultPages.Count > 0 ? 1 : null, tab: resultPages.Count > 0 ? "read" : null);
        }
        if (includeOutline)
        {
            payload["outline"] = outline ?? new List<OutlineEntry>();
            payload["outline_source"] = outlineSource ?? "none";
        }
        if (includeNotes && itemKey is not null)
        {
            payload["notes"] = ListNoteRows(db, itemKey);
        }
        if (includeAnnotations && itemKey is not null)
        {
            payload["annotations"] = ListItemAnnotations(db, itemKey);
        }
        return payload;
    }

    public static object GetNotes(VaultDatabase db, string id)
    {
        var itemKey = ResolveItemKey(db, id);
        var notes = ListNoteRows(db, itemKey);
        return new { item_key = itemKey, notes };
    }

    public static object SaveNoteForCli(VaultDatabase db, string id, string? noteKey, string markdown)
    {
        var itemKey = ResolveItemKey(db, id);
        var now = VaultDatabase.NowMs();
        var key = !string.IsNullOrWhiteSpace(noteKey) ? noteKey.Trim() : VaultDatabase.NewZoteroKey();
        var title = markdown.Split('\n').FirstOrDefault()?.TrimStart('#', ' ').Trim();
        if (string.IsNullOrEmpty(title)) title = "Note";

        lock (db.SyncRoot)
        {
            if (!string.IsNullOrWhiteSpace(noteKey))
            {
                using var check = db.Connection.CreateCommand();
                check.CommandText = "SELECT parent_item_key FROM notes WHERE zotero_key = $k";
                check.Parameters.AddWithValue("$k", key);
                var existingParent = check.ExecuteScalar() as string;
                if (existingParent is not null && !string.Equals(existingParent, itemKey, StringComparison.Ordinal))
                {
                    throw new CliErrorException(4, $"Note {key} does not belong to item {itemKey}.");
                }
            }

            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ($k, $pk, $ti, $md, 0, 'dirty', $t)
ON CONFLICT(zotero_key) DO UPDATE SET title = excluded.title, markdown = excluded.markdown, sync_state = 'dirty', updated_at = excluded.updated_at";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$pk", itemKey);
            cmd.Parameters.AddWithValue("$ti", title);
            cmd.Parameters.AddWithValue("$md", markdown);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.ExecuteNonQuery();
            db.RefreshFtsItem(null, itemKey);
        }

        return new
        {
            item_key = itemKey,
            note_key = key,
            updated_at = DateTimeOffset.FromUnixTimeMilliseconds(now).ToString("O"),
        };
    }

    public static object SetFirstNote(VaultDatabase db, string id, string markdown)
    {
        var itemKey = ResolveItemKey(db, id);
        string? existingKey = null;
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT zotero_key FROM notes WHERE parent_item_key = $pk ORDER BY updated_at ASC, zotero_key LIMIT 1";
            cmd.Parameters.AddWithValue("$pk", itemKey);
            existingKey = cmd.ExecuteScalar() as string;
        }
        return SaveNoteForCli(db, itemKey, existingKey, markdown);
    }

    public static object AppendNote(VaultDatabase db, string id, string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            throw new CliErrorException(2, "--text must not be empty.");
        }
        var itemKey = ResolveItemKey(db, id);
        string? existingKey = null;
        string existingMd = "";
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT zotero_key, markdown FROM notes WHERE parent_item_key = $pk ORDER BY updated_at ASC, zotero_key LIMIT 1";
            cmd.Parameters.AddWithValue("$pk", itemKey);
            using var r = cmd.ExecuteReader();
            if (r.Read())
            {
                existingKey = r.GetString(0);
                existingMd = r.IsDBNull(1) ? "" : r.GetString(1);
            }
        }
        var combined = string.IsNullOrEmpty(existingMd) ? text : existingMd.TrimEnd() + "\n\n" + text;
        return SaveNoteForCli(db, itemKey, existingKey, combined);
    }

    public static object DeleteNote(VaultDatabase db, string id, string noteKey)
    {
        var expectedItemKey = ResolveItemKey(db, id);
        var trimmed = (noteKey ?? "").Trim();
        if (trimmed.Length == 0) throw new CliErrorException(2, "Note key is required.");
        string? itemKey = null;
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT parent_item_key FROM notes WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", trimmed);
            itemKey = cmd.ExecuteScalar() as string;
        }
        if (itemKey is null) throw new CliErrorException(4, $"Note not found: {trimmed}");
        if (!string.Equals(itemKey, expectedItemKey, StringComparison.Ordinal))
        {
            throw new CliErrorException(4, $"Note {trimmed} does not belong to item {expectedItemKey}.");
        }
        db.DeleteEntity("notes", "note", trimmed);
        lock (db.SyncRoot) { db.RefreshFtsItem(null, itemKey); }
        return new { deleted = trimmed };
    }

    public static object ListAnnotationsForCli(VaultDatabase db, string id)
    {
        var itemKey = ResolveItemKey(db, id);
        return new { item_key = itemKey, annotations = ListItemAnnotations(db, itemKey) };
    }

    public static object AddAnnotation(VaultDatabase db, string id, int page1Based, string text, string? comment, string? color, bool toNote)
    {
        if (page1Based < 1) throw new CliErrorException(2, "--page must be >= 1.");
        if (string.IsNullOrWhiteSpace(text)) throw new CliErrorException(2, "--text is required.");
        var itemKey = ResolveItemKey(db, id);
        var attKey = db.GetPrimaryAttachmentKey(itemKey)
            ?? throw new CliErrorException(4, $"No PDF attachment found for item {itemKey}.");

        var relPath = db.GetAttachmentRelPath(attKey);
        var pdfPath = !string.IsNullOrEmpty(relPath) ? SafeResolve(db, relPath) : null;
        if (string.IsNullOrEmpty(pdfPath) || !File.Exists(pdfPath))
        {
            throw new CliErrorException(4, $"No local PDF found for item {itemKey}.");
        }

        var located = PdfQuoteLocator.Locate(pdfPath, page1Based, text);

        var key = VaultDatabase.NewZoteroKey();
        var now = VaultDatabase.NowMs();
        var pageIndex = located.PageIndex;
        var chosenColor = string.IsNullOrWhiteSpace(color) ? "#ffd400" : color.Trim();
        var posJson = JsonSerializer.Serialize(new { pageIndex, pageLabel = page1Based.ToString(), rects = located.Rects });
        var sortIndex = PdfQuoteLocator.BuildSortIndex(pageIndex, located.TextOffset, located.PageHeight, located.Rects);

        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO annotations (zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment, position_json, sort_index, version, sync_state, updated_at)
VALUES ($k, $ak, $pk, 'highlight', $co, $pi, $tx, $cm, $po, $si, 0, 'dirty', $t)";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$pk", itemKey);
            cmd.Parameters.AddWithValue("$co", chosenColor);
            cmd.Parameters.AddWithValue("$pi", pageIndex);
            cmd.Parameters.AddWithValue("$tx", text);
            cmd.Parameters.AddWithValue("$cm", (object?)comment ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$po", posJson);
            cmd.Parameters.AddWithValue("$si", sortIndex);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.ExecuteNonQuery();
            db.RefreshFtsItem(null, itemKey);
        }

        if (toNote)
        {
            var excerpt = $"> {text.Trim()} ([p.{page1Based}]({MakeDeepLink(itemKey, page: page1Based, annotationKey: key)}))";
            if (!string.IsNullOrWhiteSpace(comment)) excerpt += $"\n\n{comment.Trim()}";
            AppendNote(db, itemKey, excerpt);
        }

        return new
        {
            key,
            item_key = itemKey,
            attachment_key = attKey,
            page = page1Based,
            text,
            comment,
            color = chosenColor,
            rects = located.Rects,
        };
    }

    public static object UpdateAnnotation(VaultDatabase db, string id, string annKey, string? comment, string? color)
    {
        var expectedItemKey = ResolveItemKey(db, id);
        var trimmed = (annKey ?? "").Trim();
        if (trimmed.Length == 0) throw new CliErrorException(2, "Annotation key is required.");
        string? itemKey;
        lock (db.SyncRoot)
        {
            using (var sel = db.Connection.CreateCommand())
            {
                sel.CommandText = "SELECT parent_item_key FROM annotations WHERE zotero_key = $k";
                sel.Parameters.AddWithValue("$k", trimmed);
                itemKey = sel.ExecuteScalar() as string;
            }
            if (itemKey is null) throw new CliErrorException(4, $"Annotation not found: {trimmed}");
            if (!string.Equals(itemKey, expectedItemKey, StringComparison.Ordinal))
            {
                throw new CliErrorException(4, $"Annotation {trimmed} does not belong to item {expectedItemKey}.");
            }

            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
UPDATE annotations
SET color = COALESCE($c, color), comment = COALESCE($m, comment), sync_state = 'dirty', updated_at = $t
WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$c", (object?)color ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$m", (object?)comment ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.Parameters.AddWithValue("$k", trimmed);
            cmd.ExecuteNonQuery();
            db.RefreshFtsItem(null, itemKey);
        }
        return new { key = trimmed, updated = true };
    }

    public static object DeleteAnnotation(VaultDatabase db, string id, string annKey)
    {
        var expectedItemKey = ResolveItemKey(db, id);
        var trimmed = (annKey ?? "").Trim();
        if (trimmed.Length == 0) throw new CliErrorException(2, "Annotation key is required.");
        string? itemKey;
        lock (db.SyncRoot)
        {
            using var sel = db.Connection.CreateCommand();
            sel.CommandText = "SELECT parent_item_key FROM annotations WHERE zotero_key = $k";
            sel.Parameters.AddWithValue("$k", trimmed);
            itemKey = sel.ExecuteScalar() as string;
        }
        if (itemKey is null) throw new CliErrorException(4, $"Annotation not found: {trimmed}");
        if (!string.Equals(itemKey, expectedItemKey, StringComparison.Ordinal))
        {
            throw new CliErrorException(4, $"Annotation {trimmed} does not belong to item {expectedItemKey}.");
        }
        db.DeleteEntity("annotations", "annotation", trimmed);
        lock (db.SyncRoot) { db.RefreshFtsItem(null, itemKey); }
        return new { deleted = trimmed };
    }

    public static ItemDetailDto CreateItemFull(
        VaultDatabase db,
        string title,
        string itemType,
        List<string> authors,
        int? year,
        string? venue,
        string? doi,
        string? arxiv,
        string? url,
        string? abs,
        string? citeKey,
        List<string> cols,
        List<string> tags)
    {
        if (string.IsNullOrWhiteSpace(title))
        {
            throw new CliErrorException(2, "--title is required.");
        }

        // Validate collections exist before mutating
        var colKeys = cols.Select(c => ResolveCollectionKey(db, c)).Distinct(StringComparer.Ordinal).ToList();
        var key = VaultDatabase.NewZoteroKey();
        var now = VaultDatabase.NowMs();
        var creators = authors.Select(ParseCreatorName).ToList();
        var creatorsJson = JsonSerializer.Serialize(creators);
        var normDoi = NormalizeDoi(doi);
        var normArxiv = NormalizeArxivId(arxiv);
        var computedCiteKey = !string.IsNullOrWhiteSpace(citeKey) ? citeKey.Trim() : GenerateCiteKey(authors, year, title);

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, url, abstract, cite_key, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, $it, $ti, $cr, $yr, $ve, $doi, $ax, $ur, $ab, $ck, $fp, '{}', 0, 'dirty', $t, $t)";
                cmd.Parameters.AddWithValue("$k", key);
                cmd.Parameters.AddWithValue("$it", string.IsNullOrWhiteSpace(itemType) ? "journalArticle" : itemType.Trim());
                cmd.Parameters.AddWithValue("$ti", title.Trim());
                cmd.Parameters.AddWithValue("$cr", creatorsJson);
                cmd.Parameters.AddWithValue("$yr", (object?)year ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ve", (object?)NullIfBlank(venue) ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$doi", (object?)normDoi ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ax", (object?)normArxiv ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ur", (object?)NullIfBlank(url) ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ab", (object?)NullIfBlank(abs) ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ck", (object?)computedCiteKey ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$fp", $"library/{key}");
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }

            foreach (var ck in colKeys)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES ($ck, $ik)";
                cmd.Parameters.AddWithValue("$ck", ck);
                cmd.Parameters.AddWithValue("$ik", key);
                cmd.ExecuteNonQuery();
            }

            foreach (var t in tags.Where(x => !string.IsNullOrWhiteSpace(x)).Select(x => x.Trim()).Distinct(StringComparer.OrdinalIgnoreCase))
            {
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($n)";
                    cmd.Parameters.AddWithValue("$n", t);
                    cmd.ExecuteNonQuery();
                }
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $n, 0)";
                    cmd.Parameters.AddWithValue("$ik", key);
                    cmd.Parameters.AddWithValue("$n", t);
                    cmd.ExecuteNonQuery();
                }
            }

            db.RefreshFtsItem(tx, key);
            tx.Commit();
        }

        return ShowItem(db, key);
    }

    public static ItemDetailDto UpdateItem(
        VaultDatabase db,
        string id,
        string? title = null,
        string? venue = null,
        int? year = null,
        string? doi = null,
        string? arxiv = null,
        string? url = null,
        string? abs = null,
        string? citeKey = null,
        string? itemType = null,
        IReadOnlyList<string>? authors = null,
        string? dateRaw = null,
        string? publisher = null,
        string? pages = null,
        string? volume = null,
        string? issue = null,
        string? place = null,
        bool clearYear = false)
    {
        if (title is not null && string.IsNullOrWhiteSpace(title))
        {
            throw new CliErrorException(2, "--title cannot be empty.");
        }
        if (itemType is not null && string.IsNullOrWhiteSpace(itemType))
        {
            throw new CliErrorException(2, "--type cannot be empty.");
        }

        var itemKey = ResolveItemKey(db, id);
        lock (db.SyncRoot)
        {
            string? existingRawJson = null;
            bool hasRawBibUpdate = publisher is not null || pages is not null || volume is not null || issue is not null || place is not null;
            if (hasRawBibUpdate)
            {
                using var sel = db.Connection.CreateCommand();
                sel.CommandText = "SELECT raw_zotero_json FROM items WHERE zotero_key = $k";
                sel.Parameters.AddWithValue("$k", itemKey);
                existingRawJson = sel.ExecuteScalar() as string;
            }

            var updates = new List<string>();
            using var tx = db.Connection.BeginTransaction();
            using var cmd = db.Connection.CreateCommand();
            cmd.Transaction = tx;

            if (title is not null)
            {
                updates.Add("title = $ti");
                cmd.Parameters.AddWithValue("$ti", title.Trim());
            }
            if (itemType is not null)
            {
                updates.Add("item_type = $it");
                cmd.Parameters.AddWithValue("$it", itemType.Trim());
            }
            if (authors is { Count: > 0 })
            {
                var parsedCreators = authors
                    .Where(a => !string.IsNullOrWhiteSpace(a))
                    .Select(ParseCreatorName)
                    .ToList();
                updates.Add("creators_json = $cr");
                cmd.Parameters.AddWithValue("$cr", JsonSerializer.Serialize(parsedCreators));
            }
            if (clearYear)
            {
                updates.Add("year = NULL");
            }
            else if (year.HasValue)
            {
                updates.Add("year = $yr");
                cmd.Parameters.AddWithValue("$yr", year.Value > 0 ? (object)year.Value : DBNull.Value);
            }
            if (dateRaw is not null)
            {
                updates.Add("date_raw = $dr");
                cmd.Parameters.AddWithValue("$dr", (object?)NullIfBlank(dateRaw) ?? DBNull.Value);
            }
            if (venue is not null)
            {
                updates.Add("venue = $ve");
                cmd.Parameters.AddWithValue("$ve", (object?)NullIfBlank(venue) ?? DBNull.Value);
            }
            if (doi is not null)
            {
                updates.Add("doi = $doi");
                cmd.Parameters.AddWithValue("$doi", (object?)NormalizeDoi(doi) ?? DBNull.Value);
            }
            if (arxiv is not null)
            {
                updates.Add("arxiv_id = $ax");
                cmd.Parameters.AddWithValue("$ax", (object?)NormalizeArxivId(arxiv) ?? DBNull.Value);
            }
            if (url is not null)
            {
                updates.Add("url = $ur");
                cmd.Parameters.AddWithValue("$ur", (object?)NullIfBlank(url) ?? DBNull.Value);
            }
            if (abs is not null)
            {
                updates.Add("abstract = $ab");
                cmd.Parameters.AddWithValue("$ab", (object?)NullIfBlank(abs) ?? DBNull.Value);
            }
            if (citeKey is not null)
            {
                updates.Add("cite_key = $ck");
                cmd.Parameters.AddWithValue("$ck", (object?)NullIfBlank(citeKey) ?? DBNull.Value);
            }

            if (hasRawBibUpdate)
            {
                var rawPatch = new Dictionary<string, string>(StringComparer.Ordinal);
                if (publisher is not null) rawPatch["publisher"] = publisher;
                if (pages is not null) rawPatch["pages"] = pages;
                if (volume is not null) rawPatch["volume"] = volume;
                if (issue is not null) rawPatch["issue"] = issue;
                if (place is not null) rawPatch["place"] = place;

                using var patchDoc = JsonDocument.Parse(JsonSerializer.Serialize(rawPatch));
                var updatedRawJson = VaultDatabase.BuildRawBibJson(existingRawJson, patchDoc.RootElement);
                if (!string.Equals(updatedRawJson, existingRawJson ?? "{}", StringComparison.Ordinal))
                {
                    updates.Add("raw_zotero_json = $rz");
                    cmd.Parameters.AddWithValue("$rz", updatedRawJson);
                }
            }

            updates.Add("sync_state = 'dirty'");
            updates.Add("updated_at = $t");
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.Parameters.AddWithValue("$k", itemKey);
            cmd.CommandText = $"UPDATE items SET {string.Join(", ", updates)} WHERE zotero_key = $k";
            cmd.ExecuteNonQuery();
            db.RefreshFtsItem(tx, itemKey);
            tx.Commit();
        }
        return ShowItem(db, itemKey);
    }

    public static object OrganizeItem(
        VaultDatabase db,
        string id,
        List<string> addCols,
        List<string> rmCols,
        List<string> addTags,
        List<string> rmTags)
    {
        var itemKey = ResolveItemKey(db, id);
        var addColKeys = addCols.Select(c => ResolveCollectionKey(db, c)).ToList();
        var rmColKeys = rmCols.Select(c => ResolveCollectionKey(db, c)).ToList();
        bool changed = false;

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            foreach (var ck in addColKeys)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES ($ck, $ik)";
                cmd.Parameters.AddWithValue("$ck", ck);
                cmd.Parameters.AddWithValue("$ik", itemKey);
                if (cmd.ExecuteNonQuery() > 0) changed = true;
            }
            foreach (var ck in rmColKeys)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "DELETE FROM collection_items WHERE collection_key = $ck AND item_key = $ik";
                cmd.Parameters.AddWithValue("$ck", ck);
                cmd.Parameters.AddWithValue("$ik", itemKey);
                if (cmd.ExecuteNonQuery() > 0) changed = true;
            }
            foreach (var rawTag in addTags)
            {
                var t = rawTag.Trim();
                if (t.Length == 0) continue;
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($n)";
                    cmd.Parameters.AddWithValue("$n", t);
                    cmd.ExecuteNonQuery();
                }
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $n, 0)";
                    cmd.Parameters.AddWithValue("$ik", itemKey);
                    cmd.Parameters.AddWithValue("$n", t);
                    if (cmd.ExecuteNonQuery() > 0) changed = true;
                }
            }
            foreach (var rawTag in rmTags)
            {
                var t = rawTag.Trim();
                if (t.Length == 0) continue;
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "DELETE FROM item_tags WHERE item_key = $ik AND tag_name = $n COLLATE NOCASE";
                cmd.Parameters.AddWithValue("$ik", itemKey);
                cmd.Parameters.AddWithValue("$n", t);
                if (cmd.ExecuteNonQuery() > 0) changed = true;
            }

            if (changed)
            {
                using var upd = db.Connection.CreateCommand();
                upd.Transaction = tx;
                upd.CommandText = "UPDATE items SET sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                upd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                upd.Parameters.AddWithValue("$k", itemKey);
                upd.ExecuteNonQuery();
                db.RefreshFtsItem(tx, itemKey);
            }
            tx.Commit();
        }

        var (_, fullPaths) = LoadCollectionIndex(db);
        var colsNow = new List<string>();
        var tagsNow = new List<string>();
        lock (db.SyncRoot)
        {
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT collection_key FROM collection_items WHERE item_key = $k";
                cmd.Parameters.AddWithValue("$k", itemKey);
                using var r = cmd.ExecuteReader();
                while (r.Read()) if (fullPaths.TryGetValue(r.GetString(0), out var p)) colsNow.Add(p);
            }
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT tag_name FROM item_tags WHERE item_key = $k ORDER BY tag_name";
                cmd.Parameters.AddWithValue("$k", itemKey);
                using var r = cmd.ExecuteReader();
                while (r.Read()) tagsNow.Add(r.GetString(0));
            }
        }
        return new { item_key = itemKey, changed, collections = colsNow, tags = tagsNow };
    }

    public static List<(string ItemKey, string CiteKey, string Bibtex)> ExportBibTeX(VaultDatabase db, string? col, string? keysCsv)
    {
        using var conn = db.OpenReadConnection();

        HashSet<string>? allowed = null;
        if (!string.IsNullOrWhiteSpace(keysCsv))
        {
            allowed = new HashSet<string>(StringComparer.Ordinal);
            foreach (var raw in keysCsv.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                allowed.Add(ResolveItemKey(conn, raw));
            }
        }
        else if (!string.IsNullOrWhiteSpace(col))
        {
            allowed = CollectCollectionItemKeys(conn, ResolveCollectionKey(conn, col));
        }

        var entries = new List<(string ItemKey, string CiteKey, string Bibtex)>();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, url, cite_key
FROM items WHERE trashed_at IS NULL ORDER BY cite_key, zotero_key";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            var key = r.GetString(0);
            if (allowed is not null && !allowed.Contains(key)) continue;

            var itemType = r.IsDBNull(1) ? "article" : r.GetString(1);
            var title = r.IsDBNull(2) ? "" : r.GetString(2);
            var authors = ExtractCreatorNames(r.IsDBNull(3) ? "[]" : r.GetString(3));
            int? year = r.IsDBNull(4) ? null : r.GetInt32(4);
            var venue = r.IsDBNull(5) ? null : r.GetString(5);
            var doi = r.IsDBNull(6) ? null : r.GetString(6);
            var arxiv = r.IsDBNull(7) ? null : r.GetString(7);
            var url = r.IsDBNull(8) ? null : r.GetString(8);
            var citeKey = r.IsDBNull(9) || string.IsNullOrWhiteSpace(r.GetString(9))
                ? (GenerateCiteKey(authors, year, title) ?? key)
                : r.GetString(9);

            var bibType = itemType switch
            {
                "conferencePaper" => "inproceedings",
                "book" => "book",
                "journalArticle" => "article",
                _ => "misc",
            };

            var sb = new StringBuilder();
            sb.Append('@').Append(bibType).Append('{').Append(citeKey).AppendLine(",");
            sb.AppendLine($"  title = {{{title}}},");
            if (authors.Count > 0) sb.AppendLine($"  author = {{{string.Join(" and ", authors)}}},");
            if (year.HasValue) sb.AppendLine($"  year = {{{year.Value}}},");
            if (!string.IsNullOrWhiteSpace(venue))
            {
                var venueField = bibType == "inproceedings" ? "booktitle" : "journal";
                sb.AppendLine($"  {venueField} = {{{venue}}},");
            }
            if (!string.IsNullOrWhiteSpace(doi)) sb.AppendLine($"  doi = {{{doi}}},");
            if (!string.IsNullOrWhiteSpace(arxiv))
            {
                sb.AppendLine($"  eprint = {{{arxiv}}},");
                sb.AppendLine("  archivePrefix = {arXiv},");
            }
            if (!string.IsNullOrWhiteSpace(url)) sb.AppendLine($"  url = {{{url}}},");
            sb.AppendLine("}");
            entries.Add((key, citeKey, sb.ToString()));
        }
        return entries;
    }

    public static Task<object> IngestAsync(
        VaultDatabase db,
        string source,
        List<string> cols,
        List<string> tags,
        bool offline,
        bool dryRun,
        HttpClient http,
        CancellationToken ct) =>
        IngestAsync(db, source, cols, tags, offline, dryRun, http, hostValidator: null, maxPdfBytes: MaxIngestPdfBytes, ct: ct);

    public static async Task<object> IngestAsync(
        VaultDatabase db,
        string source,
        List<string> cols,
        List<string> tags,
        bool offline,
        bool dryRun,
        HttpClient http,
        IngestPublicHostValidator? hostValidator,
        long maxPdfBytes = MaxIngestPdfBytes,
        CancellationToken ct = default)
    {
        var trimmed = (source ?? "").Trim();
        if (trimmed.Length == 0) throw new CliErrorException(2, "Ingest source is required.");

        // Validate target collections upfront
        foreach (var c in cols) ResolveCollectionKey(db, c);

        var expanded = VaultConfigStore.ExpandHome(trimmed);
        if (File.Exists(expanded) && expanded.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
        {
            var fullPath = Path.GetFullPath(expanded);
            if (!VaultDatabase.HasPdfMagicHeader(fullPath))
            {
                throw new CliErrorException(2, $"Not a valid PDF file (missing %PDF- header): {fullPath}");
            }
            var title = Path.GetFileNameWithoutExtension(expanded).Replace('_', ' ').Trim();
            if (dryRun) return new { dry_run = true, source = trimmed, title, pdf = fullPath };

            var created = CreateItemFull(db, title, "journalArticle", new(), null, null, null, null, null, null, null, cols, tags);
            var itemKey = created.item_key;
            var attKey = db.ImportLocalPdf(itemKey, fullPath);
            return new IngestResultDto
            {
                item_key = itemKey,
                attachment_key = attKey,
                title = title,
                deduplicated = false,
            };
        }

        if (offline)
        {
            throw new CliErrorException(5, "Cannot fetch remote metadata in --offline mode.");
        }

        var validator = hostValidator ?? IngestPublicHostValidator.Live;
        var doi = NormalizeDoi(trimmed);
        var arxivId = NormalizeArxivId(trimmed);

        if (doi is not null && arxivId is null)
        {
            return await IngestDoiAsync(db, trimmed, doi, pdfHint: null, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
        }

        if (arxivId is not null)
        {
            return await IngestArxivAsync(db, trimmed, arxivId, pdfHint: null, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
        }

        if (TryParseHttpUri(trimmed, out var remoteUri))
        {
            return await IngestGenericUrlAsync(db, trimmed, remoteUri, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
        }

        throw new CliErrorException(2, $"Unrecognized ingest source (expected arXiv ID, DOI, URL, or local .pdf path): {trimmed}");
    }

    private static async Task<object> IngestDoiAsync(
        VaultDatabase db,
        string rawSource,
        string doi,
        Uri? pdfHint,
        List<string> cols,
        List<string> tags,
        bool dryRun,
        HttpClient http,
        IngestPublicHostValidator validator,
        long maxPdfBytes,
        CancellationToken ct)
    {
        var existing = FindItemByDoi(db, doi);
        if (existing is not null)
        {
            return new IngestResultDto
            {
                item_key = existing,
                doi = doi,
                deduplicated = true,
            };
        }

        var meta = await FetchCrossrefMetadataAsync(http, doi, ct);
        if (dryRun)
        {
            return new { dry_run = true, source = rawSource, doi, meta.Title, meta.Year, meta.Venue, meta.Authors };
        }

        var created = CreateItemFull(db, meta.Title, meta.ItemType, meta.Authors, meta.Year, meta.Venue, doi, null, meta.Url ?? $"https://doi.org/{doi}", meta.Abstract, null, cols, tags);
        var itemKey = created.item_key;
        string? attKey = null;
        var warnings = new List<string>();
        if (pdfHint is not null)
        {
            var (importedKey, pdfWarning) = await TryDownloadAndImportPdfAsync(
                db, itemKey, pdfHint, $"doi:{doi}", http, validator, maxPdfBytes, ct);
            attKey = importedKey;
            if (pdfWarning is not null) warnings.Add(pdfWarning);
        }

        return new IngestResultDto
        {
            item_key = itemKey,
            attachment_key = attKey,
            doi = doi,
            title = meta.Title,
            deduplicated = false,
            warnings = warnings,
        };
    }

    private static async Task<object> IngestArxivAsync(
        VaultDatabase db,
        string rawSource,
        string arxivId,
        Uri? pdfHint,
        List<string> cols,
        List<string> tags,
        bool dryRun,
        HttpClient http,
        IngestPublicHostValidator validator,
        long maxPdfBytes,
        CancellationToken ct)
    {
        var existing = FindItemByArxiv(db, arxivId);
        if (existing is not null)
        {
            return new IngestResultDto
            {
                item_key = existing,
                arxiv_id = arxivId,
                deduplicated = true,
            };
        }

        var meta = await FetchArxivMetadataAsync(http, arxivId, ct);
        if (dryRun)
        {
            return new { dry_run = true, source = rawSource, arxiv_id = arxivId, meta.Title, meta.Year, meta.Authors };
        }

        var created = CreateItemFull(db, meta.Title, "preprint", meta.Authors, meta.Year, "arXiv", null, arxivId, $"https://arxiv.org/abs/{arxivId}", meta.Abstract, null, cols, tags);
        var itemKey = created.item_key;
        var pdfUri = pdfHint ?? new Uri($"https://arxiv.org/pdf/{arxivId}.pdf");
        var (attKey, warning) = await TryDownloadAndImportPdfAsync(
            db, itemKey, pdfUri, $"arXiv:{arxivId}", http, validator, maxPdfBytes, ct);

        var warnings = new List<string>();
        if (warning is not null) warnings.Add(warning);

        return new IngestResultDto
        {
            item_key = itemKey,
            attachment_key = attKey,
            arxiv_id = arxivId,
            title = meta.Title,
            deduplicated = false,
            warnings = warnings,
        };
    }

    private static async Task<object> IngestGenericUrlAsync(
        VaultDatabase db,
        string rawSource,
        Uri initialUri,
        List<string> cols,
        List<string> tags,
        bool dryRun,
        HttpClient http,
        IngestPublicHostValidator validator,
        long maxPdfBytes,
        CancellationToken ct)
    {
        validator.Validate(initialUri);

        using var fetched = await SendValidatedAsync(
            http,
            initialUri,
            accept: "text/html,application/xhtml+xml,application/pdf;q=0.9,*/*;q=0.8",
            validator: validator,
            ct: ct);

        var finalUri = fetched.FinalUri;
        var response = fetched.Response;
        if (!response.IsSuccessStatusCode)
        {
            throw new CliErrorException(5, $"HTTP {(int)response.StatusCode} from {finalUri.AbsoluteUri}");
        }

        // Check if redirect landed on a canonical arXiv or DOI URL
        var redirectedArxiv = NormalizeArxivId(finalUri.AbsoluteUri);
        if (redirectedArxiv is not null)
        {
            return await IngestArxivAsync(db, rawSource, redirectedArxiv, pdfHint: null, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
        }
        var redirectedDoi = NormalizeDoi(finalUri.AbsoluteUri);
        if (redirectedDoi is not null)
        {
            return await IngestDoiAsync(db, rawSource, redirectedDoi, pdfHint: null, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
        }

        var mediaType = response.Content.Headers.ContentType?.MediaType ?? "";
        bool isPdfContentType = mediaType.Equals("application/pdf", StringComparison.OrdinalIgnoreCase)
            || mediaType.Equals("application/x-pdf", StringComparison.OrdinalIgnoreCase);

        if (isPdfContentType)
        {
            var title = InferTitleFromUri(finalUri);
            if (dryRun)
            {
                return new { dry_run = true, source = rawSource, url = finalUri.AbsoluteUri, Title = title, pdf_url = finalUri.AbsoluteUri };
            }

            var created = CreateItemFull(db, title, "document", new(), null, null, null, null, finalUri.AbsoluteUri, null, null, cols, tags);
            var itemKey = created.item_key;
            var warnings = new List<string>();
            string? attKey = null;
            var tmpPdf = CreateTempPdfPath("url");
            try
            {
                await StreamResponseToValidatedPdfFileAsync(response, finalUri, tmpPdf, maxPdfBytes, ct);
                attKey = db.ImportLocalPdf(itemKey, tmpPdf);
            }
            catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
            {
                warnings.Add($"PDF download/import failed for {finalUri.AbsoluteUri}: {ex.Message}");
            }
            finally
            {
                TryDeleteFile(tmpPdf);
            }

            return new IngestResultDto
            {
                item_key = itemKey,
                attachment_key = attKey,
                url = finalUri.AbsoluteUri,
                title = title,
                deduplicated = false,
                warnings = warnings,
            };
        }

        // Non-PDF response: read bounded HTML (up to 5 MiB) and sniff for %PDF- magic bytes
        var rawBytes = await ReadBoundedBytesAsync(response, MaxIngestHtmlBytes, ct);
        if (StartsWithPdfMagic(rawBytes))
        {
            var title = InferTitleFromUri(finalUri);
            if (dryRun)
            {
                return new { dry_run = true, source = rawSource, url = finalUri.AbsoluteUri, Title = title, pdf_url = finalUri.AbsoluteUri };
            }

            var created = CreateItemFull(db, title, "document", new(), null, null, null, null, finalUri.AbsoluteUri, null, null, cols, tags);
            var itemKey = created.item_key;
            var tmpPdf = CreateTempPdfPath("url");
            try
            {
                await File.WriteAllBytesAsync(tmpPdf, rawBytes, ct);
                var attKey = db.ImportLocalPdf(itemKey, tmpPdf);
                return new IngestResultDto
                {
                    item_key = itemKey,
                    attachment_key = attKey,
                    url = finalUri.AbsoluteUri,
                    title = title,
                    deduplicated = false,
                };
            }
            finally
            {
                TryDeleteFile(tmpPdf);
            }
        }

        var html = Encoding.UTF8.GetString(rawBytes);
        var page = ParseHtmlMetadata(html, finalUri);

        // Handoff to embedded arXiv ID or DOI if present in HTML metadata
        if (page.ArxivId is not null)
        {
            try
            {
                return await IngestArxivAsync(db, rawSource, page.ArxivId, page.PdfUri, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
            }
            catch (CliErrorException)
            {
                // Fall back to HTML metadata if upstream arXiv lookup fails
            }
        }

        if (page.Doi is not null)
        {
            try
            {
                return await IngestDoiAsync(db, rawSource, page.Doi, page.PdfUri, cols, tags, dryRun, http, validator, maxPdfBytes, ct);
            }
            catch (CliErrorException)
            {
                // Fall back to HTML metadata if upstream Crossref lookup fails
            }
        }

        var resolvedTitle = page.Title ?? InferTitleFromUri(finalUri);
        if (dryRun)
        {
            return new
            {
                dry_run = true,
                source = rawSource,
                url = finalUri.AbsoluteUri,
                Title = resolvedTitle,
                page.Year,
                page.Venue,
                page.Authors,
                pdf_url = page.PdfUri?.AbsoluteUri,
            };
        }

        var itemType = !string.IsNullOrWhiteSpace(page.Venue) ? "journalArticle" : "webpage";
        var itemCreated = CreateItemFull(
            db,
            resolvedTitle,
            itemType,
            page.Authors,
            page.Year,
            page.Venue,
            page.Doi,
            page.ArxivId,
            finalUri.AbsoluteUri,
            page.Abstract,
            null,
            cols,
            tags);

        string? attachedKey = null;
        var pageWarnings = new List<string>();
        if (page.PdfUri is not null)
        {
            var (importedKey, pdfWarning) = await TryDownloadAndImportPdfAsync(
                db, itemCreated.item_key, page.PdfUri, finalUri.AbsoluteUri, http, validator, maxPdfBytes, ct);
            attachedKey = importedKey;
            if (pdfWarning is not null) pageWarnings.Add(pdfWarning);
        }

        return new IngestResultDto
        {
            item_key = itemCreated.item_key,
            attachment_key = attachedKey,
            url = finalUri.AbsoluteUri,
            title = resolvedTitle,
            deduplicated = false,
            warnings = pageWarnings,
        };
    }

    private sealed class ValidatedHttpResult : IDisposable
    {
        public HttpResponseMessage Response { get; }
        public Uri FinalUri { get; }

        public ValidatedHttpResult(HttpResponseMessage response, Uri finalUri)
        {
            Response = response;
            FinalUri = finalUri;
        }

        public void Dispose() => Response.Dispose();
    }

    private static async Task<ValidatedHttpResult> SendValidatedAsync(
        HttpClient http,
        Uri initialUri,
        string accept,
        IngestPublicHostValidator validator,
        CancellationToken ct)
    {
        var currentUri = initialUri;
        for (int hop = 0; hop <= MaxIngestRedirects; hop++)
        {
            validator.Validate(currentUri);

            using var request = new HttpRequestMessage(HttpMethod.Get, currentUri);
            request.Headers.TryAddWithoutValidation("Accept", accept);

            HttpResponseMessage response;
            try
            {
                response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
            }
            catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
            {
                throw new CliErrorException(5, $"Failed to reach {currentUri.AbsoluteUri}: {ex.Message}", ex);
            }

            if (IsRedirectStatus(response.StatusCode))
            {
                var location = response.Headers.Location;
                if (location is null && response.Headers.TryGetValues("Location", out var values))
                {
                    var rawLoc = values.FirstOrDefault()?.Trim();
                    if (!string.IsNullOrEmpty(rawLoc))
                    {
                        Uri.TryCreate(rawLoc, UriKind.RelativeOrAbsolute, out location);
                    }
                }
                response.Dispose();

                if (location is null)
                {
                    throw new CliErrorException(5, $"Redirect response without Location header from {currentUri.AbsoluteUri}");
                }

                var nextUri = location.IsAbsoluteUri ? location : new Uri(currentUri, location);
                validator.Validate(nextUri);

                if (hop == MaxIngestRedirects)
                {
                    throw new CliErrorException(5, $"Too many redirects requesting {initialUri.AbsoluteUri}");
                }

                currentUri = nextUri;
                continue;
            }

            return new ValidatedHttpResult(response, currentUri);
        }

        throw new CliErrorException(5, $"Too many redirects requesting {initialUri.AbsoluteUri}");
    }

    private static bool IsRedirectStatus(HttpStatusCode statusCode) =>
        statusCode is HttpStatusCode.MovedPermanently
            or HttpStatusCode.Found
            or HttpStatusCode.SeeOther
            or HttpStatusCode.TemporaryRedirect
            or HttpStatusCode.PermanentRedirect;

    private static async Task<(string? AttachmentKey, string? Warning)> TryDownloadAndImportPdfAsync(
        VaultDatabase db,
        string itemKey,
        Uri pdfUri,
        string label,
        HttpClient http,
        IngestPublicHostValidator validator,
        long maxPdfBytes,
        CancellationToken ct)
    {
        var tmpPdf = CreateTempPdfPath(label);
        try
        {
            await DownloadValidatedPdfToTempFileAsync(http, pdfUri, tmpPdf, maxPdfBytes, validator, ct);
            var attKey = db.ImportLocalPdf(itemKey, tmpPdf);
            return (attKey, null);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
        {
            return (null, $"PDF download/import failed for {label}: {ex.Message}");
        }
        finally
        {
            TryDeleteFile(tmpPdf);
        }
    }

    internal static async Task DownloadValidatedPdfToTempFileAsync(
        HttpClient http,
        Uri pdfUri,
        string destinationTempPath,
        long maxPdfBytes,
        IngestPublicHostValidator validator,
        CancellationToken ct)
    {
        using var fetched = await SendValidatedAsync(
            http,
            pdfUri,
            accept: "application/pdf,*/*;q=0.8",
            validator: validator,
            ct: ct);

        if (!fetched.Response.IsSuccessStatusCode)
        {
            throw new CliErrorException(5, $"HTTP {(int)fetched.Response.StatusCode} from {fetched.FinalUri.AbsoluteUri}");
        }

        await StreamResponseToValidatedPdfFileAsync(fetched.Response, fetched.FinalUri, destinationTempPath, maxPdfBytes, ct);
    }

    private static async Task StreamResponseToValidatedPdfFileAsync(
        HttpResponseMessage response,
        Uri sourceUri,
        string destinationTempPath,
        long maxPdfBytes,
        CancellationToken ct)
    {
        var contentLength = response.Content.Headers.ContentLength;
        if (contentLength.HasValue && contentLength.Value > maxPdfBytes)
        {
            throw new CliErrorException(5, $"PDF response is {contentLength.Value} bytes, exceeding the {maxPdfBytes} byte limit.");
        }

        try
        {
            await using var networkStream = await response.Content.ReadAsStreamAsync(ct);
            await using (var fileStream = new FileStream(
                destinationTempPath,
                FileMode.Create,
                FileAccess.Write,
                FileShare.None,
                bufferSize: 81920,
                useAsync: true))
            {
                var buffer = new byte[81920];
                long totalBytes = 0;
                var header = new byte[5];
                int headerBytesRead = 0;

                while (true)
                {
                    int read = await networkStream.ReadAsync(buffer.AsMemory(0, buffer.Length), ct);
                    if (read == 0) break;

                    if (headerBytesRead < header.Length)
                    {
                        int toCopy = Math.Min(header.Length - headerBytesRead, read);
                        Buffer.BlockCopy(buffer, 0, header, headerBytesRead, toCopy);
                        headerBytesRead += toCopy;
                        if (headerBytesRead == header.Length && !StartsWithPdfMagic(header))
                        {
                            throw new CliErrorException(5, $"Downloaded content from {sourceUri.AbsoluteUri} is not a valid PDF (missing %PDF- header).");
                        }
                    }

                    totalBytes += read;
                    if (totalBytes > maxPdfBytes)
                    {
                        throw new CliErrorException(5, $"PDF response exceeded the {maxPdfBytes} byte limit.");
                    }

                    await fileStream.WriteAsync(buffer.AsMemory(0, read), ct);
                }

                if (headerBytesRead < header.Length || !StartsWithPdfMagic(header))
                {
                    throw new CliErrorException(5, $"Downloaded content from {sourceUri.AbsoluteUri} is not a valid PDF (missing %PDF- header).");
                }
            }
        }
        catch
        {
            TryDeleteFile(destinationTempPath);
            throw;
        }
    }

    private static async Task<byte[]> ReadBoundedBytesAsync(HttpResponseMessage response, long maxBytes, CancellationToken ct)
    {
        var contentLength = response.Content.Headers.ContentLength;
        if (contentLength.HasValue && contentLength.Value > maxBytes)
        {
            throw new CliErrorException(5, $"Response is {contentLength.Value} bytes, exceeding the {maxBytes} byte limit.");
        }

        await using var stream = await response.Content.ReadAsStreamAsync(ct);
        using var ms = new MemoryStream();
        var buffer = new byte[16384];
        long total = 0;
        while (true)
        {
            int read = await stream.ReadAsync(buffer.AsMemory(0, buffer.Length), ct);
            if (read == 0) break;
            total += read;
            if (total > maxBytes)
            {
                throw new CliErrorException(5, $"Response exceeded the {maxBytes} byte limit.");
            }
            ms.Write(buffer, 0, read);
        }
        return ms.ToArray();
    }

    private static bool StartsWithPdfMagic(ReadOnlySpan<byte> bytes) =>
        bytes.Length >= 5
        && bytes[0] == (byte)'%'
        && bytes[1] == (byte)'P'
        && bytes[2] == (byte)'D'
        && bytes[3] == (byte)'F'
        && bytes[4] == (byte)'-';

    private static bool TryParseHttpUri(string raw, out Uri uri)
    {
        if (Uri.TryCreate(raw, UriKind.Absolute, out var parsed)
            && (parsed.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                || parsed.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
        {
            uri = parsed;
            return true;
        }
        uri = null!;
        return false;
    }

    private static string InferTitleFromUri(Uri uri)
    {
        var lastSegment = uri.Segments.Length > 0 ? uri.Segments[^1].Trim('/') : "";
        if (!string.IsNullOrWhiteSpace(lastSegment))
        {
            var decoded = Uri.UnescapeDataString(lastSegment);
            var stem = Path.GetFileNameWithoutExtension(decoded).Replace('_', ' ').Replace('-', ' ').Trim();
            if (!string.IsNullOrWhiteSpace(stem)) return stem;
        }
        return uri.AbsoluteUri;
    }

    private static string CreateTempPdfPath(string label)
    {
        var safeLabel = new string(label.Select(c => char.IsLetterOrDigit(c) || c is '.' or '-' ? c : '_').ToArray());
        if (safeLabel.Length > 40) safeLabel = safeLabel[..40];
        return Path.Combine(Path.GetTempPath(), $"quillore-{safeLabel}-{Guid.NewGuid():N}.pdf");
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch { }
    }

    private sealed record HtmlPageMeta(
        string? Title,
        List<string> Authors,
        int? Year,
        string? Venue,
        string? Abstract,
        string? Doi,
        string? ArxivId,
        Uri? PdfUri);

    private static HtmlPageMeta ParseHtmlMetadata(string html, Uri baseUri)
    {
        string? htmlTitle = null;
        var titleMatch = HtmlTitleRegex.Match(html);
        if (titleMatch.Success)
        {
            htmlTitle = NullIfBlank(CollapseWs(WebUtility.HtmlDecode(titleMatch.Groups[1].Value)));
        }

        string? citationTitle = null;
        string? dcTitle = null;
        string? ogTitle = null;
        var citationAuthors = new List<string>();
        var dcCreators = new List<string>();
        string? pubDate = null;
        string? citDate = null;
        string? dcDate = null;
        string? rawDoi = null;
        string? rawArxiv = null;
        string? dcIdentifier = null;
        string? rawPdfUrl = null;
        string? journalTitle = null;
        string? conferenceTitle = null;
        string? citAbstract = null;
        string? dcDescription = null;

        foreach (Match tagMatch in HtmlMetaTagRegex.Matches(html))
        {
            var attrs = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (Match attrMatch in HtmlAttrRegex.Matches(tagMatch.Value))
            {
                var k = attrMatch.Groups[1].Value;
                var v = attrMatch.Groups[2].Success ? attrMatch.Groups[2].Value
                    : attrMatch.Groups[3].Success ? attrMatch.Groups[3].Value
                    : attrMatch.Groups[4].Value;
                attrs[k] = v;
            }

            var key = (attrs.TryGetValue("name", out var n) ? n
                : attrs.TryGetValue("property", out var p) ? p
                : attrs.TryGetValue("itemprop", out var ip) ? ip
                : "").Trim().ToLowerInvariant();
            if (key.Length == 0 || !attrs.TryGetValue("content", out var rawContent)) continue;

            var decoded = CollapseWs(WebUtility.HtmlDecode(rawContent));
            if (decoded.Length == 0) continue;

            switch (key)
            {
                case "citation_title":
                    citationTitle ??= decoded;
                    break;
                case "citation_author":
                case "citation_authors":
                    citationAuthors.Add(decoded);
                    break;
                case "citation_publication_date":
                    pubDate ??= decoded;
                    break;
                case "citation_date":
                    citDate ??= decoded;
                    break;
                case "citation_doi":
                    rawDoi ??= decoded;
                    break;
                case "citation_arxiv_id":
                    rawArxiv ??= decoded;
                    break;
                case "citation_pdf_url":
                    rawPdfUrl ??= WebUtility.HtmlDecode(rawContent).Trim();
                    break;
                case "citation_journal_title":
                    journalTitle ??= decoded;
                    break;
                case "citation_conference_title":
                    conferenceTitle ??= decoded;
                    break;
                case "citation_abstract":
                    citAbstract ??= decoded;
                    break;
                case "dc.title":
                case "dcterms.title":
                    dcTitle ??= decoded;
                    break;
                case "dc.creator":
                case "dcterms.creator":
                    dcCreators.Add(decoded);
                    break;
                case "dc.date":
                case "dcterms.date":
                case "dc.date.issued":
                    dcDate ??= decoded;
                    break;
                case "dc.identifier":
                case "dcterms.identifier":
                    dcIdentifier ??= decoded;
                    break;
                case "dc.description":
                case "dcterms.description":
                case "dcterms.abstract":
                    dcDescription ??= decoded;
                    break;
                case "og:title":
                    ogTitle ??= decoded;
                    break;
            }
        }

        string? resolvedArxiv = NormalizeArxivId(rawArxiv)
            ?? NormalizeArxivId(rawDoi)
            ?? NormalizeArxivId(dcIdentifier);

        string? resolvedDoi = null;
        if (resolvedArxiv is null)
        {
            resolvedDoi = NormalizeDoi(rawDoi) ?? NormalizeDoi(dcIdentifier);
        }

        int? year = null;
        var rawDate = pubDate ?? citDate ?? dcDate;
        if (!string.IsNullOrWhiteSpace(rawDate))
        {
            var ym = YearRegex.Match(rawDate);
            if (ym.Success && int.TryParse(ym.Groups[1].Value, out var parsedYear))
            {
                year = parsedYear;
            }
        }

        Uri? pdfUri = null;
        if (!string.IsNullOrWhiteSpace(rawPdfUrl))
        {
            if (Uri.TryCreate(baseUri, rawPdfUrl, out var candidatePdf)
                && (candidatePdf.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                    || candidatePdf.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
            {
                pdfUri = candidatePdf;
            }
        }

        var title = citationTitle ?? dcTitle ?? ogTitle ?? htmlTitle;
        var authors = citationAuthors.Count > 0 ? citationAuthors : dcCreators;
        var venue = journalTitle ?? conferenceTitle;
        var abs = citAbstract ?? dcDescription;

        return new HtmlPageMeta(title, authors, year, venue, abs, resolvedDoi, resolvedArxiv, pdfUri);
    }

    public static DoctorReportDto Doctor(VaultDatabase db, OnnxSearchService searchService)
    {
        var issues = new List<string>();
        string integrity = "unknown";
        int itemCount = 0;

        lock (db.SyncRoot)
        {
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "PRAGMA integrity_check";
                integrity = cmd.ExecuteScalar()?.ToString() ?? "unknown";
                if (!string.Equals(integrity, "ok", StringComparison.OrdinalIgnoreCase))
                {
                    issues.Add($"SQLite integrity_check returned: {integrity}");
                }
            }
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT COUNT(*) FROM items WHERE trashed_at IS NULL";
                itemCount = Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
            }
        }

        var idxStats = searchService.GetIndexStatus(db);
        var modelStatus = searchService.GetModelStatus();

        return new DoctorReportDto(
            ok: issues.Count == 0,
            vault_root: db.VaultRoot,
            db_path: db.DbPath,
            sqlite_integrity: integrity,
            item_count: itemCount,
            attachments: new DoctorAttachmentsDto(
                total: idxStats.totalAttachments,
                local_pdfs: idxStats.totalLocalPdfs,
                indexed: idxStats.indexedAttachments,
                stale: idxStats.staleAttachments,
                total_chunks: idxStats.totalChunks),
            model: new DoctorModelDto(
                installed: modelStatus.installed,
                embedder_id: modelStatus.embedderID,
                accelerator: modelStatus.acceleratorLabel,
                path: modelStatus.path),
            issues: issues);
    }

    // ---- Internal helpers ----

    private sealed record CollectionRow(string Key, string? ParentKey, string Name);
    internal sealed record RemoteMeta(string Title, string ItemType, List<string> Authors, int? Year, string? Venue, string? Url, string? Abstract);

    internal static async Task<RemoteMeta> FetchArxivMetadataAsync(HttpClient http, string arxivId, CancellationToken ct)
    {
        string xml;
        try
        {
            xml = await http.GetStringAsync($"https://export.arxiv.org/api/query?id_list={Uri.EscapeDataString(arxivId)}", ct);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
        {
            throw new CliErrorException(5, $"Failed to reach arXiv API: {ex.Message}", ex);
        }

        var doc = XDocument.Parse(xml);
        XNamespace atom = "http://www.w3.org/2005/Atom";
        var entry = doc.Descendants(atom + "entry").FirstOrDefault()
            ?? throw new CliErrorException(4, $"arXiv entry not found: {arxivId}");

        var title = CollapseWs(entry.Element(atom + "title")?.Value ?? arxivId);
        var abs = CollapseWs(entry.Element(atom + "summary")?.Value ?? "");
        var authors = entry.Elements(atom + "author")
            .Select(a => CollapseWs(a.Element(atom + "name")?.Value ?? ""))
            .Where(n => n.Length > 0)
            .ToList();
        int? year = null;
        var pub = entry.Element(atom + "published")?.Value;
        if (DateTimeOffset.TryParse(pub, out var dt)) year = dt.Year;

        return new RemoteMeta(title, "preprint", authors, year, "arXiv", $"https://arxiv.org/abs/{arxivId}", abs);
    }

    internal static async Task<RemoteMeta> FetchCrossrefMetadataAsync(HttpClient http, string doi, CancellationToken ct)
    {
        string json;
        try
        {
            json = await http.GetStringAsync($"https://api.crossref.org/works/{Uri.EscapeDataString(doi)}", ct);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
        {
            throw new CliErrorException(5, $"Failed to reach Crossref API: {ex.Message}", ex);
        }

        using var doc = JsonDocument.Parse(json);
        var msg = doc.RootElement.GetProperty("message");
        var title = msg.TryGetProperty("title", out var tArr) && tArr.ValueKind == JsonValueKind.Array && tArr.GetArrayLength() > 0
            ? (tArr[0].GetString() ?? doi)
            : doi;
        var authors = new List<string>();
        if (msg.TryGetProperty("author", out var aArr) && aArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var a in aArr.EnumerateArray())
            {
                var given = a.TryGetProperty("given", out var g) ? g.GetString() ?? "" : "";
                var family = a.TryGetProperty("family", out var f) ? f.GetString() ?? "" : "";
                var full = $"{given} {family}".Trim();
                if (full.Length > 0) authors.Add(full);
            }
        }
        int? year = null;
        if (msg.TryGetProperty("published", out var pub) && pub.TryGetProperty("date-parts", out var dp)
            && dp.ValueKind == JsonValueKind.Array && dp.GetArrayLength() > 0
            && dp[0].ValueKind == JsonValueKind.Array && dp[0].GetArrayLength() > 0)
        {
            if (dp[0][0].TryGetInt32(out var y)) year = y;
        }
        string? venue = null;
        if (msg.TryGetProperty("container-title", out var ctArr) && ctArr.ValueKind == JsonValueKind.Array && ctArr.GetArrayLength() > 0)
        {
            venue = ctArr[0].GetString();
        }
        string? url = msg.TryGetProperty("URL", out var u) ? u.GetString() : null;
        string? abs = msg.TryGetProperty("abstract", out var ab) ? Regex.Replace(ab.GetString() ?? "", "<[^>]+>", " ").Trim() : null;
        string rawType = msg.TryGetProperty("type", out var ty) ? ty.GetString() ?? "" : "";
        string itemType = rawType.Contains("proceedings", StringComparison.OrdinalIgnoreCase) ? "conferencePaper" : "journalArticle";
        return new RemoteMeta(title, itemType, authors, year, venue, url, NullIfBlank(abs));
    }

    private static string? FindItemByArxiv(VaultDatabase db, string normArxiv)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT zotero_key, arxiv_id FROM items WHERE trashed_at IS NULL AND arxiv_id IS NOT NULL";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (string.Equals(NormalizeArxivId(r.GetString(1)), normArxiv, StringComparison.OrdinalIgnoreCase))
                    return r.GetString(0);
            }
        }
        return null;
    }

    private static string? FindItemByDoi(VaultDatabase db, string normDoi)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT zotero_key FROM items WHERE trashed_at IS NULL AND LOWER(doi) = $d LIMIT 1";
            cmd.Parameters.AddWithValue("$d", normDoi);
            return cmd.ExecuteScalar() as string;
        }
    }

    private static (Dictionary<string, CollectionRow> ByKey, Dictionary<string, string> FullPaths) LoadCollectionIndex(VaultDatabase db)
    {
        using var conn = db.OpenReadConnection();
        return LoadCollectionIndex(conn);
    }

    private static (Dictionary<string, CollectionRow> ByKey, Dictionary<string, string> FullPaths) LoadCollectionIndex(SqliteConnection conn)
    {
        var byKey = new Dictionary<string, CollectionRow>(StringComparer.Ordinal);
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT zotero_key, parent_key, name FROM collections";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var key = r.GetString(0);
                var parent = r.IsDBNull(1) ? null : r.GetString(1);
                var name = r.IsDBNull(2) ? "" : r.GetString(2);
                byKey[key] = new CollectionRow(key, parent, name);
            }
        }

        var paths = new Dictionary<string, string>(StringComparer.Ordinal);
        string ResolvePath(string key, HashSet<string> visiting)
        {
            if (paths.TryGetValue(key, out var cached)) return cached;
            if (!byKey.TryGetValue(key, out var row)) return "";
            if (!visiting.Add(key)) return row.Name;
            var p = row.ParentKey is not null && byKey.ContainsKey(row.ParentKey)
                ? ResolvePath(row.ParentKey, visiting) + "/" + row.Name
                : row.Name;
            visiting.Remove(key);
            paths[key] = p;
            return p;
        }

        foreach (var key in byKey.Keys) ResolvePath(key, new HashSet<string>(StringComparer.Ordinal));
        return (byKey, paths);
    }

    private static HashSet<string> CollectCollectionItemKeys(VaultDatabase db, string rootKey)
    {
        using var conn = db.OpenReadConnection();
        return CollectCollectionItemKeys(conn, rootKey);
    }

    private static HashSet<string> CollectCollectionItemKeys(SqliteConnection conn, string rootKey)
    {
        var (byKey, _) = LoadCollectionIndex(conn);
        var subtree = new HashSet<string>(StringComparer.Ordinal);
        var stack = new Stack<string>();
        stack.Push(rootKey);
        while (stack.Count > 0)
        {
            var cur = stack.Pop();
            if (!subtree.Add(cur)) continue;
            foreach (var col in byKey.Values)
            {
                if (col.ParentKey == cur) stack.Push(col.Key);
            }
        }

        var items = new HashSet<string>(StringComparer.Ordinal);
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT collection_key, item_key FROM collection_items";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (subtree.Contains(r.GetString(0))) items.Add(r.GetString(1));
            }
        }
        return items;
    }

    private static List<object> ListNoteRows(VaultDatabase db, string itemKey)
    {
        var list = new List<object>();
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT zotero_key, title, markdown, updated_at FROM notes WHERE parent_item_key = $k ORDER BY updated_at ASC, zotero_key";
            cmd.Parameters.AddWithValue("$k", itemKey);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                list.Add(new
                {
                    key = r.GetString(0),
                    title = r.IsDBNull(1) ? "" : r.GetString(1),
                    markdown = r.IsDBNull(2) ? "" : r.GetString(2),
                    updated_at = DateTimeOffset.FromUnixTimeMilliseconds(r.GetInt64(3)).ToString("O"),
                });
            }
        }
        return list;
    }

    private static List<object> ListItemAnnotations(VaultDatabase db, string itemKey)
    {
        var list = new List<object>();
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
SELECT zotero_key, attachment_key, annotation_type, color, page_index, text, comment, updated_at
FROM annotations WHERE parent_item_key = $k ORDER BY page_index, sort_index, zotero_key";
            cmd.Parameters.AddWithValue("$k", itemKey);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                list.Add(new
                {
                    key = r.GetString(0),
                    attachment_key = r.GetString(1),
                    type = r.GetString(2),
                    color = r.GetString(3),
                    page = r.GetInt32(4) + 1,
                    text = r.IsDBNull(5) ? "" : r.GetString(5),
                    comment = r.IsDBNull(6) ? "" : r.GetString(6),
                    updated_at = DateTimeOffset.FromUnixTimeMilliseconds(r.GetInt64(7)).ToString("O"),
                });
            }
        }
        return list;
    }

    private static List<int> ParsePageRangeSpec(string? spec, int pageCount)
    {
        if (pageCount <= 0) return new List<int>();
        if (string.IsNullOrWhiteSpace(spec))
        {
            return Enumerable.Range(1, pageCount).ToList();
        }

        var set = new SortedSet<int>();
        foreach (var part in spec.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var bounds = part.Split('-', 2, StringSplitOptions.TrimEntries);
            if (bounds.Length == 1)
            {
                if (!int.TryParse(bounds[0], out var p) || p < 1)
                    throw new CliErrorException(2, $"Invalid page range: {spec}");
                if (p <= pageCount) set.Add(p);
            }
            else
            {
                if (!int.TryParse(bounds[0], out var s) || !int.TryParse(bounds[1], out var e) || s < 1 || e < s)
                    throw new CliErrorException(2, $"Invalid page range: {spec}");
                for (int p = s; p <= Math.Min(e, pageCount); p++) set.Add(p);
            }
        }
        return set.ToList();
    }

    private static object ParseCreatorName(string raw)
    {
        var trimmed = raw.Trim();
        var parts = trimmed.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length >= 2)
        {
            return new
            {
                creatorType = "author",
                firstName = string.Join(' ', parts[..^1]),
                lastName = parts[^1],
            };
        }
        return new { creatorType = "author", name = trimmed };
    }

    private static string? GenerateCiteKey(List<string> authors, int? year, string title)
    {
        var firstAuthor = authors.Count > 0
            ? authors[0].Split(' ', StringSplitOptions.RemoveEmptyEntries).LastOrDefault() ?? "Anon"
            : "Anon";
        var authorPart = new string(firstAuthor.Where(char.IsLetterOrDigit).ToArray());
        if (authorPart.Length == 0) authorPart = "Anon";
        var firstWord = title.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
            .Select(w => new string(w.Where(char.IsLetterOrDigit).ToArray()))
            .FirstOrDefault(w => w.Length >= 3) ?? "Paper";
        return $"{authorPart}{year?.ToString() ?? ""}{firstWord}";
    }

    private static List<string> ExtractCreatorNames(string creatorsJson)
    {
        var result = new List<string>();
        try
        {
            using var doc = JsonDocument.Parse(creatorsJson);
            if (doc.RootElement.ValueKind != JsonValueKind.Array) return result;
            foreach (var c in doc.RootElement.EnumerateArray())
            {
                if (c.TryGetProperty("name", out var n) && n.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(n.GetString()))
                {
                    result.Add(n.GetString()!);
                }
                else
                {
                    var fn = c.TryGetProperty("firstName", out var f) ? f.GetString() ?? "" : "";
                    var ln = c.TryGetProperty("lastName", out var l) ? l.GetString() ?? "" : "";
                    var full = $"{fn} {ln}".Trim();
                    if (full.Length > 0) result.Add(full);
                }
            }
        }
        catch { }
        return result;
    }

    internal static string? SafeResolve(VaultDatabase db, string rel)
    {
        if (string.IsNullOrWhiteSpace(rel)) return null;
        try { return db.ResolveSafePath(rel); }
        catch { return null; }
    }

    private static string CollapseWs(string text) =>
        string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    private static string? NullIfBlank(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : value.Trim();
}
