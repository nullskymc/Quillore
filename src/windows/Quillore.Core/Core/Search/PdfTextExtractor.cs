using System.Text.RegularExpressions;
using UglyToad.PdfPig;
using UglyToad.PdfPig.DocumentLayoutAnalysis.TextExtractor;
using UglyToad.PdfPig.Outline;

namespace Quillore.Windows.Core.Search;

public sealed record OutlineEntry(
    string title,
    int? page,
    int level);

/// <summary>
/// Extracts per-page reading-order text and bookmark/inferred outlines from PDFs using managed <c>PdfPig</c>.
/// </summary>
public static class PdfTextExtractor
{
    private static readonly Regex NumberedHeadingRegex = new(
        @"^(?:(?:\d+(?:\.\d+){0,2}|[A-Z](?:\.\d+){0,2})\.?\s+)[A-Z][^\r\n]{2,72}$",
        RegexOptions.Compiled);

    private static readonly HashSet<string> MajorHeadingNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "abstract", "introduction", "related work", "background", "method", "methods",
        "methodology", "approach", "experiments", "experimental setup", "evaluation",
        "results", "discussion", "limitations", "conclusion", "conclusions",
        "acknowledgments", "acknowledgements", "references", "bibliography", "appendix",
        "摘要", "引言", "相关工作", "方法", "实验", "结果", "讨论", "结论", "参考文献", "附录",
    };

    public static List<string> ExtractPages(string pdfPath)
    {
        if (!File.Exists(pdfPath))
        {
            throw new FileNotFoundException($"PDF file not found: {pdfPath}", pdfPath);
        }

        var pages = new List<string>();
        using var document = PdfDocument.Open(pdfPath);
        foreach (var page in document.GetPages())
        {
            try
            {
                pages.Add(ContentOrderTextExtractor.GetText(page) ?? "");
            }
            catch
            {
                try
                {
                    pages.Add(page.Text ?? "");
                }
                catch
                {
                    pages.Add("");
                }
            }
        }
        return pages;
    }

    public static (List<OutlineEntry> Entries, string Source) ExtractOutline(
        string pdfPath,
        IReadOnlyList<string>? pages = null)
    {
        if (!File.Exists(pdfPath))
        {
            throw new FileNotFoundException($"PDF file not found: {pdfPath}", pdfPath);
        }

        var entries = new List<OutlineEntry>();
        try
        {
            using var document = PdfDocument.Open(pdfPath);
            if (document.TryGetBookmarks(out var bookmarks) && bookmarks?.Roots is { Count: > 0 })
            {
                WalkBookmarks(bookmarks.Roots, entries);
                if (entries.Count > 0)
                {
                    return (entries, "pdf");
                }
            }
        }
        catch { }

        var sourcePages = pages ?? ExtractPages(pdfPath);
        var inferred = InferOutlineFromPages(sourcePages);
        return inferred.Count > 0
            ? (inferred, "inferred")
            : (entries, "none");
    }

    private static void WalkBookmarks(IReadOnlyList<BookmarkNode> nodes, List<OutlineEntry> output)
    {
        foreach (var node in nodes)
        {
            var title = (node.Title ?? "").Trim();
            if (title.Length > 0)
            {
                int? page = node is DocumentBookmarkNode docNode ? docNode.PageNumber : null;
                output.Add(new OutlineEntry(title, page, node.Level));
            }
            if (node.Children is { Count: > 0 })
            {
                WalkBookmarks(node.Children, output);
            }
        }
    }

    private static List<OutlineEntry> InferOutlineFromPages(IReadOnlyList<string> pages)
    {
        var results = new List<OutlineEntry>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        for (int i = 0; i < pages.Count; i++)
        {
            var text = pages[i];
            if (string.IsNullOrWhiteSpace(text)) continue;
            var lines = text.Split(new[] { "\r\n", "\r", "\n" }, StringSplitOptions.RemoveEmptyEntries);
            foreach (var raw in lines)
            {
                var line = raw.Trim();
                if (line.Length is < 2 or > 80) continue;
                if (line.EndsWith('.') && !char.IsDigit(line[0])) continue;

                bool isMajor = MajorHeadingNames.Contains(line.TrimEnd(':'));
                bool isNumbered = line.Length >= 3
                    && NumberedHeadingRegex.IsMatch(line)
                    && !line.Contains("http", StringComparison.OrdinalIgnoreCase);
                if (!isMajor && !isNumbered) continue;
                if (!seen.Add(line)) continue;

                int level = 1;
                if (isNumbered)
                {
                    var prefix = line.Split(' ', 2)[0].TrimEnd('.');
                    level = Math.Clamp(prefix.Count(c => c == '.') + 1, 1, 4);
                }
                results.Add(new OutlineEntry(line, i + 1, level));
                if (results.Count >= 60) return results;
            }
        }
        return results;
    }
}
