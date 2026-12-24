using System.Text.RegularExpressions;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Typed representation and parser for <c>quillore://</c> deep links shared across
/// <c>Quillore.Cli</c>, <c>Quillore.Core</c>, and <c>Quillore.Windows</c>.
/// </summary>
public sealed record QuilloreDeepLink
{
    public const string Scheme = "quillore";

    private static readonly HashSet<string> ValidTabs = new(StringComparer.OrdinalIgnoreCase)
    {
        "read", "overview", "notes", "cite",
    };

    private static readonly HashSet<string> ValidSearchModes = new(StringComparer.OrdinalIgnoreCase)
    {
        "hybrid", "semantic", "lexical",
    };

    private static readonly Regex ArxivRegex = new(
        @"^(?:arxiv:)?(?:\d{4}\.\d{4,5}|[a-z-]+(?:\.[A-Z]{2})?/\d{7})(?:v\d+)?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex DoiRegex = new(
        @"^(?:doi:)?10\.\d{4,9}/\S+$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public required string Action { get; init; }
    public string RawUri { get; init; } = "";

    // open
    public string? ItemKey { get; init; }
    public int? Page { get; init; }
    public string? Tab { get; init; }
    public string? NoteKey { get; init; }
    public string? AnnotationKey { get; init; }
    public bool NewWindow { get; init; }

    // search
    public string? Query { get; init; }
    public string? Mode { get; init; }
    public string? Collection { get; init; }
    public string? Tag { get; init; }

    // ingest
    public string? Source { get; init; }
    public IReadOnlyList<string> Tags { get; init; } = Array.Empty<string>();

    public static bool IsValidTab(string? tab) =>
        !string.IsNullOrWhiteSpace(tab) && ValidTabs.Contains(tab.Trim());

    public static string? NormalizeTab(string? tab)
    {
        if (string.IsNullOrWhiteSpace(tab)) return null;
        var lower = tab.Trim().ToLowerInvariant();
        return ValidTabs.Contains(lower) ? lower : null;
    }

    public static bool TryParse(string? rawUri, out QuilloreDeepLink? deepLink)
    {
        deepLink = null;
        if (string.IsNullOrWhiteSpace(rawUri)) return false;

        var trimmed = rawUri.Trim().Trim('"');
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)) return false;
        if (!string.Equals(uri.Scheme, Scheme, StringComparison.OrdinalIgnoreCase)) return false;

        var host = (uri.Host ?? "").ToLowerInvariant();
        var query = ParseQueryString(uri.Query);

        string? Value(string key)
        {
            if (!query.TryGetValue(key, out var v)) return null;
            var clean = v.Trim();
            return clean.Length == 0 ? null : clean;
        }

        switch (host)
        {
            case "open":
            {
                var itemKey = Value("item") ?? ExtractPathSegment(uri.AbsolutePath);
                if (string.IsNullOrEmpty(itemKey)) return false;

                int? page = null;
                if (Value("page") is { } rawPage && int.TryParse(rawPage, out var parsedPage) && parsedPage >= 1)
                {
                    page = parsedPage;
                }

                var tab = NormalizeTab(Value("tab"));
                var noteKey = Value("note");
                var annotationKey = Value("annotation");

                var windowParam = Value("window")?.ToLowerInvariant();
                var newWindowParam = Value("new_window")?.ToLowerInvariant();
                bool newWindow = windowParam is "new" or "detached"
                    || newWindowParam is "1" or "true" or "yes";

                deepLink = new QuilloreDeepLink
                {
                    Action = "open",
                    RawUri = trimmed,
                    ItemKey = itemKey,
                    Page = page,
                    Tab = tab,
                    NoteKey = noteKey,
                    AnnotationKey = annotationKey,
                    NewWindow = newWindow,
                };
                return true;
            }

            case "search":
            {
                var q = Value("q") ?? Value("query");
                if (string.IsNullOrEmpty(q)) return false;

                var rawMode = Value("mode")?.ToLowerInvariant();
                var mode = rawMode is not null && ValidSearchModes.Contains(rawMode) ? rawMode : null;
                var col = Value("collection") ?? Value("col");
                var tag = Value("tag");

                deepLink = new QuilloreDeepLink
                {
                    Action = "search",
                    RawUri = trimmed,
                    Query = q,
                    Mode = mode,
                    Collection = col,
                    Tag = tag,
                };
                return true;
            }

            case "ingest":
            {
                var source = Value("source") ?? Value("url");
                if (string.IsNullOrEmpty(source) || !IsAllowedIngestSource(source)) return false;

                var col = Value("col") ?? Value("collection");
                var tags = (Value("tags") ?? "")
                    .Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                    .Where(t => t.Length > 0)
                    .ToArray();

                deepLink = new QuilloreDeepLink
                {
                    Action = "ingest",
                    RawUri = trimmed,
                    Source = source,
                    Collection = col,
                    Tags = tags,
                };
                return true;
            }

            default:
                return false;
        }
    }

    public static bool TryParseFromCommandLineArgs(IEnumerable<string>? args, out QuilloreDeepLink? deepLink)
    {
        deepLink = null;
        if (args is null) return false;

        foreach (var arg in args)
        {
            if (string.IsNullOrWhiteSpace(arg)) continue;
            if (TryParse(arg, out deepLink))
            {
                return true;
            }
        }
        return false;
    }

    public Dictionary<string, object?> ToBridgePayload()
    {
        switch (Action)
        {
            case "open":
            {
                var payload = new Dictionary<string, object?>
                {
                    ["action"] = "open",
                    ["itemKey"] = ItemKey,
                    ["newWindow"] = NewWindow,
                };
                if (Page.HasValue) payload["page"] = Page.Value;
                if (!string.IsNullOrEmpty(Tab)) payload["tab"] = Tab;
                if (!string.IsNullOrEmpty(NoteKey)) payload["noteKey"] = NoteKey;
                if (!string.IsNullOrEmpty(AnnotationKey)) payload["annotationKey"] = AnnotationKey;
                return payload;
            }

            case "search":
            {
                var payload = new Dictionary<string, object?>
                {
                    ["action"] = "search",
                    ["query"] = Query,
                };
                if (!string.IsNullOrEmpty(Mode)) payload["mode"] = Mode;
                if (!string.IsNullOrEmpty(Collection)) payload["collection"] = Collection;
                if (!string.IsNullOrEmpty(Tag)) payload["tag"] = Tag;
                return payload;
            }

            case "ingest":
            {
                var payload = new Dictionary<string, object?>
                {
                    ["action"] = "ingest",
                    ["source"] = Source,
                    ["tags"] = Tags,
                };
                if (!string.IsNullOrEmpty(Collection)) payload["collection"] = Collection;
                return payload;
            }

            default:
                return new Dictionary<string, object?> { ["action"] = Action };
        }
    }

    public string ToStandaloneReaderQuery()
    {
        if (!string.Equals(Action, "open", StringComparison.Ordinal) || string.IsNullOrEmpty(ItemKey))
        {
            throw new InvalidOperationException("Only 'open' deep links can be converted to a standalone reader query.");
        }

        var parts = new List<string>
        {
            "standalone=1",
            $"item={Uri.EscapeDataString(ItemKey)}",
        };
        if (Page.HasValue) parts.Add($"page={Page.Value}");
        if (!string.IsNullOrEmpty(Tab)) parts.Add($"tab={Uri.EscapeDataString(Tab)}");
        if (!string.IsNullOrEmpty(NoteKey)) parts.Add($"note={Uri.EscapeDataString(NoteKey)}");
        if (!string.IsNullOrEmpty(AnnotationKey)) parts.Add($"annotation={Uri.EscapeDataString(AnnotationKey)}");
        return string.Join('&', parts);
    }

    public static bool IsAllowedIngestSource(string source)
    {
        var trimmed = (source ?? "").Trim();
        if (trimmed.Length == 0) return false;
        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            return string.Equals(uri.Scheme, "http", StringComparison.OrdinalIgnoreCase)
                || string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase);
        }
        return DoiRegex.IsMatch(trimmed) || ArxivRegex.IsMatch(trimmed);
    }

    private static string? ExtractPathSegment(string path)
    {
        var clean = (path ?? "").Trim('/', ' ');
        return clean.Length == 0 ? null : Uri.UnescapeDataString(clean);
    }

    private static Dictionary<string, string> ParseQueryString(string query)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (string.IsNullOrEmpty(query)) return result;

        var trimmed = query.StartsWith('?') ? query[1..] : query;
        foreach (var pair in trimmed.Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            var eq = pair.IndexOf('=');
            if (eq < 0)
            {
                var k = Uri.UnescapeDataString(pair.Replace('+', ' '));
                result.TryAdd(k, "");
            }
            else
            {
                var k = Uri.UnescapeDataString(pair[..eq].Replace('+', ' '));
                var v = Uri.UnescapeDataString(pair[(eq + 1)..].Replace('+', ' '));
                result.TryAdd(k, v);
            }
        }
        return result;
    }
}
