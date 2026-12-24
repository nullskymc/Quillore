using System.Text;

namespace Quillore.Core.Tests;

/// <summary>
/// Minimal offline PDF 1.4 generator for unit tests (multi-page text + optional /Outlines bookmarks).
/// </summary>
internal static class TestPdfBuilder
{
    public static void CreatePdf(
        string outputPath,
        IReadOnlyList<string> pageTexts,
        IReadOnlyList<(string Title, int PageNumber)>? bookmarks = null)
    {
        if (pageTexts.Count == 0)
        {
            throw new ArgumentException("At least one page is required.", nameof(pageTexts));
        }

        // Object numbering:
        // 1: Catalog
        // 2: Pages
        // 3: Font (/Helvetica)
        // For each page i (0..N-1):
        //   4 + 2*i     : Page object
        //   4 + 2*i + 1 : Content stream object
        // Optional bookmarks:
        //   outlineRootId = 4 + 2*N
        //   bookmark item j = outlineRootId + 1 + j
        int pageCount = pageTexts.Count;
        bool hasBookmarks = bookmarks is { Count: > 0 };
        int outlineRootId = 4 + 2 * pageCount;

        var objects = new List<(int Id, string Body)>();

        var catalogOutlineRef = hasBookmarks ? $" /Outlines {outlineRootId} 0 R" : "";
        objects.Add((1, $"<< /Type /Catalog /Pages 2 0 R{catalogOutlineRef} >>"));

        var kids = string.Join(" ", Enumerable.Range(0, pageCount).Select(i => $"{4 + 2 * i} 0 R"));
        objects.Add((2, $"<< /Type /Pages /Kids [ {kids} ] /Count {pageCount} >>"));
        objects.Add((3, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"));

        for (int i = 0; i < pageCount; i++)
        {
            int pageObjId = 4 + 2 * i;
            int contentObjId = pageObjId + 1;

            var contentStream = BuildPageContentStream(pageTexts[i]);
            var contentBytes = Encoding.ASCII.GetByteCount(contentStream);

            objects.Add((pageObjId,
                $"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {contentObjId} 0 R >>"));
            objects.Add((contentObjId,
                $"<< /Length {contentBytes} >>\nstream\n{contentStream}\nendstream"));
        }

        if (hasBookmarks)
        {
            int bmCount = bookmarks!.Count;
            int firstId = outlineRootId + 1;
            int lastId = outlineRootId + bmCount;
            objects.Add((outlineRootId,
                $"<< /Type /Outlines /First {firstId} 0 R /Last {lastId} 0 R /Count {bmCount} >>"));

            for (int j = 0; j < bmCount; j++)
            {
                int itemId = firstId + j;
                var (title, pageNum) = bookmarks[j];
                int pageIndex = Math.Clamp(pageNum - 1, 0, pageCount - 1);
                int targetPageObjId = 4 + 2 * pageIndex;

                var prevRef = j > 0 ? $" /Prev {itemId - 1} 0 R" : "";
                var nextRef = j + 1 < bmCount ? $" /Next {itemId + 1} 0 R" : "";
                objects.Add((itemId,
                    $"<< /Title ({EscapePdfString(title)}) /Parent {outlineRootId} 0 R{prevRef}{nextRef} /Dest [{targetPageObjId} 0 R /Fit] >>"));
            }
        }

        using var ms = new MemoryStream();
        WriteAscii(ms, "%PDF-1.4\n");

        var offsets = new List<long> { 0 }; // object 0
        foreach (var (id, body) in objects.OrderBy(o => o.Id))
        {
            offsets.Add(ms.Position);
            WriteAscii(ms, $"{id} 0 obj\n{body}\nendobj\n");
        }

        long xrefOffset = ms.Position;
        WriteAscii(ms, $"xref\n0 {offsets.Count}\n");
        WriteAscii(ms, "0000000000 65535 f \n");
        for (int i = 1; i < offsets.Count; i++)
        {
            WriteAscii(ms, $"{offsets[i]:D10} 00000 n \n");
        }

        WriteAscii(ms, $"trailer\n<< /Size {offsets.Count} /Root 1 0 R >>\nstartxref\n{xrefOffset}\n%%EOF\n");
        File.WriteAllBytes(outputPath, ms.ToArray());
    }

    private static string BuildPageContentStream(string text)
    {
        var lines = text.Split(new[] { "\r\n", "\r", "\n" }, StringSplitOptions.None);
        var sb = new StringBuilder();
        sb.Append("BT\n/F1 12 Tf\n14 TL\n72 720 Td\n");
        for (int i = 0; i < lines.Length; i++)
        {
            if (i > 0) sb.Append("T*\n");
            sb.Append('(').Append(EscapePdfString(lines[i])).Append(") Tj\n");
        }
        sb.Append("ET");
        return sb.ToString();
    }

    private static string EscapePdfString(string value)
    {
        var sb = new StringBuilder(value.Length);
        foreach (var ch in value)
        {
            if (ch is '\\' or '(' or ')')
            {
                sb.Append('\\');
            }
            // Keep PDF Type1 Helvetica content strictly ASCII-safe.
            sb.Append(ch >= 32 && ch <= 126 ? ch : ' ');
        }
        return sb.ToString();
    }

    private static void WriteAscii(Stream stream, string text)
    {
        var bytes = Encoding.ASCII.GetBytes(text);
        stream.Write(bytes, 0, bytes.Length);
    }
}
