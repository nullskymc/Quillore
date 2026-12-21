using UglyToad.PdfPig;
using UglyToad.PdfPig.DocumentLayoutAnalysis.TextExtractor;

namespace Quillore.Windows.Core.Search;

/// <summary>
/// Extracts per-page reading-order text from PDFs using managed <c>PdfPig</c>.
/// </summary>
public static class PdfTextExtractor
{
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
}
