using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
using SQLitePCL;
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
                            sha256 = "OLDSHA",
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
        Assert.Equal("OLDSHA", QueryScalar<string>(db, "SELECT sha256 FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal(12L, QueryScalar<long>(db, "SELECT version FROM attachments WHERE zotero_key = 'ATT1'"));
    }

    [Fact]
    public async Task SyncAsync_PullPreservesDirtyLocalStateWhileUpdatingRemoteMetadata()
    {
        using var db = CreateDb("attachment-dirty-preserve");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Test Paper', '[]', 'library/test', '{}', 1, 'synced', 100, 100)");

        // Create on-disk files for ATT_DIRTY_DISK and ATT_MISSING_DISK
        var dirtyDiskPath = db.ResolveSafePath("library/test/dirty-disk.pdf");
        Directory.CreateDirectory(Path.GetDirectoryName(dirtyDiskPath)!);
        await File.WriteAllBytesAsync(dirtyDiskPath, new byte[] { 0x25, 0x50, 0x44, 0x46 });

        var missingDiskPath = db.ResolveSafePath("library/test/missing-disk.pdf");
        await File.WriteAllBytesAsync(missingDiskPath, new byte[] { 0x25, 0x50, 0x44, 0x46 });

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count, local_state, zotero_link_mode, last_read_page, last_read_scale, version, sync_state, updated_at)
VALUES
  ('ATT_DIRTY_DISK', 'ITEM1', 'dirty-disk.pdf', 'application/pdf', 'library/test/dirty-disk.pdf', 'oldsha1', 100, 5, 'present', 'linked_url', 1, 1.0, 1, 'synced', 100),
  ('ATT_DIRTY_ABSENT', 'ITEM1', 'dirty-absent.pdf', 'application/pdf', 'library/test/dirty-absent.pdf', 'oldsha2', 100, 5, 'dirty', 'linked_url', 1, 1.0, 1, 'synced', 100),
  ('ATT_LEGACY_LOCAL', 'ITEM1', 'legacy.pdf', 'application/pdf', 'library/test/legacy.pdf', 'oldsha3', 100, 5, 'local', 'linked_url', 1, 1.0, 1, 'synced', 100),
  ('ATT_MISSING_DISK', 'ITEM1', 'missing-disk.pdf', 'application/pdf', 'library/test/missing-disk.pdf', 'oldsha4', 100, 5, 'missing', 'linked_url', 1, 1.0, 1, 'synced', 100),
  ('ATT_MISSING_ABSENT', 'ITEM1', 'missing-absent.pdf', 'application/pdf', 'library/test/missing-absent.pdf', 'oldsha5', 100, 5, 'missing', 'linked_url', 1, 1.0, 1, 'synced', 100)");

        // Mark ATT_DIRTY_DISK dirty via VaultDatabase.MarkAttachmentLocal (leaves sync_state = 'synced')
        db.MarkAttachmentLocal("ATT_DIRTY_DISK", "dirty");
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));

        object MakeRemoteAttachment(string key, string filename, string relPath, int lastReadPage, double lastReadScale, string sha256, long seq) => new
        {
            zotero_key = key,
            parent_item_key = "ITEM1",
            filename,
            content_type = "application/pdf",
            rel_path = relPath,
            sha256,
            size_bytes = 2048L,
            page_count = 12,
            remote_backend = "s3",
            remote_object_key = $"blobs/{key}.pdf",
            remote_provider_id = "s3_1",
            remote_etag = $"etag_{key}",
            zotero_link_mode = "linked_url",
            title = $"Updated {key}",
            url = (string?)null,
            linked_path = (string?)null,
            last_read_page = lastReadPage,
            last_read_scale = lastReadScale,
            last_read_zoom_mode = "page-width",
            last_read_dest_y = 120.5,
            auto_crop = true,
            updated_at = 5000L,
            deleted_at = (long?)null,
            seq,
        };

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            Assert.EndsWith("/rpc/sync_pull", req.RequestUri!.AbsolutePath);
            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 0L,
                nextSeq = 25L,
                hasMore = false,
                changes = new
                {
                    collections = Array.Empty<object>(),
                    items = Array.Empty<object>(),
                    attachments = new[]
                    {
                        MakeRemoteAttachment("ATT_DIRTY_DISK", "dirty-disk.pdf", "library/test/dirty-disk.pdf", 7, 1.35, "newsha1", 21L),
                        MakeRemoteAttachment("ATT_DIRTY_ABSENT", "dirty-absent.pdf", "library/test/dirty-absent.pdf", 8, 1.4, "newsha2", 22L),
                        MakeRemoteAttachment("ATT_LEGACY_LOCAL", "legacy.pdf", "library/test/legacy.pdf", 4, 1.1, "oldsha3", 23L),
                        MakeRemoteAttachment("ATT_MISSING_DISK", "missing-disk.pdf", "library/test/missing-disk.pdf", 5, 1.2, "oldsha4", 24L),
                        MakeRemoteAttachment("ATT_MISSING_ABSENT", "missing-absent.pdf", "library/test/missing-absent.pdf", 6, 1.25, "newsha5", 25L),
                    },
                    notes = Array.Empty<object>(),
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // 'dirty' is preserved whether the file exists on disk ('present') or not ('missing'),
        // while remote metadata fields are still updated.
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));
        Assert.Equal(7, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));
        Assert.Equal(1.35, QueryScalar<double>(db, "SELECT last_read_scale FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));
        Assert.Equal("newsha1", QueryScalar<string>(db, "SELECT sha256 FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));
        Assert.Equal(21L, QueryScalar<long>(db, "SELECT version FROM attachments WHERE zotero_key = 'ATT_DIRTY_DISK'"));

        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_DIRTY_ABSENT'"));
        Assert.Equal(8, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_DIRTY_ABSENT'"));
        Assert.Equal(22L, QueryScalar<long>(db, "SELECT version FROM attachments WHERE zotero_key = 'ATT_DIRTY_ABSENT'"));

        // Legacy 'local' still normalizes to 'present'.
        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_LEGACY_LOCAL'"));
        Assert.Equal(4, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_LEGACY_LOCAL'"));

        // 'missing' still adopts excluded.local_state ('present' when on disk, 'missing' when absent).
        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_MISSING_DISK'"));
        Assert.Equal(5, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_MISSING_DISK'"));

        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_MISSING_ABSENT'"));
        Assert.Equal(6, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_MISSING_ABSENT'"));
    }

    [Fact]
    public void ApplyServerRow_AttachmentConflictOverwritePreservesDirtyLocalState()
    {
        using var db = CreateDb("attachment-dirty-conflict-overwrite");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Test Paper', '[]', 'library/test', '{}', 1, 'synced', 100, 100)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count, local_state, zotero_link_mode, last_read_page, version, sync_state, updated_at)
VALUES ('ATT_CONFLICT', 'ITEM1', 'paper.pdf', 'application/pdf', 'library/test/paper.pdf', 'oldsha', 100, 5, 'dirty', 'linked_url', 2, 1, 'conflict', 100)");

        using var serverRowDoc = JsonDocument.Parse(JsonSerializer.Serialize(new
        {
            zotero_key = "ATT_CONFLICT",
            parent_item_key = "ITEM1",
            filename = "paper.pdf",
            content_type = "application/pdf",
            rel_path = "library/test/paper.pdf",
            sha256 = "oldsha",
            size_bytes = 4096L,
            page_count = 20,
            zotero_link_mode = "linked_url",
            last_read_page = 11,
            updated_at = 9000L,
            seq = 30L,
        }));

        var dirtyFts = new HashSet<string>(StringComparer.Ordinal);
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            var applied = PostgresSyncClient.ApplyServerRow(db, tx, "attachment", serverRowDoc.RootElement, dirtyFts);
            Assert.True(applied);
            tx.Commit();
        }

        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_CONFLICT'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT_CONFLICT'"));
        Assert.Equal(11, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_CONFLICT'"));
        Assert.Equal(30L, QueryScalar<long>(db, "SELECT version FROM attachments WHERE zotero_key = 'ATT_CONFLICT'"));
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

    [Fact]
    public async Task SyncAsync_PushMultiChunkDirtyItems_PreservesCollectionAndTagOrdering()
    {
        using var db = CreateDb("push-multi-chunk-600");
        const int itemCount = 600;

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            foreach (var (colKey, colName) in new[] { ("COL_C", "C"), ("COL_A", "A"), ("COL_B", "B") })
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($k, NULL, $n, 1, 'synced', 1000)";
                cmd.Parameters.AddWithValue("$k", colKey);
                cmd.Parameters.AddWithValue("$n", colName);
                cmd.ExecuteNonQuery();
            }

            foreach (var tagName in new[] { "z-tag", "a-tag", "m-tag" })
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT INTO tags (name) VALUES ($n)";
                cmd.Parameters.AddWithValue("$n", tagName);
                cmd.ExecuteNonQuery();
            }

            for (int i = 0; i < itemCount; i++)
            {
                var key = $"ITEM{i:D4}";
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, 'journalArticle', $ti, '[]', $fp, '{}', 1, 'dirty', 1000, 2000)";
                    cmd.Parameters.AddWithValue("$k", key);
                    cmd.Parameters.AddWithValue("$ti", $"Paper {i}");
                    cmd.Parameters.AddWithValue("$fp", $"library/{key}");
                    cmd.ExecuteNonQuery();
                }

                // Vary membership patterns across chunk boundaries: 0, 1, or 3 collections (inserted unsorted)
                if (i % 3 == 1)
                {
                    using var cmd = db.Connection.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL_B', $ik)";
                    cmd.Parameters.AddWithValue("$ik", key);
                    cmd.ExecuteNonQuery();
                }
                else if (i % 3 == 2)
                {
                    foreach (var ck in new[] { "COL_C", "COL_A", "COL_B" })
                    {
                        using var cmd = db.Connection.CreateCommand();
                        cmd.Transaction = tx;
                        cmd.CommandText = "INSERT INTO collection_items (collection_key, item_key) VALUES ($ck, $ik)";
                        cmd.Parameters.AddWithValue("$ck", ck);
                        cmd.Parameters.AddWithValue("$ik", key);
                        cmd.ExecuteNonQuery();
                    }
                }

                // Vary tag patterns across chunk boundaries: 0, 1, or 3 tags (inserted unsorted)
                if (i % 4 == 1)
                {
                    using var cmd = db.Connection.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, 'm-tag', 1)";
                    cmd.Parameters.AddWithValue("$ik", key);
                    cmd.ExecuteNonQuery();
                }
                else if (i % 4 >= 2)
                {
                    foreach (var (tn, tt) in new[] { ("z-tag", 0), ("a-tag", 1), ("m-tag", 0) })
                    {
                        using var cmd = db.Connection.CreateCommand();
                        cmd.Transaction = tx;
                        cmd.CommandText = "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $tn, $tt)";
                        cmd.Parameters.AddWithValue("$ik", key);
                        cmd.Parameters.AddWithValue("$tn", tn);
                        cmd.Parameters.AddWithValue("$tt", tt);
                        cmd.ExecuteNonQuery();
                    }
                }
            }
            tx.Commit();
        }

        var itemMutations = new List<JsonElement>(itemCount);
        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
            {
                using var doc = JsonDocument.Parse(body);
                foreach (var m in doc.RootElement.GetProperty("p_mutations").EnumerateArray())
                {
                    if (m.GetProperty("entity").GetString() == "items")
                    {
                        itemMutations.Add(m.Clone());
                    }
                }
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    serverSeq = 1000L,
                    applied = Array.Empty<object>(),
                    conflicts = Array.Empty<object>(),
                });
            }
            return JsonResponse(EmptyPullResponse(0, 0));
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(itemCount, itemMutations.Count);

        for (int i = 0; i < itemCount; i++)
        {
            var expectedKey = $"ITEM{i:D4}";
            Assert.Equal(expectedKey, itemMutations[i].GetProperty("key").GetString());

            var payload = itemMutations[i].GetProperty("payload");
            var actualCols = payload.GetProperty("collection_keys")
                .EnumerateArray()
                .Select(e => e.GetString()!)
                .ToArray();

            string[] expectedCols = (i % 3) switch
            {
                1 => new[] { "COL_B" },
                2 => new[] { "COL_A", "COL_B", "COL_C" },
                _ => Array.Empty<string>(),
            };
            Assert.Equal(expectedCols, actualCols);

            var actualTags = payload.GetProperty("tags")
                .EnumerateArray()
                .Select(t => (Name: t.GetProperty("name").GetString()!, Type: t.GetProperty("type").GetInt32()))
                .ToArray();

            (string Name, int Type)[] expectedTags = (i % 4) switch
            {
                1 => new[] { ("m-tag", 1) },
                2 or 3 => new[] { ("a-tag", 1), ("m-tag", 0), ("z-tag", 0) },
                _ => Array.Empty<(string, int)>(),
            };
            Assert.Equal(expectedTags, actualTags);
        }
    }

    [Fact]
    public async Task SyncAsync_PullSetsAttachmentLocalState_ForPresentMissingAndInvalidPaths()
    {
        using var db = CreateDb("pull-attachment-local-state");

        var presentFullPath = db.ResolveSafePath("library/ITEM1/present.pdf");
        Directory.CreateDirectory(Path.GetDirectoryName(presentFullPath)!);
        File.WriteAllBytes(presentFullPath, "%PDF-1.4\n%%EOF\n"u8.ToArray());

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            Assert.EndsWith("/rpc/sync_pull", req.RequestUri!.AbsolutePath);
            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 0L,
                nextSeq = 10L,
                hasMore = false,
                changes = new
                {
                    collections = Array.Empty<object>(),
                    items = new[]
                    {
                        new
                        {
                            zotero_key = "ITEM1",
                            item_type = "journalArticle",
                            title = "Attachment Test Paper",
                            creators_json = Array.Empty<object>(),
                            folder_rel_path = "library/ITEM1",
                            raw_zotero_json = new { },
                            starred = false,
                            collection_keys = Array.Empty<string>(),
                            tags = Array.Empty<object>(),
                            created_at = 1000L,
                            updated_at = 2000L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                    },
                    attachments = new[]
                    {
                        new
                        {
                            zotero_key = "ATT_PRESENT",
                            parent_item_key = "ITEM1",
                            filename = "present.pdf",
                            content_type = "application/pdf",
                            rel_path = "library/ITEM1/present.pdf",
                            zotero_link_mode = "linked_url",
                            updated_at = 2000L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                        new
                        {
                            zotero_key = "ATT_MISSING",
                            parent_item_key = "ITEM1",
                            filename = "missing.pdf",
                            content_type = "application/pdf",
                            rel_path = "library/ITEM1/missing.pdf",
                            zotero_link_mode = "linked_url",
                            updated_at = 2000L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                        new
                        {
                            zotero_key = "ATT_ESCAPE",
                            parent_item_key = "ITEM1",
                            filename = "escape.pdf",
                            content_type = "application/pdf",
                            rel_path = "../outside.pdf",
                            zotero_link_mode = "linked_url",
                            updated_at = 2000L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                        new
                        {
                            zotero_key = "ATT_EMPTY",
                            parent_item_key = "ITEM1",
                            filename = "empty.pdf",
                            content_type = "application/pdf",
                            rel_path = "",
                            zotero_link_mode = "linked_url",
                            updated_at = 2000L,
                            deleted_at = (long?)null,
                            seq = 10L,
                        },
                    },
                    notes = Array.Empty<object>(),
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_PRESENT'"));
        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_MISSING'"));
        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_ESCAPE'"));
        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_EMPTY'"));
    }

    [Fact]
    public async Task ApplyChanges_And_RefreshFtsItems_MatchSingleItemRefreshFtsItem()
    {
        using var dbBatch = CreateDb("fts-parity-batch");
        using var dbSingle = CreateDb("fts-parity-single");

        var pullResponse = new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 50L,
            hasMore = false,
            changes = new
            {
                collections = Array.Empty<object>(),
                items = new object[]
                {
                    new
                    {
                        zotero_key = "ITEM_A",
                        item_type = "journalArticle",
                        title = "Neural Scaling Laws",
                        creators_json = new[] { new { firstName = "Jared", lastName = "Kaplan" } },
                        @abstract = "Empirical scaling laws for language model performance.",
                        folder_rel_path = "library/ITEM_A",
                        raw_zotero_json = new { },
                        starred = false,
                        collection_keys = Array.Empty<string>(),
                        tags = new object[] { new { name = "scaling", type = 0 }, new { name = "llm", type = 1 } },
                        created_at = 1000L,
                        updated_at = 2000L,
                        deleted_at = (long?)null,
                        seq = 48L,
                    },
                    new
                    {
                        zotero_key = "ITEM_B",
                        item_type = "conferencePaper",
                        title = "Zero-Shot Reasoning",
                        creators_json = new[] { new { name = "Open Research Group" } },
                        @abstract = (string?)null,
                        folder_rel_path = "library/ITEM_B",
                        raw_zotero_json = new { },
                        starred = true,
                        collection_keys = Array.Empty<string>(),
                        tags = Array.Empty<object>(),
                        created_at = 1000L,
                        updated_at = 2000L,
                        deleted_at = (long?)null,
                        seq = 49L,
                    },
                },
                attachments = new[]
                {
                    new
                    {
                        zotero_key = "ATT_A",
                        parent_item_key = "ITEM_A",
                        filename = "scaling.pdf",
                        content_type = "application/pdf",
                        rel_path = "library/ITEM_A/scaling.pdf",
                        zotero_link_mode = "linked_url",
                        updated_at = 2000L,
                        deleted_at = (long?)null,
                        seq = 48L,
                    },
                },
                notes = new[]
                {
                    new { zotero_key = "NOTE_A1", parent_item_key = "ITEM_A", title = "Summary", markdown = "Power-law loss decay", updated_at = 2000L, deleted_at = (long?)null, seq = 48L },
                    new { zotero_key = "NOTE_A2", parent_item_key = "ITEM_A", title = "Follow-up", markdown = "Compute optimal frontier", updated_at = 2001L, deleted_at = (long?)null, seq = 49L },
                },
                annotations = new object[]
                {
                    new { zotero_key = "ANN_A1", attachment_key = "ATT_A", parent_item_key = "ITEM_A", annotation_type = "highlight", color = "#ffd400", page_index = 1, text = "smooth power law", comment = "key finding", position_json = new { }, updated_at = 2000L, deleted_at = (long?)null, seq = 48L },
                    new { zotero_key = "ANN_A2", attachment_key = "ATT_A", parent_item_key = "ITEM_A", annotation_type = "highlight", color = "#ffd400", page_index = 2, text = (string?)null, comment = "comment only", position_json = new { }, updated_at = 2000L, deleted_at = (long?)null, seq = 49L },
                    new { zotero_key = "ANN_A3", attachment_key = "ATT_A", parent_item_key = "ITEM_A", annotation_type = "highlight", color = "#ffd400", page_index = 3, text = (string?)null, comment = (string?)null, position_json = new { }, updated_at = 2000L, deleted_at = (long?)null, seq = 50L },
                },
            },
        };

        using var httpBatch = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(pullResponse)));
        using var httpSingle = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(pullResponse)));

        await new PostgresSyncClient(dbBatch, httpBatch)
            .SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);
        await new PostgresSyncClient(dbSingle, httpSingle)
            .SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // Rebuild dbSingle FTS using single-item RefreshFtsItem to verify exact parity
        lock (dbSingle.SyncRoot)
        {
            using var tx = dbSingle.Connection.BeginTransaction();
            dbSingle.RefreshFtsItem(tx, "ITEM_A");
            dbSingle.RefreshFtsItem(tx, "ITEM_B");
            tx.Commit();
        }

        static List<(string Key, string Title, string Creators, string Abstract, string Notes, string Tags)> ReadFts(VaultDatabase db)
        {
            var rows = new List<(string, string, string, string, string, string)>();
            using var conn = db.OpenReadConnection();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT item_key, title, creators, abstract, notes, tags FROM fts_items ORDER BY item_key";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                rows.Add((r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetString(4), r.GetString(5)));
            }
            return rows;
        }

        Assert.Equal(ReadFts(dbSingle), ReadFts(dbBatch));

        // Verify RefreshFtsItems deduplicates keys and removes stale FTS rows for non-existent items
        ExecSql(dbBatch, "INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags) VALUES ('GHOST_ITEM', 'stale', '', '', '', '')");
        lock (dbBatch.SyncRoot)
        {
            using var tx = dbBatch.Connection.BeginTransaction();
            dbBatch.RefreshFtsItems(tx, new[] { "ITEM_A", "ITEM_A", "GHOST_ITEM", "ITEM_B" });
            tx.Commit();
        }

        Assert.Equal(ReadFts(dbSingle), ReadFts(dbBatch));
        Assert.Equal(0L, QueryScalar<long>(dbBatch, "SELECT COUNT(*) FROM fts_items WHERE item_key = 'GHOST_ITEM'"));
    }

    [Fact]
    public async Task SyncAsync_And_RefreshFtsItems_500ItemBatch_AvoidNPlusOneQueries()
    {
        using var db = CreateDb("n-plus-one-regression-500");
        const int itemCount = 500;
        var allKeys = new List<string>(itemCount);

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            using (var colCmd = db.Connection.CreateCommand())
            {
                colCmd.Transaction = tx;
                colCmd.CommandText = "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ('COL1', NULL, 'Batch Col', 1, 'synced', 1000)";
                colCmd.ExecuteNonQuery();
            }
            using (var tagCmd = db.Connection.CreateCommand())
            {
                tagCmd.Transaction = tx;
                tagCmd.CommandText = "INSERT INTO tags (name) VALUES ('batch-tag')";
                tagCmd.ExecuteNonQuery();
            }
            for (int i = 0; i < itemCount; i++)
            {
                var key = $"REG{i:D4}";
                allKeys.Add(key);
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, abstract, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, 'journalArticle', $ti, '[]', 'abstract', $fp, '{}', 1, 'dirty', 1000, 2000)";
                    cmd.Parameters.AddWithValue("$k", key);
                    cmd.Parameters.AddWithValue("$ti", $"Regression Paper {i}");
                    cmd.Parameters.AddWithValue("$fp", $"library/{key}");
                    cmd.ExecuteNonQuery();
                }
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL1', $ik)";
                    cmd.Parameters.AddWithValue("$ik", key);
                    cmd.ExecuteNonQuery();
                }
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, 'batch-tag', 0)";
                    cmd.Parameters.AddWithValue("$ik", key);
                    cmd.ExecuteNonQuery();
                }
            }
            tx.Commit();
        }

        db.SetSyncState("pg_device_id", "regression-dev");

        // 1. Verify PushDirtyAsync runs at most 2 child queries (1 collection_items + 1 item_tags) for 500 items
        var pushSql = new List<string>();
        raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile)((_, sql, _) =>
        {
            if (sql is not null) pushSql.Add(sql);
        }), null);

        try
        {
            using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
            {
                if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_push"))
                {
                    return JsonResponse(new { schemaVersion = 2, serverSeq = 500L, applied = Array.Empty<object>(), conflicts = Array.Empty<object>() });
                }
                return JsonResponse(EmptyPullResponse(0, 0));
            }));

            var client = new PostgresSyncClient(db, http);
            await client.SyncAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);
        }
        finally
        {
            raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile?)null, null);
        }

        var collectionItemQueries = pushSql.Count(s => s.Contains("FROM collection_items", StringComparison.OrdinalIgnoreCase));
        var itemTagQueries = pushSql.Count(s => s.Contains("FROM item_tags", StringComparison.OrdinalIgnoreCase));
        Assert.Equal(1, collectionItemQueries);
        Assert.Equal(1, itemTagQueries);

        // 2. Verify RefreshFtsItems runs 1 batch DELETE, 4 batch SELECTs, and 500 INSERTs for a 500-item chunk
        var ftsSql = new List<string>();
        raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile)((_, sql, _) =>
        {
            if (sql is not null) ftsSql.Add(sql);
        }), null);

        try
        {
            lock (db.SyncRoot)
            {
                using var tx = db.Connection.BeginTransaction();
                db.RefreshFtsItems(tx, allKeys);
                tx.Commit();
            }
        }
        finally
        {
            raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile?)null, null);
        }

        Assert.Equal(1, ftsSql.Count(s => s.StartsWith("DELETE FROM fts_items", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(1, ftsSql.Count(s => s.Contains("FROM items WHERE zotero_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(1, ftsSql.Count(s => s.Contains("FROM notes WHERE parent_item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(1, ftsSql.Count(s => s.Contains("FROM annotations WHERE parent_item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(1, ftsSql.Count(s => s.Contains("FROM item_tags WHERE item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(itemCount, ftsSql.Count(s => s.TrimStart().StartsWith("INSERT INTO fts_items", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal((long)itemCount, QueryScalar<long>(db, "SELECT COUNT(*) FROM fts_items"));
    }

    [Fact]
    public async Task PullAsync_MultiPageChildrenBeforeParentItem_InsertsAllAndRefreshesFtsOnce()
    {
        using var db = CreateDb("multipage-children-before-item");
        var pdfRelPath = "library/ITEM_P2/paper.pdf";
        var pdfFullPath = db.ResolveSafePath(pdfRelPath);
        Directory.CreateDirectory(Path.GetDirectoryName(pdfFullPath)!);
        await File.WriteAllBytesAsync(pdfFullPath, "%PDF-1.4\n%%EOF\n"u8.ToArray());

        var observedSinceSeqs = new List<long>();
        using var http = new HttpClient(new StubHttpMessageHandler((req, body) =>
        {
            Assert.EndsWith("/rpc/sync_pull", req.RequestUri!.AbsolutePath);
            using var doc = JsonDocument.Parse(body);
            var sinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();
            observedSinceSeqs.Add(sinceSeq);

            if (sinceSeq == 0L)
            {
                // Page 1: attachment, note, and annotation arrive BEFORE their parent item
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 0L,
                    nextSeq = 500L,
                    hasMore = true,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = Array.Empty<object>(),
                        attachments = new[]
                        {
                            new
                            {
                                zotero_key = "ATT_P1",
                                parent_item_key = "ITEM_P2",
                                filename = "paper.pdf",
                                content_type = "application/pdf",
                                rel_path = pdfRelPath,
                                zotero_link_mode = "imported_file",
                                updated_at = 1001L,
                                deleted_at = (long?)null,
                                seq = 10L,
                            },
                        },
                        notes = new[]
                        {
                            new
                            {
                                zotero_key = "NOTE_P1",
                                parent_item_key = "ITEM_P2",
                                title = "Reading Note",
                                markdown = "Key insight from page 1",
                                updated_at = 1002L,
                                deleted_at = (long?)null,
                                seq = 20L,
                            },
                        },
                        annotations = new[]
                        {
                            new
                            {
                                zotero_key = "ANN_P1",
                                attachment_key = "ATT_P1",
                                parent_item_key = "ITEM_P2",
                                annotation_type = "highlight",
                                color = "#ffd400",
                                page_index = 1,
                                text = "highlighted theorem",
                                comment = "verify proof",
                                position_json = new { },
                                updated_at = 1003L,
                                deleted_at = (long?)null,
                                seq = 30L,
                            },
                        },
                    },
                });
            }

            if (sinceSeq == 500L)
            {
                // Page 2: parent item arrives later because it was edited after its children
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 500L,
                    nextSeq = 520L,
                    hasMore = false,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = new[]
                        {
                            new
                            {
                                zotero_key = "ITEM_P2",
                                item_type = "journalArticle",
                                title = "Edited Parent Paper",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_P2",
                                raw_zotero_json = new { },
                                starred = true,
                                collection_keys = Array.Empty<string>(),
                                tags = new[] { "staged" },
                                created_at = 900L,
                                updated_at = 2000L,
                                deleted_at = (long?)null,
                                seq = 520L,
                            },
                        },
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            throw new InvalidOperationException($"Unexpected sinceSeq={sinceSeq}");
        }));

        var profiledSql = new List<string>();
        raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile)((_, sql, _) =>
        {
            if (sql is not null) profiledSql.Add(sql);
        }), null);

        (int pulled, long seq) result;
        try
        {
            var client = new PostgresSyncClient(db, http);
            result = await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);
        }
        finally
        {
            raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile?)null, null);
        }

        Assert.Equal(new[] { 0L, 500L }, observedSinceSeqs);
        Assert.Equal(4, result.pulled);
        Assert.Equal(520L, result.seq);
        Assert.Equal("520", db.GetSyncState("pg_last_seq", "0"));

        Assert.Equal("Edited Parent Paper", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_P2'"));
        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_P1'"));
        Assert.Equal("Key insight from page 1", QueryScalar<string>(db, "SELECT markdown FROM notes WHERE zotero_key = 'NOTE_P1'"));
        Assert.Equal("highlighted theorem", QueryScalar<string>(db, "SELECT text FROM annotations WHERE zotero_key = 'ANN_P1'"));

        // FTS was refreshed once for the committed batch and indexes title + note + annotation text
        Assert.Equal(1, profiledSql.Count(s => s.StartsWith("DELETE FROM fts_items", StringComparison.OrdinalIgnoreCase)));
        var ftsNotes = QueryScalar<string>(db, "SELECT notes FROM fts_items WHERE item_key = 'ITEM_P2'");
        Assert.Contains("Key insight from page 1", ftsNotes);
        Assert.Contains("highlighted theorem", ftsNotes);
    }

    [Fact]
    public async Task PullAsync_MultiPageItemBeforeParentCollection_CreatesCollectionMembership()
    {
        using var db = CreateDb("multipage-item-before-collection");

        using var http = new HttpClient(new StubHttpMessageHandler((_, body) =>
        {
            using var doc = JsonDocument.Parse(body);
            var sinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();

            if (sinceSeq == 0L)
            {
                // Page 1: item + child collection arrive before root parent collection
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 0L,
                    nextSeq = 500L,
                    hasMore = true,
                    changes = new
                    {
                        collections = new[]
                        {
                            new { zotero_key = "COL_CHILD", parent_key = (string?)"COL_ROOT", name = "Child Collection", updated_at = 1001L, deleted_at = (long?)null, seq = 15L },
                        },
                        items = new[]
                        {
                            new
                            {
                                zotero_key = "ITEM_P1",
                                item_type = "journalArticle",
                                title = "Member Paper",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_P1",
                                raw_zotero_json = new { },
                                starred = false,
                                collection_keys = new[] { "COL_ROOT", "COL_CHILD" },
                                tags = Array.Empty<object>(),
                                created_at = 1000L,
                                updated_at = 1002L,
                                deleted_at = (long?)null,
                                seq = 25L,
                            },
                        },
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 500L,
                nextSeq = 510L,
                hasMore = false,
                changes = new
                {
                    collections = new[]
                    {
                        new { zotero_key = "COL_ROOT", parent_key = (string?)null, name = "Root Collection", updated_at = 2000L, deleted_at = (long?)null, seq = 510L },
                    },
                    items = Array.Empty<object>(),
                    attachments = Array.Empty<object>(),
                    notes = Array.Empty<object>(),
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        var (pulled, seq) = await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(3, pulled);
        Assert.Equal(510L, seq);
        Assert.Equal("510", db.GetSyncState("pg_last_seq", "0"));
        Assert.Equal("COL_ROOT", QueryScalar<string>(db, "SELECT parent_key FROM collections WHERE zotero_key = 'COL_CHILD'"));
        Assert.Equal(1L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collection_items WHERE collection_key = 'COL_ROOT' AND item_key = 'ITEM_P1'"));
        Assert.Equal(1L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collection_items WHERE collection_key = 'COL_CHILD' AND item_key = 'ITEM_P1'"));
    }

    [Theory]
    [InlineData(2000, false)]
    [InlineData(1, true)]
    public async Task PullAsync_ThreePageChain_AnnotationPage1AttachmentPage2ItemPage3_InsertsAllThree(int spillThreshold, bool expectSpill)
    {
        using var db = CreateDb($"threepage-ann-att-item-{spillThreshold}");

        using var http = new HttpClient(new StubHttpMessageHandler((_, body) =>
        {
            using var doc = JsonDocument.Parse(body);
            var sinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();

            return sinceSeq switch
            {
                0L => JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 0L,
                    nextSeq = 100L,
                    hasMore = true,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = Array.Empty<object>(),
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = new[]
                        {
                            new
                            {
                                zotero_key = "ANN_1",
                                attachment_key = "ATT_2",
                                parent_item_key = "ITEM_3",
                                annotation_type = "highlight",
                                color = "#ffd400",
                                page_index = 4,
                                text = "three page chain",
                                comment = "arrived on page 1",
                                position_json = new { },
                                updated_at = 1001L,
                                deleted_at = (long?)null,
                                seq = 100L,
                            },
                        },
                    },
                }),
                100L => JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 100L,
                    nextSeq = 200L,
                    hasMore = true,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = Array.Empty<object>(),
                        attachments = new[]
                        {
                            new
                            {
                                zotero_key = "ATT_2",
                                parent_item_key = "ITEM_3",
                                filename = "chain.pdf",
                                content_type = "application/pdf",
                                rel_path = "library/ITEM_3/chain.pdf",
                                zotero_link_mode = "imported_file",
                                updated_at = 1002L,
                                deleted_at = (long?)null,
                                seq = 200L,
                            },
                        },
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                }),
                200L => JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 200L,
                    nextSeq = 300L,
                    hasMore = false,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = new[]
                        {
                            new
                            {
                                zotero_key = "ITEM_3",
                                item_type = "journalArticle",
                                title = "Page 3 Parent Item",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_3",
                                raw_zotero_json = new { },
                                starred = false,
                                collection_keys = Array.Empty<string>(),
                                tags = Array.Empty<object>(),
                                created_at = 900L,
                                updated_at = 1003L,
                                deleted_at = (long?)null,
                                seq = 300L,
                            },
                        },
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                }),
                _ => throw new InvalidOperationException($"Unexpected sinceSeq={sinceSeq}"),
            };
        }));

        var client = new PostgresSyncClient(db, http)
        {
            PullStageSpillThreshold = spillThreshold,
        };
        var (pulled, seq) = await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(expectSpill, client.LastPullSpilledToDisk);
        if (expectSpill)
        {
            Assert.NotNull(client.LastPullSpillPath);
            Assert.False(File.Exists(client.LastPullSpillPath));
        }
        Assert.Equal(3, pulled);
        Assert.Equal(300L, seq);
        Assert.Equal("300", db.GetSyncState("pg_last_seq", "0"));
        Assert.Equal("Page 3 Parent Item", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_3'"));
        Assert.Equal("chain.pdf", QueryScalar<string>(db, "SELECT filename FROM attachments WHERE zotero_key = 'ATT_2'"));
        Assert.Equal("three page chain", QueryScalar<string>(db, "SELECT text FROM annotations WHERE zotero_key = 'ANN_1'"));
    }

    [Fact]
    public async Task PullAsync_NetworkErrorOnPage2_LeavesCursorAndDatabaseUnchangedUntilRetry()
    {
        using var db = CreateDb("multipage-error-page2");
        db.SetSyncState("pg_last_seq", "50");

        bool failPage2 = true;
        using var http = new HttpClient(new StubHttpMessageHandler((_, body) =>
        {
            using var doc = JsonDocument.Parse(body);
            var sinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();

            if (sinceSeq == 50L)
            {
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 50L,
                    nextSeq = 150L,
                    hasMore = true,
                    changes = new
                    {
                        collections = new[]
                        {
                            new { zotero_key = "COL_P1", parent_key = (string?)null, name = "Page 1 Collection", updated_at = 1001L, deleted_at = (long?)null, seq = 60L },
                        },
                        items = Array.Empty<object>(),
                        attachments = Array.Empty<object>(),
                        notes = new[]
                        {
                            new { zotero_key = "NOTE_P1", parent_item_key = "ITEM_P2", title = "Child Note", markdown = "Do not drop me", updated_at = 1002L, deleted_at = (long?)null, seq = 150L },
                        },
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            if (sinceSeq == 150L)
            {
                if (failPage2)
                {
                    throw new HttpRequestException("Simulated network drop on page 2");
                }

                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 150L,
                    nextSeq = 200L,
                    hasMore = false,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = new[]
                        {
                            new
                            {
                                zotero_key = "ITEM_P2",
                                item_type = "journalArticle",
                                title = "Recovered Parent Item",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_P2",
                                raw_zotero_json = new { },
                                starred = false,
                                collection_keys = new[] { "COL_P1" },
                                tags = Array.Empty<object>(),
                                created_at = 900L,
                                updated_at = 2000L,
                                deleted_at = (long?)null,
                                seq = 200L,
                            },
                        },
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            throw new InvalidOperationException($"Unexpected sinceSeq={sinceSeq}");
        }));

        var client = new PostgresSyncClient(db, http)
        {
            PullStageSpillThreshold = 1, // Force spill on page 1 so cleanup on failure is also verified
        };

        await Assert.ThrowsAsync<HttpRequestException>(() =>
            client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false));

        // Cursor stayed at initial 50, page 1 rows were NOT committed, and spill file was cleaned up
        Assert.Equal("50", db.GetSyncState("pg_last_seq", "0"));
        Assert.Equal(0L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collections"));
        Assert.Equal(0L, QueryScalar<long>(db, "SELECT COUNT(*) FROM notes"));
        Assert.True(client.LastPullSpilledToDisk);
        Assert.NotNull(client.LastPullSpillPath);
        Assert.False(File.Exists(client.LastPullSpillPath));

        // Next pull retries cleanly from cursor 50 and inserts everything
        failPage2 = false;
        var (pulled, seq) = await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(3, pulled);
        Assert.Equal(200L, seq);
        Assert.Equal("200", db.GetSyncState("pg_last_seq", "0"));
        Assert.Equal("Recovered Parent Item", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_P2'"));
        Assert.Equal("Do not drop me", QueryScalar<string>(db, "SELECT markdown FROM notes WHERE zotero_key = 'NOTE_P1'"));
        Assert.Equal(1L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collection_items WHERE collection_key = 'COL_P1' AND item_key = 'ITEM_P2'"));
        Assert.False(File.Exists(client.LastPullSpillPath));
    }

    [Fact]
    public async Task PullAsync_MultiPageGuardedDirtyRow_HoldsCursorAtMinSkippedSeqMinusOne()
    {
        using var db = CreateDb("multipage-guarded-dirty");
        db.SetSyncState("pg_last_seq", "10");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM_DIRTY', 'journalArticle', 'Local Unsynced Title', '[]', 'library/ITEM_DIRTY', '{}', 5, 'dirty', 1000, 3000)");

        using var http = new HttpClient(new StubHttpMessageHandler((_, body) =>
        {
            using var doc = JsonDocument.Parse(body);
            var sinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();

            if (sinceSeq == 10L)
            {
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 10L,
                    nextSeq = 100L,
                    hasMore = true,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = new[]
                        {
                            new
                            {
                                zotero_key = "ITEM_DIRTY",
                                item_type = "journalArticle",
                                title = "Remote Overwrite Attempt",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_DIRTY",
                                raw_zotero_json = new { },
                                starred = false,
                                collection_keys = Array.Empty<string>(),
                                tags = Array.Empty<object>(),
                                created_at = 1000L,
                                updated_at = 4000L,
                                deleted_at = (long?)null,
                                seq = 42L,
                            },
                        },
                        attachments = Array.Empty<object>(),
                        notes = new[]
                        {
                            new { zotero_key = "NOTE_CLEAN", parent_item_key = "ITEM_CLEAN", title = "Note", markdown = "Cross-page child", updated_at = 2000L, deleted_at = (long?)null, seq = 90L },
                        },
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 100L,
                nextSeq = 150L,
                hasMore = false,
                changes = new
                {
                    collections = Array.Empty<object>(),
                    items = new[]
                    {
                        new
                        {
                            zotero_key = "ITEM_CLEAN",
                            item_type = "journalArticle",
                            title = "Clean Parent",
                            creators_json = Array.Empty<object>(),
                            folder_rel_path = "library/ITEM_CLEAN",
                            raw_zotero_json = new { },
                            starred = false,
                            collection_keys = Array.Empty<string>(),
                            tags = Array.Empty<object>(),
                            created_at = 1000L,
                            updated_at = 2100L,
                            deleted_at = (long?)null,
                            seq = 150L,
                        },
                    },
                    attachments = Array.Empty<object>(),
                    notes = Array.Empty<object>(),
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http);
        var (_, seq) = await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        // Guarded row was NOT overwritten and held cursor back to 42 - 1 = 41
        Assert.Equal("Local Unsynced Title", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_DIRTY'"));
        Assert.Equal("dirty", QueryScalar<string>(db, "SELECT sync_state FROM items WHERE zotero_key = 'ITEM_DIRTY'"));
        Assert.Equal(41L, seq);
        Assert.Equal("41", db.GetSyncState("pg_last_seq", "0"));

        // Non-guarded cross-page parent and child were both applied cleanly
        Assert.Equal("Clean Parent", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_CLEAN'"));
        Assert.Equal("Cross-page child", QueryScalar<string>(db, "SELECT markdown FROM notes WHERE zotero_key = 'NOTE_CLEAN'"));
    }

    [Theory]
    [InlineData(2000, false)]
    [InlineData(2, true)]
    public async Task PullAsync_DeduplicatesAcrossPagesAndAppliesLatestSeqVersion(int spillThreshold, bool expectSpill)
    {
        using var db = CreateDb($"dedup-spill-{spillThreshold}");

        // Pre-seed an item that will be upserted on page 1 and deleted on page 2
        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM_DEL', 'journalArticle', 'Initial Title', '[]', 'library/ITEM_DEL', '{}', 1, 'synced', 1000, 1000)");

        using var http = new HttpClient(new StubHttpMessageHandler((_, body) =>
        {
            using var doc = JsonDocument.Parse(body);
            var sinceSeq = doc.RootElement.GetProperty("p_since_seq").GetInt64();

            if (sinceSeq == 0L)
            {
                return JsonResponse(new
                {
                    schemaVersion = 2,
                    sinceSeq = 0L,
                    nextSeq = 100L,
                    hasMore = true,
                    changes = new
                    {
                        collections = new[]
                        {
                            new { zotero_key = "COL_DUP", parent_key = (string?)null, name = "Old Collection Name", updated_at = 1001L, deleted_at = (long?)null, seq = 10L },
                            new { zotero_key = "COL_REVIVE", parent_key = (string?)null, name = "Deleted On Page 1", updated_at = 1002L, deleted_at = (long?)1002L, seq = 20L },
                        },
                        items = new[]
                        {
                            new
                            {
                                zotero_key = "ITEM_DUP",
                                item_type = "journalArticle",
                                title = "Old Item Title",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_DUP",
                                raw_zotero_json = new { },
                                starred = false,
                                collection_keys = new[] { "COL_DUP" },
                                tags = Array.Empty<object>(),
                                created_at = 1000L,
                                updated_at = 1003L,
                                deleted_at = (long?)null,
                                seq = 30L,
                            },
                            new
                            {
                                zotero_key = "ITEM_DEL",
                                item_type = "journalArticle",
                                title = "Updated On Page 1",
                                creators_json = Array.Empty<object>(),
                                folder_rel_path = "library/ITEM_DEL",
                                raw_zotero_json = new { },
                                starred = false,
                                collection_keys = Array.Empty<string>(),
                                tags = Array.Empty<object>(),
                                created_at = 1000L,
                                updated_at = 1004L,
                                deleted_at = (long?)null,
                                seq = 40L,
                            },
                        },
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
            }

            return JsonResponse(new
            {
                schemaVersion = 2,
                sinceSeq = 100L,
                nextSeq = 200L,
                hasMore = false,
                changes = new
                {
                    collections = new[]
                    {
                        new { zotero_key = "COL_DUP", parent_key = (string?)null, name = "Latest Collection Name", updated_at = 2001L, deleted_at = (long?)null, seq = 110L },
                        new { zotero_key = "COL_REVIVE", parent_key = (string?)"COL_DUP", name = "Revived Collection", updated_at = 2002L, deleted_at = (long?)null, seq = 120L },
                    },
                    items = new[]
                    {
                        new
                        {
                            zotero_key = "ITEM_DUP",
                            item_type = "journalArticle",
                            title = "Latest Item Title",
                            creators_json = Array.Empty<object>(),
                            folder_rel_path = "library/ITEM_DUP",
                            raw_zotero_json = new { },
                            starred = true,
                            collection_keys = new[] { "COL_DUP", "COL_REVIVE" },
                            tags = Array.Empty<object>(),
                            created_at = 1000L,
                            updated_at = 2003L,
                            deleted_at = (long?)null,
                            seq = 130L,
                        },
                        new
                        {
                            zotero_key = "ITEM_DEL",
                            item_type = "journalArticle",
                            title = "Deleted On Page 2",
                            creators_json = Array.Empty<object>(),
                            folder_rel_path = "library/ITEM_DEL",
                            raw_zotero_json = new { },
                            starred = false,
                            collection_keys = Array.Empty<string>(),
                            tags = Array.Empty<object>(),
                            created_at = 1000L,
                            updated_at = 2004L,
                            deleted_at = (long?)2004L,
                            seq = 140L,
                        },
                    },
                    attachments = Array.Empty<object>(),
                    notes = Array.Empty<object>(),
                    annotations = Array.Empty<object>(),
                },
            });
        }));

        var client = new PostgresSyncClient(db, http)
        {
            PullStageSpillThreshold = spillThreshold,
        };
        var (pulled, seq) = await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal(expectSpill, client.LastPullSpilledToDisk);
        if (expectSpill)
        {
            Assert.NotNull(client.LastPullSpillPath);
            Assert.False(File.Exists(client.LastPullSpillPath));
        }

        Assert.Equal(4, pulled);
        Assert.Equal(200L, seq);
        Assert.Equal("200", db.GetSyncState("pg_last_seq", "0"));

        Assert.Equal("Latest Collection Name", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_DUP'"));
        Assert.Equal(110L, QueryScalar<long>(db, "SELECT version FROM collections WHERE zotero_key = 'COL_DUP'"));

        Assert.Equal("Revived Collection", QueryScalar<string>(db, "SELECT name FROM collections WHERE zotero_key = 'COL_REVIVE'"));
        Assert.Equal("COL_DUP", QueryScalar<string>(db, "SELECT parent_key FROM collections WHERE zotero_key = 'COL_REVIVE'"));

        Assert.Equal("Latest Item Title", QueryScalar<string>(db, "SELECT title FROM items WHERE zotero_key = 'ITEM_DUP'"));
        Assert.Equal(130L, QueryScalar<long>(db, "SELECT version FROM items WHERE zotero_key = 'ITEM_DUP'"));
        Assert.Equal(1L, QueryScalar<long>(db, "SELECT COUNT(*) FROM collection_items WHERE collection_key = 'COL_REVIVE' AND item_key = 'ITEM_DUP'"));

        Assert.Equal(0L, QueryScalar<long>(db, "SELECT COUNT(*) FROM items WHERE zotero_key = 'ITEM_DEL'"));
    }

    [Fact]
    public async Task SyncAsync_PullInvalidatesLocalStateAndMtimeWhenRemoteSha256Changes()
    {
        using var db = CreateDb("attachment-sha-invalidation");
        var relPath = "library/item1/paper.pdf";
        var fullPath = db.ResolveSafePath(relPath);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        await File.WriteAllBytesAsync(fullPath, "%PDF-1.4\nstale local bytes\n%%EOF\n"u8.ToArray());

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Updated Paper', '[]', 'library/item1', '{}', 1, 'synced', 100, 100)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, local_mtime, zotero_link_mode, version, sync_state, updated_at)
VALUES ('ATT1', 'ITEM1', 'paper.pdf', 'application/pdf', $rp, 'aaa111', 1000, 'present', 123456789, 'imported_file', 1, 'synced', 100)",
            ("$rp", relPath));

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 15L,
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
                        rel_path = relPath,
                        sha256 = "bbb222",
                        size_bytes = 2048L,
                        remote_backend = "s3",
                        remote_object_key = relPath,
                        zotero_link_mode = "imported_file",
                        updated_at = 5000L,
                        deleted_at = (long?)null,
                        seq = 15L,
                    },
                },
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        })));

        var client = new PostgresSyncClient(db, http);
        await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Null(QueryScalar<long?>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("bbb222", QueryScalar<string>(db, "SELECT sha256 FROM attachments WHERE zotero_key = 'ATT1'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT1'"));
    }

    [Fact]
    public async Task SyncAsync_PullMetadataOnlyUpdatePreservesPresentAndLocalMtime()
    {
        using var db = CreateDb("attachment-metadata-only-preserve");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Paper', '[]', 'library/item1', '{}', 1, 'synced', 100, 100)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, local_mtime, zotero_link_mode, last_read_page, version, sync_state, updated_at)
VALUES
  ('ATT_SAME', 'ITEM1', 'same.pdf', 'application/pdf', 'library/item1/same.pdf', 'abcdef1234', 1000, 'present', 111222333, 'imported_file', 1, 1, 'synced', 100),
  ('ATT_EMPTY_SHA', 'ITEM1', 'empty.pdf', 'application/pdf', 'library/item1/empty.pdf', 'fedcba9876', 1000, 'present', 444555666, 'imported_file', 1, 1, 'synced', 100)");

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 20L,
            hasMore = false,
            changes = new
            {
                collections = Array.Empty<object>(),
                items = Array.Empty<object>(),
                attachments = new object[]
                {
                    new
                    {
                        zotero_key = "ATT_SAME",
                        parent_item_key = "ITEM1",
                        filename = "same.pdf",
                        content_type = "application/pdf",
                        rel_path = "library/item1/same.pdf",
                        sha256 = "ABCDEF1234",
                        size_bytes = 1000L,
                        zotero_link_mode = "imported_file",
                        title = "Renamed Title Only",
                        last_read_page = 8,
                        updated_at = 5000L,
                        deleted_at = (long?)null,
                        seq = 19L,
                    },
                    new
                    {
                        zotero_key = "ATT_EMPTY_SHA",
                        parent_item_key = "ITEM1",
                        filename = "empty.pdf",
                        content_type = "application/pdf",
                        rel_path = "library/item1/empty.pdf",
                        sha256 = (string?)null,
                        size_bytes = 1000L,
                        zotero_link_mode = "imported_file",
                        last_read_page = 5,
                        updated_at = 5000L,
                        deleted_at = (long?)null,
                        seq = 20L,
                    },
                },
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        })));

        var client = new PostgresSyncClient(db, http);
        await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_SAME'"));
        Assert.Equal(111222333L, QueryScalar<long>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT_SAME'"));
        Assert.Equal(8, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_SAME'"));

        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_EMPTY_SHA'"));
        Assert.Equal(444555666L, QueryScalar<long>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT_EMPTY_SHA'"));
        Assert.Equal(5, QueryScalar<int>(db, "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT_EMPTY_SHA'"));
    }

    [Fact]
    public async Task SyncAsync_PullRemoteRenameInvalidatesLocalStateAndDeletesOnlyUnreferencedPriorFile()
    {
        using var db = CreateDb("attachment-remote-rename");
        var orphanOldRel = "library/item1/old-orphan.pdf";
        var orphanNewRel = "library/item1/renamed-orphan.pdf";
        var sharedOldRel = "library/item1/shared.pdf";
        var sharedNewRel = "library/item1/renamed-copy.pdf";

        var orphanOldFull = db.ResolveSafePath(orphanOldRel);
        var sharedOldFull = db.ResolveSafePath(sharedOldRel);
        Directory.CreateDirectory(Path.GetDirectoryName(orphanOldFull)!);
        await File.WriteAllBytesAsync(orphanOldFull, "%PDF-1.4\norphan\n%%EOF\n"u8.ToArray());
        await File.WriteAllBytesAsync(sharedOldFull, "%PDF-1.4\nshared\n%%EOF\n"u8.ToArray());

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Renamed Paper', '[]', 'library/item1', '{}', 1, 'synced', 100, 100)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, local_mtime, zotero_link_mode, version, sync_state, updated_at)
VALUES
  ('ATT_ORPHAN', 'ITEM1', 'old-orphan.pdf', 'application/pdf', $r1, 'sha1', 100, 'present', 11111, 'imported_file', 1, 'synced', 100),
  ('ATT_SHARED_1', 'ITEM1', 'shared.pdf', 'application/pdf', $r2, 'sha2', 100, 'present', 22222, 'imported_file', 1, 'synced', 100),
  ('ATT_SHARED_2', 'ITEM1', 'shared.pdf', 'application/pdf', $r2, 'sha2', 100, 'present', 33333, 'imported_file', 1, 'synced', 100)",
            ("$r1", orphanOldRel), ("$r2", sharedOldRel));

        using var http = new HttpClient(new StubHttpMessageHandler((_, _) => JsonResponse(new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 25L,
            hasMore = false,
            changes = new
            {
                collections = Array.Empty<object>(),
                items = Array.Empty<object>(),
                attachments = new[]
                {
                    new
                    {
                        zotero_key = "ATT_ORPHAN",
                        parent_item_key = "ITEM1",
                        filename = "renamed-orphan.pdf",
                        content_type = "application/pdf",
                        rel_path = orphanNewRel,
                        sha256 = "sha1",
                        size_bytes = 100L,
                        zotero_link_mode = "imported_file",
                        updated_at = 6000L,
                        deleted_at = (long?)null,
                        seq = 24L,
                    },
                    new
                    {
                        zotero_key = "ATT_SHARED_1",
                        parent_item_key = "ITEM1",
                        filename = "renamed-copy.pdf",
                        content_type = "application/pdf",
                        rel_path = sharedNewRel,
                        sha256 = "sha2",
                        size_bytes = 100L,
                        zotero_link_mode = "imported_file",
                        updated_at = 6000L,
                        deleted_at = (long?)null,
                        seq = 25L,
                    },
                },
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        })));

        var client = new PostgresSyncClient(db, http);
        await client.PullAsync("https://sync.example.invalid", _ => Task.FromResult("jwt"), allowRetryOn401: false);

        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_ORPHAN'"));
        Assert.Null(QueryScalar<long?>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT_ORPHAN'"));
        Assert.Equal(orphanNewRel, QueryScalar<string>(db, "SELECT rel_path FROM attachments WHERE zotero_key = 'ATT_ORPHAN'"));
        Assert.False(File.Exists(orphanOldFull));

        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_SHARED_1'"));
        Assert.Null(QueryScalar<long?>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT_SHARED_1'"));
        Assert.Equal(sharedNewRel, QueryScalar<string>(db, "SELECT rel_path FROM attachments WHERE zotero_key = 'ATT_SHARED_1'"));
        // ATT_SHARED_2 still references shared.pdf, so the file on disk must NOT be deleted.
        Assert.True(File.Exists(sharedOldFull));
        Assert.Equal("present", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_SHARED_2'"));
    }

    [Fact]
    public void ApplyServerRow_KeepRemoteConflictOverwriteResetsDirtyToMissingOnHashOrPathChange()
    {
        using var db = CreateDb("attachment-keep-remote-conflict");

        ExecSql(db, @"
INSERT INTO items (zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ('ITEM1', 'journalArticle', 'Conflict Paper', '[]', 'library/test', '{}', 1, 'synced', 100, 100)");

        ExecSql(db, @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count, local_state, local_mtime, zotero_link_mode, last_read_page, version, sync_state, updated_at)
VALUES
  ('ATT_SHA', 'ITEM1', 'sha.pdf', 'application/pdf', 'library/test/sha.pdf', 'localsha', 100, 5, 'dirty', 55555, 'imported_file', 2, 1, 'conflict', 100),
  ('ATT_PATH', 'ITEM1', 'old.pdf', 'application/pdf', 'library/test/old.pdf', 'samesha', 100, 5, 'dirty', 66666, 'imported_file', 2, 1, 'conflict', 100)");

        using var shaRowDoc = JsonDocument.Parse(JsonSerializer.Serialize(new
        {
            zotero_key = "ATT_SHA",
            parent_item_key = "ITEM1",
            filename = "sha.pdf",
            content_type = "application/pdf",
            rel_path = "library/test/sha.pdf",
            sha256 = "serversha",
            size_bytes = 4096L,
            page_count = 20,
            zotero_link_mode = "imported_file",
            last_read_page = 11,
            updated_at = 9000L,
            seq = 30L,
        }));

        using var pathRowDoc = JsonDocument.Parse(JsonSerializer.Serialize(new
        {
            zotero_key = "ATT_PATH",
            parent_item_key = "ITEM1",
            filename = "new.pdf",
            content_type = "application/pdf",
            rel_path = "library/test/new.pdf",
            sha256 = "samesha",
            size_bytes = 100L,
            page_count = 5,
            zotero_link_mode = "imported_file",
            last_read_page = 3,
            updated_at = 9001L,
            seq = 31L,
        }));

        var dirtyFts = new HashSet<string>(StringComparer.Ordinal);
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            Assert.True(PostgresSyncClient.ApplyServerRow(db, tx, "attachment", shaRowDoc.RootElement, dirtyFts));
            Assert.True(PostgresSyncClient.ApplyServerRow(db, tx, "attachment", pathRowDoc.RootElement, dirtyFts));
            tx.Commit();
        }

        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_SHA'"));
        Assert.Null(QueryScalar<long?>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT_SHA'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT_SHA'"));
        Assert.Equal("serversha", QueryScalar<string>(db, "SELECT sha256 FROM attachments WHERE zotero_key = 'ATT_SHA'"));

        Assert.Equal("missing", QueryScalar<string>(db, "SELECT local_state FROM attachments WHERE zotero_key = 'ATT_PATH'"));
        Assert.Null(QueryScalar<long?>(db, "SELECT local_mtime FROM attachments WHERE zotero_key = 'ATT_PATH'"));
        Assert.Equal("synced", QueryScalar<string>(db, "SELECT sync_state FROM attachments WHERE zotero_key = 'ATT_PATH'"));
        Assert.Equal("library/test/new.pdf", QueryScalar<string>(db, "SELECT rel_path FROM attachments WHERE zotero_key = 'ATT_PATH'"));
    }
}
