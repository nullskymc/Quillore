using System.Text;
using UglyToad.PdfPig;
using UglyToad.PdfPig.Content;

namespace Quillore.Windows.Core.Search;

public sealed record LocatedPdfQuote(
    int PageIndex,
    List<double[]> Rects,
    int TextOffset,
    double PageHeight);

/// <summary>
/// Locates a text quote on a PDF page using <c>UglyToad.PdfPig</c> and computes normalized
/// PDF user-space bounding boxes (<c>[x1, y1, x2, y2]</c>, origin at bottom-left) matching
/// macOS <c>AnnotationQuoteLocator</c>.
/// </summary>
public static class PdfQuoteLocator
{
    public static LocatedPdfQuote Locate(string pdfPath, int page1Based, string quote)
    {
        if (page1Based < 1)
        {
            throw new CliErrorException(2, "--page must be >= 1.");
        }

        var needle = NormalizeWhitespace(quote ?? "");
        if (needle.Length == 0)
        {
            throw new CliErrorException(2, "--text is required.");
        }

        if (!File.Exists(pdfPath))
        {
            throw new CliErrorException(4, $"PDF file not found: {pdfPath}");
        }

        using var document = PdfDocument.Open(pdfPath);
        if (page1Based > document.NumberOfPages)
        {
            throw new CliErrorException(2, $"Page {page1Based} is outside the PDF (1..{document.NumberOfPages}).");
        }

        var page = document.GetPage(page1Based);
        var pageHeight = page.Height;

        var matched = TryMatchViaWords(page, needle)
            ?? TryMatchViaLetters(page, needle);

        if (matched is null)
        {
            throw new CliErrorException(4, $"Quote not found on page {page1Based}: \"{needle}\"");
        }

        var rects = BuildNormalizedLineRects(matched.Value.Letters);
        if (rects.Count == 0)
        {
            throw new CliErrorException(4, $"Quote on page {page1Based} produced no renderable highlight geometry: \"{needle}\"");
        }

        return new LocatedPdfQuote(
            PageIndex: page1Based - 1,
            Rects: rects,
            TextOffset: matched.Value.TextOffset,
            PageHeight: pageHeight);
    }

    public static string BuildSortIndex(int pageIndex, int textOffset, double pageHeight, IReadOnlyList<double[]> rects)
    {
        double top = 0;
        if (rects.Count > 0 && pageHeight > 0)
        {
            var maxY = rects.Max(r => r[3]);
            top = Math.Max(0, pageHeight - maxY);
        }
        var p = Math.Clamp(pageIndex, 0, 99999);
        var o = Math.Clamp(textOffset, 0, 999999);
        var t = Math.Clamp((int)Math.Round(top), 0, 99999);
        return $"{p:D5}|{o:D6}|{t:D5}";
    }

    private static (List<Letter> Letters, int TextOffset)? TryMatchViaWords(Page page, string normalizedNeedle)
    {
        var words = page.GetWords().ToList();
        if (words.Count == 0) return null;

        var sb = new StringBuilder();
        var charToLetter = new List<Letter?>();

        foreach (var word in words)
        {
            if (word.Letters.Count == 0) continue;

            if (sb.Length > 0 && sb[^1] != ' ')
            {
                sb.Append(' ');
                charToLetter.Add(null);
            }

            foreach (var letter in word.Letters)
            {
                var val = letter.Value;
                if (string.IsNullOrEmpty(val)) continue;
                foreach (var ch in val)
                {
                    if (char.IsWhiteSpace(ch))
                    {
                        if (sb.Length > 0 && sb[^1] != ' ')
                        {
                            sb.Append(' ');
                            charToLetter.Add(null);
                        }
                    }
                    else
                    {
                        sb.Append(ch);
                        charToLetter.Add(letter);
                    }
                }
            }
        }

        return FindSpan(sb.ToString(), charToLetter, normalizedNeedle);
    }

    private static (List<Letter> Letters, int TextOffset)? TryMatchViaLetters(Page page, string normalizedNeedle)
    {
        var letters = page.Letters;
        if (letters.Count == 0) return null;

        var sb = new StringBuilder();
        var charToLetter = new List<Letter?>();

        foreach (var letter in letters)
        {
            var val = letter.Value;
            if (string.IsNullOrEmpty(val)) continue;
            foreach (var ch in val)
            {
                if (char.IsWhiteSpace(ch))
                {
                    if (sb.Length > 0 && sb[^1] != ' ')
                    {
                        sb.Append(' ');
                        charToLetter.Add(null);
                    }
                }
                else
                {
                    sb.Append(ch);
                    charToLetter.Add(letter);
                }
            }
        }

        return FindSpan(sb.ToString(), charToLetter, normalizedNeedle);
    }

    private static (List<Letter> Letters, int TextOffset)? FindSpan(
        string haystack,
        List<Letter?> charToLetter,
        string normalizedNeedle)
    {
        if (haystack.Length == 0) return null;

        var idx = haystack.IndexOf(normalizedNeedle, StringComparison.Ordinal);
        if (idx < 0)
        {
            idx = haystack.IndexOf(normalizedNeedle, StringComparison.OrdinalIgnoreCase);
        }
        if (idx < 0) return null;

        var matchedLetters = new List<Letter>();
        var seen = new HashSet<Letter>(ReferenceEqualityComparer.Instance);
        var end = Math.Min(idx + normalizedNeedle.Length, charToLetter.Count);
        for (int i = idx; i < end; i++)
        {
            var letter = charToLetter[i];
            if (letter is not null && seen.Add(letter))
            {
                matchedLetters.Add(letter);
            }
        }

        return matchedLetters.Count > 0 ? (matchedLetters, idx) : null;
    }

    private static List<double[]> BuildNormalizedLineRects(List<Letter> letters)
    {
        var rawLines = new List<(double MinX, double MinY, double MaxX, double MaxY)>();

        foreach (var letter in letters)
        {
            var rect = letter.BoundingBox;
            var x1 = Math.Min(rect.Left, rect.Right);
            var x2 = Math.Max(rect.Left, rect.Right);
            var y1 = Math.Min(rect.Bottom, rect.Top);
            var y2 = Math.Max(rect.Bottom, rect.Top);

            if (x2 - x1 <= 0 && y2 - y1 <= 0)
            {
                continue;
            }
            if (y2 - y1 <= 0)
            {
                var fontSize = letter.PointSize > 0 ? letter.PointSize : 10.0;
                y2 = y1 + fontSize;
            }
            if (x2 - x1 <= 0)
            {
                x2 = x1 + Math.Max(1.0, letter.Width);
            }

            if (rawLines.Count > 0)
            {
                var last = rawLines[^1];
                var lastHeight = Math.Max(1.0, last.MaxY - last.MinY);
                var curHeight = Math.Max(1.0, y2 - y1);
                var verticalTolerance = Math.Max(4.0, Math.Max(lastHeight, curHeight) * 0.6);
                var verticalOverlap = Math.Min(last.MaxY, y2) - Math.Max(last.MinY, y1);
                var sameLine = verticalOverlap > 0 || Math.Abs(last.MinY - y1) <= verticalTolerance;

                if (sameLine)
                {
                    rawLines[^1] = (
                        Math.Min(last.MinX, x1),
                        Math.Min(last.MinY, y1),
                        Math.Max(last.MaxX, x2),
                        Math.Max(last.MaxY, y2));
                    continue;
                }
            }

            rawLines.Add((x1, y1, x2, y2));
        }

        var normalized = new List<double[]>(rawLines.Count);
        foreach (var (minX, minY, maxX, maxY) in rawLines)
        {
            var x1 = Round3(Math.Min(minX, maxX));
            var y1 = Round3(Math.Min(minY, maxY));
            var x2 = Round3(Math.Max(minX, maxX));
            var y2 = Round3(Math.Max(minY, maxY));
            if (x2 - x1 > 0 && y2 - y1 > 0)
            {
                normalized.Add(new[] { x1, y1, x2, y2 });
            }
        }
        return normalized;
    }

    private static double Round3(double value) => Math.Round(value, 3, MidpointRounding.AwayFromZero);

    private static string NormalizeWhitespace(string input)
    {
        var sb = new StringBuilder(input.Length);
        bool inSpace = false;
        foreach (var ch in input)
        {
            if (char.IsWhiteSpace(ch))
            {
                if (sb.Length > 0 && !inSpace)
                {
                    sb.Append(' ');
                    inSpace = true;
                }
            }
            else
            {
                sb.Append(ch);
                inSpace = false;
            }
        }
        if (sb.Length > 0 && sb[^1] == ' ')
        {
            sb.Length--;
        }
        return sb.ToString();
    }
}
