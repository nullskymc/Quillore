using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class WindowsDeltaAndAutoExportParityTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;
    private readonly VaultSessionCoordinator _vault;
    private readonly InMemoryCredentialStore _credentials = new();
    private readonly S3BlobClient _blobs = new();
    private readonly OnnxSearchService _search = new();
    private readonly GoogleDriveClient _google;
    private readonly FakeRpcHostAdapter _host;
    private readonly StubHttpMessageHandler _httpHandler = new();
    private readonly HttpClient _http;
    private readonly RpcDispatcher _rpc;

    public WindowsDeltaAndAutoExportParityTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-delta-parity-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
        _vault = new VaultSessionCoordinator(_vaultDir);
        _google = new GoogleDriveClient(_credentials);
        _host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        _http = new HttpClient(_httpHandler);
        _rpc = new RpcDispatcher(_vault, _credentials, _blobs, _search, _google, _host, _http);
    }

    public void Dispose()
    {
        _vault.Dispose();
        _search.Dispose();
        _http.Dispose();
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private async Task<JsonElement> CallOkAsync(RpcDispatcher rpc, string method, object? parameters = null)
    {
        var req = parameters is null
            ? JsonSerializer.Serialize(new { id = "req-1", method })
            : JsonSerializer.Serialize(new { id = "req-1", method, @params = parameters });
        var envelope = await rpc.HandleMessageAsync(req);
        Assert.True(envelope.response.ok, $"RPC '{method}' failed: {envelope.response.error?.message} ({envelope.response.error?.category})");
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(envelope.response.result));
        return doc.RootElement.Clone();
    }

    private Task<JsonElement> CallOkAsync(string method, object? parameters = null) =>
        CallOkAsync(_rpc, method, parameters);

    private static JsonElement AssertSingleUpsertItem(JsonElement response, string expectedItemKey)
    {
        Assert.True(response.TryGetProperty("delta", out var delta), "Expected 'delta' property on mutation response.");
        Assert.Equal(JsonValueKind.Object, delta.ValueKind);
        Assert.True(delta.TryGetProperty("upsertItems", out var upsertItems), "Expected 'delta.upsertItems'.");
        Assert.Equal(1, upsertItems.GetArrayLength());
        var item = upsertItems[0];
        Assert.Equal(expectedItemKey, item.GetProperty("key").GetString());
        foreach (var note in item.GetProperty("notes").EnumerateArray())
        {
            Assert.False(note.TryGetProperty("markdown", out _), "Delta item notes must omit full markdown bodies.");
        }
        return item;
    }

    [Fact]
    public async Task SevenPreviouslyBrokenMutations_ReturnIncrementalDeltaAndOmitNoteMarkdown()
    {
        // Seed an item with a long note so we also verify lazy-note omission on every delta.
        var created = await CallOkAsync("items.create", new { title = "Initial Title", year = 2022 });
        var itemKey = created.GetProperty("itemKey").GetString()!;
        await CallOkAsync("notes.save", new { itemKey, markdown = "# Long Note\n\nBody that must not appear in delta." });

        // 1. items.update
        var updated = await CallOkAsync("items.update", new
        {
            itemKey,
            title = "Updated Title",
            venue = "ICLR",
            year = 2025,
            authors = new[] { "Grace Hopper" },
        });
        var updatedItem = AssertSingleUpsertItem(updated, itemKey);
        Assert.Equal("Updated Title", updatedItem.GetProperty("title").GetString());
        Assert.Equal("ICLR", updatedItem.GetProperty("venue").GetString());
        Assert.Equal(2025, updatedItem.GetProperty("year").GetInt32());

        // 2. attachments.attachPDF
        var pdfPath = Path.Combine(_tempRoot, "attached.pdf");
        File.WriteAllText(pdfPath, "%PDF-1.4\n%%EOF\n");
        var attachPdfRes = await CallOkAsync("attachments.attachPDF", new { itemKey, path = pdfPath });
        var pdfAttKey = attachPdfRes.GetProperty("attachmentKey").GetString()!;
        var afterAttachPdf = AssertSingleUpsertItem(attachPdfRes, itemKey);
        Assert.Contains(
            pdfAttKey,
            afterAttachPdf.GetProperty("attachments").EnumerateArray().Select(a => a.GetProperty("key").GetString()));

        // 3. attachments.addFile
        var extraFile = Path.Combine(_tempRoot, "appendix.txt");
        File.WriteAllText(extraFile, "Appendix text");
        var addFileRes = await CallOkAsync("attachments.addFile", new { itemKey, paths = new[] { extraFile } });
        var fileAttKey = addFileRes.GetProperty("attachmentKey").GetString()!;
        var afterAddFile = AssertSingleUpsertItem(addFileRes, itemKey);
        Assert.Contains(
            fileAttKey,
            afterAddFile.GetProperty("attachments").EnumerateArray().Select(a => a.GetProperty("key").GetString()));

        // 4. attachments.addLink
        var addLinkRes = await CallOkAsync("attachments.addLink", new
        {
            itemKey,
            url = "https://example.org/code",
            title = "Code Repo",
        });
        var linkAttKey = addLinkRes.GetProperty("attachmentKey").GetString()!;
        var afterAddLink = AssertSingleUpsertItem(addLinkRes, itemKey);
        Assert.Contains(
            linkAttKey,
            afterAddLink.GetProperty("attachments").EnumerateArray().Select(a => a.GetProperty("key").GetString()));

        // 5. items.importPDF
        var importPdfPath = Path.Combine(_tempRoot, "Imported_Paper_2025.pdf");
        File.WriteAllText(importPdfPath, "%PDF-1.4\n%%EOF\n");
        var importRes = await CallOkAsync("items.importPDF", new
        {
            path = importPdfPath,
            collectionKeys = Array.Empty<string>(),
            tags = new[] { "pdf-import" },
        });
        var importedKey = importRes.GetProperty("itemKey").GetString()!;
        var importedItem = AssertSingleUpsertItem(importRes, importedKey);
        Assert.Equal("Imported Paper 2025", importedItem.GetProperty("title").GetString());
        Assert.Single(importedItem.GetProperty("attachments").EnumerateArray());

        // 6. items.ingest
        _httpHandler.Register(
            "https://api.crossref.org/works/10.1000%2Fdelta-test",
            """
            {
              "message": {
                "title": ["Published Delta Paper"],
                "author": [{"given": "Alan", "family": "Turing"}],
                "published": {"date-parts": [[2024]]},
                "container-title": ["Nature"],
                "URL": "https://doi.org/10.1000/delta-test",
                "type": "journal-article"
              }
            }
            """);
        var ingestRes = await CallOkAsync("items.ingest", new
        {
            source = "10.1000/delta-test",
            collectionKeys = Array.Empty<string>(),
            tags = new[] { "ingested" },
        });
        var ingestedKey = ingestRes.GetProperty("itemKey").GetString()!;
        var ingestedItem = AssertSingleUpsertItem(ingestRes, ingestedKey);
        Assert.Equal("Published Delta Paper", ingestedItem.GetProperty("title").GetString());

        // 7. items.refreshMetadata (preview vs apply)
        await CallOkAsync("items.update", new { itemKey = ingestedKey, title = "Old Draft Title", venue = "Preprint" });

        // Bind an auto-export rule to verify preview does NOT rewrite the .bib file.
        var previewBibPath = Path.Combine(_tempRoot, "preview-check.bib");
        await CallOkAsync("collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = previewBibPath,
            enabled = true,
        });
        var beforePreviewText = File.ReadAllText(previewBibPath);
        Assert.Contains("Old Draft Title", beforePreviewText);

        var preview = await CallOkAsync("items.refreshMetadata", new { itemKey = ingestedKey, apply = false });
        Assert.False(preview.GetProperty("applied").GetBoolean());
        Assert.False(preview.TryGetProperty("delta", out _), "Preview refreshMetadata must not return a delta.");
        Assert.Equal(beforePreviewText, File.ReadAllText(previewBibPath));

        var applied = await CallOkAsync("items.refreshMetadata", new { itemKey = ingestedKey, apply = true });
        Assert.True(applied.GetProperty("applied").GetBoolean());
        var refreshedItem = AssertSingleUpsertItem(applied, ingestedKey);
        Assert.Equal("Published Delta Paper", refreshedItem.GetProperty("title").GetString());
        Assert.Equal("Nature", refreshedItem.GetProperty("venue").GetString());
        Assert.Contains("Published Delta Paper", File.ReadAllText(previewBibPath));
    }

    [Fact]
    public async Task RemainingThirteenMutations_ReturnAccurateIncrementalDeltas()
    {
        var parentCol = (await CallOkAsync("collections.create", new { name = "Parent Col" })).GetProperty("key").GetString()!;
        var childCol = (await CallOkAsync("collections.create", new { name = "Child Col", parentKey = parentCol })).GetProperty("key").GetString()!;
        var otherCol = (await CallOkAsync("collections.create", new { name = "Other Col" })).GetProperty("key").GetString()!;

        var k1 = (await CallOkAsync("items.create", new { title = "Paper One", year = 2023 })).GetProperty("itemKey").GetString()!;
        var k2 = (await CallOkAsync("items.create", new { title = "Paper Two", year = 2024 })).GetProperty("itemKey").GetString()!;

        // 1. items.updateState
        var stateRes = await CallOkAsync("items.updateState", new
        {
            itemKey = k1,
            starred = true,
            readStatus = "reading",
            coverAnnotationKey = "ANN123",
        });
        var stateItem = AssertSingleUpsertItem(stateRes, k1);
        Assert.True(stateItem.GetProperty("starred").GetBoolean());
        Assert.Equal("reading", stateItem.GetProperty("readStatus").GetString());
        Assert.Equal("ANN123", stateItem.GetProperty("coverAnnotationKey").GetString());

        // 2. items.organize
        var orgRes = await CallOkAsync("items.organize", new
        {
            itemKey = k1,
            addCollections = new[] { parentCol },
            addTags = new[] { "alpha", "beta" },
        });
        var orgItem = AssertSingleUpsertItem(orgRes, k1);
        Assert.Contains(parentCol, orgItem.GetProperty("collectionKeys").EnumerateArray().Select(e => e.GetString()));
        Assert.Contains("alpha", orgItem.GetProperty("tags").EnumerateArray().Select(e => e.GetString()));

        // 3. items.batchOrganize
        var batchRes = await CallOkAsync("items.batchOrganize", new
        {
            itemKeys = new[] { k1, k2 },
            addCollections = new[] { otherCol },
            addTags = new[] { "shared" },
        });
        var batchItems = batchRes.GetProperty("delta").GetProperty("upsertItems").EnumerateArray().ToDictionary(i => i.GetProperty("key").GetString()!);
        Assert.Equal(2, batchItems.Count);
        Assert.Contains("shared", batchItems[k1].GetProperty("tags").EnumerateArray().Select(e => e.GetString()));
        Assert.Contains("shared", batchItems[k2].GetProperty("tags").EnumerateArray().Select(e => e.GetString()));

        // 4. tags.rename
        var renameTagRes = await CallOkAsync("tags.rename", new { from = "shared", to = "renamed-shared" });
        var renamedTagItems = renameTagRes.GetProperty("delta").GetProperty("upsertItems").EnumerateArray().ToDictionary(i => i.GetProperty("key").GetString()!);
        Assert.Equal(2, renamedTagItems.Count);
        Assert.Contains("renamed-shared", renamedTagItems[k1].GetProperty("tags").EnumerateArray().Select(e => e.GetString()));
        Assert.DoesNotContain("shared", renamedTagItems[k2].GetProperty("tags").EnumerateArray().Select(e => e.GetString()));

        // 5. tags.delete
        var deleteTagRes = await CallOkAsync("tags.delete", new { tag = "renamed-shared" });
        var deletedTagItems = deleteTagRes.GetProperty("delta").GetProperty("upsertItems").EnumerateArray().ToDictionary(i => i.GetProperty("key").GetString()!);
        Assert.Equal(2, deletedTagItems.Count);
        Assert.DoesNotContain("renamed-shared", deletedTagItems[k1].GetProperty("tags").EnumerateArray().Select(e => e.GetString()));
        Assert.DoesNotContain("renamed-shared", deletedTagItems[k2].GetProperty("tags").EnumerateArray().Select(e => e.GetString()));

        // 6. collections.rename
        var renameColRes = await CallOkAsync("collections.rename", new { collectionKey = otherCol, name = "Renamed Col" });
        var upsertCols = renameColRes.GetProperty("delta").GetProperty("upsertCollections");
        Assert.Equal(1, upsertCols.GetArrayLength());
        Assert.Equal(otherCol, upsertCols[0].GetProperty("key").GetString());
        Assert.Equal("Renamed Col", upsertCols[0].GetProperty("name").GetString());

        // 7. collections.delete (parent with child reparented to root)
        var deleteColRes = await CallOkAsync("collections.delete", new { collectionKey = parentCol });
        var deleteColDelta = deleteColRes.GetProperty("delta");
        Assert.Equal(new[] { parentCol }, deleteColDelta.GetProperty("removeCollectionKeys").EnumerateArray().Select(e => e.GetString()).ToArray());
        Assert.True(deleteColDelta.TryGetProperty("upsertCollections", out var reparentedCols));
        Assert.Single(reparentedCols.EnumerateArray());
        Assert.Equal(childCol, reparentedCols[0].GetProperty("key").GetString());
        Assert.Equal(JsonValueKind.Null, reparentedCols[0].GetProperty("parentKey").ValueKind);

        // Leaf collection delete omits upsertCollections
        var deleteLeafRes = await CallOkAsync("collections.delete", new { collectionKey = childCol });
        Assert.Equal(new[] { childCol }, deleteLeafRes.GetProperty("delta").GetProperty("removeCollectionKeys").EnumerateArray().Select(e => e.GetString()).ToArray());
        Assert.False(deleteLeafRes.GetProperty("delta").TryGetProperty("upsertCollections", out _));

        // 8-10. attachments.rename, attachments.setPrimary, attachments.delete
        var pdf1 = Path.Combine(_tempRoot, "first.pdf");
        var pdf2 = Path.Combine(_tempRoot, "second.pdf");
        File.WriteAllText(pdf1, "%PDF-1.4\n%%EOF\n");
        File.WriteAllText(pdf2, "%PDF-1.4\n%%EOF\n");
        var att1 = (await CallOkAsync("attachments.attachPDF", new { itemKey = k1, path = pdf1 })).GetProperty("attachmentKey").GetString()!;
        var att2 = (await CallOkAsync("attachments.attachPDF", new { itemKey = k1, path = pdf2 })).GetProperty("attachmentKey").GetString()!;

        var attRenameRes = await CallOkAsync("attachments.rename", new { attachmentKey = att1, title = "Main Manuscript" });
        var attRenamedItem = AssertSingleUpsertItem(attRenameRes, k1);
        Assert.Equal(
            "Main Manuscript",
            attRenamedItem.GetProperty("attachments").EnumerateArray().Single(a => a.GetProperty("key").GetString() == att1).GetProperty("title").GetString());

        var attPrimaryRes = await CallOkAsync("attachments.setPrimary", new { itemKey = k1, attachmentKey = att2 });
        var attPrimaryItem = AssertSingleUpsertItem(attPrimaryRes, k1);
        Assert.Equal(att2, attPrimaryItem.GetProperty("primaryAttachmentKey").GetString());

        var attDeleteRes = await CallOkAsync("attachments.delete", new { attachmentKey = att1 });
        var attDeletedItem = AssertSingleUpsertItem(attDeleteRes, k1);
        Assert.DoesNotContain(
            att1,
            attDeletedItem.GetProperty("attachments").EnumerateArray().Select(a => a.GetProperty("key").GetString()));

        // 11. items.trash
        var trashRes = await CallOkAsync("items.trash", new { itemKeys = new[] { k1, k2 } });
        var trashedItems = trashRes.GetProperty("delta").GetProperty("upsertItems").EnumerateArray().ToList();
        Assert.Equal(2, trashedItems.Count);
        Assert.All(trashedItems, i => Assert.Equal(JsonValueKind.Number, i.GetProperty("trashedAt").ValueKind));

        // 12. items.restore
        var restoreRes = await CallOkAsync("items.restore", new { itemKeys = new[] { k1, k2 } });
        var restoredItems = restoreRes.GetProperty("delta").GetProperty("upsertItems").EnumerateArray().ToList();
        Assert.Equal(2, restoredItems.Count);
        Assert.All(restoredItems, i => Assert.Equal(JsonValueKind.Null, i.GetProperty("trashedAt").ValueKind));

        // 13. items.purge
        var purgeRes = await CallOkAsync("items.purge", new { itemKeys = new[] { k1, k2 } });
        var removedKeys = purgeRes.GetProperty("delta").GetProperty("removeItemKeys").EnumerateArray().Select(e => e.GetString()).ToArray();
        Assert.Equal(new[] { k1, k2 }, removedKeys);
    }

    [Fact]
    public async Task SettingsGet_HydratesAutoExportBibRulesAcrossRestart()
    {
        var colKey = (await CallOkAsync("collections.create", new { name = "Thesis" })).GetProperty("key").GetString()!;
        var colBibPath = Path.Combine(_tempRoot, "bib", "thesis.bib");
        var allBibPath = Path.Combine(_tempRoot, "bib", "all.bib");

        await CallOkAsync("collections.setAutoExportBib", new { collectionKey = colKey, outputPath = colBibPath, enabled = true });
        await CallOkAsync("collections.setAutoExportBib", new { collectionKey = "all", outputPath = allBibPath, enabled = true });

        var settingsNow = await CallOkAsync("settings.get");
        var rulesNow = settingsNow.GetProperty("autoExportBib").EnumerateArray().ToList();
        Assert.Equal(2, rulesNow.Count);
        Assert.Contains(rulesNow, r => r.GetProperty("collectionKey").GetString() == colKey && r.GetProperty("outputPath").GetString() == colBibPath && r.GetProperty("enabled").GetBoolean());
        Assert.Contains(rulesNow, r => r.GetProperty("collectionKey").GetString() == "all" && r.GetProperty("outputPath").GetString() == allBibPath && r.GetProperty("enabled").GetBoolean());

        // Simulate app restart with a brand new VaultSessionCoordinator and RpcDispatcher.
        using var reopenedVault = new VaultSessionCoordinator(_vaultDir);
        using var reopenedSearch = new OnnxSearchService();
        var reopenedRpc = new RpcDispatcher(
            reopenedVault,
            _credentials,
            _blobs,
            reopenedSearch,
            _google,
            _host,
            _http);

        var settingsAfterRestart = await CallOkAsync(reopenedRpc, "settings.get");
        var rulesAfterRestart = settingsAfterRestart.GetProperty("autoExportBib").EnumerateArray().ToList();
        Assert.Equal(2, rulesAfterRestart.Count);
        Assert.Contains(rulesAfterRestart, r => r.GetProperty("collectionKey").GetString() == colKey && r.GetProperty("outputPath").GetString() == colBibPath);
        Assert.Contains(rulesAfterRestart, r => r.GetProperty("collectionKey").GetString() == "all" && r.GetProperty("outputPath").GetString() == allBibPath);
    }

    [Fact]
    public async Task AutoExportBib_UpdatesDiskAfterMutations_AndIsolatesUnwritablePaths()
    {
        var colKey = (await CallOkAsync("collections.create", new { name = "Reading List" })).GetProperty("key").GetString()!;
        var colBib = Path.Combine(_tempRoot, "exports", "reading.bib");
        var allBib = Path.Combine(_tempRoot, "exports", "all.bib");
        var unwritableDirPath = Path.Combine(_tempRoot, "exports", "blocked-dir");
        Directory.CreateDirectory(unwritableDirPath);

        // Bind a broken/unwritable rule (path is an existing directory) plus valid collection and "all" rules.
        var badColKey = (await CallOkAsync("collections.create", new { name = "Broken Target" })).GetProperty("key").GetString()!;
        await CallOkAsync("collections.setAutoExportBib", new { collectionKey = badColKey, outputPath = unwritableDirPath, enabled = true });
        await CallOkAsync("collections.setAutoExportBib", new { collectionKey = colKey, outputPath = colBib, enabled = true });
        await CallOkAsync("collections.setAutoExportBib", new { collectionKey = "all", outputPath = allBib, enabled = true });

        // items.create in collection -> both valid .bib files update despite the broken rule.
        var created = await CallOkAsync("items.create", new
        {
            title = "First Live Bib Paper",
            itemType = "journalArticle",
            authors = new[] { "Ada Lovelace" },
            year = 2024,
            collectionKeys = new[] { colKey },
        });
        var itemKey = created.GetProperty("itemKey").GetString()!;
        Assert.Contains("First Live Bib Paper", File.ReadAllText(colBib));
        Assert.Contains("First Live Bib Paper", File.ReadAllText(allBib));

        // items.update -> title revision propagates to .bib files, primary RPC succeeds with delta.
        var updated = await CallOkAsync("items.update", new { itemKey, title = "Revised Live Bib Paper", year = 2025 });
        AssertSingleUpsertItem(updated, itemKey);
        Assert.Contains("Revised Live Bib Paper", File.ReadAllText(colBib));
        Assert.DoesNotContain("First Live Bib Paper", File.ReadAllText(colBib));
        Assert.Contains("Revised Live Bib Paper", File.ReadAllText(allBib));

        // items.organize removing item from collection -> removed from collection .bib, kept in "all" .bib.
        await CallOkAsync("items.organize", new { itemKey, removeCollections = new[] { colKey } });
        Assert.DoesNotContain("Revised Live Bib Paper", File.ReadAllText(colBib));
        Assert.Contains("Revised Live Bib Paper", File.ReadAllText(allBib));

        // items.batchOrganize adding item back -> reappears in collection .bib.
        await CallOkAsync("items.batchOrganize", new { itemKeys = new[] { itemKey }, addCollections = new[] { colKey } });
        Assert.Contains("Revised Live Bib Paper", File.ReadAllText(colBib));

        // items.trash -> disappears from both .bib files.
        await CallOkAsync("items.trash", new { itemKeys = new[] { itemKey } });
        Assert.DoesNotContain("Revised Live Bib Paper", File.ReadAllText(colBib));
        Assert.DoesNotContain("Revised Live Bib Paper", File.ReadAllText(allBib));

        // items.restore -> reappears in both .bib files.
        await CallOkAsync("items.restore", new { itemKeys = new[] { itemKey } });
        Assert.Contains("Revised Live Bib Paper", File.ReadAllText(colBib));
        Assert.Contains("Revised Live Bib Paper", File.ReadAllText(allBib));

        // items.purge -> permanently removed from both .bib files.
        await CallOkAsync("items.purge", new { itemKeys = new[] { itemKey } });
        Assert.DoesNotContain("Revised Live Bib Paper", File.ReadAllText(colBib));
        Assert.DoesNotContain("Revised Live Bib Paper", File.ReadAllText(allBib));
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _store = new();
        public void Set(string service, string account, string secret) => _store[(service, account)] = secret;
        public string? Get(string service, string account) => _store.TryGetValue((service, account), out var v) ? v : null;
        public void Delete(string service, string account) => _store.Remove((service, account));
    }

    private sealed class FakeRpcHostAdapter : IRpcHostAdapter
    {
        private readonly string _defaultVaultDir;
        public FakeRpcHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;
        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => Task.FromResult<IReadOnlyList<string>>(Array.Empty<string>());
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public bool OpenExternalUri(Uri uri) => true;
        public bool OpenLocalFile(string fullPath) => true;
        public bool RevealInFileManager(string fullPath) => true;
        public void OpenReaderWindow(string vaultRoot, string query) { }
        public void SetWindowTitle(string title) { }
        public void CloseWindow() { }
        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect) { }
        public void EmitEvent(string eventName, object? payload) { }
        public void SaveVaultRootConfig(string vaultDir) { }
        public string GetDefaultVaultDir() => _defaultVaultDir;
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Dictionary<string, string> _responses = new(StringComparer.OrdinalIgnoreCase);
        public void Register(string url, string body) => _responses[url] = body;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var url = request.RequestUri?.AbsoluteUri ?? "";
            if (_responses.TryGetValue(url, out var body))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(body, Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }
    }
}
