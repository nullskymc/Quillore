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

    internal const int MaxBookmarkDepth = 64;
    internal const int MaxBookmarkEntries = 4096;

    public static List<string> ExtractPages(string pdfPath, CancellationToken ct = default)
        => ExtractPages(pdfPath, ct, onPageExtracted: null);

    internal static List<string> ExtractPages(
        string pdfPath,
        CancellationToken ct,
        Action<int>? onPageExtracted)
    {
        ct.ThrowIfCancellationRequested();
        if (!File.Exists(pdfPath))
        {
            throw new FileNotFoundException($"PDF file not found: {pdfPath}", pdfPath);
        }

        var pages = new List<string>();
        using var document = PdfDocument.Open(pdfPath);
        foreach (var page in document.GetPages())
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                pages.Add(ContentOrderTextExtractor.GetText(page) ?? "");
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch
            {
                try
                {
                    pages.Add(page.Text ?? "");
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch
                {
                    pages.Add("");
                }
            }
            onPageExtracted?.Invoke(pages.Count);
        }
        return pages;
    }

    public static (List<OutlineEntry> Entries, string Source) ExtractOutline(
        string pdfPath,
        IReadOnlyList<string>? pages = null,
        CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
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
                WalkBookmarks(bookmarks.Roots, entries, ct);
                if (entries.Count > 0)
                {
                    return (entries, "pdf");
                }
            }
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch { }

        var sourcePages = pages ?? ExtractPages(pdfPath, ct);
        var inferred = InferOutlineFromPages(sourcePages, ct);
        return inferred.Count > 0
            ? (inferred, "inferred")
            : (entries, "none");
    }

    internal static void WalkBookmarks(
        IReadOnlyList<BookmarkNode> nodes,
        List<OutlineEntry> output,
        CancellationToken ct = default)
    {
        if (nodes.Count == 0 || output.Count >= MaxBookmarkEntries) return;

        var visited = new HashSet<BookmarkNode>(ReferenceEqualityComparer.Instance);
        var stack = new Stack<(BookmarkNode Node, int Depth)>();

        for (int i = nodes.Count - 1; i >= 0; i--)
        {
            var root = nodes[i];
            if (root is not null)
            {
                stack.Push((root, 0));
            }
        }

        while (stack.Count > 0 && output.Count < MaxBookmarkEntries)
        {
            ct.ThrowIfCancellationRequested();

            var (node, depth) = stack.Pop();
            if (depth > MaxBookmarkDepth)
            {
                continue;
            }
            if (!visited.Add(node))
            {
                continue;
            }

            var title = (node.Title ?? "").Trim();
            if (title.Length > 0)
            {
                int? page = node is DocumentBookmarkNode docNode ? docNode.PageNumber : null;
                output.Add(new OutlineEntry(title, page, node.Level));
                if (output.Count >= MaxBookmarkEntries)
                {
                    break;
                }
            }

            if (depth < MaxBookmarkDepth && node.Children is { Count: > 0 } children)
            {
                for (int i = children.Count - 1; i >= 0; i--)
                {
                    var child = children[i];
                    if (child is not null && !visited.Contains(child))
                    {
                        stack.Push((child, depth + 1));
                    }
                }
            }
        }
    }

    private static List<OutlineEntry> InferOutlineFromPages(IReadOnlyList<string> pages, CancellationToken ct)
    {
        var results = new List<OutlineEntry>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        for (int i = 0; i < pages.Count; i++)
        {
            ct.ThrowIfCancellationRequested();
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
