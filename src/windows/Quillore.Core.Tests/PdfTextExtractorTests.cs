using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class PdfTextExtractorTests : IDisposable
{
    private readonly string _tempDir;

    public PdfTextExtractorTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-pdf-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void ExtractPages_MissingFile_ThrowsFileNotFoundException()
    {
        var missing = Path.Combine(_tempDir, "missing.pdf");
        Assert.Throws<FileNotFoundException>(() => PdfTextExtractor.ExtractPages(missing));
    }

    [Fact]
    public void ExtractOutline_MissingFile_ThrowsFileNotFoundException()
    {
        var missing = Path.Combine(_tempDir, "missing.pdf");
        Assert.Throws<FileNotFoundException>(() => PdfTextExtractor.ExtractOutline(missing));
    }

    [Fact]
    public void ExtractPages_MultiPagePdf_ReturnsTextInPageOrder()
    {
        var pdfPath = Path.Combine(_tempDir, "multi-page.pdf");
        TestPdfBuilder.CreatePdf(pdfPath, new[]
        {
            "First Page Title\nQuantum entanglement overview.",
            "Second Page Heading\nExperimental setup details.",
        });

        var pages = PdfTextExtractor.ExtractPages(pdfPath);

        Assert.Equal(2, pages.Count);
        Assert.Contains("First Page Title", pages[0]);
        Assert.Contains("Quantum entanglement overview.", pages[0]);
        Assert.Contains("Second Page Heading", pages[1]);
        Assert.Contains("Experimental setup details.", pages[1]);
    }

    [Fact]
    public void ExtractOutline_WithNativePdfBookmarks_ReturnsPdfSource()
    {
        var pdfPath = Path.Combine(_tempDir, "bookmarked.pdf");
        TestPdfBuilder.CreatePdf(
            pdfPath,
            new[] { "Page one content", "Page two content" },
            bookmarks: new[]
            {
                ("1. Introduction", 1),
                ("2. Results", 2),
            });

        var (entries, source) = PdfTextExtractor.ExtractOutline(pdfPath);

        Assert.Equal("pdf", source);
        Assert.Equal(2, entries.Count);
        Assert.Equal("1. Introduction", entries[0].title);
        Assert.Equal(1, entries[0].page);
        Assert.Equal("2. Results", entries[1].title);
        Assert.Equal(2, entries[1].page);
    }

    [Fact]
    public void ExtractOutline_WithoutBookmarks_InfersMajorAndNumberedHeadingsWithLevels()
    {
        var pdfPath = Path.Combine(_tempDir, "no-bookmarks.pdf");
        TestPdfBuilder.CreatePdf(pdfPath, new[] { "Placeholder page" });

        // Pass pre-extracted pages directly to test both ASCII and CJK heading inference,
        // deduplication, level depth, and URL/sentence filtering.
        var pages = new[]
        {
            string.Join('\n', new[]
            {
                "Abstract",
                "This is a normal sentence ending with a period.",
                "1. Introduction",
                "1.1 Motivation and Scope",
                "1.1.1 Detailed Hypothesis",
                "1.2 http://example.com should be ignored",
                "Abstract", // duplicate should be ignored
            }),
            string.Join('\n', new[]
            {
                "摘要",
                "2. Methods",
                "Conclusion",
            }),
        };

        var (entries, source) = PdfTextExtractor.ExtractOutline(pdfPath, pages);

        Assert.Equal("inferred", source);
        Assert.Collection(
            entries,
            e => { Assert.Equal("Abstract", e.title); Assert.Equal(1, e.page); Assert.Equal(1, e.level); },
            e => { Assert.Equal("1. Introduction", e.title); Assert.Equal(1, e.page); Assert.Equal(1, e.level); },
            e => { Assert.Equal("1.1 Motivation and Scope", e.title); Assert.Equal(1, e.page); Assert.Equal(2, e.level); },
            e => { Assert.Equal("1.1.1 Detailed Hypothesis", e.title); Assert.Equal(1, e.page); Assert.Equal(3, e.level); },
            e => { Assert.Equal("摘要", e.title); Assert.Equal(2, e.page); Assert.Equal(1, e.level); },
            e => { Assert.Equal("2. Methods", e.title); Assert.Equal(2, e.page); Assert.Equal(1, e.level); },
            e => { Assert.Equal("Conclusion", e.title); Assert.Equal(2, e.page); Assert.Equal(1, e.level); });
    }

    [Fact]
    public void ExtractOutline_WithoutBookmarksOrHeadings_ReturnsNoneSource()
    {
        var pdfPath = Path.Combine(_tempDir, "plain.pdf");
        TestPdfBuilder.CreatePdf(pdfPath, new[] { "just some lowercase body text without headings." });

        var (entries, source) = PdfTextExtractor.ExtractOutline(pdfPath);

        Assert.Equal("none", source);
        Assert.Empty(entries);
    }
}
