using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class LibraryIndexerTests : IDisposable
{
    private readonly string _vaultRoot;

    public LibraryIndexerTests()
    {
        _vaultRoot = Path.Combine(Path.GetTempPath(), $"quillore-indexer-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_vaultRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_vaultRoot, recursive: true); } catch { }
    }

    private sealed class DeterministicFakeEmbedder : ITextEmbedder
    {
        public string EmbedderId => OnnxEmbeddingContract.EmbedderId;
        public string ExecutionProvider => "FakeCPU";
        public int Dimension => 4;
        public int EmbedCalls { get; private set; }

        public int TokenCount(string text) =>
            string.IsNullOrWhiteSpace(text) ? 0 : text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;

        public float[] Embed(string text, EmbeddingPurpose purpose)
        {
            EmbedCalls++;
            return VectorMath.L2Normalize(new[] { 1f, 2f, 3f, 4f });
        }

        public void Dispose() { }
    }

    private static (string ItemKey, string AttachmentKey) AddPdfItem(
        VaultDatabase db,
        string title,
        string fileName,
        IReadOnlyList<string> pageTexts)
    {
        using var doc = JsonDocument.Parse(
            $$"""{"title":{{JsonSerializer.Serialize(title)}},"kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(doc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var srcPdf = Path.Combine(db.VaultRoot, fileName);
        TestPdfBuilder.CreatePdf(srcPdf, pageTexts);
        var attKey = db.ImportLocalPdf(itemKey, srcPdf);
        File.Delete(srcPdf);
        return (itemKey, attKey);
    }

    [Fact]
    public async Task IndexLibraryAsync_IndexesPdfPersistsChunksAndSkipsWhenUnchanged()
    {
        using var db = new VaultDatabase(_vaultRoot);
        Assert.False(LibraryIndexer.HasChunks(db));

        var initialStats = LibraryIndexer.GetStats(db, isIndexing: false);
        Assert.Equal(0, initialStats.totalLocalPdfs);
        Assert.Equal(0, initialStats.indexedAttachments);

        AddPdfItem(db, "Transformer Architectures", "paper1.pdf", new[]
        {
            "Self-attention enables parallel sequence modeling across long contexts.",
            "Multi-head attention attends to information from different representation subspaces.",
        });

        var preStats = LibraryIndexer.GetStats(db, isIndexing: false);
        Assert.Equal(1, preStats.totalLocalPdfs);
        Assert.Equal(1, preStats.staleAttachments);
        Assert.Equal(0, preStats.indexedAttachments);

        using var embedder = new DeterministicFakeEmbedder();
        var progressEvents = new List<IndexProgress>();
        var first = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, p => progressEvents.Add(p), CancellationToken.None);

        Assert.Equal(1, first.indexed);
        Assert.Equal(0, first.skipped);
        Assert.Equal(0, first.failed);
        Assert.False(first.cancelled);
        Assert.True(first.stats.totalChunks >= 1);
        Assert.Equal(1, first.stats.indexedAttachments);
        Assert.Equal(0, first.stats.staleAttachments);
        Assert.True(LibraryIndexer.HasChunks(db));
        Assert.Contains(progressEvents, p => p.state == "done");
        Assert.True(embedder.EmbedCalls >= 1);

        // Verify fts_chunks was populated alongside chunks
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT COUNT(*) FROM fts_chunks";
            Assert.Equal(first.stats.totalChunks, Convert.ToInt32(cmd.ExecuteScalar()));
        }

        // Second run without rebuild should skip the unchanged attachment
        int callsAfterFirst = embedder.EmbedCalls;
        var second = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, onProgress: null, CancellationToken.None);

        Assert.Equal(0, second.indexed);
        Assert.Equal(1, second.skipped);
        Assert.Equal(0, second.failed);
        Assert.Equal(callsAfterFirst, embedder.EmbedCalls);

        // Rebuild forces re-indexing without duplicating chunk count
        var rebuilt = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: true, onProgress: null, CancellationToken.None);

        Assert.Equal(1, rebuilt.indexed);
        Assert.Equal(0, rebuilt.skipped);
        Assert.Equal(first.stats.totalChunks, rebuilt.stats.totalChunks);
    }

    [Fact]
    public async Task IndexSingleAttachmentAsync_OnlyIndexesTargetedAttachment()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var (_, att1) = AddPdfItem(db, "Paper One", "one.pdf", new[] { "Content for paper one." });
        AddPdfItem(db, "Paper Two", "two.pdf", new[] { "Content for paper two." });

        using var embedder = new DeterministicFakeEmbedder();
        var summary = await LibraryIndexer.IndexSingleAttachmentAsync(
            db, embedder, att1, onProgress: null, CancellationToken.None);

        Assert.Equal(1, summary.total);
        Assert.Equal(1, summary.indexed);
        Assert.Equal(1, summary.stats.indexedAttachments);
        Assert.Equal(1, summary.stats.staleAttachments);
    }

    [Fact]
    public async Task IndexLibraryAsync_IsolatesCorruptPdfFailuresAndRespectsCancellation()
    {
        using var db = new VaultDatabase(_vaultRoot);
        AddPdfItem(db, "Valid Paper", "valid.pdf", new[] { "Valid scientific paper text for indexing." });

        // Add a corrupt PDF attachment
        using var doc = JsonDocument.Parse("""{"title":"Corrupt Paper","kind":"journalArticle","year":2025}""");
        var itemObj = db.CreateItem(doc.RootElement);
        var corruptItemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;
        var corruptPath = Path.Combine(db.VaultRoot, "corrupt.pdf");
        File.WriteAllText(corruptPath, "%PDF-1.4\nnot a valid pdf body");
        db.ImportLocalPdf(corruptItemKey, corruptPath);
        File.Delete(corruptPath);

        using var embedder = new DeterministicFakeEmbedder();
        var summary = await LibraryIndexer.IndexLibraryAsync(
            db, embedder, rebuild: false, onProgress: null, CancellationToken.None);

        Assert.Equal(2, summary.total);
        Assert.Equal(1, summary.indexed);
        Assert.Equal(1, summary.failed);
        Assert.False(summary.cancelled);

        // Pre-cancelled token should cancel immediately without indexing
        using var cts = new CancellationTokenSource();
        cts.Cancel();
        var progress = new List<IndexProgress>();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            LibraryIndexer.IndexLibraryAsync(db, embedder, rebuild: true, p => progress.Add(p), cts.Token));
    }
}
