using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class PostgresSyncClientTests : IDisposable
{
    private readonly string _tempRoot;

    public PostgresSyncClientTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-pg-sync-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private VaultDatabase CreateDb(string name)
    {
        var dir = Path.Combine(_tempRoot, name);
        Directory.CreateDirectory(dir);
        return new VaultDatabase(dir);
    }

    private static void ExecSql(VaultDatabase db, string sql, params (string name, object? value)[] args)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = sql;
            foreach (var (name, value) in args) cmd.Parameters.AddWithValue(name, value ?? DBNull.Value);
            cmd.ExecuteNonQuery();
        }
    }

    private static T? QueryScalar<T>(VaultDatabase db, string sql, params (string name, object? value)[] args)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = sql;
            foreach (var (name, value) in args) cmd.Parameters.AddWithValue(name, value ?? DBNull.Value);
            var val = cmd.ExecuteScalar();
            if (val is null || val == DBNull.Value) return default;
            return (T)Convert.ChangeType(val, typeof(T));
        }
    }

    private static HttpResponseMessage JsonResponse(object body, HttpStatusCode status = HttpStatusCode.OK) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };

    private static object EmptyPullResponse(long sinceSeq, long nextSeq) => new
    {
        schemaVersion = 2,
        sinceSeq,
        nextSeq,
        hasMore = false,
        changes = new
        {
            collections = Array.Empty<object>(),
            items = Array.Empty<object>(),
            attachments = Array.Empty<object>(),
            notes = Array.Empty<object>(),
            annotations = Array.Empty<object>(),
        },
    };

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, string, HttpResponseMessage> _handler;

        public StubHttpMessageHandler(Func<HttpRequestMessage, string, HttpResponseMessage> handler)
        {
            _handler = handler;
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            return _handler(request, body);
        }
    }

    [Fact]
    public async Task SyncAsync_ExecutesPushBeforePull()
    {
        using var db = CreateDb("push-first");
        ExecSql(db, @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ('COL1', NULL, 'Local Collection', 1, 'dirty', 2000)");

        var calls = new List<string>();
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            calls.Add(path);
            if (path.EndsWith("/rpc/sync_push"))
            {
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 5L,
                    applied = new[] { new { entity = "collections", key = "COL1", seq = 5L } },
                    conflicts = Array.Empty<object>(),
                });
            }
            if (path.EndsWith("/rpc/sync_pull"))
            {
                return JsonResponse(EmptyPullResponse(0, 5));
            }
            throw new InvalidOperationException($"Unexpected path: {path}");
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(new[] { "/rpc/sync_push", "/rpc/sync_pull" }, calls);
    }

    [Fact]
    public async Task SyncAsync_PushesAllFiveEntitiesIncludingItemCollectionsAndTags()
    {
        using var db = CreateDb("full-entity-push");

        ExecSql(db, @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ('COL1', NULL, 'ML Papers', 2, 'dirty', 1001)");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url, abstract, cite_key, folder_rel_path, extra, raw_zotero_json, starred, read_status, trashed_at, cover_annotation_key, primary_attachment_key, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'conferencePaper', 'Attention Is All You Need', '[{""firstName"":""Ashish"",""lastName"":""Vaswani""}]', 2017, '2017', 'NeurIPS', '10.1234/attn', '1706.03762', 'https://arxiv.org/abs/1706.03762', 'Transformers abstract', 'vaswani2017', 'library/vaswani2017', 'extra text', '{""k"":""v""}', 1, 'reading', NULL, 'ANN1', 'ATT1', 3, 'dirty', 900, 1002)");

        ExecSql(db, "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL1', 'ITEM1')");
        ExecSql(db, "INSERT INTO tags (name) VALUES ('transformers'), ('nlp')");
        ExecSql(db, "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ('ITEM1', 'transformers', 0), ('ITEM1', 'nlp', 1)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count, local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag, zotero_link_mode, title, url, linked_path, last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop, version, sync_state, updated_at)
VALUES ('ATT1', 'ITEM1', 'paper.pdf', 'application/pdf', 'library/vaswani2017/paper.pdf', 'abc123', 4096, 15, 'local', 's3', 'blobs/abc123.pdf', 'prov1', 'etag1', 'linked_url', 'Paper PDF', NULL, NULL, 7, 1.25, 'page-width', 120.5, 1, 4, 'local', 1003)");

        ExecSql(db, @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state, updated_at)
VALUES ('NOTE1', 'ITEM1', 'Reading Notes', '# Key takeaway', '<p>Key takeaway</p>', 5, 'dirty', 1004)");

        ExecSql(db, @"
INSERT INTO annotations (zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment, position_json, sort_index, version, sync_state, updated_at)
VALUES ('ANN1', 'ATT1', 'ITEM1', 'highlight', '#ffd400', 2, 'self-attention', 'important', '{""pageIndex"":2,""rects"":[[1,2,3,4]]}', '00002|000001|00001', 6, 'dirty', 1005)");

        JsonElement capturedPushBody = default;
        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                using var doc = JsonDocument.Parse(body);
                capturedPushBody = doc.RootElement.Clone();
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 20L,
                    applied = new[]
                    {
                        new { entity = "collections", key = "COL1", seq = 16L },
                        new { entity = "items", key = "ITEM1", seq = 17L },
                        new { entity = "attachments", key = "ATT1", seq = 18L },
                        new { entity = "notes", key = "NOTE1", seq = 19L },
                        new { entity = "annotations", key = "ANN1", seq = 20L },
                    },
                    conflicts = Array.Empty<object>(),
                });
            }
            return JsonResponse(EmptyPullResponse(0, 20));
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        var mutations = capturedPushBody.GetProperty("p_mutations").EnumerateArray().ToList();
        Assert.Equal(5, mutations.Count);
        Assert.Equal(new[] { "collections", "items", "attachments", "notes", "annotations" },
            mutations.Select(m => m.GetProperty("entity").GetString()).ToArray());

        // Verify item payload includes collection_keys, tags, creators_json array, raw_zotero_json object, boolean starred
        var itemPayload = mutations[1].GetProperty("payload");
        Assert.Equal("Attention Is All You Need", itemPayload.GetProperty("title").GetString());
        Assert.Equal(JsonValueKind.Array, itemPayload.GetProperty("creators_json").ValueKind);
        Assert.Equal(JsonValueKind.Object, itemPayload.GetProperty("raw_zotero_json").ValueKind);
        Assert.True(itemPayload.GetProperty("starred").GetBoolean());
        Assert.Equal(new[] { "COL1" },
            itemPayload.GetProperty("collection_keys").EnumerateArray().Select(e => e.GetString()).ToArray());
        var pushedTags = itemPayload.GetProperty("tags").EnumerateArray()
            .Select(t => (Name: t.GetProperty("name").GetString()!, Type: t.GetProperty("type").GetInt32()))
            .ToArray();
        Assert.Equal(new[] { ("nlp", 1), ("transformers", 0) }, pushedTags);

        // Verify attachment payload includes reading progress, remote blob metadata, and boolean auto_crop
        var attPayload = mutations[2].GetProperty("payload");
        Assert.Equal(7, attPayload.GetProperty("last_read_page").GetInt32());
        Assert.Equal(1.25, attPayload.GetProperty("last_read_scale").GetDouble());
        Assert.Equal("page-width", attPayload.GetProperty("last_read_zoom_mode").GetString());
        Assert.Equal("s3", attPayload.GetProperty("remote_backend").GetString());
        Assert.Equal("blobs/abc123.pdf", attPayload.GetProperty("remote_object_key").GetString());
        Assert.True(attPayload.GetProperty("auto_crop").GetBoolean());

        // Verify all 5 rows were marked synced with updated versions
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM collections WHERE zotero_key = 'COL1'"));
        Assert.Equal(16L, QueryScalar<long>(db, "SELECT version FROM collections WHERE zotero_key = 'COL1'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM1'"));
        Assert.Equal(17L, QueryScalar<long>(db, "SELECT version FROM items WHERE zotero_key = 'ITEM1'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(18L, QueryScalar<long>(db, "SELECT version FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM notes WHERE zotero_key = 'NOTE1'"));
        Assert.Equal(19L, QueryScalar<long>(db, "SELECT version FROM notes WHERE zotero_key = 'NOTE1'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM annotations WHERE zotero_key = 'ANN1'"));
        Assert.Equal(20L, QueryScalar<long>(db, "SELECT version FROM annotations WHERE zotero_key = 'ANN1'"));
    }

    [Fact]
    public async Task SyncAsync_PullUpdatesExistingAttachmentWhilePreservingLocalState()
    {
        using var db = CreateDb("attachment-upsert");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Test Paper', '[]', 'library/test', '{}', 1, 'synced', 100, 100)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count, local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag, zotero_link_mode, last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop, version, sync_state, updated_at)
VALUES ('ATT1', 'ITEM1', 'paper.pdf', 'application/pdf', 'library/test/paper.pdf', 'oldsha', 1000, 10, 'local', NULL, NULL, NULL, NULL, 'linked_url', 2, 1.0, 'auto', 0.0, 0, 1, 'synced', 100)");

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            Assert.EndsWith("/rpc/sync_pull", req.RequestUri!.AbsolutePath);
            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 0L,
                nextSeq = 12L,
                hasMore = false,
                changes = new
                {
                    collections = Array.Empty<object>(),
                    items = Array.Empty<object>(),
                    attachments = new[]
                    {
                        new
                        {
                            zotero_key = "ATT1",
                            parent_item_key = "ITEM1",
                            filename = "paper.pdf",
                            content_type = "application/pdf",
                            rel_path = "library/test/paper.pdf",
                            sha256 = "newsha",
                            size_bytes = 2048L,
                            page_count = 14,
                            remote_backend = "gdrive",
                            remote_object_key = "file_999",
                            remote_provider_id = "gd_1",
                            remote_etag = "etag_2",
                            zotero_link_mode = "linked_url",
                            title = "Updated PDF",
                            url = (string?)null,
                            linked_path = (string?)null,
                            last_read_page = 9,
                            last_read_scale = 1.5,
                            last_read_zoom_mode = "page-fit",
                            last_read_dest_y = 240.25,
                            auto_crop = true,
                            updated_at = 5000L,
                            deleted_at = (long?)null,
                            seq = 12L,
                        },
                    },
                    notes = Array.Empty<object>(),
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(9, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(1.5, QueryScalar<double>(db, "SELECT last_read_scale FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("page-fit", QueryScalar<string>(db, "SELECT last_read_zoom_mode FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(240.25, QueryScalar<double>(db, "SELECT last_read_dest_y FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(1, QueryScalar<int>(db, "SELECT auto_crop FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("gdrive", QueryScalar<string>(db, "SELECT remote_backend FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("file_999", QueryScalar<string>(db, "SELECT remote_object_key FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("etag_2", QueryScalar<string>(db, "SELECT remote_etag FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("newsha", QueryScalar<string>(db, "SELECT sha256 FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(12L, QueryScalar<long>(db, "SELECT version FROM attachments WHERE zotero_key = 'ATT1'"));
    }

    [Fact]
    public async Task SyncAsync_PullGuardsDirtyLocalRowsFromOverwriteAndDelete()
    {
        using var db = CreateDb("pull-guards-dirty");

        ExecSql(db, @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ('COL1', NULL, 'Local Dirty Collection', 1, 'dirty', 3000)");
        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Local Dirty Title', '[]', 'library/item1', '{}', 1, 'dirty', 1000, 3000)");
        ExecSql(db, "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL1', 'ITEM1')");
        ExecSql(db, "INSERT INTO tags (name) VALUES ('local-tag')");
        ExecSql(db, "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ('ITEM1', 'local-tag', 0)");
        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, last_read_page, version, sync_state, updated_at)
VALUES ('ATT1', 'ITEM1', 'local.pdf', 'application/pdf', 'library/item1/local.pdf', 'local', 'linked_url', 11, 1, 'dirty', 3000)");
        ExecSql(db, @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ('NOTE1', 'ITEM1', 'Local Note', 'Local markdown', 1, 'dirty', 3000)");
        ExecSql(db, @"
INSERT INTO annotations (zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment, position_json, version, sync_state, updated_at)
VALUES ('ANN1', 'ATT1', 'ITEM1', 'highlight', '#00ff00', 3, 'local quote', 'local comment', '{}', 1, 'local', 3000)");

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                // Simulate server rejecting all mutations as conflicts (none applied) so rows remain dirty during pull
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 10L,
                    applied = Array.Empty<object>(),
                    conflicts = Array.Empty<object>(),
                });
            }

            // Pull attempts to overwrite or delete all five dirty rows
            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 0L,
                nextSeq = 10L,
                hasMore = false,
                changes = new
                {
                    collections = new[]
                    {
                        new { zotero_key = "COL1", parent_key = (string?)null, name = "Remote Collection", updated_at = 9999L, deleted_at = (long?)null, seq = 10L },
                    },
                    items = new[]
                    {
                        new
                        {
                            zotero_key = "ITEM1",
                            item_type = "journalArticle",
                            title = "Remote Title",
                            creators_json = Array.Empty<object>(),
                            folder_rel_path = "library/item1",
                            raw_zotero_json = new { },
                            starred = false,
                            collection_keys = Array.Empty<string>(),
                            tags = new[] { "remote-tag" },
                            created_at = 1000L,
                            updated_at = 9999L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                    },
                    attachments = new[]
                    {
                        new
                        {
                            zotero_key = "ATT1",
                            parent_item_key = "ITEM1",
                            filename = "remote.pdf",
                            content_type = "application/pdf",
                            rel_path = "library/item1/remote.pdf",
                            zotero_link_mode = "linked_url",
                            last_read_page = 1,
                            updated_at = 9999L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                    },
                    notes = new[]
                    {
                        new { zotero_key = "NOTE1", parent_item_key = "ITEM1", title = "Remote Note", markdown = "Remote markdown", updated_at = 9999L, deleted_at = 9999L, seq = 10L },
                    },
                    annotations = new[]
                    {
                        new { zotero_key = "ANN1", attachment_key = "ATT1", parent_item_key = "ITEM1", annotation_type = "highlight", color = "#ff0000", page_index = 1, text = "remote quote", comment = "remote", position_json = new { }, updated_at = 9999L, deleted_at = (long?)null, seq = 10L },
                    },
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("Local Dirty Collection", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL1'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM collections WHERE zotero_key = 'COL1'"));

        Assert.Equal("Local Dirty Title", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM1'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM1'"));
        Assert.Equal(1L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collection_items WHERE item_key = 'ITEM1' AND collection_key = 'COL1'"));
        Assert.Equal("local-tag", QueryScalar<string>(db, "SELECT tag_name FROM item_tags WHERE item_key = 'ITEM1'"));

        Assert.Equal(11, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT1'"));

        Assert.Equal("Local markdown", QueryScalar<string>(db, "SELECT markdown FROM notes WHERE zotero_key = 'NOTE1'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM notes WHERE zotero_key = 'NOTE1'"));

        Assert.Equal("local comment", QueryScalar<string>(db, "SELECT comment FROM annotations WHERE zotero_key = 'ANN1'"));
        Assert.Equal("local", QueryScalar<string>(db, "SELECT sync_state FROM annotations WHERE zotero_key = 'ANN1'"));
    }

    [Fact]
    public async Task SyncAsync_DoesNotClearDirtyStateWhenRowEditedDuringPush()
    {
        using var db = CreateDb("guarded-dirty-clear");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'V1 Title', '[]', 'library/item1', '{}', 1, 'dirty', 1000, 2000)");
        ExecSql(db, @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ('NOTE1', 'ITEM1', 'Note', 'V1 Markdown', 1, 'dirty', 2000)");

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                // Simulate concurrent local edit to NOTE1 while rpc/sync_push is in flight
                ExecSql(db, "UPDATE notes SET markdown = 'V2 Concurrent Edit', sync_state = 'dirty', updated_at = 2500 WHERE zotero_key = 'NOTE1'");
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 15L,
                    applied = new[]
                    {
                        new { entity = "items", key = "ITEM1", seq = 14L },
                        new { entity = "notes", key = "NOTE1", seq = 15L },
                    },
                    conflicts = Array.Empty<object>(),
                });
            }

            // Pull returns the echoed V1 version from server; pull guard must preserve the concurrent V2 edit
            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 0L,
                nextSeq = 15L,
                hasMore = false,
                changes = new
                {
                    collections = Array.Empty<object>(),
                    items = Array.Empty<object>(),
                    attachments = Array.Empty<object>(),
                    notes = new[]
                    {
                        new { zotero_key = "NOTE1", parent_item_key = "ITEM1", title = "Note", markdown = "V1 Markdown", updated_at = 2000L, deleted_at = (long?)null, seq = 15L },
                    },
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // ITEM1 was not edited during push -> marked synced
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM1'"));
        Assert.Equal(14L, QueryScalar<long>(db, "SELECT version FROM items WHERE zotero_key = 'ITEM1'"));

        // NOTE1 was edited during push -> stays dirty with V2 edit intact
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM notes WHERE zotero_key = 'NOTE1'"));
        Assert.Equal("V2 Concurrent Edit", QueryScalar<string>(db, "SELECT markdown FROM notes WHERE zotero_key = 'NOTE1'"));
        Assert.Equal(2500L, QueryScalar<long>(db, "SELECT updated_at FROM notes WHERE zotero_key = 'NOTE1'"));
    }

    [Fact]
    public async Task SyncAsync_DeletesOnlyPushedAndAcceptedOutboxEntries()
    {
        using var db = CreateDb("selective-outbox-delete");

        // 1. Delete entry that will be pushed and accepted
        ExecSql(db, "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('note', 'NOTE_DEL_OK', 'delete', 'tok1', 1001)");
        // 2. Delete entry that will be pushed but rejected (not in applied)
        ExecSql(db, "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('note', 'NOTE_DEL_CONFLICT', 'delete', 'tok2', 1002)");
        // 3. Non-delete entry (never pushed)
        ExecSql(db, "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('item', 'ITEM_UPSERT', 'upsert', 'tok3', 1003)");
        // 4. Unknown entity type delete (never pushed)
        ExecSql(db, "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('unknown_entity', 'UNK1', 'delete', 'tok4', 1004)");

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                // Also insert a new outbox entry while push is in flight
                ExecSql(db, "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('item', 'ITEM_DEL_LATER', 'delete', 'tok5', 1005)");
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 8L,
                    applied = new[] { new { entity = "notes", key = "NOTE_DEL_OK", seq = 8L } },
                    conflicts = new[] { new { entity = "notes", key = "NOTE_DEL_CONFLICT", reason = "stale_update", serverRow = new { } } },
                });
            }
            return JsonResponse(EmptyPullResponse(0, 8));
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        var remaining = new List<string>();
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT entity_key FROM sync_outbox ORDER BY id";
            using var r = cmd.ExecuteReader();
            while (r.Read()) remaining.Add(r.GetString(0));
        }

        Assert.Equal(new[] { "NOTE_DEL_CONFLICT", "ITEM_UPSERT", "UNK1", "ITEM_DEL_LATER" }, remaining);
    }

    [Fact]
    public async Task SyncAsync_DoesNotAdvancePullCursorFromPushServerSeq()
    {
        using var db = CreateDb("cursor-preservation");
        db.SetSyncState("pg_last_seq", "10");

        ExecSql(db, @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ('COL_WIN', NULL, 'From Windows', 0, 'dirty', 3000)");

        long? observedPullSinceSeq = null;
        string? pgLastSeqAfterPushBeforePull = null;

        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                // Another device already committed seq 11; Windows push gets seq 12.
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 12L,
                    applied = new[] { new { entity = "collections", key = "COL_WIN", seq = 12L } },
                    conflicts = Array.Empty<object>(),
                });
            }

            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_pull"))
            {
                pgLastSeqAfterPushBeforePull = db.GetSyncState("pg_last_seq", "0");
                using var doc = JsonDocument.Parse(body);
                observedPullSinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();

                // Server delivers concurrent seq 11 from another device
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = observedPullSinceSeq.Value,
                    nextSeq = 12L,
                    hasMore = false,
                    changes = new
                    {
                        collections = new[]
                        {
                            new { zotero_key = "COL_MAC", parent_key = (string?)null, name = "From macOS", updated_at = 2900L, deleted_at = (long?)null, seq = 11L },
                        },
                        items = Array.Empty<object>(),
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            throw new InvalidOperationException($"Unexpected path: {req.RequestUri!.AbsolutePath}");
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // Push must NOT have overwritten pg_last_seq (10) with serverSeq (12)
        Assert.Equal("10", pgLastSeqAfterPushBeforePull);
        Assert.Equal(10L, observedPullSinceSeq);

        // Concurrent remote collection from seq 11 was fetched and applied
        Assert.Equal("From macOS", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_MAC'"));
        Assert.Equal("12", db.GetSyncState("pg_last_seq", "0"));
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("not-a-number")]
    [InlineData("-5")]
    public async Task SyncAsync_EmptyOrMalformedCursorFallsBackToZero(string badCursor)
    {
        using var db = CreateDb("bad-cursor-" + Guid.NewGuid().ToString("N")[..8]);
        db.SetSyncState("pg_last_seq", badCursor);

        long? observedSinceSeq = null;
        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            Assert.EndsWith("/rpc/sync_pull", req.RequestUri!.AbsolutePath);
            using var doc = JsonDocument.Parse(body);
            observedSinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();
            return JsonResponse(EmptyPullResponse(0, 0));
        }));

        var client = new PostgresSyncClient(db, http);
        var result = await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(0L, observedSinceSeq);
        Assert.Equal(0L, result.GetType().GetProperty("seq")!.GetValue(result));
    }

    [Fact]
    public async Task SyncAsync_PullSetsLocalStatePresentWhenAttachmentFileExistsOnDisk()
    {
        using var db = CreateDb("attachment-present-on-disk");
        var relPath = "library/test/paper.pdf";
        var fullPath = db.ResolveSafePath(relPath);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        await File.WriteAllBytesAsync(fullPath, "%PDF-1.4\n"u8.ToArray());

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'On-Disk Paper', '[]', 'library/test', '{}', 1, 'synced', 100, 100)");

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 5L,
            hasMore = false,
            changes = new
            {
                collections = Array.Empty<object>(),
                items = Array.Empty<object>(),
                attachments = new[]
                {
                    new
                    {
                        zotero_key = "ATT_DISK",
                        parent_item_key = "ITEM1",
                        filename = "paper.pdf",
                        content_type = "application/pdf",
                        rel_path = relPath,
                        zotero_link_mode = "imported_file",
                        updated_at = 2000L,
                        deleted_at = (long?)null,
                        seq = 5L,
                    },
                },
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        })));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_DISK'"));
    }

    [Fact]
    public void VaultDatabase_OpenMigratesLegacyLocalAttachmentStateToPresent()
    {
        var dir = Path.Combine(_tempRoot, "migrate-local-state");
        Directory.CreateDirectory(dir);

        using (var db = new VaultDatabase(dir))
        {
            ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Legacy Paper', '[]', 'library/legacy', '{}', 1, 'synced', 100, 100)");
            ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ('ATT_LEG', 'ITEM1', 'legacy.pdf', 'application/pdf', 'library/legacy/legacy.pdf', 'local', 'imported_file', 1, 'synced', 100)");
        }

        using (var reopened = new VaultDatabase(dir))
        {
            Assert.Equal("present", QueryScalar<string>(reopened, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_LEG'"));
        }
    }

    [Fact]
    public async Task SyncAsync_PullAppliesChildCollectionBeforeParentUnderForeignKeysOn()
    {
        using var db = CreateDb("nested-collections-fk");

        // Verify PRAGMA foreign_keys is ON
        Assert.Equal(1L, QueryScalar<long>(db, "PRAGMA foreign_keys;"));

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 10L,
            hasMore = false,
            changes = new
            {
                // Child and grandchild appear BEFORE their parent in server response
                collections = new[]
                {
                    new { zotero_key = "COL_GRANDCHILD", parent_key = (string?)"COL_CHILD", name = "Grandchild", updated_at = 1003L, deleted_at = (long?)null, seq = 8L },
                    new { zotero_key = "COL_CHILD", parent_key = (string?)"COL_ROOT", name = "Child", updated_at = 1002L, deleted_at = (long?)null, seq = 9L },
                    new { zotero_key = "COL_ROOT", parent_key = (string?)null, name = "Root", updated_at = 1001L, deleted_at = (long?)null, seq = 10L },
                },
                items = Array.Empty<object>(),
                attachments = Array.Empty<object>(),
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        })));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("Root", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_ROOT'"));
        Assert.Equal("COL_ROOT", QueryScalar<string>(db, "SELECT parent_key FROM collections WHERE zotero_key = 'COL_CHILD'"));
        Assert.Equal("COL_CHILD", QueryScalar<string>(db, "SELECT parent_key FROM collections WHERE zotero_key = 'COL_GRANDCHILD'"));
    }

    [Fact]
    public async Task SyncAsync_PullDoesNotAdvanceCursorPastSkippedDirtyOrConflictedRow()
    {
        using var db = CreateDb("cursor-no-skip-dirty");
        db.SetSyncState("pg_last_seq", "5");

        ExecSql(db, @"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ('COL_CONFLICT', NULL, 'Conflicted Local', 1, 'conflict', 2000)");

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(new
        {
            schemaVersion = 2,
            sinceSeq = 5L,
            nextSeq = 12L,
            hasMore = false,
            changes = new
            {
                collections = new[]
                {
                    new { zotero_key = "COL_OK_1", parent_key = (string?)null, name = "Before Conflict", updated_at = 2001L, deleted_at = (long?)null, seq = 7L },
                    new { zotero_key = "COL_CONFLICT", parent_key = (string?)null, name = "Remote Version", updated_at = 3000L, deleted_at = (long?)null, seq = 9L },
                    new { zotero_key = "COL_OK_2", parent_key = (string?)null, name = "After Conflict", updated_at = 3001L, deleted_at = (long?)null, seq = 12L },
                },
                items = Array.Empty<object>(),
                attachments = Array.Empty<object>(),
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        })));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // Non-conflicting collections still applied
        Assert.Equal("Before Conflict", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_OK_1'"));
        Assert.Equal("After Conflict", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_OK_2'"));
        // Conflicted row was NOT overwritten
        Assert.Equal("Conflicted Local", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_CONFLICT'"));
        // Cursor stopped at minSkippedSeq - 1 = 8 (did NOT advance to 12)
        Assert.Equal("8", db.GetSyncState("pg_last_seq", "0"));
    }

    [Fact]
    public async Task SyncAsync_DeleteMutationUsesMaxOfCreatedAtAndNow()
    {
        using var db = CreateDb("delete-timestamp-max");
        var staleCreatedAt = 1000L;
        ExecSql(db, "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('collection', 'COL_OLD', 'delete', 'tok1', $t)", ("$t", staleCreatedAt));

        long? pushedUpdatedAt = null;
        long? pushedDeletedAt = null;
        var beforeSync = VaultDatabase.NowMs();

        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                using var doc = JsonDocument.Parse(body);
                var mut = doc.RootElement.GetProperty("p_mutations")[0];
                pushedUpdatedAt = mut.GetProperty("updatedAt").GetInt64();
                pushedDeletedAt = mut.GetProperty("deletedAt").GetInt64();
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 3L,
                    applied = new[] { new { entity = "collections", key = "COL_OLD", seq = 3L } },
                    conflicts = Array.Empty<object>(),
                });
            }
            return JsonResponse(EmptyPullResponse(0, 3));
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.NotNull(pushedUpdatedAt);
        Assert.Equal(pushedUpdatedAt, pushedDeletedAt);
        Assert.True(pushedUpdatedAt >= beforeSync, $"Expected delete timestamp {pushedUpdatedAt} >= {beforeSync}");
    }

    [Fact]
    public async Task SyncAsync_RecordsPushConflictsAndResolvesWithKeepLocalKeepRemoteAndMerged()
    {
        using var db = CreateDb("conflict-lifecycle");

        // Seed 3 dirty items (one for each resolution strategy) + 1 clean dirty item that succeeds
        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES
  ('ITEM_LOCAL', 'journalArticle', 'Local Title A', '[]', 'library/a', '{}', 1, 'dirty', 1000, 2000),
  ('ITEM_REMOTE', 'journalArticle', 'Local Title B', '[]', 'library/b', '{}', 1, 'dirty', 1000, 2000),
  ('ITEM_MERGED', 'journalArticle', 'Local Title C', '[]', 'library/c', '{}', 1, 'dirty', 1000, 2000),
  ('ITEM_OK', 'journalArticle', 'Clean Item', '[]', 'library/ok', '{}', 1, 'dirty', 1000, 2000)");

        var pushBatches = new List<List<(string Key, long BaseSeq, long UpdatedAt, string Title)>>();
        int pushCall = 0;

        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                pushCall++;
                using var doc = JsonDocument.Parse(body);
                var batch = doc.RootElement.GetProperty("p_mutations").EnumerateArray()
                    .Select(m => (
                        Key: m.GetProperty("key").GetString()!,
                        BaseSeq: m.GetProperty("baseSeq").GetInt64(),
                        UpdatedAt: m.GetProperty("updatedAt").GetInt64(),
                        Title: m.GetProperty("payload").GetProperty("title").GetString()!))
                    .ToList();
                pushBatches.Add(batch);

                if (pushCall == 1)
                {
                    return JsonResponse(new
                    {
                        schemaVersion = 2,
                        serverSeq = 20L,
                        applied = new[] { new { entity = "items", key = "ITEM_OK", seq = 20L } },
                        conflicts = new object[]
                        {
                            new
                            {
                                entity = "items",
                                key = "ITEM_LOCAL",
                                reason = "stale_update",
                                serverRow = new
                                {
                                    zotero_key = "ITEM_LOCAL",
                                    item_type = "journalArticle",
                                    title = "Remote Title A",
                                    creators_json = Array.Empty<object>(),
                                    folder_rel_path = "library/a",
                                    raw_zotero_json = new { },
                                    starred = false,
                                    collection_keys = Array.Empty<string>(),
                                    tags = Array.Empty<string>(),
                                    created_at = 1000L,
                                    updated_at = 5000L,
                                    deleted_at = (long?)null,
                                    seq = 15L,
                                },
                            },
                            new
                            {
                                entity = "items",
                                key = "ITEM_REMOTE",
                                reason = "stale_update",
                                serverRow = new
                                {
                                    zotero_key = "ITEM_REMOTE",
                                    item_type = "journalArticle",
                                    title = "Remote Title B",
                                    creators_json = Array.Empty<object>(),
                                    folder_rel_path = "library/b",
                                    raw_zotero_json = new { },
                                    starred = true,
                                    collection_keys = Array.Empty<string>(),
                                    tags = Array.Empty<string>(),
                                    created_at = 1000L,
                                    updated_at = 5100L,
                                    deleted_at = (long?)null,
                                    seq = 16L,
                                },
                            },
                            new
                            {
                                entity = "items",
                                key = "ITEM_MERGED",
                                reason = "stale_update",
                                serverRow = new
                                {
                                    zotero_key = "ITEM_MERGED",
                                    item_type = "journalArticle",
                                    title = "Remote Title C",
                                    creators_json = Array.Empty<object>(),
                                    folder_rel_path = "library/c",
                                    raw_zotero_json = new { },
                                    starred = false,
                                    collection_keys = Array.Empty<string>(),
                                    tags = Array.Empty<string>(),
                                    created_at = 1000L,
                                    updated_at = 5200L,
                                    deleted_at = (long?)null,
                                    seq = 17L,
                                },
                            },
                        },
                    });
                }

                // Subsequent push accepts resolved mutations
                long nextSeq = 21;
                var appliedList = batch.Select(m => new { entity = "items", key = m.Key, seq = nextSeq++ }).ToArray();
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = nextSeq - 1,
                    applied = appliedList,
                    conflicts = Array.Empty<object>(),
                });
            }

            return JsonResponse(EmptyPullResponse(0, 20));
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // Non-conflicting item synced cleanly; conflicted items marked 'conflict'
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_OK'"));
        Assert.Equal("conflict", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_LOCAL'"));
        Assert.Equal("conflict", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_REMOTE'"));
        Assert.Equal("conflict", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_MERGED'"));

        // Conflicts surfaced via ListConflicts with local and remote versions
        var conflicts = db.ListConflicts();
        Assert.Equal(3, conflicts.Count);
        var cLocal = conflicts.Single(c => c.entityKey == "ITEM_LOCAL");
        var cRemote = conflicts.Single(c => c.entityKey == "ITEM_REMOTE");
        var cMerged = conflicts.Single(c => c.entityKey == "ITEM_MERGED");
        Assert.Equal("stale_update", cLocal.remoteSummary);
        Assert.Contains("Local Title A", cLocal.localContent);
        Assert.Contains("Remote Title A", cLocal.remoteContent);

        // Unresolved conflicts are NOT re-pushed on another sync
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);
        Assert.Single(pushBatches);

        // Resolve each conflict with its strategy
        db.ResolveConflict(cLocal.id, "keepLocal", null);
        db.ResolveConflict(cRemote.id, "keepRemote", null);
        db.ResolveConflict(cMerged.id, "merged", JsonSerializer.Serialize(new { title = "Merged Title C" }));

        Assert.Empty(db.ListConflicts());
        Assert.Equal("Remote Title B", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_REMOTE'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_REMOTE'"));
        Assert.Equal("Merged Title C", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_MERGED'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_MERGED'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_LOCAL'"));

        // Next sync pushes keepLocal and merged items with baseSeq >= serverSeq and updatedAt > serverUpdatedAt
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);
        Assert.Equal(2, pushBatches.Count);
        var resolvedBatch = pushBatches[1];
        Assert.Equal(2, resolvedBatch.Count);

        var pushedLocal = resolvedBatch.Single(m => m.Key == "ITEM_LOCAL");
        Assert.Equal("Local Title A", pushedLocal.Title);
        Assert.True(pushedLocal.BaseSeq >= 15L);
        Assert.True(pushedLocal.UpdatedAt > 5000L);

        var pushedMerged = resolvedBatch.Single(m => m.Key == "ITEM_MERGED");
        Assert.Equal("Merged Title C", pushedMerged.Title);
        Assert.True(pushedMerged.BaseSeq >= 17L);
        Assert.True(pushedMerged.UpdatedAt > 5200L);

        // All items converged to synced
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_LOCAL'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_REMOTE'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_MERGED'"));
    }

    [Theory]
    [InlineData("http://sync.example.com")]
    [InlineData("http://192.168.1.50:3000")]
    [InlineData("http://localhost.evil.com")]
    [InlineData("ftp://sync.example.com")]
    [InlineData("https://user:pass@sync.example.com")]
    public async Task PostRpcAsync_RejectsNonHttpsRemoteEndpointsBeforeSendingBearerToken(string insecureEndpoint)
    {
        using var db = CreateDb("https-reject-" + Guid.NewGuid().ToString("N")[..8]);
        bool tokenProviderCalled = false;
        bool httpCalled = false;

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) =>
        {
            httpCalled = true;
            return JsonResponse(new { ok = true });
        }));

        var client = new PostgresSyncClient(db, http);
        await Assert.ThrowsAsync<InvalidOperationException>(() =>
            client.StatusAsync(insecureEndpoint, _ =>
            {
                tokenProviderCalled = true;
                return Task.FromResult("secret-bearer-token");
            }, allowRetryOn401: false));

        Assert.False(tokenProviderCalled, "Token provider must not be invoked for insecure endpoints.");
        Assert.False(httpCalled, "HTTP request must not be sent for insecure endpoints.");
    }

    [Theory]
    [InlineData("https://sync.example.invalid")]
    [InlineData("http://localhost:3000")]
    [InlineData("http://127.0.0.1:3000")]
    public async Task PostRpcAsync_AllowsHttpsAndLoopbackDevEndpoints(string allowedEndpoint)
    {
        using var db = CreateDb("https-allow-" + Guid.NewGuid().ToString("N")[..8]);
        string? observedAuthScheme = null;

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            observedAuthScheme = req.Headers.Authorization?.Scheme;
            return JsonResponse(new { schemaVersion = 2, latestSeq = 0L, serverTimeMs = 1L });
        }));

        var client = new PostgresSyncClient(db, http);
        var res = await client.StatusAsync(allowedEndpoint, _ => Task.FromResult("dev-jwt"), allowRetryOn401: false);

        Assert.Equal("Bearer", observedAuthScheme);
        Assert.Equal(2, res.GetProperty("schemaVersion").GetInt32());
    }

    [Fact]
    public async Task SyncAsync_Chunks550MutationsIntoBatchesOf200AndCommitsEachChunk()
    {
        using var db = CreateDb("chunked-push-550");

        // 540 dirty collections + 10 pending outbox deletes = 550 mutations -> 3 chunks (200, 200, 150)
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            for (int i = 0; i < 540; i++)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($k, NULL, $n, 0, 'dirty', $t)";
                cmd.Parameters.AddWithValue("$k", $"COL_{i:D4}");
                cmd.Parameters.AddWithValue("$n", $"Collection {i}");
                cmd.Parameters.AddWithValue("$t", 1000L + i);
                cmd.ExecuteNonQuery();
            }
            for (int i = 0; i < 10; i++)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('note', $k, 'delete', $tok, $t)";
                cmd.Parameters.AddWithValue("$k", $"DEL_NOTE_{i:D2}");
                cmd.Parameters.AddWithValue("$tok", $"tok_{i}");
                cmd.Parameters.AddWithValue("$t", 2000L + i);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }

        var batchSizes = new List<int>();
        var syncedCountBeforeChunk = new List<long>();
        long nextSeq = 0;

        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                // Observe SQLite state BEFORE this chunk is processed to verify previous chunk already committed
                syncedCountBeforeChunk.Add(QueryScalar<long>(db, "SELECT COUNT(*) FROM collections WHERE sync_state = 'synced'"));

                using var doc = JsonDocument.Parse(body);
                var muts = doc.RootElement.GetProperty("p_mutations").EnumerateArray().ToList();
                batchSizes.Add(muts.Count);

                var applied = muts.Select(m => new
                {
                    entity = m.GetProperty("entity").GetString()!,
                    key = m.GetProperty("key").GetString()!,
                    seq = ++nextSeq,
                }).ToArray();

                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = nextSeq,
                    applied,
                    conflicts = Array.Empty<object>(),
                });
            }

            return JsonResponse(EmptyPullResponse(0, nextSeq));
        }));

        var client = new PostgresSyncClient(db, http);
        var result = await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(new[] { 200, 200, 150 }, batchSizes);
        Assert.Equal(new[] { 0L, 200L, 400L }, syncedCountBeforeChunk);
        Assert.Equal(550, result.GetType().GetProperty("pushed")!.GetValue(result));
        Assert.Equal(540L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collections WHERE sync_state = 'synced'"));
        Assert.Equal(0L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collections WHERE sync_state IN ('dirty', 'local')"));
        Assert.Equal(0L, QueryScalar<long>(db, "SELECT COUNT(*) FROM sync_outbox"));
    }

    [Fact]
    public async Task SyncAsync_InterruptedChunkedPushRetainsCommittedChunksAndResumesRemaining()
    {
        using var db = CreateDb("chunked-push-interrupted");

        // 440 dirty collections + 10 pending outbox deletes = 450 mutations -> 3 chunks (200, 200, 50)
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            for (int i = 0; i < 440; i++)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($k, NULL, $n, 0, 'dirty', $t)";
                cmd.Parameters.AddWithValue("$k", $"COL_{i:D4}");
                cmd.Parameters.AddWithValue("$n", $"Collection {i}");
                cmd.Parameters.AddWithValue("$t", 1000L + i);
                cmd.ExecuteNonQuery();
            }
            for (int i = 0; i < 10; i++)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('note', $k, 'delete', $tok, $t)";
                cmd.Parameters.AddWithValue("$k", $"DEL_NOTE_{i:D2}");
                cmd.Parameters.AddWithValue("$tok", $"tok_{i}");
                cmd.Parameters.AddWithValue("$t", 2000L + i);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }

        var pushCallCount = 0;
        var secondRunBatchSizes = new List<int>();
        long nextSeq = 0;
        bool failSecondPush = true;

        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                pushCallCount++;
                if (failSecondPush && pushCallCount == 2)
                {
                    return new HttpResponseMessage(HttpStatusCode.InternalServerError)
                    {
                        Content = new StringContent("simulated network drop", Encoding.UTF8, "text/plain"),
                    };
                }

                using var doc = JsonDocument.Parse(body);
                var muts = doc.RootElement.GetProperty("p_mutations").EnumerateArray().ToList();
                if (!failSecondPush) secondRunBatchSizes.Add(muts.Count);

                var applied = muts.Select(m => new
                {
                    entity = m.GetProperty("entity").GetString()!,
                    key = m.GetProperty("key").GetString()!,
                    seq = ++nextSeq,
                }).ToArray();

                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = nextSeq,
                    applied,
                    conflicts = Array.Empty<object>(),
                });
            }

            return JsonResponse(EmptyPullResponse(0, nextSeq));
        }));

        var client = new PostgresSyncClient(db, http);
        await Assert.ThrowsAnyAsync<Exception>(() =>
            client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false));

        // Chunk 1 (200 rows) must remain committed as synced; remaining 240 collections + 10 outbox deletes stay pending
        Assert.Equal(200L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collections WHERE sync_state = 'synced'"));
        Assert.Equal(240L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collections WHERE sync_state = 'dirty'"));
        Assert.Equal(10L, QueryScalar<long>(db, "SELECT COUNT(*) FROM sync_outbox"));

        // Retry sync: only the remaining 250 mutations are pushed in 2 chunks (200, 50)
        failSecondPush = false;
        var result = await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(new[] { 200, 50 }, secondRunBatchSizes);
        Assert.Equal(250, result.GetType().GetProperty("pushed")!.GetValue(result));
        Assert.Equal(440L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collections WHERE sync_state = 'synced'"));
        Assert.Equal(0L, QueryScalar<long>(db, "SELECT COUNT(*) FROM sync_outbox"));
    }
}
