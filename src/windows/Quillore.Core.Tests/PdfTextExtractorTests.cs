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

        // Mid-extraction cancellation on a larger PDF stops promptly with OperationCanceledException.
        var largePdfPath = Path.Combine(_tempDir, "large-multi-page.pdf");
        CreateMultiPagePdf(largePdfPath, pageCount: 400);
        using var midRunCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(1));
        Assert.Throws<OperationCanceledException>(() =>
            PdfTextExtractor.ExtractPages(largePdfPath, midRunCts.Token));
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
