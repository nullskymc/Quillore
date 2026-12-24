using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using UglyToad.PdfPig.Content;
using UglyToad.PdfPig.Core;
using UglyToad.PdfPig.Fonts.Standard14Fonts;
using UglyToad.PdfPig.Writer;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class WindowsCliParityAndSafetyTests : IDisposable
{
    private readonly string _tempDir;

    public WindowsCliParityAndSafetyTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-parity-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempDir))
                Directory.Delete(_tempDir, recursive: true);
        }
        catch { }
    }

    [Fact]
    public void PdfQuoteLocator_And_AddAnnotation_ComputesValidBoundingBoxRects()
    {
        var vaultRoot = Path.Combine(_tempDir, "vault-pdf");
        var pdfPath = Path.Combine(_tempDir, "sample.pdf");
        CreateSamplePdf(pdfPath, new[]
        {
            "Entropy minimization improves test time adaptation",
            "across distribution shifts in modern benchmarks.",
        });

        // Single-line exact match
        var single = PdfQuoteLocator.Locate(pdfPath, 1, "test time adaptation");
        Assert.Equal(0, single.PageIndex);
        Assert.Single(single.Rects);
        AssertValidRect(single.Rects[0]);

        // Multi-line match across two lines
        var multi = PdfQuoteLocator.Locate(pdfPath, 1, "adaptation across distribution");
        Assert.Equal(2, multi.Rects.Count);
        foreach (var r in multi.Rects) AssertValidRect(r);

        // Case-insensitive match
        var ci = PdfQuoteLocator.Locate(pdfPath, 1, "ENTROPY MINIMIZATION");
        Assert.Single(ci.Rects);
        AssertValidRect(ci.Rects[0]);

        // Missing quote fails clearly with exit code 4
        var missingEx = Assert.Throws<CliErrorException>(() =>
            PdfQuoteLocator.Locate(pdfPath, 1, "phrase that does not exist"));
        Assert.Equal(4, missingEx.ExitCode);

        // Out-of-range page fails with exit code 2
        var pageEx = Assert.Throws<CliErrorException>(() =>
            PdfQuoteLocator.Locate(pdfPath, 2, "Entropy"));
        Assert.Equal(2, pageEx.ExitCode);

        // AddAnnotation stores non-empty rects in SQLite position_json
        using var db = new VaultDatabase(vaultRoot);
        var item = CreateTestItem(db, "Test-Time Adaptation");
        db.ImportLocalPdf(item.item_key, pdfPath);

        var added = LibraryCliService.AddAnnotation(
            db,
            item.item_key,
            page1Based: 1,
            text: "Entropy minimization",
            comment: "Core claim",
            color: "#ffd400",
            toNote: false);

        using var addedDoc = JsonDocument.Parse(JsonSerializer.Serialize(added));
        var annKey = addedDoc.RootElement.GetProperty("key").GetString()!;
        var returnedRects = addedDoc.RootElement.GetProperty("rects");
        Assert.True(returnedRects.GetArrayLength() >= 1);

        // Verify persisted position_json in SQLite has non-empty rects
        string? posJson;
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT position_json FROM annotations WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", annKey);
            posJson = cmd.ExecuteScalar() as string;
        }
        Assert.False(string.IsNullOrWhiteSpace(posJson));
        using var posDoc = JsonDocument.Parse(posJson!);
        var storedRects = posDoc.RootElement.GetProperty("rects");
        Assert.True(storedRects.GetArrayLength() >= 1);
        var firstRect = storedRects[0];
        Assert.Equal(4, firstRect.GetArrayLength());
        Assert.True(firstRect[2].GetDouble() > firstRect[0].GetDouble());
        Assert.True(firstRect[3].GetDouble() > firstRect[1].GetDouble());

        // Unmatched quote must not insert an annotation row
        var unmatchedEx = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.AddAnnotation(db, item.item_key, 1, "not in this pdf", null, null, false));
        Assert.Equal(4, unmatchedEx.ExitCode);
    }

    [Fact]
    public void NoteAndAnnotationMutations_EnforceItemOwnership()
    {
        var vaultRoot = Path.Combine(_tempDir, "vault-ownership");
        var pdfPath = Path.Combine(_tempDir, "paper.pdf");
        CreateSamplePdf(pdfPath, new[] { "Attention is all you need for sequence transduction." });

        using var db = new VaultDatabase(vaultRoot);
        var itemA = CreateTestItem(db, "Paper A");
        var itemB = CreateTestItem(db, "Paper B");
        db.ImportLocalPdf(itemA.item_key, pdfPath);

        var noteResult = LibraryCliService.SaveNoteForCli(db, itemA.item_key, null, "# Original A");
        var noteAKey = JsonDocument.Parse(JsonSerializer.Serialize(noteResult))
            .RootElement.GetProperty("note_key").GetString()!;

        var annResult = LibraryCliService.AddAnnotation(db, itemA.item_key, 1, "Attention is all you need", "Initial", "#ffd400", false);
        var annAKey = JsonDocument.Parse(JsonSerializer.Serialize(annResult))
            .RootElement.GetProperty("key").GetString()!;

        // Cross-item note overwrite is rejected
        var saveEx = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.SaveNoteForCli(db, itemB.item_key, noteAKey, "# Hijacked"));
        Assert.Equal(4, saveEx.ExitCode);

        // Cross-item note delete is rejected
        var delNoteEx = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.DeleteNote(db, itemB.item_key, noteAKey));
        Assert.Equal(4, delNoteEx.ExitCode);

        // Cross-item annotation update is rejected
        var updAnnEx = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.UpdateAnnotation(db, itemB.item_key, annAKey, "Hijacked", "#ff0000"));
        Assert.Equal(4, updAnnEx.ExitCode);

        // Cross-item annotation delete is rejected
        var delAnnEx = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.DeleteAnnotation(db, itemB.item_key, annAKey));
        Assert.Equal(4, delAnnEx.ExitCode);

        // Verify item A's note and annotation are still intact and unmodified
        using var notesDoc = JsonDocument.Parse(JsonSerializer.Serialize(LibraryCliService.GetNotes(db, itemA.item_key)));
        Assert.Equal("# Original A", notesDoc.RootElement.GetProperty("notes")[0].GetProperty("markdown").GetString());

        using var annsDoc = JsonDocument.Parse(JsonSerializer.Serialize(LibraryCliService.ListAnnotationsForCli(db, itemA.item_key)));
        Assert.Equal("Initial", annsDoc.RootElement.GetProperty("annotations")[0].GetProperty("comment").GetString());

        // Same-item mutations succeed
        LibraryCliService.SaveNoteForCli(db, itemA.item_key, noteAKey, "# Updated A");
        LibraryCliService.UpdateAnnotation(db, itemA.item_key, annAKey, "Updated", "#2ea8e5");
        LibraryCliService.DeleteNote(db, itemA.item_key, noteAKey);
        LibraryCliService.DeleteAnnotation(db, itemA.item_key, annAKey);
    }

    [Fact]
    public async Task VaultSyncService_FullPipeline_AndFlags_ExecuteExpectedPhases()
    {
        var vaultRoot = Path.Combine(_tempDir, "vault-sync");
        var blobDir = Path.Combine(_tempDir, "local-blobs");
        var autoBibPath = Path.Combine(_tempDir, "auto-export", "refs.bib");
        var pdfPath = Path.Combine(_tempDir, "sync-paper.pdf");
        Directory.CreateDirectory(blobDir);
        CreateSamplePdf(pdfPath, new[] { "Synced paper body text." });

        var creds = new MemoryCredentialStore();
        var autoExportBibStore = new AutoExportBibStore(Path.Combine(_tempDir, "user-config.json"));
        using var db = new VaultDatabase(vaultRoot);
        db.SetSyncState("blob_backend", "local");
        LocalBlobSettings.SetPath(creds, vaultRoot, blobDir);
        autoExportBibStore.SetRule(vaultRoot, "all", autoBibPath, enabled: true);

        var item = CreateTestItem(db, "Synced Paper");
        var attKey = db.ImportLocalPdf(item.item_key, pdfPath);

        PostgresSyncSettings.SetEndpoint(creds, "https://sync.example.test");
        PostgresSyncSettings.SetStaticToken(creds, "https://sync.example.test", "test-jwt");

        var rpcCalls = new List<string>();
        using var http = new HttpClient(new RecordingSyncHandler(rpcCalls));
        using var pg = new PostgresSyncClient(db, http);
        using var google = new GoogleDriveClient(creds);
        using var blobs = new S3BlobClient();

        // 1. Dry-run: makes no HTTP calls and writes no blobs or bib
        var dryRes = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(DryRun: true),
            autoExportBibStore: autoExportBibStore);
        Assert.True(dryRes.DryRun);
        Assert.Empty(rpcCalls);
        Assert.Empty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));
        Assert.False(File.Exists(autoBibPath));

        // 2. --meta-only: pull -> push, skips blob upload
        var metaRes = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(MetaOnly: true),
            autoExportBibStore: autoExportBibStore);
        Assert.Null(metaRes.Files);
        Assert.Equal(new[] { "rpc/sync_pull", "rpc/sync_push" }, rpcCalls);
        Assert.Empty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));
        Assert.True(File.Exists(autoBibPath));

        // 3. --files: uploads PDF without calling Postgres RPCs
        rpcCalls.Clear();
        var filesRes = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(FilesOnly: true),
            autoExportBibStore: autoExportBibStore);
        Assert.NotNull(filesRes.Files);
        Assert.Equal(1, filesRes.Files!.Uploaded);
        Assert.Empty(rpcCalls);
        Assert.NotEmpty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        // 4. Full sync (default): pull -> attachment file sync -> push -> auto-export bib
        rpcCalls.Clear();
        var pdfPath2 = Path.Combine(_tempDir, "sync-paper-2.pdf");
        CreateSamplePdf(pdfPath2, new[] { "Second synced paper." });
        var item2 = CreateTestItem(db, "Synced Paper 2");
        db.ImportLocalPdf(item2.item_key, pdfPath2);

        var fullRes = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(),
            autoExportBibStore: autoExportBibStore);
        Assert.True(fullRes.Ok);
        Assert.NotNull(fullRes.Files);
        Assert.Equal(1, fullRes.Files!.Uploaded);
        Assert.Equal(new[] { "rpc/sync_pull", "rpc/sync_push" }, rpcCalls);
        Assert.Contains("Synced Paper 2", File.ReadAllText(autoBibPath));
    }

    [Fact]
    public async Task PostgresSyncClient_PushAsync_ForceAllAndDryRun_SupportsPgMigrate()
    {
        var vaultRoot = Path.Combine(_tempDir, "vault-migrate");
        using var db = new VaultDatabase(vaultRoot);
        var item = CreateTestItem(db, "Already Synced Item");

        // Mark item as already synced
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET sync_state = 'synced' WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", item.item_key);
            cmd.ExecuteNonQuery();
        }

        var rpcCalls = new List<string>();
        using var http = new HttpClient(new RecordingSyncHandler(rpcCalls));
        using var pg = new PostgresSyncClient(db, http);
        Func<bool, Task<string>> tok = _ => Task.FromResult("jwt");

        // Normal push finds 0 dirty rows
        Assert.Equal(0, await pg.PushAsync("https://sync.example.test", tok, false));
        Assert.Empty(rpcCalls);

        // forceAll + dryRun counts the synced row without hitting HTTP
        var dryCount = await pg.PushAsync("https://sync.example.test", tok, false, forceAll: true, dryRun: true);
        Assert.Equal(1, dryCount);
        Assert.Empty(rpcCalls);

        // forceAll live pushes the synced row
        var pushedCount = await pg.PushAsync("https://sync.example.test", tok, false, forceAll: true, dryRun: false);
        Assert.Equal(1, pushedCount);
        Assert.Equal(new[] { "rpc/sync_push" }, rpcCalls);
    }

    private static ItemDetailDto CreateTestItem(VaultDatabase db, string title) =>
        LibraryCliService.CreateItemFull(
            db,
            title: title,
            itemType: "journalArticle",
            authors: new List<string> { "Ada Lovelace" },
            year: 2025,
            venue: "NeurIPS",
            doi: null,
            arxiv: null,
            url: null,
            abs: null,
            citeKey: null,
            cols: new List<string>(),
            tags: new List<string>());

    private static void CreateSamplePdf(string path, string[] lines)
    {
        var builder = new PdfDocumentBuilder();
        var font = builder.AddStandard14Font(Standard14Font.Helvetica);
        var page = builder.AddPage(PageSize.A4);
        double y = 750;
        foreach (var line in lines)
        {
            page.AddText(line, 12, new PdfPoint(50, y), font);
            y -= 20;
        }
        File.WriteAllBytes(path, builder.Build());
    }

    private static void AssertValidRect(double[] rect)
    {
        Assert.Equal(4, rect.Length);
        Assert.True(rect[2] > rect[0], $"Expected x2 > x1, got [{string.Join(", ", rect)}]");
        Assert.True(rect[3] > rect[1], $"Expected y2 > y1, got [{string.Join(", ", rect)}]");
    }

    private sealed class MemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _map = new();
        public void Set(string service, string account, string secret) => _map[(service, account)] = secret;
        public string? Get(string service, string account) => _map.TryGetValue((service, account), out var v) ? v : null;
        public void Delete(string service, string account) => _map.Remove((service, account));
    }

    private sealed class RecordingSyncHandler : HttpMessageHandler
    {
        private readonly List<string> _calls;

        public RecordingSyncHandler(List<string> calls) => _calls = calls;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath.TrimStart('/');
            _calls.Add(path);

            if (path.EndsWith("rpc/sync_pull", StringComparison.Ordinal))
            {
                const string json = """{"nextSeq":1,"hasMore":false,"changes":{"collections":[],"items":[],"attachments":[],"notes":[],"annotations":[]}}""";
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json"),
                };
            }

            if (path.EndsWith("rpc/sync_push", StringComparison.Ordinal))
            {
                var body = request.Content is not null ? await request.Content.ReadAsStringAsync(cancellationToken) : "{}";
                using var doc = JsonDocument.Parse(body);
                var applied = new List<object>();
                long seq = 10;
                if (doc.RootElement.TryGetProperty("p_mutations", out var muts) && muts.ValueKind == JsonValueKind.Array)
                {
                    foreach (var m in muts.EnumerateArray())
                    {
                        applied.Add(new
                        {
                            entity = m.GetProperty("entity").GetString(),
                            key = m.GetProperty("key").GetString(),
                            seq = ++seq,
                        });
                    }
                }
                var resp = JsonSerializer.Serialize(new { applied, conflicts = Array.Empty<object>(), serverSeq = seq });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(resp, Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }
    }
}
