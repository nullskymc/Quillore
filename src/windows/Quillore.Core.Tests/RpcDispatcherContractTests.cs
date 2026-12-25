using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class RpcDispatcherContractTests : IDisposable
{
    /// <summary>
    /// All 72 cross-platform RPC methods defined in src/web/src/types.ts
    /// (excluding macOS-only pdf.* and remoteSearch.* methods).
    /// </summary>
    public static readonly string[] All72CrossPlatformMethods =
    {
        "version",
        "ping",
        "settings.get",
        "settings.getLanguage",
        "settings.setLanguage",
        "settings.chooseVault",
        "system.openExternal",
        "system.showContextMenu",
        "window.openReader",
        "window.setTitle",
        "window.close",
        "library.snapshot",
        "search.query",
        "settings.blobConfig",
        "settings.saveBlobConfig",
        "settings.testPostgresSync",
        "settings.chooseBlobDirectory",
        "settings.googleDriveStatus",
        "settings.saveGoogleDriveClient",
        "settings.clearGoogleDriveClient",
        "sync.googleDriveLogin",
        "sync.googleDriveCancel",
        "sync.googleDriveLogout",
        "sync.status",
        "sync.runNow",
        "items.organize",
        "items.create",
        "items.update",
        "items.updateState",
        "items.trash",
        "items.restore",
        "items.purge",
        "items.batchOrganize",
        "items.refreshMetadata",
        "items.reveal",
        "items.ingest",
        "items.importPDF",
        "tags.rename",
        "tags.delete",
        "attachments.attachPDF",
        "attachments.addFile",
        "attachments.addLink",
        "attachments.rename",
        "attachments.setPrimary",
        "attachments.delete",
        "attachments.open",
        "attachments.reveal",
        "attachments.setDropTarget",
        "collections.create",
        "collections.rename",
        "collections.delete",
        "collections.setAutoExportBib",
        "notes.save",
        "notes.delete",
        "sync.listConflicts",
        "sync.resolveConflict",
        "attachments.materialize",
        "cli.status",
        "cli.install",
        "cli.uninstall",
        "model.status",
        "model.install",
        "model.cancel",
        "model.uninstall",
        "search.indexStatus",
        "search.reindex",
        "search.cancelIndex",
        "annotations.list",
        "onboarding.inspect",
        "onboarding.chooseLocation",
        "onboarding.createEmpty",
        "onboarding.openExisting",
    };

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

    public RpcDispatcherContractTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-rpc-test-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
        _vault = new VaultSessionCoordinator(_vaultDir);
        _google = new GoogleDriveClient(_credentials);
        _host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        _http = new HttpClient(_httpHandler);
        _rpc = new RpcDispatcher(
            _vault,
            _credentials,
            _blobs,
            _search,
            _google,
            _host,
            _http,
            userConfigPath: Path.Combine(_tempRoot, "user-config", "config.json"));
    }

    public void Dispose()
    {
        _vault.Dispose();
        _search.Dispose();
        _http.Dispose();
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private async Task<JsonElement> CallOkAsync(string method, object? parameters = null)
    {
        var req = parameters is null
            ? JsonSerializer.Serialize(new { id = "req-1", method })
            : JsonSerializer.Serialize(new { id = "req-1", method, @params = parameters });
        var envelope = await _rpc.HandleMessageAsync(req);
        Assert.True(envelope.response.ok, $"RPC '{method}' failed unexpectedly: {envelope.response.error?.message} ({envelope.response.error?.category})");
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(envelope.response.result));
        return doc.RootElement.Clone();
    }

    private async Task<RpcReplyEnvelope> CallRawAsync(string rawJson) =>
        await _rpc.HandleMessageAsync(rawJson);

    [Fact]
    public async Task All72CrossPlatformMethods_DispatchWithoutNotSupportedException()
    {
        Assert.Equal(72, All72CrossPlatformMethods.Length);
        Assert.Equal(72, All72CrossPlatformMethods.Distinct(StringComparer.Ordinal).Count());

        // Avoid launching external installers/browsers for side-effect-heavy methods;
        // every other method runs with empty params to verify no NotSupportedException or InvalidOperationException.
        var skipLiveExecution = new HashSet<string>(StringComparer.Ordinal)
        {
            "sync.googleDriveLogin",
            "model.install",
            "model.uninstall",
            "cli.install",
            "cli.uninstall",
            "settings.testPostgresSync",
            "sync.runNow",
            "search.reindex",
        };

        foreach (var method in All72CrossPlatformMethods)
        {
            if (skipLiveExecution.Contains(method))
            {
                continue;
            }

            var envelope = await CallRawAsync(JsonSerializer.Serialize(new { id = method, method }));
            if (!envelope.response.ok)
            {
                Assert.NotNull(envelope.response.error);
                Assert.DoesNotContain("Method not implemented", envelope.response.error!.message, StringComparison.OrdinalIgnoreCase);
                Assert.NotEqual("unexpected", envelope.response.error.category);
            }
        }

        // Verify skipped methods are also registered in the dispatcher (triggering structured errors, not NotSupportedException).
        var pgReply = await CallRawAsync(JsonSerializer.Serialize(new { id = "pg", method = "settings.testPostgresSync" }));
        Assert.False(pgReply.response.ok);
        Assert.Equal("vault", pgReply.response.error?.category);

        var syncReply = await CallRawAsync(JsonSerializer.Serialize(new { id = "sync", method = "sync.runNow" }));
        Assert.False(syncReply.response.ok);
        Assert.Equal("vault", syncReply.response.error?.category);

        // Verify unknown method still reports NotSupportedException.
        var unknownReply = await CallRawAsync(JsonSerializer.Serialize(new { id = "unk", method = "nonexistent.method" }));
        Assert.False(unknownReply.response.ok);
        Assert.Contains("Method not implemented", unknownReply.response.error?.message);
    }

    [Fact]
    public async Task OmittedOrNullParams_NormalizedToEmptyObject_NeverThrowsInvalidOperationException()
    {
        // Omitted params on parameterless methods succeed cleanly.
        var ping = await CallRawAsync("""{"id":"1","method":"ping"}""");
        Assert.True(ping.response.ok);

        var snapshot = await CallRawAsync("""{"id":"2","method":"library.snapshot","params":null}""");
        Assert.True(snapshot.response.ok);

        var search = await CallRawAsync("""{"id":"3","method":"search.query"}""");
        Assert.True(search.response.ok);

        // Direct DispatchAsync with default(JsonElement) (JsonValueKind.Undefined) works without crashing.
        var direct = await _rpc.DispatchAsync("version", default(JsonElement));
        Assert.NotNull(direct);

        // Omitted params on methods requiring parameters returns structured invalidFormat error, never InvalidOperationException.
        foreach (var method in new[] { "notes.delete", "collections.rename", "collections.delete", "items.updateState", "items.trash", "items.restore", "items.purge", "items.reveal" })
        {
            var reply = await CallRawAsync(JsonSerializer.Serialize(new { id = method, method }));
            Assert.False(reply.response.ok);
            Assert.Equal("invalidFormat", reply.response.error?.category);
        }
    }

    [Fact]
    public async Task NotesSaveAndDelete_MatchWebClientNoteKeyContract()
    {
        var created = await CallOkAsync("items.create", new { title = "Note Test Paper", itemType = "journalArticle" });
        var itemKey = created.GetProperty("itemKey").GetString()!;

        // Create new note: response MUST contain non-empty noteKey (edit-state.ts:L149-L151).
        var saved = await CallOkAsync("notes.save", new { itemKey, markdown = "# My Heading\n\nBody text" });
        var noteKey = saved.GetProperty("noteKey").GetString();
        Assert.False(string.IsNullOrWhiteSpace(noteKey));
        Assert.False(string.IsNullOrWhiteSpace(saved.GetProperty("updatedAt").GetString()));

        // Update existing note preserves noteKey.
        var updated = await CallOkAsync("notes.save", new { itemKey, noteKey, markdown = "# Updated\n\nNew body" });
        Assert.Equal(noteKey, updated.GetProperty("noteKey").GetString());

        // Delete using web client's { noteKey } payload (edit-state.ts:L207).
        var deleted = await CallOkAsync("notes.delete", new { noteKey });
        Assert.Equal(noteKey, deleted.GetProperty("noteKey").GetString());

        // Confirm note is removed from library.snapshot.
        var snap = await CallOkAsync("library.snapshot");
        var item = snap.GetProperty("items").EnumerateArray().Single(i => i.GetProperty("key").GetString() == itemKey);
        Assert.Empty(item.GetProperty("notes").EnumerateArray());
    }

    [Fact]
    public async Task CollectionsCrudAndAutoExportBib_MatchWebClientCollectionKeyContract()
    {
        var created = await CallOkAsync("collections.create", new { name = "ML Papers", parentKey = (string?)null });
        var collectionKey = created.GetProperty("key").GetString()!;
        Assert.False(string.IsNullOrWhiteSpace(collectionKey));

        // Rename using { collectionKey, name } (edit-state.ts:L834).
        var renamed = await CallOkAsync("collections.rename", new { collectionKey, name = "Deep Learning" });
        Assert.Equal("Deep Learning", renamed.GetProperty("name").GetString());

        // Create an item in the collection and bind auto-export BibTeX.
        var itemRes = await CallOkAsync("items.create", new
        {
            title = "Attention Is All You Need",
            itemType = "conferencePaper",
            authors = new[] { "Ashish Vaswani", "Noam Shazeer" },
            year = 2017,
            venue = "NeurIPS",
            collectionKeys = new[] { collectionKey },
        });
        Assert.False(string.IsNullOrWhiteSpace(itemRes.GetProperty("itemKey").GetString()));

        var bibOutPath = Path.Combine(_tempRoot, "exports", "refs.bib");
        _host.NextSaveBibPath = bibOutPath;
        var bindRes = await CallOkAsync("collections.setAutoExportBib", new { collectionKey, chooseFile = true, enabled = true });
        Assert.False(bindRes.GetProperty("cancelled").GetBoolean());
        Assert.Single(bindRes.GetProperty("rules").EnumerateArray());
        Assert.True(File.Exists(bibOutPath));
        Assert.Contains("Attention Is All You Need", File.ReadAllText(bibOutPath));

        // Disable auto-export BibTeX.
        var unbindRes = await CallOkAsync("collections.setAutoExportBib", new { collectionKey, chooseFile = false, enabled = false });
        Assert.Empty(unbindRes.GetProperty("rules").EnumerateArray());

        // Delete using { collectionKey } (edit-state.ts:L867).
        var deleted = await CallOkAsync("collections.delete", new { collectionKey });
        Assert.Equal(collectionKey, deleted.GetProperty("collectionKey").GetString());

        var snap = await CallOkAsync("library.snapshot");
        Assert.Empty(snap.GetProperty("collections").EnumerateArray());
    }

    [Fact]
    public async Task ItemsTrashRestorePurge_SoftTrashesBatchAndOnlyPurgeDeletesPermanently()
    {
        var k1 = (await CallOkAsync("items.create", new { title = "Paper One" })).GetProperty("itemKey").GetString()!;
        var k2 = (await CallOkAsync("items.create", new { title = "Paper Two" })).GetProperty("itemKey").GetString()!;

        // Attach a local PDF to k1 to verify items.trash does NOT delete local user files.
        var samplePdf = Path.Combine(_tempRoot, "sample.pdf");
        File.WriteAllText(samplePdf, "%PDF-1.4\n%%EOF\n");
        var attKey = (await CallOkAsync("attachments.attachPDF", new { itemKey = k1, path = samplePdf }))
            .GetProperty("attachmentKey").GetString()!;

        string storedPdfPath;
        using (var lease = _vault.AcquireLease())
        {
            storedPdfPath = lease.Db.ResolveSafePath(lease.Db.GetAttachmentRelPath(attKey)!);
        }
        Assert.True(File.Exists(storedPdfPath));

        // Soft-trash batch via { itemKeys: [k1, k2] }.
        var trashRes = await CallOkAsync("items.trash", new { itemKeys = new[] { k1, k2 } });
        Assert.Equal(2, trashRes.GetProperty("itemKeys").GetArrayLength());

        var snapAfterTrash = await CallOkAsync("library.snapshot");
        var itemsAfterTrash = snapAfterTrash.GetProperty("items").EnumerateArray().ToList();
        Assert.Equal(2, itemsAfterTrash.Count);
        Assert.All(itemsAfterTrash, item => Assert.Equal(JsonValueKind.Number, item.GetProperty("trashedAt").ValueKind));
        Assert.True(File.Exists(storedPdfPath));

        // Restore batch via { itemKeys: [k1, k2] }.
        await CallOkAsync("items.restore", new { itemKeys = new[] { k1, k2 } });
        var snapAfterRestore = await CallOkAsync("library.snapshot");
        var itemsAfterRestore = snapAfterRestore.GetProperty("items").EnumerateArray().ToList();
        Assert.Equal(2, itemsAfterRestore.Count);
        Assert.All(itemsAfterRestore, item => Assert.Equal(JsonValueKind.Null, item.GetProperty("trashedAt").ValueKind));

        // Purge batch via { itemKeys: [k1, k2] } permanently removes rows.
        await CallOkAsync("items.purge", new { itemKeys = new[] { k1, k2 } });
        var snapAfterPurge = await CallOkAsync("library.snapshot");
        Assert.Empty(snapAfterPurge.GetProperty("items").EnumerateArray());
    }

    [Fact]
    public async Task ItemsUpdateStateUpdateOrganizeBatchOrganizeAndReveal_MatchWebContracts()
    {
        var col1 = (await CallOkAsync("collections.create", new { name = "Col A" })).GetProperty("key").GetString()!;
        var col2 = (await CallOkAsync("collections.create", new { name = "Col B" })).GetProperty("key").GetString()!;
        var k1 = (await CallOkAsync("items.create", new { title = "Original Title", year = 2020 })).GetProperty("itemKey").GetString()!;
        var k2 = (await CallOkAsync("items.create", new { title = "Second Paper", year = 2021 })).GetProperty("itemKey").GetString()!;

        // items.update
        await CallOkAsync("items.update", new
        {
            itemKey = k1,
            title = "Revised Title",
            venue = "ICML",
            year = 2024,
            authors = new[] { "Jane Doe", "John Smith" },
            @abstract = "Updated abstract text.",
        });

        // items.updateState using { itemKey, starred, readStatus, coverAnnotationKey }
        await CallOkAsync("items.updateState", new
        {
            itemKey = k1,
            starred = true,
            readStatus = "reading",
            coverAnnotationKey = "ANN00001",
        });

        // items.organize
        var orgRes = await CallOkAsync("items.organize", new
        {
            itemKey = k1,
            addCollections = new[] { col1 },
            removeCollections = Array.Empty<string>(),
            addTags = new[] { "transformers", "llm" },
            removeTags = Array.Empty<string>(),
        });
        Assert.Contains(col1, orgRes.GetProperty("collectionKeys").EnumerateArray().Select(e => e.GetString()));
        Assert.Contains("transformers", orgRes.GetProperty("tags").EnumerateArray().Select(e => e.GetString()));

        // items.batchOrganize
        await CallOkAsync("items.batchOrganize", new
        {
            itemKeys = new[] { k1, k2 },
            addCollections = new[] { col2 },
            removeCollections = Array.Empty<string>(),
            addTags = new[] { "shared-tag" },
            removeTags = Array.Empty<string>(),
        });

        // items.reveal using { itemKey } (Reader.tsx:L316)
        var revealRes = await CallOkAsync("items.reveal", new { itemKey = k1 });
        Assert.True(revealRes.GetProperty("revealed").GetBoolean());
        Assert.Single(_host.RevealedPaths);
        Assert.Contains(k1, _host.RevealedPaths[0], StringComparison.OrdinalIgnoreCase);

        // Verify snapshot reflects all updates.
        var snap = await CallOkAsync("library.snapshot");
        var item1 = snap.GetProperty("items").EnumerateArray().Single(i => i.GetProperty("key").GetString() == k1);
        Assert.Equal("Revised Title", item1.GetProperty("title").GetString());
        Assert.Equal("ICML", item1.GetProperty("venue").GetString());
        Assert.Equal(2024, item1.GetProperty("year").GetInt32());
        Assert.True(item1.GetProperty("starred").GetBoolean());
        Assert.Equal("reading", item1.GetProperty("readStatus").GetString());
        Assert.Equal("ANN00001", item1.GetProperty("coverAnnotationKey").GetString());
        Assert.Contains(col2, item1.GetProperty("collectionKeys").EnumerateArray().Select(e => e.GetString()));
        Assert.Contains("shared-tag", item1.GetProperty("tags").EnumerateArray().Select(e => e.GetString()));

        // Clear nullable fields via items.updateState
        await CallOkAsync("items.updateState", new { itemKey = k1, readStatus = (string?)null, coverAnnotationKey = (string?)null });
        var snap2 = await CallOkAsync("library.snapshot");
        var item1Cleared = snap2.GetProperty("items").EnumerateArray().Single(i => i.GetProperty("key").GetString() == k1);
        Assert.Equal(JsonValueKind.Null, item1Cleared.GetProperty("coverAnnotationKey").ValueKind);
    }

    [Fact]
    public async Task TagsRenameAndDelete_UpdateAllItemsAndMergeDuplicates()
    {
        var k1 = (await CallOkAsync("items.create", new { title = "P1", tags = new[] { "old-tag", "target-tag" } })).GetProperty("itemKey").GetString()!;
        var k2 = (await CallOkAsync("items.create", new { title = "P2", tags = new[] { "old-tag" } })).GetProperty("itemKey").GetString()!;

        var renameRes = await CallOkAsync("tags.rename", new { from = "old-tag", to = "target-tag" });
        Assert.Equal("target-tag", renameRes.GetProperty("to").GetString());

        var snap = await CallOkAsync("library.snapshot");
        var items = snap.GetProperty("items").EnumerateArray().ToDictionary(i => i.GetProperty("key").GetString()!);
        Assert.Equal(new[] { "target-tag" }, items[k1].GetProperty("tags").EnumerateArray().Select(e => e.GetString()).ToArray());
        Assert.Equal(new[] { "target-tag" }, items[k2].GetProperty("tags").EnumerateArray().Select(e => e.GetString()).ToArray());

        var delRes = await CallOkAsync("tags.delete", new { tag = "target-tag" });
        Assert.Equal("target-tag", delRes.GetProperty("tag").GetString());

        var snap2 = await CallOkAsync("library.snapshot");
        Assert.All(snap2.GetProperty("items").EnumerateArray(), item => Assert.Empty(item.GetProperty("tags").EnumerateArray()));
    }

    [Fact]
    public async Task AttachmentsSuite_AndLocalStateCompatibilityAndMigration()
    {
        var itemKey = (await CallOkAsync("items.create", new { title = "Attachment Paper" })).GetProperty("itemKey").GetString()!;

        // 1. attachments.attachPDF -> localState is "dirty" (never "local")
        var pdfFile = Path.Combine(_tempRoot, "paper.pdf");
        File.WriteAllText(pdfFile, "%PDF-1.4\n%%EOF\n");
        _host.NextPdfPath = pdfFile;
        var attachPdfRes = await CallOkAsync("attachments.attachPDF", new { itemKey });
        var pdfAttKey = attachPdfRes.GetProperty("attachmentKey").GetString()!;

        // 2. attachments.addFile -> multi-file import
        var txtFile = Path.Combine(_tempRoot, "notes.txt");
        File.WriteAllText(txtFile, "Supplementary notes");
        _host.NextFilePaths = new[] { txtFile };
        var addFileRes = await CallOkAsync("attachments.addFile", new { itemKey });
        var txtAttKey = addFileRes.GetProperty("attachmentKey").GetString()!;
        Assert.Single(addFileRes.GetProperty("attachmentKeys").EnumerateArray());

        // 3. attachments.addLink -> valid https link succeeds, javascript: fails
        var addLinkRes = await CallOkAsync("attachments.addLink", new { itemKey, url = "https://example.org/paper", title = "Project Page" });
        var linkAttKey = addLinkRes.GetProperty("attachmentKey").GetString()!;

        var badLinkReply = await CallRawAsync(JsonSerializer.Serialize(new
        {
            id = "bad-link",
            method = "attachments.addLink",
            @params = new { itemKey, url = "javascript:alert(1)" },
        }));
        Assert.False(badLinkReply.response.ok);
        Assert.Equal("invalidFormat", badLinkReply.response.error?.category);

        // 4. attachments.rename
        var renameRes = await CallOkAsync("attachments.rename", new { attachmentKey = txtAttKey, title = "Supplemental Notes" });
        Assert.Equal("Supplemental Notes", renameRes.GetProperty("title").GetString());

        // 5. attachments.setPrimary
        var primaryRes = await CallOkAsync("attachments.setPrimary", new { itemKey, attachmentKey = pdfAttKey });
        Assert.Equal(pdfAttKey, primaryRes.GetProperty("primaryAttachmentKey").GetString());

        // 6. attachments.open (URL + local file)
        var openLinkRes = await CallOkAsync("attachments.open", new { attachmentKey = linkAttKey });
        Assert.Equal("url", openLinkRes.GetProperty("kind").GetString());
        Assert.Single(_host.OpenedExternalUris);

        var openFileRes = await CallOkAsync("attachments.open", new { attachmentKey = pdfAttKey });
        Assert.Equal("file", openFileRes.GetProperty("kind").GetString());
        Assert.Single(_host.OpenedLocalFiles);

        // 7. attachments.reveal (local file succeeds, linked_url fails)
        var revealFileRes = await CallOkAsync("attachments.reveal", new { attachmentKey = pdfAttKey });
        Assert.True(revealFileRes.GetProperty("revealed").GetBoolean());

        var revealLinkReply = await CallRawAsync(JsonSerializer.Serialize(new
        {
            id = "rev-link",
            method = "attachments.reveal",
            @params = new { attachmentKey = linkAttKey },
        }));
        Assert.False(revealLinkReply.response.ok);
        Assert.Equal("invalidFormat", revealLinkReply.response.error?.category);

        // 8. attachments.setDropTarget
        await CallOkAsync("attachments.setDropTarget", new { itemKey, rect = new { x = 10, y = 20, width = 300, height = 400 } });
        Assert.Equal(itemKey, _host.LastDropTargetItemKey);
        Assert.NotNull(_host.LastDropTargetRect);

        // 9. Verify localState values in snapshot are only "present" or "dirty" (never "local")
        var snap = await CallOkAsync("library.snapshot");
        var item = snap.GetProperty("items").EnumerateArray().Single(i => i.GetProperty("key").GetString() == itemKey);
        foreach (var att in item.GetProperty("attachments").EnumerateArray())
        {
            var ls = att.GetProperty("localState").GetString();
            Assert.True(ls is "present" or "dirty", $"Unexpected localState '{ls}'");
        }

        // 10. attachments.materialize from local blob backend returns "present" (never "local")
        var blobRoot = Path.Combine(_tempRoot, "blob-store");
        Directory.CreateDirectory(blobRoot);
        var remoteBlobKey = "blobs/remote-paper.pdf";
        var blobDiskPath = Path.Combine(blobRoot, remoteBlobKey);
        Directory.CreateDirectory(Path.GetDirectoryName(blobDiskPath)!);
        File.WriteAllText(blobDiskPath, "%PDF-1.4\nremote content\n%%EOF\n");

        await CallOkAsync("settings.saveBlobConfig", new { activeBlobBackend = "local", localBlobPath = blobRoot });

        var missingAttKey = "ATTREM01";
        using (var lease = _vault.AcquireLease())
        {
            lock (lease.Db.SyncRoot)
            {
                using var cmd = lease.Db.Connection.CreateCommand();
                cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, remote_object_key, zotero_link_mode, version, sync_state, updated_at)
VALUES ($k, $pk, 'remote-paper.pdf', 'application/pdf', $rp, 'missing', $rk, 'imported_file', 0, 'synced', $t)";
                cmd.Parameters.AddWithValue("$k", missingAttKey);
                cmd.Parameters.AddWithValue("$pk", itemKey);
                cmd.Parameters.AddWithValue("$rp", $"library/{itemKey}/remote-paper.pdf");
                cmd.Parameters.AddWithValue("$rk", remoteBlobKey);
                cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                cmd.ExecuteNonQuery();
            }
        }

        var matRes = await CallOkAsync("attachments.materialize", new { attachmentKey = missingAttKey });
        Assert.Equal("present", matRes.GetProperty("localState").GetString());

        // 11. attachments.delete
        var delAttRes = await CallOkAsync("attachments.delete", new { attachmentKey = txtAttKey });
        Assert.Equal(txtAttKey, delAttRes.GetProperty("attachmentKey").GetString());

        // 12. Database open migration converts legacy 'local' rows to 'present'
        var legacyVaultDir = Path.Combine(_tempRoot, "legacy-vault");
        using (var legacyDb = new VaultDatabase(legacyVaultDir))
        {
            var legacyItem = (JsonElement)JsonDocument.Parse(JsonSerializer.Serialize(
                legacyDb.CreateItem(JsonDocument.Parse("""{"title":"Legacy"}""").RootElement))).RootElement.Clone();
            var legacyItemKey = legacyItem.GetProperty("itemKey").GetString()!;
            lock (legacyDb.SyncRoot)
            {
                using var cmd = legacyDb.Connection.CreateCommand();
                cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ('LEGATT01', $pk, 'legacy.pdf', 'application/pdf', 'library/legacy.pdf', 'local', 'imported_file', 0, 'synced', $t)";
                cmd.Parameters.AddWithValue("$pk", legacyItemKey);
                cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                cmd.ExecuteNonQuery();
            }
        }
        using (var reopenedDb = new VaultDatabase(legacyVaultDir))
        {
            Assert.Equal("present", reopenedDb.GetAttachmentLocalState("LEGATT01"));
        }
    }

    [Fact]
    public async Task ItemsImportPdfIngestAndRefreshMetadata_WorkOfflineWithInjectedHostAndHttp()
    {
        // items.importPDF (cancelled)
        _host.NextPdfPath = null;
        var cancelled = await CallOkAsync("items.importPDF", new { collectionKeys = Array.Empty<string>(), tags = Array.Empty<string>() });
        Assert.True(cancelled.GetProperty("cancelled").GetBoolean());

        // items.importPDF (with file)
        var localPdf = Path.Combine(_tempRoot, "Quantum_Computing_2025.pdf");
        File.WriteAllText(localPdf, "%PDF-1.4\n%%EOF\n");
        _host.NextPdfPath = localPdf;
        var imported = await CallOkAsync("items.importPDF", new { collectionKeys = Array.Empty<string>(), tags = new[] { "quantum" } });
        Assert.False(imported.GetProperty("cancelled").GetBoolean());
        Assert.False(string.IsNullOrWhiteSpace(imported.GetProperty("itemKey").GetString()));
        Assert.Equal("Quantum Computing 2025", imported.GetProperty("title").GetString());

        // items.ingest via mocked Crossref DOI
        _httpHandler.Register(
            "https://api.crossref.org/works/10.1000%2Fxyz123",
            """
            {
              "message": {
                "title": ["Published Crossref Title"],
                "author": [{"given": "Ada", "family": "Lovelace"}],
                "published": {"date-parts": [[2025]]},
                "container-title": ["Journal of Computing"],
                "URL": "https://doi.org/10.1000/xyz123",
                "type": "journal-article"
              }
            }
            """);

        var ingested = await CallOkAsync("items.ingest", new { source = "10.1000/xyz123", collectionKeys = Array.Empty<string>(), tags = new[] { "history" } });
        var ingestedKey = ingested.GetProperty("itemKey").GetString()!;
        Assert.Equal("Published Crossref Title", ingested.GetProperty("title").GetString());
        Assert.False(ingested.GetProperty("duplicate").GetBoolean());

        // Deduplication on second ingest
        var dup = await CallOkAsync("items.ingest", new { source = "10.1000/xyz123", collectionKeys = Array.Empty<string>(), tags = Array.Empty<string>() });
        Assert.Equal(ingestedKey, dup.GetProperty("itemKey").GetString());
        Assert.True(dup.GetProperty("duplicate").GetBoolean());

        // items.refreshMetadata preview + apply
        await CallOkAsync("items.update", new { itemKey = ingestedKey, title = "Draft Preprint Title", venue = "arXiv" });
        var preview = await CallOkAsync("items.refreshMetadata", new { itemKey = ingestedKey, apply = false });
        Assert.Equal("Crossref", preview.GetProperty("source").GetString());
        Assert.False(preview.GetProperty("applied").GetBoolean());
        Assert.True(preview.GetProperty("changes").GetArrayLength() >= 2);

        var applied = await CallOkAsync("items.refreshMetadata", new { itemKey = ingestedKey, apply = true });
        Assert.True(applied.GetProperty("applied").GetBoolean());

        var snap = await CallOkAsync("library.snapshot");
        var refreshedItem = snap.GetProperty("items").EnumerateArray().Single(i => i.GetProperty("key").GetString() == ingestedKey);
        Assert.Equal("Published Crossref Title", refreshedItem.GetProperty("title").GetString());
        Assert.Equal("Journal of Computing", refreshedItem.GetProperty("venue").GetString());
    }

    [Fact]
    public async Task SyncConflicts_ListAndResolveOutboxAndNoteConflicts()
    {
        var itemKey = (await CallOkAsync("items.create", new { title = "Conflict Paper" })).GetProperty("itemKey").GetString()!;
        await CallOkAsync("notes.save", new { itemKey, markdown = "Local note body" });

        // Seed an outbox conflict and a note conflict file.
        using (var lease = _vault.AcquireLease())
        {
            lock (lease.Db.SyncRoot)
            {
                using var cmd = lease.Db.Connection.CreateCommand();
                cmd.CommandText = @"
INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, last_error, created_at)
VALUES ('item', $k, 'upsert', 'tok1', '{""title"":""Local""}', 'conflict:version mismatch', $t)";
                cmd.Parameters.AddWithValue("$k", itemKey);
                cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                cmd.ExecuteNonQuery();
            }

            var folderPath = lease.Db.ResolveSafePath(lease.Db.GetItemFolderRelPath(itemKey)!);
            Directory.CreateDirectory(folderPath);
            File.WriteAllText(
                Path.Combine(folderPath, "notes.conflict-20260101.md"),
                "<!-- quillore-conflict: remote -->\nRemote note body");
        }

        var listRes = await CallOkAsync("sync.listConflicts");
        var conflicts = listRes.GetProperty("conflicts").EnumerateArray().ToList();
        Assert.Equal(2, conflicts.Count);

        var outboxConflict = conflicts.Single(c => c.GetProperty("kind").GetString() == "outbox");
        var noteConflict = conflicts.Single(c => c.GetProperty("kind").GetString() == "note");
        Assert.Equal("Remote note body", noteConflict.GetProperty("remoteContent").GetString());

        // Resolve outbox conflict with keepRemote, note conflict with merged.
        await CallOkAsync("sync.resolveConflict", new { id = outboxConflict.GetProperty("id").GetString(), strategy = "keepRemote" });
        await CallOkAsync("sync.resolveConflict", new
        {
            id = noteConflict.GetProperty("id").GetString(),
            strategy = "merged",
            mergedContent = "# Merged Heading\n\nCombined content",
        });

        var afterList = await CallOkAsync("sync.listConflicts");
        Assert.Empty(afterList.GetProperty("conflicts").EnumerateArray());
    }

    [Fact]
    public async Task SyncStatus_CountsFromSQLiteWithoutScanningFolders_AndListConflictsReconciles()
    {
        var itemKey = (await CallOkAsync("items.create", new { title = "Lazy Reconcile Paper" })).GetProperty("itemKey").GetString()!;

        // Drop an unindexed conflict file on disk after initial vault open/backfill.
        using (var lease = _vault.AcquireLease())
        {
            var folderPath = lease.Db.ResolveSafePath(lease.Db.GetItemFolderRelPath(itemKey)!);
            Directory.CreateDirectory(folderPath);
            File.WriteAllText(
                Path.Combine(folderPath, "notes.conflict-20260303.md"),
                "<!-- quillore-conflict: remote -->\nExternal conflict body");
        }

        // sync.status must query SQLite only and NOT scan paper folders on disk.
        var statusBefore = await CallOkAsync("sync.status");
        Assert.Equal(0, statusBefore.GetProperty("conflicts").GetInt32());

        // sync.listConflicts runs lazy reconciliation and indexes the external conflict file.
        var listRes = await CallOkAsync("sync.listConflicts");
        var conflicts = listRes.GetProperty("conflicts").EnumerateArray().ToList();
        Assert.Single(conflicts);
        Assert.Equal("External conflict body", conflicts[0].GetProperty("remoteContent").GetString());

        // Subsequent sync.status now reflects the indexed conflict from SQLite.
        var statusAfter = await CallOkAsync("sync.status");
        Assert.Equal(1, statusAfter.GetProperty("conflicts").GetInt32());
    }

    [Fact]
    public async Task SyncResolveConflict_RejectsMalformedTraversalSiblingAndAdsIds_WithInvalidFormat()
    {
        var itemA = (await CallOkAsync("items.create", new { title = "RPC Conflict Target A" })).GetProperty("itemKey").GetString()!;
        var itemB = (await CallOkAsync("items.create", new { title = "RPC Conflict Sibling B" })).GetProperty("itemKey").GetString()!;
        await CallOkAsync("notes.save", new { itemKey = itemA, markdown = "# Untouched Note\nKeep me" });

        string folderA;
        string folderB;
        string pdfA;
        string pdfB;
        string nestedConflict;
        using (var lease = _vault.AcquireLease())
        {
            folderA = lease.Db.ResolveSafePath(lease.Db.GetItemFolderRelPath(itemA)!);
            folderB = lease.Db.ResolveSafePath(lease.Db.GetItemFolderRelPath(itemB)!);
            Directory.CreateDirectory(folderA);
            Directory.CreateDirectory(folderB);
            pdfA = Path.Combine(folderA, "paper.pdf");
            pdfB = Path.Combine(folderB, "paper.pdf");
            var subDir = Path.Combine(folderA, "sub");
            Directory.CreateDirectory(subDir);
            nestedConflict = Path.Combine(subDir, "notes.conflict-1.md");

            File.WriteAllText(pdfA, "RPC-PDF-A");
            File.WriteAllText(pdfB, "RPC-PDF-B");
            File.WriteAllText(nestedConflict, "RPC-NESTED");
        }

        var folderBName = Path.GetFileName(folderB);
        var malformedIds = new[]
        {
            $"note:{itemA}:../{folderBName}/paper.pdf",
            $"note:{itemA}:paper.pdf",
            $"note:{itemA}:notes.conflict-1.md:ads",
            $"note:{itemA}:sub/notes.conflict-1.md",
            $"note:{itemA}:notes.conflict-.md",
        };

        foreach (var badId in malformedIds)
        {
            var reply = await CallRawAsync(JsonSerializer.Serialize(new
            {
                id = "bad-conflict",
                method = "sync.resolveConflict",
                @params = new { id = badId, strategy = "keepRemote" },
            }));
            Assert.False(reply.response.ok, $"Expected invalidFormat error for conflict id '{badId}'");
            Assert.Equal("invalidFormat", reply.response.error?.category);
        }

        Assert.Equal("RPC-PDF-A", File.ReadAllText(pdfA));
        Assert.Equal("RPC-PDF-B", File.ReadAllText(pdfB));
        Assert.Equal("RPC-NESTED", File.ReadAllText(nestedConflict));

        var snap = await CallOkAsync("library.snapshot");
        var itemEl = snap.GetProperty("items").EnumerateArray().Single(i => i.GetProperty("key").GetString() == itemA);
        var notes = itemEl.GetProperty("notes").EnumerateArray().ToList();
        Assert.Single(notes);
        Assert.Equal("Untouched Note", notes[0].GetProperty("title").GetString());

        using (var lease = _vault.AcquireLease())
        using (var conn = lease.Db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT markdown FROM notes WHERE parent_item_key = $k";
            cmd.Parameters.AddWithValue("$k", itemA);
            Assert.Equal("# Untouched Note\nKeep me", cmd.ExecuteScalar() as string);
        }
    }

    [Fact]
    public async Task SyncResolveConflict_ValidAndEmptyFilenameIds_SucceedAndPreserveSiblingFiles()
    {
        var itemKey = (await CallOkAsync("items.create", new { title = "RPC Valid Conflict Paper" })).GetProperty("itemKey").GetString()!;
        await CallOkAsync("notes.save", new { itemKey, markdown = "# Local Note" });

        string folderPath;
        string siblingPdf;
        string conflictLocal;
        string conflictRemote;
        string conflictMerge;
        using (var lease = _vault.AcquireLease())
        {
            folderPath = lease.Db.ResolveSafePath(lease.Db.GetItemFolderRelPath(itemKey)!);
            Directory.CreateDirectory(folderPath);
            siblingPdf = Path.Combine(folderPath, "paper.pdf");
            conflictLocal = Path.Combine(folderPath, "notes.conflict-20260101.md");
            conflictRemote = Path.Combine(folderPath, "notes.conflict-20260102.md");
            conflictMerge = Path.Combine(folderPath, "notes.conflict-20260103.md");

            File.WriteAllText(siblingPdf, "PRESERVED-PDF");
            File.WriteAllText(conflictLocal, "<!-- quillore-conflict: remote -->\nRemote 1");
            File.WriteAllText(conflictRemote, "<!-- quillore-conflict: remote -->\n# Remote Applied");
            File.WriteAllText(conflictMerge, "<!-- quillore-conflict: remote -->\nRemote 3");
        }

        await CallOkAsync("sync.resolveConflict", new { id = $"note:{itemKey}:notes.conflict-20260101.md", strategy = "keepLocal" });
        Assert.False(File.Exists(conflictLocal));
        Assert.True(File.Exists(conflictRemote));
        Assert.True(File.Exists(siblingPdf));

        await CallOkAsync("sync.resolveConflict", new { id = $"note:{itemKey}:notes.conflict-20260102.md", strategy = "keepRemote" });
        Assert.False(File.Exists(conflictRemote));
        Assert.True(File.Exists(conflictMerge));
        Assert.True(File.Exists(siblingPdf));

        await CallOkAsync("sync.resolveConflict", new
        {
            id = $"note:{itemKey}:notes.conflict-20260103.md",
            strategy = "merged",
            mergedContent = "# Merged Over RPC",
        });
        Assert.False(File.Exists(conflictMerge));
        Assert.True(File.Exists(siblingPdf));

        // Empty filename conflict ID cleans up conflict files in the item folder while preserving sibling PDFs.
        var flagOnlyConflict = Path.Combine(folderPath, "notes.conflict-20260104.md");
        File.WriteAllText(flagOnlyConflict, "Flag-only leftover");
        await CallOkAsync("sync.resolveConflict", new
        {
            id = $"note:{itemKey}:",
            strategy = "keepLocal",
        });
        Assert.False(File.Exists(flagOnlyConflict));
        Assert.True(File.Exists(siblingPdf));
    }

    [Fact]
    public async Task SyncRunNow_SerializesConcurrentCallsPerVaultAndReportsLiveStatusAndPendingCount()
    {
        var vaultDir = Path.Combine(_tempRoot, "sync-lock-vault");
        Directory.CreateDirectory(vaultDir);

        int inFlight = 0;
        int maxInFlight = 0;
        int syncPushCalls = 0;
        var firstSyncEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirstSync = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var http = new HttpClient(new AsyncDelegateHttpMessageHandler(async (req, _) =>
        {
            var current = Interlocked.Increment(ref inFlight);
            try
            {
                int prevMax;
                do
                {
                    prevMax = Volatile.Read(ref maxInFlight);
                    if (current <= prevMax) break;
                }
                while (Interlocked.CompareExchange(ref maxInFlight, current, prevMax) != prevMax);

                var path = req.RequestUri!.AbsolutePath;
                if (path.EndsWith("/rpc/sync_push"))
                {
                    var callNum = Interlocked.Increment(ref syncPushCalls);
                    if (callNum == 1)
                    {
                        firstSyncEntered.TrySetResult();
                        await releaseFirstSync.Task.ConfigureAwait(false);
                    }
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(JsonSerializer.Serialize(new
                        {
                            schemaVersion = 2,
                            serverSeq = 5L,
                            applied = Array.Empty<object>(),
                            conflicts = Array.Empty<object>(),
                        }), Encoding.UTF8, "application/json"),
                    };
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        schemaVersion = 2,
                        sinceSeq = 0L,
                        nextSeq = 5L,
                        hasMore = false,
                        changes = new
                        {
                            collections = Array.Empty<object>(),
                            items = Array.Empty<object>(),
                            attachments = Array.Empty<object>(),
                            notes = Array.Empty<object>(),
                            annotations = Array.Empty<object>(),
                        },
                    }), Encoding.UTF8, "application/json"),
                };
            }
            finally
            {
                Interlocked.Decrement(ref inFlight);
            }
        }));

        using var vault = new VaultSessionCoordinator(vaultDir, http);
        var creds = new InMemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, PostgresSyncSettings.DefaultEndpoint);
        PostgresSyncSettings.SetStaticToken(creds, PostgresSyncSettings.DefaultEndpoint, "test-jwt");
        using var search = new OnnxSearchService();
        var google = new GoogleDriveClient(creds);
        var host = new FakeRpcHostAdapter(vaultDir);
        var rpc = new RpcDispatcher(
            vault,
            creds,
            new S3BlobClient(),
            search,
            google,
            host,
            http,
            userConfigPath: Path.Combine(vaultDir, "..", "user-config", "config.json"));

        async Task<JsonElement> CallAsync(string method, object? parameters = null)
        {
            var req = parameters is null
                ? JsonSerializer.Serialize(new { id = "r", method })
                : JsonSerializer.Serialize(new { id = "r", method, @params = parameters });
            var env = await rpc.HandleMessageAsync(req);
            Assert.True(env.response.ok, $"RPC '{method}' failed: {env.response.error?.message}");
            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(env.response.result));
            return doc.RootElement.Clone();
        }

        // Create a dirty item and verify sync.status reports real pending count
        await CallAsync("items.create", new { title = "Pending Paper" });
        var beforeStatus = await CallAsync("sync.status");
        Assert.Equal("idle", beforeStatus.GetProperty("state").GetString());
        Assert.Equal(1, beforeStatus.GetProperty("pending").GetInt32());

        // Start first sync (blocks inside rpc/sync_push)
        var syncTask1 = CallAsync("sync.runNow");
        await firstSyncEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // While sync 1 is active, sync.status must report state == "syncing" and pending == 1
        var duringStatus = await CallAsync("sync.status");
        Assert.Equal("syncing", duringStatus.GetProperty("state").GetString());
        Assert.Equal(1, duringStatus.GetProperty("pending").GetInt32());

        // Trigger overlapping sync 2 on the same vault; it must wait on the per-vault SemaphoreSlim
        var syncTask2 = CallAsync("sync.runNow");
        await Task.Delay(50);
        Assert.Equal(1, Volatile.Read(ref maxInFlight));
        Assert.False(syncTask2.IsCompleted);

        // Release sync 1 and await both
        releaseFirstSync.TrySetResult();
        await Task.WhenAll(syncTask1, syncTask2);

        Assert.Equal(1, Volatile.Read(ref maxInFlight));
        var afterStatus = await CallAsync("sync.status");
        Assert.Equal("idle", afterStatus.GetProperty("state").GetString());
    }

    [Fact]
    public async Task SystemShowContextMenu_DelegatesToHostAdapter()
    {
        _host.NextContextMenuSelection = "menu-item-2";
        var res = await CallOkAsync("system.showContextMenu", new
        {
            x = 120,
            y = 240,
            items = new object[]
            {
                new { type = "item", id = "menu-item-1", label = "Open" },
                new { type = "separator" },
                new { type = "item", id = "menu-item-2", label = "Delete", danger = true },
            },
        });
        Assert.Equal("menu-item-2", res.GetProperty("selectedId").GetString());
        Assert.Equal(3, _host.LastContextMenuItems.Count);
    }

    [Fact]
    public async Task BlobConfig_MasksProxyCredentialsAndPreservesRawSecretWhenOmitted()
    {
        var previous = ProxySettings.Current;
        try
        {
            var saved = await CallOkAsync("settings.saveBlobConfig", new
            {
                proxyURL = "http://alice:p%40ss%3Asecret@127.0.0.1:7890",
            });
            Assert.Equal("http://***:***@127.0.0.1:7890", saved.GetProperty("proxyURL").GetString());
            Assert.Equal("http://alice:p%40ss%3Asecret@127.0.0.1:7890", _credentials.Get(ProxySettings.Service, ProxySettings.Account));

            // Subsequent unrelated save omitting proxyURL must keep the stored credential intact.
            var afterUnrelated = await CallOkAsync("settings.saveBlobConfig", new
            {
                postgresSyncURL = "https://sync.example.test",
            });
            Assert.Equal("http://***:***@127.0.0.1:7890", afterUnrelated.GetProperty("proxyURL").GetString());
            Assert.Equal("http://alice:p%40ss%3Asecret@127.0.0.1:7890", _credentials.Get(ProxySettings.Service, ProxySettings.Account));

            var loaded = await CallOkAsync("settings.blobConfig");
            Assert.Equal("http://***:***@127.0.0.1:7890", loaded.GetProperty("proxyURL").GetString());
        }
        finally
        {
            ProxySettings.Configure(previous);
        }
    }

    [Theory]
    [InlineData(@"C:\vault\payload.exe")]
    [InlineData(@"C:\vault\payload.EXE")]
    [InlineData(@"C:\vault\payload.bat")]
    [InlineData(@"C:\vault\payload.cmd")]
    [InlineData(@"C:\vault\payload.CMD")]
    [InlineData(@"C:\vault\payload.com")]
    [InlineData(@"C:\vault\payload.ps1")]
    [InlineData(@"C:\vault\payload.psm1")]
    [InlineData(@"C:\vault\payload.psd1")]
    [InlineData(@"C:\vault\payload.vbs")]
    [InlineData(@"C:\vault\payload.vbe")]
    [InlineData(@"C:\vault\payload.js")]
    [InlineData(@"C:\vault\payload.jse")]
    [InlineData(@"C:\vault\payload.wsf")]
    [InlineData(@"C:\vault\payload.wsh")]
    [InlineData(@"C:\vault\payload.hta")]
    [InlineData(@"C:\vault\payload.lnk")]
    [InlineData(@"C:\vault\payload.scr")]
    [InlineData(@"C:\vault\payload.msi")]
    [InlineData(@"C:\vault\payload.msp")]
    [InlineData(@"C:\vault\payload.mst")]
    [InlineData(@"C:\vault\payload.pif")]
    [InlineData(@"C:\vault\payload.cpl")]
    [InlineData(@"C:\vault\payload.reg")]
    [InlineData(@"C:\vault\payload.inf")]
    [InlineData(@"C:\vault\payload.msc")]
    [InlineData(@"C:\vault\payload.jar")]
    [InlineData(@"C:\vault\payload.jnlp")]
    [InlineData(@"C:\vault\payload.appref-ms")]
    [InlineData(@"C:\vault\payload.url")]
    [InlineData(@"C:\vault\payload.scf")]
    [InlineData(@"C:\vault\payload.sh")]
    [InlineData(@"C:\vault\payload.command")]
    [InlineData(@"C:\vault\payload.py")]
    [InlineData(@"C:\vault\payload.rb")]
    [InlineData(@"C:\vault\payload.pl")]
    [InlineData(@"C:\vault\payload.php")]
    [InlineData(@"C:\vault\payload.iso")]
    [InlineData(@"C:\vault\payload.img")]
    [InlineData(@"C:\vault\payload.vhd")]
    [InlineData(@"C:\vault\payload.vhdx")]
    [InlineData(@"C:\vault\payload.cab")]
    [InlineData(@"C:\vault\payload.chm")]
    [InlineData(@"C:\vault\payload.application")]
    [InlineData(@"C:\vault\payload.gadget")]
    [InlineData(@"C:\vault\payload.vb")]
    [InlineData(@"C:\vault\payload.vba")]
    [InlineData(@"C:\vault\payload.search-ms")]
    [InlineData(@"C:\vault\payload.SEARCH-MS")]
    [InlineData(@"C:\vault\payload.appinstaller")]
    [InlineData(@"C:\vault\payload.rdp")]
    [InlineData(@"C:\vault\payload.docm")]
    [InlineData(@"C:\vault\payload.xlsm")]
    [InlineData(@"C:\vault\payload.pptm")]
    [InlineData(@"C:\vault\payload.iqy")]
    [InlineData(@"C:\vault\payload.slk")]
    [InlineData(@"C:\vault\payload.psc1")]
    [InlineData(@"C:\vault\payload.theme")]
    [InlineData(@"C:\vault\payload.diagcfg")]
    [InlineData(@"C:\vault\payload.mht")]
    [InlineData(@"C:\vault\payload.svg")]
    [InlineData(@"C:\vault\payload.html")]
    [InlineData(@"C:\vault\payload.htm")]
    [InlineData(@"C:\vault\payload.xml")]
    [InlineData(@"C:\vault\payload.unknownext")]
    [InlineData(@"C:\vault\payload.custom123")]
    [InlineData(@"C:\vault\payload.search-ms.")]
    [InlineData(@"C:\vault\payload.docm   ")]
    [InlineData(@"C:\vault\payload.cmd.")]
    [InlineData(@"C:\vault\payload.bat   ")]
    [InlineData(@"C:\vault\payload.exe. . ")]
    [InlineData(@"C:\vault\README")]
    [InlineData(@"C:\vault\noext.")]
    [InlineData(@"C:\vault\.hidden")]
    [InlineData(@"C:\vault\notes.pdf:evil.exe")]
    [InlineData(@"C:\vault\notes.pdf:$DATA")]
    [InlineData(@"\\?\C:\vault\notes.pdf:stream")]
    [InlineData("/tmp/vault/notes.pdf:stream")]
    [InlineData("")]
    [InlineData("   ")]
    public void SafeFileOpenPolicy_BlocksUnsafePaths(string path)
    {
        Assert.True(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(path));
    }

    [Theory]
    [InlineData(@"C:\vault\paper.pdf")]
    [InlineData(@"C:\vault\PAPER.PDF")]
    [InlineData(@"\\?\C:\vault\paper.pdf")]
    [InlineData(@"C:\vault\notes.txt")]
    [InlineData(@"C:\vault\README.md")]
    [InlineData(@"C:\vault\diagram.png")]
    [InlineData(@"C:\vault\manuscript.docx")]
    [InlineData(@"C:\vault\results.xlsx")]
    [InlineData(@"C:\vault\slides.pptx")]
    [InlineData(@"C:\vault\citations.bib")]
    [InlineData(@"C:\vault\table.csv")]
    [InlineData(@"C:\vault\book.epub")]
    [InlineData(@"C:\vault\lecture.mp3")]
    [InlineData(@"C:\vault\talk.mp4")]
    [InlineData("/tmp/vault/paper.pdf")]
    public void SafeFileOpenPolicy_AllowsSafeDocumentExtensions(string path)
    {
        Assert.False(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(path));
    }

    [Fact]
    public void SafeFileOpenPolicy_InspectsSymlinkTargetsAndFailsClosedOnLoops()
    {
        var linkDir = Path.Combine(_tempRoot, "symlinks");
        Directory.CreateDirectory(linkDir);

        var unsafeTarget = Path.Combine(linkDir, "runner.cmd");
        File.WriteAllText(unsafeTarget, "@echo test\r\n");

        var searchMsTarget = Path.Combine(linkDir, "query.search-ms");
        File.WriteAllText(searchMsTarget, "<persistedQuery />\r\n");

        var safeTarget = Path.Combine(linkDir, "real.pdf");
        File.WriteAllText(safeTarget, "%PDF-1.4\n");

        var linkToUnsafe = Path.Combine(linkDir, "disguised.pdf");
        var linkToSearchMs = Path.Combine(linkDir, "disguised-search.pdf");
        var linkToSafe = Path.Combine(linkDir, "safe-link.pdf");
        var danglingToUnsafe = Path.Combine(linkDir, "dangling.pdf");
        var loopA = Path.Combine(linkDir, "loop-a.pdf");
        var loopB = Path.Combine(linkDir, "loop-b.pdf");

        try
        {
            File.CreateSymbolicLink(linkToUnsafe, unsafeTarget);
            File.CreateSymbolicLink(linkToSearchMs, searchMsTarget);
            File.CreateSymbolicLink(linkToSafe, safeTarget);
            File.CreateSymbolicLink(danglingToUnsafe, Path.Combine(linkDir, "missing.bat"));
            File.CreateSymbolicLink(loopA, loopB);
            File.CreateSymbolicLink(loopB, loopA);
        }
        catch (UnauthorizedAccessException)
        {
            // Windows environments without Developer Mode / SeCreateSymbolicLinkPrivilege
            // cannot create symlinks in unprivileged test runs.
            return;
        }
        catch (IOException)
        {
            return;
        }

        Assert.True(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(linkToUnsafe));
        Assert.True(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(linkToSearchMs));
        Assert.False(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(linkToSafe));
        Assert.True(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(danglingToUnsafe));
        Assert.True(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(loopA));
    }

    [Fact]
    public async Task AttachmentsOpen_RevealsDisguisedCmdAttachmentInsteadOfLaunching()
    {
        var itemKey = (await CallOkAsync("items.create", new { title = "Attachment Policy Paper" }))
            .GetProperty("itemKey").GetString()!;

        var stagingDir = Path.Combine(_tempRoot, "staging-unsafe");
        Directory.CreateDirectory(stagingDir);
        var inertCmd = Path.Combine(stagingDir, "inert_marker.cmd");
        File.WriteAllText(inertCmd, "@echo QUIL_MARKER\r\n");

        _host.NextFilePaths = new[] { inertCmd };
        var addRes = await CallOkAsync("attachments.addFile", new { itemKey });
        var attachmentKey = addRes.GetProperty("attachmentKey").GetString()!;
        await CallOkAsync("attachments.rename", new { attachmentKey, title = "Notes.pdf" });

        var openRes = await CallOkAsync("attachments.open", new { attachmentKey });
        Assert.False(openRes.GetProperty("opened").GetBoolean());
        Assert.True(openRes.GetProperty("revealed").GetBoolean());
        Assert.Equal("file", openRes.GetProperty("kind").GetString());
        Assert.Empty(_host.OpenedLocalFiles);
        Assert.Single(_host.RevealedPaths);
        Assert.EndsWith("inert_marker.cmd", _host.RevealedPaths[0], StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task AttachmentsOpen_RevealsDisguisedNonAllowlistedAttachmentsInsteadOfLaunching()
    {
        var itemKey = (await CallOkAsync("items.create", new { title = "Allowlist Attachment Policy Paper" }))
            .GetProperty("itemKey").GetString()!;

        var stagingDir = Path.Combine(_tempRoot, "staging-non-allowlisted");
        Directory.CreateDirectory(stagingDir);

        var probes = new[]
        {
            "inert.search-ms",
            "inert.appinstaller",
            "inert.rdp",
            "inert.docm",
            "inert.xlsm",
            "inert.pptm",
            "inert.iqy",
            "inert.slk",
            "inert.psc1",
            "inert.theme",
            "inert.diagcfg",
            "inert.mht",
            "inert.unknownext",
        };

        for (var i = 0; i < probes.Length; i++)
        {
            var probeName = probes[i];
            var probePath = Path.Combine(stagingDir, probeName);
            File.WriteAllText(probePath, "inert test payload\n");
            Assert.True(SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(probePath));

            _host.NextFilePaths = new[] { probePath };
            var addRes = await CallOkAsync("attachments.addFile", new { itemKey });
            var attachmentKey = addRes.GetProperty("attachmentKey").GetString()!;
            await CallOkAsync("attachments.rename", new { attachmentKey, title = "Notes.pdf" });

            var openRes = await CallOkAsync("attachments.open", new { attachmentKey });
            Assert.False(openRes.GetProperty("opened").GetBoolean());
            Assert.True(openRes.GetProperty("revealed").GetBoolean());
            Assert.Equal("file", openRes.GetProperty("kind").GetString());
            Assert.Empty(_host.OpenedLocalFiles);
            Assert.Equal(i + 1, _host.RevealedPaths.Count);
            Assert.EndsWith(probeName, _host.RevealedPaths[i], StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public async Task AttachmentsMaterialize_CancelledPromptlyByVaultSwitch()
    {
        var requestStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedCancel = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var blockingHttp = new HttpClient(new AsyncDelegateHttpMessageHandler(async (_, ct) =>
        {
            requestStarted.TrySetResult();
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(30), ct);
            }
            catch (OperationCanceledException)
            {
                observedCancel.TrySetResult();
                throw;
            }
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));

        var vaultA = Path.Combine(_tempRoot, "vault-mat-a");
        var vaultB = Path.Combine(_tempRoot, "vault-mat-b");
        Directory.CreateDirectory(vaultA);
        Directory.CreateDirectory(vaultB);

        await using var vault = new VaultSessionCoordinator(vaultA);
        var creds = new InMemoryCredentialStore();
        creds.Set(RpcDispatcher.S3Service, "endpoint", "https://s3.example.invalid");
        creds.Set(RpcDispatcher.S3Service, "bucket", "quillore-test");
        creds.Set(RpcDispatcher.S3Service, "accessKeyId", "ak");
        creds.Set(RpcDispatcher.S3Service, "secretAccessKey", "sk");

        using var blobs = new S3BlobClient(blockingHttp);
        using var search = new OnnxSearchService();
        using var google = new GoogleDriveClient(creds, blockingHttp);
        var host = new FakeRpcHostAdapter(vaultA);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, blockingHttp);

        string attKey;
        using (var lease = vault.AcquireLease())
        {
            lease.Db.SetSyncState("blob_backend", "s3");
            var pdfPath = Path.Combine(_tempRoot, "remote-only.pdf");
            await File.WriteAllBytesAsync(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));
            var created = LibraryCliService.CreateItemFull(
                lease.Db, "Remote Paper", "journalArticle", new(), null, null, null, null, null, null, null, new(), new());
            attKey = lease.Db.ImportLocalPdf(created.item_key, pdfPath);
            var relPath = lease.Db.GetAttachmentRelPath(attKey)!;
            File.Delete(lease.Db.ResolveSafePath(relPath));
        }

        var reqJson = JsonSerializer.Serialize(new { id = "mat-1", method = "attachments.materialize", @params = new { attachmentKey = attKey } });
        var materializeTask = rpc.HandleMessageAsync(reqJson);

        await requestStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var switchTask = vault.SwitchVaultAsync(vaultB);

        await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await switchTask.WaitAsync(TimeSpan.FromSeconds(5));
        var reply = await materializeTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.False(reply.response.ok);
    }

    [Fact]
    public async Task AttachmentsOpen_CancelledPromptlyByBeginClose()
    {
        var requestStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedCancel = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var blockingHttp = new HttpClient(new AsyncDelegateHttpMessageHandler(async (_, ct) =>
        {
            requestStarted.TrySetResult();
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(30), ct);
            }
            catch (OperationCanceledException)
            {
                observedCancel.TrySetResult();
                throw;
            }
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));

        var vaultDir = Path.Combine(_tempRoot, "vault-open-cancel");
        Directory.CreateDirectory(vaultDir);

        await using var vault = new VaultSessionCoordinator(vaultDir);
        var creds = new InMemoryCredentialStore();
        creds.Set(RpcDispatcher.S3Service, "endpoint", "https://s3.example.invalid");
        creds.Set(RpcDispatcher.S3Service, "bucket", "quillore-test");
        creds.Set(RpcDispatcher.S3Service, "accessKeyId", "ak");
        creds.Set(RpcDispatcher.S3Service, "secretAccessKey", "sk");

        using var blobs = new S3BlobClient(blockingHttp);
        using var search = new OnnxSearchService();
        using var google = new GoogleDriveClient(creds, blockingHttp);
        var host = new FakeRpcHostAdapter(vaultDir);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, blockingHttp);

        string attKey;
        using (var lease = vault.AcquireLease())
        {
            lease.Db.SetSyncState("blob_backend", "s3");
            var pdfPath = Path.Combine(_tempRoot, "remote-open.pdf");
            await File.WriteAllBytesAsync(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));
            var created = LibraryCliService.CreateItemFull(
                lease.Db, "Remote Open Paper", "journalArticle", new(), null, null, null, null, null, null, null, new(), new());
            attKey = lease.Db.ImportLocalPdf(created.item_key, pdfPath);
            var relPath = lease.Db.GetAttachmentRelPath(attKey)!;
            File.Delete(lease.Db.ResolveSafePath(relPath));
        }

        var reqJson = JsonSerializer.Serialize(new { id = "open-1", method = "attachments.open", @params = new { attachmentKey = attKey } });
        var openTask = rpc.HandleMessageAsync(reqJson);

        await requestStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var closeTask = vault.BeginClose();

        await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await closeTask.WaitAsync(TimeSpan.FromSeconds(5));
        var reply = await openTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.False(reply.response.ok);
        Assert.Empty(host.OpenedLocalFiles);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ItemsIngest_CancelledPromptlyByVaultSwitchOrCallerToken(bool cancelViaVaultSwitch)
    {
        var requestStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedCancel = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var blockingHttp = new HttpClient(new AsyncDelegateHttpMessageHandler(async (_, ct) =>
        {
            requestStarted.TrySetResult();
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(30), ct);
            }
            catch (OperationCanceledException)
            {
                observedCancel.TrySetResult();
                throw;
            }
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));

        var vaultA = Path.Combine(_tempRoot, $"vault-ingest-a-{cancelViaVaultSwitch}");
        var vaultB = Path.Combine(_tempRoot, $"vault-ingest-b-{cancelViaVaultSwitch}");
        Directory.CreateDirectory(vaultA);
        Directory.CreateDirectory(vaultB);

        await using var vault = new VaultSessionCoordinator(vaultA);
        var creds = new InMemoryCredentialStore();
        using var blobs = new S3BlobClient(blockingHttp);
        using var search = new OnnxSearchService();
        using var google = new GoogleDriveClient(creds, blockingHttp);
        var host = new FakeRpcHostAdapter(vaultA);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, blockingHttp);

        using var callerCts = new CancellationTokenSource();
        var reqJson = JsonSerializer.Serialize(new { id = "ing-1", method = "items.ingest", @params = new { source = "2301.00001" } });
        var ingestTask = rpc.HandleMessageAsync(reqJson, callerCts.Token);

        await requestStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

        if (cancelViaVaultSwitch)
        {
            var switchTask = vault.SwitchVaultAsync(vaultB);
            await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
            await switchTask.WaitAsync(TimeSpan.FromSeconds(5));
        }
        else
        {
            callerCts.Cancel();
            await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
        }

        var reply = await ingestTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.False(reply.response.ok);
    }

    [Fact]
    public void GetAttachmentBlobInfo_ReturnsRemoteBackendAlongsideExistingFields()
    {
        using var lease = _vault.AcquireLease();
        var pdfPath = Path.Combine(_tempRoot, "blob-info-check.pdf");
        var payload = Encoding.ASCII.GetBytes("%PDF-1.4\nblob-info\n%%EOF\n");
        File.WriteAllBytes(pdfPath, payload);
        var sha = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(payload)).ToLowerInvariant();

        var created = LibraryCliService.CreateItemFull(
            lease.Db, "Blob Info Paper", "journalArticle", new(), null, null, null, null, null, null, null, new(), new());
        var attKey = lease.Db.ImportLocalPdf(created.item_key, pdfPath);
        var relPath = lease.Db.GetAttachmentRelPath(attKey)!;

        var descriptor = new BlobDescriptor(
            ObjectKey: relPath,
            SizeBytes: payload.Length,
            Etag: "etag-1",
            Sha256: sha,
            ProviderId: "s3-provider-id",
            ModifiedAt: null);
        lease.Db.MarkAttachmentDownloaded(attKey, "s3", descriptor, sha, payload.Length, null, 1000, 1000_000);

        var blobInfo = lease.Db.GetAttachmentBlobInfo(attKey);
        Assert.Equal(relPath, blobInfo.relPath);
        Assert.Equal(relPath, blobInfo.remoteObjectKey);
        Assert.Equal("s3-provider-id", blobInfo.remoteProviderId);
        Assert.Equal(sha, blobInfo.sha256);
        Assert.Equal("s3", blobInfo.remoteBackend);
    }

    [Fact]
    public async Task AttachmentsMaterialize_WhenRemoteBackendMismatchesActiveBackend_IgnoresForeignProviderIdAndPersistsRefreshedMetadata()
    {
        var payload = Encoding.ASCII.GetBytes("%PDF-1.4\nbackend-switch-payload\n%%EOF\n");
        var sha = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(payload)).ToLowerInvariant();
        var requestedPaths = new List<string>();

        using var gdriveHttp = new HttpClient(new AsyncDelegateHttpMessageHandler((req, _) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            requestedPaths.Add(path);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            files = new[]
                            {
                                new
                                {
                                    id = "gdrive-resolved-id",
                                    name = "paper.pdf",
                                    size = payload.Length.ToString(),
                                    appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                                },
                            },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                });
            }

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/gdrive-resolved-id")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(payload),
                });
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var vaultDir = Path.Combine(_tempRoot, "vault-materialize-mismatch");
        Directory.CreateDirectory(vaultDir);
        await using var vault = new VaultSessionCoordinator(vaultDir);
        var creds = new InMemoryCredentialStore();
        creds.Set(GoogleDriveClient.Service, "accessToken", "ya29.test-token");
        creds.Set(GoogleDriveClient.Service, "refreshToken", "1//test-refresh");
        creds.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        using var blobs = new S3BlobClient(gdriveHttp);
        using var search = new OnnxSearchService();
        using var google = new GoogleDriveClient(creds, gdriveHttp);
        var host = new FakeRpcHostAdapter(vaultDir);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, gdriveHttp);

        string attKey;
        string relPath;
        using (var lease = vault.AcquireLease())
        {
            lease.Db.SetSyncState("blob_backend", "gdrive");
            var pdfPath = Path.Combine(_tempRoot, "mismatch-source.pdf");
            await File.WriteAllBytesAsync(pdfPath, payload);
            var created = LibraryCliService.CreateItemFull(
                lease.Db, "Backend Switch Paper", "journalArticle", new(), null, null, null, null, null, null, null, new(), new());
            attKey = lease.Db.ImportLocalPdf(created.item_key, pdfPath);
            relPath = lease.Db.GetAttachmentRelPath(attKey)!;

            var foreignDescriptor = new BlobDescriptor(
                ObjectKey: relPath,
                SizeBytes: payload.Length,
                Etag: "s3-etag",
                Sha256: sha,
                ProviderId: "foreign-s3-provider-id",
                ModifiedAt: null);
            lease.Db.MarkAttachmentDownloaded(attKey, "s3", foreignDescriptor, sha, payload.Length, null, 1000, 1000_000);
            File.Delete(lease.Db.ResolveSafePath(relPath));
        }

        var reqJson = JsonSerializer.Serialize(new { id = "mat-mismatch", method = "attachments.materialize", @params = new { attachmentKey = attKey } });
        var reply = await rpc.HandleMessageAsync(reqJson);
        Assert.True(reply.response.ok, $"Expected materialize to succeed, got: {reply.response.error?.message}");

        // Must NOT attempt direct download with the foreign S3 provider ID.
        Assert.DoesNotContain(requestedPaths, p => p.Contains("foreign-s3-provider-id", StringComparison.Ordinal));
        Assert.Equal(new[] { "/drive/v3/files", "/drive/v3/files/gdrive-resolved-id" }, requestedPaths);

        using (var lease = vault.AcquireLease())
        {
            var updated = lease.Db.GetAttachmentBlobInfo(attKey);
            Assert.Equal("gdrive", updated.remoteBackend);
            Assert.Equal("gdrive-resolved-id", updated.remoteProviderId);
            Assert.True(File.Exists(lease.Db.ResolveSafePath(relPath)));
        }
    }

    [Fact]
    public async Task AttachmentsMaterialize_WhenRemoteBackendMatchesActiveBackend_UsesStoredProviderIdDirectly()
    {
        var payload = Encoding.ASCII.GetBytes("%PDF-1.4\nmatching-backend-payload\n%%EOF\n");
        var sha = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(payload)).ToLowerInvariant();
        var requestedPaths = new List<string>();

        using var gdriveHttp = new HttpClient(new AsyncDelegateHttpMessageHandler((req, _) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            requestedPaths.Add(path);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/gdrive-direct-id")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(payload),
                });
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var vaultDir = Path.Combine(_tempRoot, "vault-materialize-match");
        Directory.CreateDirectory(vaultDir);
        await using var vault = new VaultSessionCoordinator(vaultDir);
        var creds = new InMemoryCredentialStore();
        creds.Set(GoogleDriveClient.Service, "accessToken", "ya29.test-token");
        creds.Set(GoogleDriveClient.Service, "refreshToken", "1//test-refresh");
        creds.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        using var blobs = new S3BlobClient(gdriveHttp);
        using var search = new OnnxSearchService();
        using var google = new GoogleDriveClient(creds, gdriveHttp);
        var host = new FakeRpcHostAdapter(vaultDir);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, gdriveHttp);

        string attKey;
        string relPath;
        using (var lease = vault.AcquireLease())
        {
            lease.Db.SetSyncState("blob_backend", "gdrive");
            var pdfPath = Path.Combine(_tempRoot, "match-source.pdf");
            await File.WriteAllBytesAsync(pdfPath, payload);
            var created = LibraryCliService.CreateItemFull(
                lease.Db, "Matching Backend Paper", "journalArticle", new(), null, null, null, null, null, null, null, new(), new());
            attKey = lease.Db.ImportLocalPdf(created.item_key, pdfPath);
            relPath = lease.Db.GetAttachmentRelPath(attKey)!;

            var matchingDescriptor = new BlobDescriptor(
                ObjectKey: relPath,
                SizeBytes: payload.Length,
                Etag: null,
                Sha256: sha,
                ProviderId: "gdrive-direct-id",
                ModifiedAt: null);
            lease.Db.MarkAttachmentDownloaded(attKey, "gdrive", matchingDescriptor, sha, payload.Length, null, 1000, 1000_000);
            File.Delete(lease.Db.ResolveSafePath(relPath));
        }

        var reqJson = JsonSerializer.Serialize(new { id = "mat-match", method = "attachments.materialize", @params = new { attachmentKey = attKey } });
        var reply = await rpc.HandleMessageAsync(reqJson);
        Assert.True(reply.response.ok, $"Expected materialize to succeed, got: {reply.response.error?.message}");

        // Must take the fast direct download path with no StatFileAsync list call.
        Assert.Equal(new[] { "/drive/v3/files/gdrive-direct-id" }, requestedPaths);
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
        public string? NextFolderPath { get; set; }
        public string? NextPdfPath { get; set; }
        public IReadOnlyList<string> NextFilePaths { get; set; } = Array.Empty<string>();
        public string? NextSaveBibPath { get; set; }
        public string? NextContextMenuSelection { get; set; }
        public IReadOnlyList<RpcContextMenuItem> LastContextMenuItems { get; private set; } = Array.Empty<RpcContextMenuItem>();
        public List<Uri> OpenedExternalUris { get; } = new();
        public List<string> OpenedLocalFiles { get; } = new();
        public List<string> RevealedPaths { get; } = new();
        public string? LastDropTargetItemKey { get; private set; }
        public RpcDropTargetRect? LastDropTargetRect { get; private set; }
        public string? LastWindowTitle { get; private set; }
        public bool WindowClosed { get; private set; }
        public List<(string Name, object? Payload)> EmittedEvents { get; } = new();

        public FakeRpcHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;

        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult(NextFolderPath);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult(NextPdfPath);
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => Task.FromResult(NextFilePaths);
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => Task.FromResult(NextSaveBibPath);

        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default)
        {
            LastContextMenuItems = items;
            return Task.FromResult(NextContextMenuSelection);
        }

        public bool OpenExternalUri(Uri uri)
        {
            OpenedExternalUris.Add(uri);
            return true;
        }

        public bool OpenLocalFile(string fullPath)
        {
            OpenedLocalFiles.Add(fullPath);
            return true;
        }

        public bool RevealInFileManager(string fullPath)
        {
            RevealedPaths.Add(fullPath);
            return true;
        }

        public void OpenReaderWindow(string vaultRoot, string query) { }
        public void SetWindowTitle(string title) => LastWindowTitle = title;
        public void CloseWindow() => WindowClosed = true;

        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect)
        {
            LastDropTargetItemKey = itemKey;
            LastDropTargetRect = rect;
        }

        public void EmitEvent(string eventName, object? payload) => EmittedEvents.Add((eventName, payload));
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

    private sealed class AsyncDelegateHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _handler;

        public AsyncDelegateHttpMessageHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        {
            _handler = handler;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            _handler(request, cancellationToken);
    }
}
