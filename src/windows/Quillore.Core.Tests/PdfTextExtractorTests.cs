using Quillore.Windows.Core.Search;
using UglyToad.PdfPig.Content;
using UglyToad.PdfPig.Core;
using UglyToad.PdfPig.Fonts.Standard14Fonts;
using UglyToad.PdfPig.Outline;
using UglyToad.PdfPig.Writer;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class PdfTextExtractorTests : IDisposable
{
    private readonly string _tempDir;

    public PdfTextExtractorTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-pdf-extractor-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void WalkBookmarks_CyclicBookmarkTree_TerminatesWithBoundedOutput()
    {
        var rootChildren = new List<BookmarkNode>();
        var childChildren = new List<BookmarkNode>();
        var root = new ContainerBookmarkNode("Chapter 1", 0, rootChildren);
        var child = new ContainerBookmarkNode("Section 1.1", 1, childChildren);

        // Create both a 2-node cycle (root -> child -> root) and a self-cycle (child -> child).
        rootChildren.Add(child);
        childChildren.Add(root);
        childChildren.Add(child);

        var output = new List<OutlineEntry>();
        PdfTextExtractor.WalkBookmarks(new BookmarkNode[] { root }, output);

        Assert.Equal(2, output.Count);
        Assert.Equal("Chapter 1", output[0].title);
        Assert.Equal("Section 1.1", output[1].title);
    }

    [Fact]
    public void WalkBookmarks_DeeplyNestedBookmarkTree_RespectsMaxDepthWithoutStackOverflow()
    {
        // 20,000 nested levels would trigger StackOverflowException under recursion.
        const int totalDepth = 20_000;
        BookmarkNode current = new ContainerBookmarkNode($"Level {totalDepth}", totalDepth, Array.Empty<BookmarkNode>());
        for (int level = totalDepth - 1; level >= 0; level--)
        {
            current = new ContainerBookmarkNode($"Level {level}", level, new[] { current });
        }

        var output = new List<OutlineEntry>();
        PdfTextExtractor.WalkBookmarks(new[] { current }, output);

        Assert.Equal(PdfTextExtractor.MaxBookmarkDepth + 1, output.Count);
        Assert.Equal("Level 0", output[0].title);
        Assert.Equal($"Level {PdfTextExtractor.MaxBookmarkDepth}", output[^1].title);
    }

    [Fact]
    public void WalkBookmarks_ExcessiveBookmarkCount_RespectsMaxEntryCap()
    {
        var roots = new List<BookmarkNode>(PdfTextExtractor.MaxBookmarkEntries + 500);
        for (int i = 0; i < PdfTextExtractor.MaxBookmarkEntries + 500; i++)
        {
            roots.Add(new ContainerBookmarkNode($"Entry {i}", 0, Array.Empty<BookmarkNode>()));
        }

        var output = new List<OutlineEntry>();
        PdfTextExtractor.WalkBookmarks(roots, output);

        Assert.Equal(PdfTextExtractor.MaxBookmarkEntries, output.Count);
        Assert.Equal("Entry 0", output[0].title);
        Assert.Equal($"Entry {PdfTextExtractor.MaxBookmarkEntries - 1}", output[^1].title);
    }

    [Fact]
    public void ExtractPages_CancelledToken_ThrowsOperationCanceledExceptionPromptly()
    {
        var pdfPath = Path.Combine(_tempDir, "multi-page.pdf");
        CreateMultiPagePdf(pdfPath, pageCount: 25);

        // Pre-cancelled token must throw immediately.
        using (var preCancelled = new CancellationTokenSource())
        {
            preCancelled.Cancel();
            Assert.Throws<OperationCanceledException>(() =>
                PdfTextExtractor.ExtractPages(pdfPath, preCancelled.Token));
        }

        // Baseline uncancelled extraction succeeds.
        var pages = PdfTextExtractor.ExtractPages(pdfPath);
        Assert.Equal(25, pages.Count);
        Assert.Contains("Page 1 content", pages[0], StringComparison.Ordinal);

        // Mid-extraction cancellation stops promptly on the next page boundary.
        using var midRunCts = new CancellationTokenSource();
        var extractedBeforeCancel = 0;
        Assert.Throws<OperationCanceledException>(() =>
            PdfTextExtractor.ExtractPages(
                pdfPath,
                midRunCts.Token,
                count =>
                {
                    extractedBeforeCancel = count;
                    if (count == 5) midRunCts.Cancel();
                }));
        Assert.Equal(5, extractedBeforeCancel);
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

    private static void CreateMultiPagePdf(string path, int pageCount)
    {
        var builder = new PdfDocumentBuilder();
        var font = builder.AddStandard14Font(Standard14Font.Helvetica);
        for (int i = 1; i <= pageCount; i++)
        {
            var page = builder.AddPage(PageSize.A4);
            page.AddText($"Page {i} content for cancellation testing.", 12, new PdfPoint(40, 750), font);
        }
        File.WriteAllBytes(path, builder.Build());
    }
}
