using System.Collections.Concurrent;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using SQLitePCL;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class VaultDatabaseHardeningTests : IDisposable
{
    private readonly string _tempRoot;

    public VaultDatabaseHardeningTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-hardening-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private string NewVaultDir(string name)
    {
        var dir = Path.Combine(_tempRoot, name);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static string GetStringProp(object obj, string name) =>
        obj.GetType().GetProperty(name)!.GetValue(obj)!.ToString()!;

    private static List<string> SearchItemKeys(VaultDatabase db, string query)
    {
        var res = db.SearchFts(query);
        var json = JsonSerializer.Serialize(res);
        using var doc = JsonDocument.Parse(json);
        return doc.RootElement
            .GetProperty("hits")
            .EnumerateArray()
            .Select(h => h.GetProperty("itemKey").GetString()!)
            .ToList();
    }

    private static int CountFtsRows(VaultDatabase db, string itemKey)
    {
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT COUNT(*) FROM fts_items WHERE item_key = $k";
        cmd.Parameters.AddWithValue("$k", itemKey);
        return Convert.ToInt32(cmd.ExecuteScalar());
    }

    private static List<string> ExplainQueryPlan(SqliteConnection conn, string sql)
    {
        var details = new List<string>();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "EXPLAIN QUERY PLAN " + sql;
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            details.Add(reader.GetString(3));
        }
        return details;
    }

    private static string CreatePdf(string vaultRoot, string filename = "sample.pdf")
    {
        var pdfPath = Path.Combine(vaultRoot, filename);
        File.WriteAllBytes(pdfPath, "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n"u8.ToArray());
        return pdfPath;
    }

    [Fact]
    public void Pragmas_And_CacheMode_AreConfiguredForWalReliability()
    {
        using var db = new VaultDatabase(NewVaultDir("pragmas"));

        var cs = new SqliteConnectionStringBuilder(db.Connection.ConnectionString);
        Assert.Equal(SqliteCacheMode.Default, cs.Cache);

        lock (db.SyncRoot)
        {
            using var journalCmd = db.Connection.CreateCommand();
            journalCmd.CommandText = "PRAGMA journal_mode;";
            Assert.Equal("wal", journalCmd.ExecuteScalar()?.ToString(), ignoreCase: true);

            using var syncCmd = db.Connection.CreateCommand();
            syncCmd.CommandText = "PRAGMA synchronous;";
            // SQLite NORMAL == 1
            Assert.Equal(1L, Convert.ToInt64(syncCmd.ExecuteScalar()));

            using var fkCmd = db.Connection.CreateCommand();
            fkCmd.CommandText = "PRAGMA foreign_keys;";
            Assert.Equal(1L, Convert.ToInt64(fkCmd.ExecuteScalar()));

            using var busyCmd = db.Connection.CreateCommand();
            busyCmd.CommandText = "PRAGMA busy_timeout;";
            Assert.Equal(5000L, Convert.ToInt64(busyCmd.ExecuteScalar()));
        }
    }

    [Fact]
    public async Task SwitchVault_ReleasesConnectionPools_AllowingImmediateMoveAndDelete()
    {
        var vaultA = NewVaultDir("vaultA");
        var vaultB = NewVaultDir("vaultB");
        var movedVaultA = Path.Combine(_tempRoot, "vaultA-moved");

        await using (var coordinator = new VaultSessionCoordinator(vaultA))
        {
            using (var lease = coordinator.AcquireLease())
            {
                using var doc = JsonDocument.Parse("""{"title":"Vault Switch Paper","kind":"journalArticle"}""");
                lease.Db.CreateItem(doc.RootElement);
                Assert.NotEmpty(SearchItemKeys(lease.Db, "Switch"));
                _ = lease.Db.GetDataVersion();
            }

            await coordinator.SwitchVaultAsync(vaultB);

            // Previous vault directory and SQLite files must be movable and deletable immediately.
            Directory.Move(vaultA, movedVaultA);
            Assert.False(Directory.Exists(vaultA));
            Assert.True(File.Exists(Path.Combine(movedVaultA, ".quillore", "library.sqlite")));

            Directory.Delete(movedVaultA, recursive: true);
            Assert.False(Directory.Exists(movedVaultA));
        }
    }

    [Fact]
    public void LegacyVaultAtUserVersion0_MigratesToVersion1_CreatesAllSevenIndexes_AndIsIdempotent()
    {
        var vaultDir = NewVaultDir("legacy");
        var metaDir = Path.Combine(vaultDir, ".quillore");
        Directory.CreateDirectory(metaDir);
        var dbPath = Path.Combine(metaDir, "library.sqlite");

        // Create a legacy vault at user_version = 0 without the 7 secondary indexes.
        var cs = new SqliteConnectionStringBuilder
        {
            DataSource = dbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        using (var legacyConn = new SqliteConnection(cs))
        {
            legacyConn.Open();
            using var cmd = legacyConn.CreateCommand();
            cmd.CommandText = @"
CREATE TABLE items (
    zotero_key TEXT PRIMARY KEY,
    item_type TEXT NOT NULL,
    title TEXT NOT NULL,
    creators_json TEXT NOT NULL DEFAULT '[]',
    year INTEGER,
    date_raw TEXT,
    venue TEXT,
    doi TEXT,
    arxiv_id TEXT,
    url TEXT,
    abstract TEXT,
    cite_key TEXT,
    folder_rel_path TEXT NOT NULL,
    extra TEXT,
    raw_zotero_json TEXT NOT NULL DEFAULT '{}',
    starred INTEGER NOT NULL DEFAULT 0,
    read_status TEXT,
    trashed_at INTEGER,
    cover_annotation_key TEXT,
    primary_attachment_key TEXT,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
INSERT INTO items (zotero_key, item_type, title, folder_rel_path, created_at, updated_at)
VALUES ('LEGACY01', 'journalArticle', 'Pre-existing Legacy Paper', 'library/LEGACY01', 1000, 1000);
PRAGMA user_version = 0;
";
            cmd.ExecuteNonQuery();
            SqliteConnection.ClearPool(legacyConn);
        }

        string[] expectedIndexes =
        [
            "idx_attachments_parent",
            "idx_notes_parent",
            "idx_notes_sync_state",
            "idx_annotations_attachment",
            "idx_annotations_parent",
            "idx_collection_items_item",
            "idx_item_tags_tag",
            "idx_items_trashed_sync",
        ];

        using (var db = new VaultDatabase(vaultDir))
        {
            lock (db.SyncRoot)
            {
                using var verCmd = db.Connection.CreateCommand();
                verCmd.CommandText = "PRAGMA user_version;";
                Assert.Equal(2L, Convert.ToInt64(verCmd.ExecuteScalar()));

                using var idxCmd = db.Connection.CreateCommand();
                idxCmd.CommandText = "SELECT name FROM sqlite_master WHERE type = 'index';";
                var actualIndexes = new HashSet<string>(StringComparer.Ordinal);
                using (var r = idxCmd.ExecuteReader())
                {
                    while (r.Read()) actualIndexes.Add(r.GetString(0));
                }

                foreach (var expected in expectedIndexes)
                {
                    Assert.Contains(expected, actualIndexes);
                }

                // Legacy data must be preserved.
                using var itemCmd = db.Connection.CreateCommand();
                itemCmd.CommandText = "SELECT title FROM items WHERE zotero_key = 'LEGACY01';";
                Assert.Equal("Pre-existing Legacy Paper", itemCmd.ExecuteScalar() as string);
            }
        }

        // Re-opening must be idempotent.
        using (var reopened = new VaultDatabase(vaultDir))
        {
            lock (reopened.SyncRoot)
            {
                using var verCmd = reopened.Connection.CreateCommand();
                verCmd.CommandText = "PRAGMA user_version;";
                Assert.Equal(2L, Convert.ToInt64(verCmd.ExecuteScalar()));

                // Simulate a future schema version and ensure reopening does not downgrade it.
                using var bumpCmd = reopened.Connection.CreateCommand();
                bumpCmd.CommandText = "PRAGMA user_version = 3;";
                bumpCmd.ExecuteNonQuery();
            }
        }

        using (var futureReopened = new VaultDatabase(vaultDir))
        {
            lock (futureReopened.SyncRoot)
            {
                using var verCmd = futureReopened.Connection.CreateCommand();
                verCmd.CommandText = "PRAGMA user_version;";
                Assert.Equal(3L, Convert.ToInt64(verCmd.ExecuteScalar()));
            }
        }
    }

    [Fact]
    public void ExplainQueryPlan_UsesSecondaryIndexes_ForForeignKeysTagFiltersAndTrashSyncQueries()
    {
        using var db = new VaultDatabase(NewVaultDir("eqp"));

        // Seed multiple items/rows so SQLite query planner chooses index scans cleanly.
        var (colKey, _, _) = db.CreateCollectionTuple("ML", null);
        string? targetItemKey = null;
        string? targetAttKey = null;

        for (int i = 0; i < 10; i++)
        {
            using var itemDoc = JsonDocument.Parse($$"""{"title":"Paper {{i}}","kind":"journalArticle","year":2024}""");
            var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
            var attKey = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, $"p{i}.pdf"));

            using var annDoc = JsonDocument.Parse(
                $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":0,"text":"text {{i}}","comment":"comment {{i}}"}""");
            db.CreateAnnotation(annDoc.RootElement);

            using var noteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Note {{i}}"}""");
            db.SaveNote(noteDoc.RootElement);

            lock (db.SyncRoot)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.CommandText = @"
INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES ($ck, $ik);
INSERT OR IGNORE INTO tags (name) VALUES ($tag);
INSERT OR IGNORE INTO item_tags (item_key, tag_name) VALUES ($ik, $tag);";
                cmd.Parameters.AddWithValue("$ck", colKey);
                cmd.Parameters.AddWithValue("$ik", itemKey);
                cmd.Parameters.AddWithValue("$tag", $"tag-{i}");
                cmd.ExecuteNonQuery();
            }

            if (i == 0)
            {
                targetItemKey = itemKey;
                targetAttKey = attKey;
            }
        }

        using var readConn = db.OpenReadConnection();

        var attPlan = string.Join("\n", ExplainQueryPlan(readConn, $"SELECT zotero_key FROM attachments WHERE parent_item_key = '{targetItemKey}'"));
        Assert.Contains("idx_attachments_parent", attPlan);

        var notePlan = string.Join("\n", ExplainQueryPlan(readConn, $"SELECT zotero_key FROM notes WHERE parent_item_key = '{targetItemKey}'"));
        Assert.Contains("idx_notes_parent", notePlan);

        var annByAttPlan = string.Join("\n", ExplainQueryPlan(readConn, $"SELECT zotero_key FROM annotations WHERE attachment_key = '{targetAttKey}'"));
        Assert.Contains("idx_annotations_attachment", annByAttPlan);

        var annByParentPlan = string.Join("\n", ExplainQueryPlan(readConn, $"SELECT zotero_key FROM annotations WHERE parent_item_key = '{targetItemKey}'"));
        Assert.Contains("idx_annotations_parent", annByParentPlan);

        var colItemsPlan = string.Join("\n", ExplainQueryPlan(readConn, $"SELECT collection_key FROM collection_items WHERE item_key = '{targetItemKey}'"));
        Assert.Contains("idx_collection_items_item", colItemsPlan);

        var tagFilterPlan = string.Join("\n", ExplainQueryPlan(readConn, "SELECT item_key FROM item_tags WHERE tag_name = 'tag-0'"));
        Assert.Contains("idx_item_tags_tag", tagFilterPlan);

        var trashSyncPlan = string.Join("\n", ExplainQueryPlan(readConn, "SELECT zotero_key FROM items WHERE trashed_at IS NULL AND sync_state = 'dirty'"));
        Assert.Contains("idx_items_trashed_sync", trashSyncPlan);

        // Verify cascade delete uses primary key / indexed child lookups and removes all child rows.
        lock (db.SyncRoot)
        {
            var deletePlan = string.Join("\n", ExplainQueryPlan(db.Connection, $"DELETE FROM items WHERE zotero_key = '{targetItemKey}'"));
            Assert.Contains("SEARCH items USING INDEX sqlite_autoindex_items_1", deletePlan);
        }

        db.DeleteEntity("items", "item", targetItemKey!);
        lock (db.SyncRoot)
        {
            using var checkCmd = db.Connection.CreateCommand();
            checkCmd.CommandText = @"
SELECT
    (SELECT COUNT(*) FROM attachments WHERE parent_item_key = $k) +
    (SELECT COUNT(*) FROM notes WHERE parent_item_key = $k) +
    (SELECT COUNT(*) FROM annotations WHERE parent_item_key = $k) +
    (SELECT COUNT(*) FROM collection_items WHERE item_key = $k) +
    (SELECT COUNT(*) FROM item_tags WHERE item_key = $k) +
    (SELECT COUNT(*) FROM fts_items WHERE item_key = $k)";
            checkCmd.Parameters.AddWithValue("$k", targetItemKey!);
            Assert.Equal(0L, Convert.ToInt64(checkCmd.ExecuteScalar()));
        }
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("sync_state")]
    [InlineData("sync_outbox")]
    [InlineData("fts_items")]
    [InlineData("ITEMS")]
    [InlineData("items; DROP TABLE items; --")]
    public void DeleteEntity_RejectsDisallowedTableNames_WithArgumentException(string invalidTable)
    {
        using var db = new VaultDatabase(NewVaultDir("allowlist-" + Guid.NewGuid().ToString("N")[..8]));
        Assert.Throws<ArgumentException>(() => db.DeleteEntity(invalidTable, "item", "KEY12345"));
    }

    [Fact]
    public void FtsItems_StaysAccurate_AcrossCreateUpdateAndDeleteLifecycle()
    {
        using var db = new VaultDatabase(NewVaultDir("fts-lifecycle"));

        // CreateItem -> searchable immediately.
        using var itemDoc = JsonDocument.Parse("""{"title":"Quantum Entanglement Survey","kind":"journalArticle","year":2025}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
        Assert.Contains(itemKey, SearchItemKeys(db, "Entanglement"));

        // SaveNote -> note content searchable.
        using var noteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Findings\nSuperconducting qubit coherence"}""");
        var noteKey = GetStringProp(db.SaveNote(noteDoc.RootElement), "key");
        Assert.Contains(itemKey, SearchItemKeys(db, "Superconducting"));

        // DeleteEntity("notes") -> note text removed from FTS, item title remains searchable.
        db.DeleteEntity("notes", "note", noteKey);
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "Superconducting"));
        Assert.Contains(itemKey, SearchItemKeys(db, "Entanglement"));

        // CreateAnnotation -> text & comment searchable.
        var attKey = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "quantum.pdf"));
        using var annDoc = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":0,"text":"Bell inequality violation","comment":"InitialCommentToken"}""");
        var annKey = GetStringProp(db.CreateAnnotation(annDoc.RootElement), "key");
        Assert.Contains(itemKey, SearchItemKeys(db, "InitialCommentToken"));

        // UpdateAnnotation -> updated comment searchable, old comment removed.
        using var updAnnDoc = JsonDocument.Parse($$"""{"key":"{{annKey}}","comment":"RefinedCommentToken"}""");
        db.UpdateAnnotation(updAnnDoc.RootElement);
        Assert.Contains(itemKey, SearchItemKeys(db, "RefinedCommentToken"));
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "InitialCommentToken"));

        // DeleteEntity("annotations") -> annotation text & comment removed from FTS.
        db.DeleteEntity("annotations", "annotation", annKey);
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "RefinedCommentToken"));
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "inequality"));
        Assert.Contains(itemKey, SearchItemKeys(db, "Entanglement"));

        // DeleteEntity("attachments") -> cascades to child annotations and refreshes parent FTS.
        using var annDoc2 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":0,"text":"AttachmentCascadeToken","comment":"CascadeComment"}""");
        db.CreateAnnotation(annDoc2.RootElement);
        Assert.Contains(itemKey, SearchItemKeys(db, "AttachmentCascadeToken"));

        db.DeleteEntity("attachments", "attachment", attKey);
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "AttachmentCascadeToken"));
        Assert.Contains(itemKey, SearchItemKeys(db, "Entanglement"));

        // DeleteEntity("items") -> removes item from fts_items completely with zero stale rows.
        db.DeleteEntity("items", "item", itemKey);
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "Entanglement"));
        Assert.Equal(0, CountFtsRows(db, itemKey));
    }

    [Fact]
    public void WriteOperations_RollBackCleanly_WhenMidTransactionFailureOccurs()
    {
        // 1. CreateItem rollback when RefreshFtsItem fails.
        using (var db = new VaultDatabase(NewVaultDir("rb-create-item")))
        {
            lock (db.SyncRoot)
            {
                using var drop = db.Connection.CreateCommand();
                drop.CommandText = "DROP TABLE fts_items;";
                drop.ExecuteNonQuery();
            }

            using var itemDoc = JsonDocument.Parse("""{"title":"Should Roll Back","kind":"journalArticle"}""");
            Assert.Throws<SqliteException>(() => db.CreateItem(itemDoc.RootElement));

            lock (db.SyncRoot)
            {
                using var cnt = db.Connection.CreateCommand();
                cnt.CommandText = "SELECT COUNT(*) FROM items;";
                Assert.Equal(0L, Convert.ToInt64(cnt.ExecuteScalar()));
            }
        }

        // 2. CreateAnnotation, SaveNote, UpdateAnnotation rollback when RefreshFtsItem fails.
        using (var db = new VaultDatabase(NewVaultDir("rb-child-writes")))
        {
            using var itemDoc = JsonDocument.Parse("""{"title":"Parent Item","kind":"journalArticle"}""");
            var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
            var attKey = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "rb.pdf"));

            using var existingAnnDoc = JsonDocument.Parse(
                $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":0,"text":"keep","comment":"original"}""");
            var existingAnnKey = GetStringProp(db.CreateAnnotation(existingAnnDoc.RootElement), "key");

            lock (db.SyncRoot)
            {
                using var drop = db.Connection.CreateCommand();
                drop.CommandText = "DROP TABLE fts_items;";
                drop.ExecuteNonQuery();
            }

            using var newAnnDoc = JsonDocument.Parse(
                $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":1,"text":"fail","comment":"fail"}""");
            Assert.Throws<SqliteException>(() => db.CreateAnnotation(newAnnDoc.RootElement));

            using var newNoteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Fail Note"}""");
            Assert.Throws<SqliteException>(() => db.SaveNote(newNoteDoc.RootElement));

            using var updAnnDoc = JsonDocument.Parse($$"""{"key":"{{existingAnnKey}}","comment":"mutated-should-rollback"}""");
            Assert.Throws<SqliteException>(() => db.UpdateAnnotation(updAnnDoc.RootElement));

            lock (db.SyncRoot)
            {
                using var annCnt = db.Connection.CreateCommand();
                annCnt.CommandText = "SELECT COUNT(*) FROM annotations;";
                Assert.Equal(1L, Convert.ToInt64(annCnt.ExecuteScalar()));

                using var noteCnt = db.Connection.CreateCommand();
                noteCnt.CommandText = "SELECT COUNT(*) FROM notes;";
                Assert.Equal(0L, Convert.ToInt64(noteCnt.ExecuteScalar()));

                using var annComment = db.Connection.CreateCommand();
                annComment.CommandText = "SELECT comment FROM annotations WHERE zotero_key = $k;";
                annComment.Parameters.AddWithValue("$k", existingAnnKey);
                Assert.Equal("original", annComment.ExecuteScalar() as string);
            }
        }

        // 3. UpdateItemState rollback when the second UPDATE statement fails.
        using (var db = new VaultDatabase(NewVaultDir("rb-update-item-state")))
        {
            using var itemDoc = JsonDocument.Parse("""{"title":"State Rollback Item","kind":"journalArticle"}""");
            var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");

            lock (db.SyncRoot)
            {
                using var trg = db.Connection.CreateCommand();
                trg.CommandText = @"
CREATE TRIGGER trg_fail_read_status
BEFORE UPDATE OF read_status ON items
BEGIN
    SELECT RAISE(ABORT, 'injected_read_status_failure');
END;";
                trg.ExecuteNonQuery();
            }

            using var stateDoc = JsonDocument.Parse($$"""{"key":"{{itemKey}}","starred":true,"readStatus":"reading"}""");
            Assert.Throws<SqliteException>(() => db.UpdateItemState(stateDoc.RootElement));

            lock (db.SyncRoot)
            {
                using var check = db.Connection.CreateCommand();
                check.CommandText = "SELECT starred, read_status FROM items WHERE zotero_key = $k;";
                check.Parameters.AddWithValue("$k", itemKey);
                using var r = check.ExecuteReader();
                Assert.True(r.Read());
                Assert.Equal(0, r.GetInt32(0));
                Assert.True(r.IsDBNull(1));
            }
        }

        // 4. DeleteEntity rollback when sync_outbox insert fails.
        using (var db = new VaultDatabase(NewVaultDir("rb-delete-entity")))
        {
            using var itemDoc = JsonDocument.Parse("""{"title":"Delete Rollback Paper","kind":"journalArticle"}""");
            var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");

            lock (db.SyncRoot)
            {
                using var trg = db.Connection.CreateCommand();
                trg.CommandText = @"
CREATE TRIGGER trg_fail_outbox
BEFORE INSERT ON sync_outbox
BEGIN
    SELECT RAISE(ABORT, 'injected_outbox_failure');
END;";
                trg.ExecuteNonQuery();
            }

            Assert.Throws<SqliteException>(() => db.DeleteEntity("items", "item", itemKey));

            // Both item row and fts_items row must still exist.
            Assert.Contains(itemKey, SearchItemKeys(db, "Rollback"));
            Assert.Equal(1, CountFtsRows(db, itemKey));
        }
    }

    [Fact]
    public async Task ConcurrentSyncWritesAndUiReads_ProduceZeroSqliteLockedErrors()
    {
        using var db = new VaultDatabase(NewVaultDir("concurrent"));
        var errors = new ConcurrentBag<Exception>();

        var writer = Task.Run(() =>
        {
            try
            {
                for (int i = 0; i < 40; i++)
                {
                    using var itemDoc = JsonDocument.Parse($$"""{"title":"Concurrent Item {{i}}","kind":"journalArticle","year":2025}""");
                    var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");

                    using var noteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"Note body {{i}}"}""");
                    db.SaveNote(noteDoc.RootElement);

                    using var stateDoc = JsonDocument.Parse($$"""{"key":"{{itemKey}}","starred":true,"readStatus":"reading"}""");
                    db.UpdateItemState(stateDoc.RootElement);

                    if (i % 4 == 0)
                    {
                        db.DeleteEntity("items", "item", itemKey);
                    }
                }
            }
            catch (Exception ex)
            {
                errors.Add(ex);
            }
        });

        var readers = Enumerable.Range(0, 4).Select(idx => Task.Run(() =>
        {
            _ = idx;
            try
            {
                for (int i = 0; i < 40; i++)
                {
                    _ = db.GetLibrarySnapshot();
                    _ = db.SearchFts("Concurrent");
                    _ = db.GetDataVersion();
                }
            }
            catch (Exception ex)
            {
                errors.Add(ex);
            }
        })).ToArray();

        await Task.WhenAll(readers.Append(writer));
        Assert.Empty(errors);
    }

    private static List<(string EntityType, string EntityKey, string Operation)> ReadOutboxDeletes(VaultDatabase db)
    {
        var rows = new List<(string, string, string)>();
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT entity_type, entity_key, operation FROM sync_outbox ORDER BY id ASC";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            rows.Add((r.GetString(0), r.GetString(1), r.GetString(2)));
        }
        return rows;
    }

    [Fact]
    public void PurgeItems_EnqueuesChildAttachmentNoteAndAnnotationDeleteTombstones()
    {
        using var db = new VaultDatabase(NewVaultDir("purge-tombstones"));

        using var itemDoc = JsonDocument.Parse("""{"title":"Purge Target Paper","kind":"journalArticle","year":2025}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");

        var attKey1 = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "a1.pdf"));
        var attKey2 = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "a2.pdf"));

        using var noteDoc1 = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Note 1"}""");
        var noteKey1 = GetStringProp(db.SaveNote(noteDoc1.RootElement), "key");
        using var noteDoc2 = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Note 2"}""");
        var noteKey2 = GetStringProp(db.SaveNote(noteDoc2.RootElement), "key");

        using var annDoc1 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey1}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":0,"text":"h1"}""");
        var annKey1 = GetStringProp(db.CreateAnnotation(annDoc1.RootElement), "key");
        using var annDoc2 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey2}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":1,"text":"h2"}""");
        var annKey2 = GetStringProp(db.CreateAnnotation(annDoc2.RootElement), "key");

        db.PurgeItems(new[] { itemKey });

        var outbox = ReadOutboxDeletes(db);
        Assert.Contains(("item", itemKey, "delete"), outbox);
        Assert.Contains(("attachment", attKey1, "delete"), outbox);
        Assert.Contains(("attachment", attKey2, "delete"), outbox);
        Assert.Contains(("note", noteKey1, "delete"), outbox);
        Assert.Contains(("note", noteKey2, "delete"), outbox);
        Assert.Contains(("annotation", annKey1, "delete"), outbox);
        Assert.Contains(("annotation", annKey2, "delete"), outbox);
        Assert.Equal(7, outbox.Count);
    }

    [Fact]
    public void DeleteEntity_ItemsAndAttachments_EnqueueChildDeleteTombstones()
    {
        using var db = new VaultDatabase(NewVaultDir("delete-entity-tombstones"));

        // 1. DeleteEntity("attachments") enqueues child annotation tombstones.
        using var itemDoc1 = JsonDocument.Parse("""{"title":"Attachment Delete Entity Paper","kind":"journalArticle"}""");
        var itemKey1 = GetStringProp(db.CreateItem(itemDoc1.RootElement), "key");
        var attKey1 = db.ImportLocalPdf(itemKey1, CreatePdf(db.VaultRoot, "de1.pdf"));
        using var annDoc1 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey1}}","parentItemKey":"{{itemKey1}}","annotationType":"highlight","pageIndex":0,"text":"ann1"}""");
        var annKey1 = GetStringProp(db.CreateAnnotation(annDoc1.RootElement), "key");

        db.DeleteEntity("attachments", "attachment", attKey1);

        var outbox1 = ReadOutboxDeletes(db);
        Assert.Contains(("annotation", annKey1, "delete"), outbox1);
        Assert.Contains(("attachment", attKey1, "delete"), outbox1);
        Assert.Equal(2, outbox1.Count);

        // 2. DeleteEntity("items") enqueues child attachment, note, and annotation tombstones.
        using var itemDoc2 = JsonDocument.Parse("""{"title":"Item Delete Entity Paper","kind":"journalArticle"}""");
        var itemKey2 = GetStringProp(db.CreateItem(itemDoc2.RootElement), "key");
        var attKey2 = db.ImportLocalPdf(itemKey2, CreatePdf(db.VaultRoot, "de2.pdf"));
        using var noteDoc2 = JsonDocument.Parse($$"""{"itemKey":"{{itemKey2}}","markdown":"# Child Note"}""");
        var noteKey2 = GetStringProp(db.SaveNote(noteDoc2.RootElement), "key");
        using var annDoc2 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey2}}","parentItemKey":"{{itemKey2}}","annotationType":"highlight","pageIndex":0,"text":"ann2"}""");
        var annKey2 = GetStringProp(db.CreateAnnotation(annDoc2.RootElement), "key");

        db.DeleteEntity("items", "item", itemKey2);

        var outbox2 = ReadOutboxDeletes(db);
        Assert.Contains(("annotation", annKey2, "delete"), outbox2);
        Assert.Contains(("note", noteKey2, "delete"), outbox2);
        Assert.Contains(("attachment", attKey2, "delete"), outbox2);
        Assert.Contains(("item", itemKey2, "delete"), outbox2);
        Assert.Equal(6, outbox2.Count);
    }

    [Fact]
    public void DeleteEntity_Items_DeletesLocalFiles_EnqueuesPendingBlobDeletes_AndPreservesFilesOnRollback()
    {
        using var db = new VaultDatabase(NewVaultDir("delete-entity-item-cleanup"));

        using var itemDoc = JsonDocument.Parse("""{"title":"Item Cleanup Paper","kind":"journalArticle"}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
        var attKey = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "cleanup.pdf"));
        var relPath = db.GetAttachmentRelPath(attKey)!;
        var localPdfPath = db.ResolveSafePath(relPath);
        Assert.True(File.Exists(localPdfPath));

        lock (db.SyncRoot)
        {
            using var upd = db.Connection.CreateCommand();
            upd.CommandText = "UPDATE attachments SET remote_backend = 'local', remote_object_key = $rk, remote_provider_id = 'prov-1' WHERE zotero_key = $k";
            upd.Parameters.AddWithValue("$rk", $"library/{itemKey}/cleanup.pdf");
            upd.Parameters.AddWithValue("$k", attKey);
            upd.ExecuteNonQuery();
        }

        db.DeleteEntity("items", "item", itemKey);

        Assert.False(File.Exists(localPdfPath));
        var pending = db.ListPendingBlobDeletes();
        var row = Assert.Single(pending);
        Assert.Equal(attKey, row.AttachmentKey);
        Assert.Equal("local", row.RemoteBackend);
        Assert.Equal($"library/{itemKey}/cleanup.pdf", row.RemoteObjectKey);
        Assert.Equal("prov-1", row.RemoteProviderId);

        // Rollback path must not delete local files when transaction fails before commit.
        using var rbItemDoc = JsonDocument.Parse("""{"title":"Rollback Local File Paper","kind":"journalArticle"}""");
        var rbItemKey = GetStringProp(db.CreateItem(rbItemDoc.RootElement), "key");
        var rbAttKey = db.ImportLocalPdf(rbItemKey, CreatePdf(db.VaultRoot, "rollback.pdf"));
        var rbLocalPath = db.ResolveSafePath(db.GetAttachmentRelPath(rbAttKey)!);
        Assert.True(File.Exists(rbLocalPath));

        lock (db.SyncRoot)
        {
            using var trg = db.Connection.CreateCommand();
            trg.CommandText = @"
CREATE TRIGGER trg_fail_outbox_cleanup
BEFORE INSERT ON sync_outbox
BEGIN
    SELECT RAISE(ABORT, 'injected_outbox_failure');
END;";
            trg.ExecuteNonQuery();
        }

        Assert.Throws<SqliteException>(() => db.DeleteEntity("items", "item", rbItemKey));
        Assert.True(File.Exists(rbLocalPath));
    }

    [Fact]
    public void DeleteAttachment_EnqueuesChildAnnotationTombstones_AndRefreshesParentFts()
    {
        using var db = new VaultDatabase(NewVaultDir("delete-attachment"));

        using var itemDoc = JsonDocument.Parse("""{"title":"RetainedParentTitleToken","kind":"journalArticle","year":2025}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
        var attKey = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "att-fts.pdf"));

        using var annDoc1 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":0,"text":"UniqueDeletedAnnotationToken","comment":"UniqueDeletedCommentToken"}""");
        var annKey1 = GetStringProp(db.CreateAnnotation(annDoc1.RootElement), "key");
        using var annDoc2 = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":1,"text":"SecondDeletedToken"}""");
        var annKey2 = GetStringProp(db.CreateAnnotation(annDoc2.RootElement), "key");

        Assert.Contains(itemKey, SearchItemKeys(db, "UniqueDeletedAnnotationToken"));
        Assert.Contains(itemKey, SearchItemKeys(db, "UniqueDeletedCommentToken"));

        db.DeleteAttachment(attKey);

        var outbox = ReadOutboxDeletes(db);
        Assert.Contains(("annotation", annKey1, "delete"), outbox);
        Assert.Contains(("annotation", annKey2, "delete"), outbox);
        Assert.Contains(("attachment", attKey, "delete"), outbox);
        Assert.Equal(3, outbox.Count);

        // Parent FTS must be refreshed so deleted annotation text is no longer searchable while item title remains searchable.
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "UniqueDeletedAnnotationToken"));
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "UniqueDeletedCommentToken"));
        Assert.DoesNotContain(itemKey, SearchItemKeys(db, "SecondDeletedToken"));
        Assert.Contains(itemKey, SearchItemKeys(db, "RetainedParentTitleToken"));
    }

    [Fact]
    public void ResolveConflict_EnqueuesDeleteTombstonesForRemovedNotes()
    {
        using var db = new VaultDatabase(NewVaultDir("resolve-conflict-tombstones"));

        using var itemDoc = JsonDocument.Parse("""{"title":"Conflict Paper","kind":"journalArticle"}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");

        using var noteDoc1 = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Local Note A"}""");
        var noteKey1 = GetStringProp(db.SaveNote(noteDoc1.RootElement), "key");
        using var noteDoc2 = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Local Note B"}""");
        var noteKey2 = GetStringProp(db.SaveNote(noteDoc2.RootElement), "key");

        var folderRel = db.GetItemFolderRelPath(itemKey)!;
        var folderPath = db.ResolveSafePath(folderRel);
        Directory.CreateDirectory(folderPath);
        var conflictFile = "notes.conflict-20260101.md";
        File.WriteAllText(Path.Combine(folderPath, conflictFile), "# Remote Winner\nRemote body");

        db.ResolveConflict($"note:{itemKey}:{conflictFile}", "keepRemote", null);

        var outbox = ReadOutboxDeletes(db);
        Assert.Contains(("note", noteKey1, "delete"), outbox);
        Assert.Contains(("note", noteKey2, "delete"), outbox);
        Assert.Equal(2, outbox.Count);

        // Also verify merged strategy enqueues tombstone for the replaced note.
        string? replacementNoteKey;
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT zotero_key FROM notes WHERE parent_item_key = $k";
            cmd.Parameters.AddWithValue("$k", itemKey);
            replacementNoteKey = cmd.ExecuteScalar() as string;
        }
        Assert.NotNull(replacementNoteKey);

        db.ResolveConflict($"note:{itemKey}:", "merged", "# Merged Content\nCombined");

        var outboxAfterMerge = ReadOutboxDeletes(db);
        Assert.Contains(("note", replacementNoteKey!, "delete"), outboxAfterMerge);
        Assert.Equal(3, outboxAfterMerge.Count);
    }

    [Fact]
    public void LegacySchemaWithout14AddedColumns_MigratesAllColumnsWithoutDataLoss()
    {
        var vaultDir = NewVaultDir("legacy-14-cols");
        var metaDir = Path.Combine(vaultDir, ".quillore");
        Directory.CreateDirectory(metaDir);
        var dbPath = Path.Combine(metaDir, "library.sqlite");

        var cs = new SqliteConnectionStringBuilder
        {
            DataSource = dbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        // Create legacy items and attachments tables lacking all 14 added columns.
        using (var legacyConn = new SqliteConnection(cs))
        {
            legacyConn.Open();
            using var cmd = legacyConn.CreateCommand();
            cmd.CommandText = @"
CREATE TABLE items (
    zotero_key TEXT PRIMARY KEY,
    item_type TEXT NOT NULL,
    title TEXT NOT NULL,
    creators_json TEXT NOT NULL DEFAULT '[]',
    year INTEGER,
    date_raw TEXT,
    venue TEXT,
    doi TEXT,
    arxiv_id TEXT,
    url TEXT,
    abstract TEXT,
    cite_key TEXT,
    folder_rel_path TEXT NOT NULL,
    extra TEXT,
    raw_zotero_json TEXT NOT NULL DEFAULT '{}',
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE attachments (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    filename TEXT NOT NULL,
    content_type TEXT NOT NULL DEFAULT 'application/pdf',
    rel_path TEXT NOT NULL,
    sha256 TEXT,
    size_bytes INTEGER,
    page_count INTEGER,
    local_state TEXT NOT NULL DEFAULT 'missing',
    remote_backend TEXT,
    remote_object_key TEXT,
    remote_provider_id TEXT,
    remote_etag TEXT,
    zotero_link_mode TEXT NOT NULL DEFAULT 'linked_url',
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_accessed_at INTEGER,
    updated_at INTEGER NOT NULL
);

INSERT INTO items (zotero_key, item_type, title, folder_rel_path, created_at, updated_at)
VALUES ('OLDITEM1', 'journalArticle', 'Legacy Schema Paper', 'library/OLDITEM1', 1000, 1000);

INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, updated_at)
VALUES ('OLDATT01', 'OLDITEM1', 'paper.pdf', 'library/OLDITEM1/paper.pdf', 1000);

PRAGMA user_version = 0;
";
            cmd.ExecuteNonQuery();
            SqliteConnection.ClearPool(legacyConn);
        }

        string[] expectedItemCols = ["starred", "read_status", "trashed_at", "cover_annotation_key", "primary_attachment_key"];
        string[] expectedAttCols = ["title", "url", "linked_path", "last_read_page", "last_read_scale", "last_read_zoom_mode", "last_read_dest_y", "auto_crop", "local_mtime"];

        static HashSet<string> GetColumns(SqliteConnection conn, string table)
        {
            var cols = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            using var cmd = conn.CreateCommand();
            cmd.CommandText = $"PRAGMA table_info({table});";
            using var r = cmd.ExecuteReader();
            while (r.Read()) cols.Add(r.GetString(1));
            return cols;
        }

        using (var db = new VaultDatabase(vaultDir))
        {
            lock (db.SyncRoot)
            {
                var itemCols = GetColumns(db.Connection, "items");
                foreach (var col in expectedItemCols) Assert.Contains(col, itemCols);

                var attCols = GetColumns(db.Connection, "attachments");
                foreach (var col in expectedAttCols) Assert.Contains(col, attCols);

                // Verify pre-existing rows are preserved and defaults work.
                using var checkItem = db.Connection.CreateCommand();
                checkItem.CommandText = "SELECT title, starred FROM items WHERE zotero_key = 'OLDITEM1';";
                using (var r = checkItem.ExecuteReader())
                {
                    Assert.True(r.Read());
                    Assert.Equal("Legacy Schema Paper", r.GetString(0));
                    Assert.Equal(0, r.GetInt32(1));
                }

                using var checkAtt = db.Connection.CreateCommand();
                checkAtt.CommandText = "SELECT filename, local_mtime FROM attachments WHERE zotero_key = 'OLDATT01';";
                using (var r = checkAtt.ExecuteReader())
                {
                    Assert.True(r.Read());
                    Assert.Equal("paper.pdf", r.GetString(0));
                    Assert.True(r.IsDBNull(1));
                }
            }

            // Library snapshot must work cleanly on the migrated vault.
            var item = db.GetLibraryItem("OLDITEM1");
            Assert.NotNull(item);
        }

        // Re-opening must be idempotent.
        using (var reopened = new VaultDatabase(vaultDir))
        {
            Assert.NotNull(reopened.GetLibraryItem("OLDITEM1"));
        }
    }

    [Fact]
    public void GetLibraryItems_With1500Keys_ChunksQueriesBelowSqliteParameterLimit()
    {
        using var db = new VaultDatabase(NewVaultDir("chunked-1500"));

        const int itemCount = 1500;
        var keys = new List<string>(itemCount);
        var now = VaultDatabase.NowMs();

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            for (int i = 0; i < itemCount; i++)
            {
                var key = $"K{i:D7}";
                keys.Add(key);
                using var cmd = db.Connection.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, folder_rel_path, created_at, updated_at)
VALUES ($k, 'journalArticle', $t, '[]', $y, $f, $now, $now)";
                cmd.Parameters.AddWithValue("$k", key);
                cmd.Parameters.AddWithValue("$t", $"Paper {i:D4}");
                cmd.Parameters.AddWithValue("$y", 2000 + (i % 25));
                cmd.Parameters.AddWithValue("$f", $"library/{key}");
                cmd.Parameters.AddWithValue("$now", now);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }

        var items = db.GetLibraryItems(keys);
        Assert.Equal(itemCount, items.Count);

        var returnedKeys = items.Select(o => GetStringProp(o, "key")).ToHashSet(StringComparer.Ordinal);
        Assert.Equal(itemCount, returnedKeys.Count);
        foreach (var k in keys)
        {
            Assert.Contains(k, returnedKeys);
        }
    }

    [Fact]
    public void SaveNote_RefusesToOverwriteNoteOwnedByDifferentItem()
    {
        using var db = new VaultDatabase(NewVaultDir("save-note-ownership"));

        using var itemDoc1 = JsonDocument.Parse("""{"title":"Owner Item","kind":"journalArticle"}""");
        var itemKey1 = GetStringProp(db.CreateItem(itemDoc1.RootElement), "key");

        using var itemDoc2 = JsonDocument.Parse("""{"title":"Other Item","kind":"journalArticle"}""");
        var itemKey2 = GetStringProp(db.CreateItem(itemDoc2.RootElement), "key");

        using var createNoteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey1}}","markdown":"# Original Owner Note\nSecret content"}""");
        var noteKey = GetStringProp(db.SaveNote(createNoteDoc.RootElement), "key");

        // Attempt to overwrite itemKey1's note while passing itemKey2 as itemKey.
        using var hijackDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey2}}","noteKey":"{{noteKey}}","markdown":"# Hijacked"}""");
        var ex = Assert.Throws<RpcException>(() => db.SaveNote(hijackDoc.RootElement));
        Assert.Equal("invalidFormat", ex.Category);

        // Original note must remain intact and owned by itemKey1.
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT parent_item_key, markdown FROM notes WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", noteKey);
        using var r = cmd.ExecuteReader();
        Assert.True(r.Read());
        Assert.Equal(itemKey1, r.GetString(0));
        Assert.Equal("# Original Owner Note\nSecret content", r.GetString(1));
    }

    [Fact]
    public void CreateAnnotation_ReturnsClonedRectsAfterDisposingJsonDocument()
    {
        using var db = new VaultDatabase(NewVaultDir("create-ann-rects"));

        using var itemDoc = JsonDocument.Parse("""{"title":"Annotation Rects Paper","kind":"journalArticle"}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
        var attKey = db.ImportLocalPdf(itemKey, CreatePdf(db.VaultRoot, "rects.pdf"));

        using var annDoc = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","pageIndex":2,"text":"highlighted","rects":[[10,20,30,40]]}""");
        var created = db.CreateAnnotation(annDoc.RootElement);

        // Returned object's rects JsonElement must still be safely serializable after CreateAnnotation returns.
        var json = JsonSerializer.Serialize(created);
        using var parsed = JsonDocument.Parse(json);
        var rects = parsed.RootElement.GetProperty("rects");
        Assert.Equal(JsonValueKind.Array, rects.ValueKind);
        Assert.Equal(1, rects.GetArrayLength());
        Assert.Equal(10, rects[0][0].GetInt32());
        Assert.Equal(40, rects[0][3].GetInt32());
    }

    [Fact]
    public void NoteConflicts_BackfillsPreExistingFilesOnUpgrade_AndCountsWithoutDiskScan()
    {
        var vaultDir = NewVaultDir("note-conflicts-backfill");
        string itemKey;
        string folderPath;

        using (var db = new VaultDatabase(vaultDir))
        {
            using var itemDoc = JsonDocument.Parse("""{"title":"Upgraded Conflict Paper","kind":"journalArticle"}""");
            itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
            folderPath = db.ResolveSafePath(db.GetItemFolderRelPath(itemKey)!);
            Directory.CreateDirectory(folderPath);
            File.WriteAllText(
                Path.Combine(folderPath, "notes.conflict-20260101.md"),
                "<!-- quillore-conflict: remote -->\nPre-upgrade remote note");

            // Simulate a pre-upgrade vault where the backfill has not run yet and note_conflicts is empty.
            lock (db.SyncRoot)
            {
                using var resetCmd = db.Connection.CreateCommand();
                resetCmd.CommandText = @"
DELETE FROM note_conflicts;
DELETE FROM sync_state WHERE key = 'note_conflicts_backfilled';
PRAGMA user_version = 1;";
                resetCmd.ExecuteNonQuery();
            }
        }

        // Re-opening upgrades the schema and runs the one-time backfill.
        using (var upgraded = new VaultDatabase(vaultDir))
        {
            Assert.Equal("1", upgraded.GetSyncState("note_conflicts_backfilled"));
            Assert.Equal(1, upgraded.CountConflicts());

            var listed = upgraded.ListConflicts();
            Assert.Single(listed);
            Assert.Equal($"note:{itemKey}:notes.conflict-20260101.md", listed[0].id);
            Assert.Equal("Pre-upgrade remote note", listed[0].remoteContent);

            // Create a second non-conflicted item and drop an unindexed conflict file on disk.
            // CountConflicts() and ListConflicts(reconcile: false) must NOT scan non-conflicted folders.
            using var secondDoc = JsonDocument.Parse("""{"title":"Unindexed Paper","kind":"journalArticle"}""");
            var secondKey = GetStringProp(upgraded.CreateItem(secondDoc.RootElement), "key");
            var secondFolder = upgraded.ResolveSafePath(upgraded.GetItemFolderRelPath(secondKey)!);
            Directory.CreateDirectory(secondFolder);
            File.WriteAllText(
                Path.Combine(secondFolder, "notes.conflict-20260202.md"),
                "<!-- quillore-conflict: remote -->\nExternally added conflict");

            Assert.Equal(1, upgraded.CountConflicts());
            Assert.Single(upgraded.ListConflicts(reconcile: false));

            // Lazy reconciliation discovers the externally added conflict file and updates SQLite.
            var reconciled = upgraded.ListConflicts(reconcile: true);
            Assert.Equal(2, reconciled.Count);
            Assert.Equal(2, upgraded.CountConflicts());
        }
    }

    [Fact]
    public void NoteConflicts_PrunesStaleRowsWhenFileDeletedExternally_AndResolvesCleanly()
    {
        using var db = new VaultDatabase(NewVaultDir("note-conflicts-prune"));

        using var itemDoc = JsonDocument.Parse("""{"title":"Prune Paper","kind":"journalArticle"}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
        var folderPath = db.ResolveSafePath(db.GetItemFolderRelPath(itemKey)!);
        Directory.CreateDirectory(folderPath);

        var file1 = "notes.conflict-20260101.md";
        var file2 = "notes.conflict-20260102.md";
        var path1 = Path.Combine(folderPath, file1);
        var path2 = Path.Combine(folderPath, file2);
        File.WriteAllText(path1, "Remote 1");
        File.WriteAllText(path2, "Remote 2");

        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = @"
INSERT INTO note_conflicts (item_key, file_name, updated_at) VALUES ($k, $f1, 100), ($k, $f2, 200);";
            ins.Parameters.AddWithValue("$k", itemKey);
            ins.Parameters.AddWithValue("$f1", file1);
            ins.Parameters.AddWithValue("$f2", file2);
            ins.ExecuteNonQuery();
        }

        Assert.Equal(1, db.CountConflicts());

        // Manually delete file2 on disk; ListConflicts must prune the stale row without crashing and surface file1.
        File.Delete(path2);
        var afterDeleteOne = db.ListConflicts();
        Assert.Single(afterDeleteOne);
        Assert.Equal($"note:{itemKey}:{file1}", afterDeleteOne[0].id);

        // Manually delete file1 on disk as well; ListConflicts prunes the last stale row.
        File.Delete(path1);
        Assert.Empty(db.ListConflicts());
        Assert.Equal(0, db.CountConflicts());

        // Verify ResolveConflict also removes note_conflicts rows.
        File.WriteAllText(path1, "Remote again");
        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = "INSERT INTO note_conflicts (item_key, file_name, updated_at) VALUES ($k, $f1, 300);";
            ins.Parameters.AddWithValue("$k", itemKey);
            ins.Parameters.AddWithValue("$f1", file1);
            ins.ExecuteNonQuery();
        }
        Assert.Equal(1, db.CountConflicts());
        db.ResolveConflict($"note:{itemKey}:{file1}", "keepLocal", null);
        Assert.Equal(0, db.CountConflicts());
        Assert.False(File.Exists(path1));
    }

    [Theory]
    [InlineData("notes.conflict-1.md", true)]
    [InlineData("notes.conflict-20260101.md", true)]
    [InlineData("notes.conflict-2026-01-01T12-30-00Z.md", true)]
    [InlineData(null, false)]
    [InlineData("", false)]
    [InlineData("   ", false)]
    [InlineData("notes.conflict-.md", false)]
    [InlineData("notes.conflict-   .md", false)]
    [InlineData("paper.pdf", false)]
    [InlineData("notes.md", false)]
    [InlineData("../OtherItem/paper.pdf", false)]
    [InlineData(@"..\OtherItem\paper.pdf", false)]
    [InlineData("sub/notes.conflict-1.md", false)]
    [InlineData(@"sub\notes.conflict-1.md", false)]
    [InlineData("notes.conflict-1.md:ads", false)]
    [InlineData("notes.conflict-1:ads.md", false)]
    [InlineData("notes.conflict-a..b.md", false)]
    [InlineData(@"C:\notes.conflict-1.md", false)]
    [InlineData("notes.conflict-1\0.md", false)]
    public void IsValidNoteConflictFileName_AcceptsOnlyBareConflictMarkdownFiles(string? fileName, bool expected)
    {
        Assert.Equal(expected, VaultDatabase.IsValidNoteConflictFileName(fileName));
    }

    [Fact]
    public void ResolveConflict_RejectsMalformedAndTraversalFilenames_WithoutTouchingFilesOrNotes()
    {
        using var db = new VaultDatabase(NewVaultDir("resolve-conflict-reject-malformed"));

        using var itemADoc = JsonDocument.Parse("""{"title":"Target Paper A","kind":"journalArticle"}""");
        var itemA = GetStringProp(db.CreateItem(itemADoc.RootElement), "key");
        using var itemBDoc = JsonDocument.Parse("""{"title":"Sibling Paper B","kind":"journalArticle"}""");
        var itemB = GetStringProp(db.CreateItem(itemBDoc.RootElement), "key");

        using var noteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemA}}","markdown":"# Original Local Note\nMust survive"}""");
        db.SaveNote(noteDoc.RootElement);

        var folderA = db.ResolveSafePath(db.GetItemFolderRelPath(itemA)!);
        var folderB = db.ResolveSafePath(db.GetItemFolderRelPath(itemB)!);
        Directory.CreateDirectory(folderA);
        Directory.CreateDirectory(folderB);

        var siblingPdfInA = Path.Combine(folderA, "paper.pdf");
        var siblingPdfInB = Path.Combine(folderB, "paper.pdf");
        var subDirInA = Path.Combine(folderA, "sub");
        Directory.CreateDirectory(subDirInA);
        var nestedConflict = Path.Combine(subDirInA, "notes.conflict-1.md");
        var validConflict = Path.Combine(folderA, "notes.conflict-20260101.md");

        File.WriteAllText(siblingPdfInA, "PDF-A-CONTENT");
        File.WriteAllText(siblingPdfInB, "PDF-B-CONTENT");
        File.WriteAllText(nestedConflict, "NESTED-CONFLICT-CONTENT");
        File.WriteAllText(validConflict, "VALID-CONFLICT-CONTENT");

        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = "INSERT INTO note_conflicts (item_key, file_name, updated_at) VALUES ($k, $fn, 100);";
            ins.Parameters.AddWithValue("$k", itemA);
            ins.Parameters.AddWithValue("$fn", "notes.conflict-20260101.md");
            ins.ExecuteNonQuery();
        }

        var folderBName = Path.GetFileName(folderB);
        var invalidFileNames = new[]
        {
            $"../{folderBName}/paper.pdf",
            $@"..\{folderBName}\paper.pdf",
            "paper.pdf",
            "notes.conflict-1.md:ads",
            "sub/notes.conflict-1.md",
            @"sub\notes.conflict-1.md",
            "notes.conflict-.md",
            "notes.conflict-1\0.md",
        };

        foreach (var badFileName in invalidFileNames)
        {
            foreach (var strategy in new[] { "keepRemote", "keepLocal", "merged" })
            {
                var ex = Assert.Throws<RpcException>(() =>
                    db.ResolveConflict($"note:{itemA}:{badFileName}", strategy, "# Should Not Apply"));
                Assert.Equal("invalidFormat", ex.Category);
            }
        }

        // All files on disk must be untouched.
        Assert.Equal("PDF-A-CONTENT", File.ReadAllText(siblingPdfInA));
        Assert.Equal("PDF-B-CONTENT", File.ReadAllText(siblingPdfInB));
        Assert.Equal("NESTED-CONFLICT-CONTENT", File.ReadAllText(nestedConflict));
        Assert.Equal("VALID-CONFLICT-CONTENT", File.ReadAllText(validConflict));

        // Existing note and note_conflicts row in SQLite must be untouched.
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT markdown FROM notes WHERE parent_item_key = $k";
            cmd.Parameters.AddWithValue("$k", itemA);
            Assert.Equal("# Original Local Note\nMust survive", cmd.ExecuteScalar() as string);
        }
        Assert.Equal(1, db.CountConflicts());
    }

    [Fact]
    public void ResolveConflict_RejectsSymlinkConflictFileInsideItemFolder_AndListConflictsPrunesIt()
    {
        using var db = new VaultDatabase(NewVaultDir("resolve-conflict-symlink"));

        using var itemADoc = JsonDocument.Parse("""{"title":"Symlink Item A","kind":"journalArticle"}""");
        var itemA = GetStringProp(db.CreateItem(itemADoc.RootElement), "key");
        using var itemBDoc = JsonDocument.Parse("""{"title":"Symlink Item B","kind":"journalArticle"}""");
        var itemB = GetStringProp(db.CreateItem(itemBDoc.RootElement), "key");

        using var noteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemA}}","markdown":"# Original Note"}""");
        db.SaveNote(noteDoc.RootElement);

        var folderA = db.ResolveSafePath(db.GetItemFolderRelPath(itemA)!);
        var folderB = db.ResolveSafePath(db.GetItemFolderRelPath(itemB)!);
        Directory.CreateDirectory(folderA);
        Directory.CreateDirectory(folderB);

        var targetPdf = Path.Combine(folderB, "paper.pdf");
        File.WriteAllText(targetPdf, "PROTECTED-TARGET");

        var symlinkName = "notes.conflict-symlink.md";
        var symlinkPath = Path.Combine(folderA, symlinkName);
        try
        {
            File.CreateSymbolicLink(symlinkPath, targetPdf);
        }
        catch (UnauthorizedAccessException)
        {
            return; // Symlink creation requires elevated privileges on some Windows environments.
        }
        catch (IOException)
        {
            return;
        }

        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = "INSERT INTO note_conflicts (item_key, file_name, updated_at) VALUES ($k, $fn, 100);";
            ins.Parameters.AddWithValue("$k", itemA);
            ins.Parameters.AddWithValue("$fn", symlinkName);
            ins.ExecuteNonQuery();
        }

        var ex = Assert.Throws<RpcException>(() =>
            db.ResolveConflict($"note:{itemA}:{symlinkName}", "keepRemote", null));
        Assert.Equal("invalidFormat", ex.Category);

        Assert.Equal("PROTECTED-TARGET", File.ReadAllText(targetPdf));
        Assert.True(File.Exists(symlinkPath));

        // ListConflicts must also reject and prune the symlinked conflict row.
        Assert.Empty(db.ListConflicts());
        Assert.Equal(0, db.CountConflicts());
    }

    [Fact]
    public void ResolveConflict_ValidConflictFile_SucceedsForAllStrategiesAndDeletesOnlyTargetFile()
    {
        using var db = new VaultDatabase(NewVaultDir("resolve-conflict-valid"));

        using var itemDoc = JsonDocument.Parse("""{"title":"Valid Conflict Paper","kind":"journalArticle"}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");

        using var noteDoc = JsonDocument.Parse($$"""{"itemKey":"{{itemKey}}","markdown":"# Initial Local"}""");
        db.SaveNote(noteDoc.RootElement);

        var folderPath = db.ResolveSafePath(db.GetItemFolderRelPath(itemKey)!);
        Directory.CreateDirectory(folderPath);

        var siblingPdf = Path.Combine(folderPath, "paper.pdf");
        File.WriteAllText(siblingPdf, "KEEP-PDF");

        // 1. keepLocal deletes only the targeted conflict file and preserves local note + other conflict files.
        var fileLocal = "notes.conflict-20260101.md";
        var fileRemote = "notes.conflict-20260102.md";
        var fileMerge = "notes.conflict-20260103.md";
        File.WriteAllText(Path.Combine(folderPath, fileLocal), "<!-- quillore-conflict: remote -->\nRemote 1");
        File.WriteAllText(Path.Combine(folderPath, fileRemote), "<!-- quillore-conflict: remote -->\n# Remote Winner");
        File.WriteAllText(Path.Combine(folderPath, fileMerge), "<!-- quillore-conflict: remote -->\nRemote 3");

        db.ResolveConflict($"note:{itemKey}:{fileLocal}", "keepLocal", null);
        Assert.False(File.Exists(Path.Combine(folderPath, fileLocal)));
        Assert.True(File.Exists(Path.Combine(folderPath, fileRemote)));
        Assert.True(File.Exists(Path.Combine(folderPath, fileMerge)));
        Assert.True(File.Exists(siblingPdf));

        // 2. keepRemote applies remote content and deletes only fileRemote.
        db.ResolveConflict($"note:{itemKey}:{fileRemote}", "keepRemote", null);
        Assert.False(File.Exists(Path.Combine(folderPath, fileRemote)));
        Assert.True(File.Exists(Path.Combine(folderPath, fileMerge)));
        Assert.True(File.Exists(siblingPdf));
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT markdown FROM notes WHERE parent_item_key = $k";
            cmd.Parameters.AddWithValue("$k", itemKey);
            Assert.Equal("# Remote Winner", cmd.ExecuteScalar() as string);
        }

        // 3. merged applies mergedContent and deletes only fileMerge.
        db.ResolveConflict($"note:{itemKey}:{fileMerge}", "merged", "# Final Merged");
        Assert.False(File.Exists(Path.Combine(folderPath, fileMerge)));
        Assert.True(File.Exists(siblingPdf));
        using (var conn = db.OpenReadConnection())
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT markdown FROM notes WHERE parent_item_key = $k";
            cmd.Parameters.AddWithValue("$k", itemKey);
            Assert.Equal("# Final Merged", cmd.ExecuteScalar() as string);
        }
    }

    [Fact]
    public void ResolveConflict_EmptyFilename_DeletesOnlyConflictFilesInsideItemFolder()
    {
        using var db = new VaultDatabase(NewVaultDir("resolve-conflict-empty-filename"));

        using var itemADoc = JsonDocument.Parse("""{"title":"Empty Filename Paper A","kind":"journalArticle"}""");
        var itemA = GetStringProp(db.CreateItem(itemADoc.RootElement), "key");
        using var itemBDoc = JsonDocument.Parse("""{"title":"Empty Filename Paper B","kind":"journalArticle"}""");
        var itemB = GetStringProp(db.CreateItem(itemBDoc.RootElement), "key");

        var folderA = db.ResolveSafePath(db.GetItemFolderRelPath(itemA)!);
        var folderB = db.ResolveSafePath(db.GetItemFolderRelPath(itemB)!);
        Directory.CreateDirectory(folderA);
        Directory.CreateDirectory(folderB);

        var conflictA1 = Path.Combine(folderA, "notes.conflict-20260101.md");
        var conflictA2 = Path.Combine(folderA, "notes.conflict-20260102.md");
        var siblingPdfA = Path.Combine(folderA, "paper.pdf");
        var localNotesA = Path.Combine(folderA, "notes.md");
        var conflictB = Path.Combine(folderB, "notes.conflict-20260101.md");

        File.WriteAllText(conflictA1, "Conflict A1");
        File.WriteAllText(conflictA2, "Conflict A2");
        File.WriteAllText(siblingPdfA, "PDF-A");
        File.WriteAllText(localNotesA, "# Local");
        File.WriteAllText(conflictB, "Conflict B");

        db.ResolveConflict($"note:{itemA}:", "merged", "# Resolved Flag-Only");

        Assert.False(File.Exists(conflictA1));
        Assert.False(File.Exists(conflictA2));
        Assert.True(File.Exists(siblingPdfA));
        Assert.True(File.Exists(localNotesA));
        Assert.True(File.Exists(conflictB));
    }

    [Fact]
    public void ListConflicts_PrunesInvalidAndTraversalIndexedRowsUsingSharedValidator()
    {
        using var db = new VaultDatabase(NewVaultDir("list-conflicts-prune-invalid"));

        using var itemDoc = JsonDocument.Parse("""{"title":"List Prune Paper","kind":"journalArticle"}""");
        var itemKey = GetStringProp(db.CreateItem(itemDoc.RootElement), "key");
        var folderPath = db.ResolveSafePath(db.GetItemFolderRelPath(itemKey)!);
        Directory.CreateDirectory(folderPath);

        var validFile = "notes.conflict-20260101.md";
        File.WriteAllText(Path.Combine(folderPath, validFile), "Valid remote content");
        File.WriteAllText(Path.Combine(folderPath, "paper.pdf"), "PDF");

        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = @"
INSERT INTO note_conflicts (item_key, file_name, updated_at) VALUES
    ($k, $valid, 100),
    ($k, '../Other/paper.pdf', 101),
    ($k, 'paper.pdf', 102),
    ($k, 'notes.conflict-1.md:ads', 103),
    ($k, 'notes.conflict-.md', 104),
    ($k, 'sub/notes.conflict-1.md', 105);";
            ins.Parameters.AddWithValue("$k", itemKey);
            ins.Parameters.AddWithValue("$valid", validFile);
            ins.ExecuteNonQuery();
        }

        var listed = db.ListConflicts();
        Assert.Single(listed);
        Assert.Equal($"note:{itemKey}:{validFile}", listed[0].id);

        // Only the valid row should remain in note_conflicts after stale-row pruning.
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT COUNT(*) FROM note_conflicts WHERE item_key = $k";
        cmd.Parameters.AddWithValue("$k", itemKey);
        Assert.Equal(1L, Convert.ToInt64(cmd.ExecuteScalar()));
    }

    private static List<string> SearchItemKeys(VaultDatabase db, string query, int limit)
    {
        var res = db.SearchFts(query, limit);
        var json = JsonSerializer.Serialize(res);
        using var doc = JsonDocument.Parse(json);
        return doc.RootElement
            .GetProperty("hits")
            .EnumerateArray()
            .Select(h => h.GetProperty("itemKey").GetString()!)
            .ToList();
    }

    private static List<string> CaptureProfiledSql(VaultDatabase db, Action action)
    {
        var sql = new List<string>();
        raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile)((_, stmt, _) =>
        {
            if (stmt is not null) sql.Add(stmt);
        }), null);
        try
        {
            action();
        }
        finally
        {
            raw.sqlite3_profile(db.Connection.Handle!, (strdelegate_profile?)null, null);
        }
        return sql;
    }

    private static List<string> SeedBatchItems(
        VaultDatabase db,
        int count,
        string keyPrefix,
        string? collectionKey = null,
        string? initialTag = null,
        long initialUpdatedAt = 1000)
    {
        var keys = new List<string>(count);
        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            if (collectionKey is not null)
            {
                using var col = db.Connection.CreateCommand();
                col.Transaction = tx;
                col.CommandText = "INSERT OR IGNORE INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($ck, NULL, $name, 1, 'synced', $t)";
                col.Parameters.AddWithValue("$ck", collectionKey);
                col.Parameters.AddWithValue("$name", $"Collection {collectionKey}");
                col.Parameters.AddWithValue("$t", initialUpdatedAt);
                col.ExecuteNonQuery();
            }
            if (initialTag is not null)
            {
                using var tag = db.Connection.CreateCommand();
                tag.Transaction = tx;
                tag.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($tag)";
                tag.Parameters.AddWithValue("$tag", initialTag);
                tag.ExecuteNonQuery();
            }

            for (int i = 0; i < count; i++)
            {
                var key = $"{keyPrefix}{i:D4}";
                keys.Add(key);
                using (var ins = db.Connection.CreateCommand())
                {
                    ins.Transaction = tx;
                    ins.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, abstract, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, 'journalArticle', $ti, '[]', 'batch abstract', $fp, '{}', 1, 'synced', $t, $t)";
                    ins.Parameters.AddWithValue("$k", key);
                    ins.Parameters.AddWithValue("$ti", $"Batch Paper {key}");
                    ins.Parameters.AddWithValue("$fp", $"library/{key}");
                    ins.Parameters.AddWithValue("$t", initialUpdatedAt);
                    ins.ExecuteNonQuery();
                }
                if (initialTag is not null)
                {
                    using var it = db.Connection.CreateCommand();
                    it.Transaction = tx;
                    it.CommandText = "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $tag, 0)";
                    it.Parameters.AddWithValue("$ik", key);
                    it.Parameters.AddWithValue("$tag", initialTag);
                    it.ExecuteNonQuery();
                }
            }

            db.RefreshFtsItems(tx, keys);
            tx.Commit();
        }
        return keys;
    }

    private static void ResetItemsSyncState(VaultDatabase db, long updatedAt = 1000)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET sync_state = 'synced', updated_at = $t";
            cmd.Parameters.AddWithValue("$t", updatedAt);
            cmd.ExecuteNonQuery();
        }
    }

    private static Dictionary<string, (string SyncState, long UpdatedAt)> ReadItemsSyncState(VaultDatabase db)
    {
        var result = new Dictionary<string, (string, long)>(StringComparer.Ordinal);
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT zotero_key, sync_state, updated_at FROM items";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            result[r.GetString(0)] = (r.GetString(1), r.GetInt64(2));
        }
        return result;
    }

    private static void AssertBatchedDirtyAndFtsQueries(List<string> sql, int expectedChunks, int expectedFtsInserts)
    {
        Assert.Equal(
            expectedChunks,
            sql.Count(s => s.StartsWith("UPDATE items SET sync_state = 'dirty', updated_at = $t WHERE zotero_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            0,
            sql.Count(s => s.StartsWith("UPDATE items SET sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            expectedChunks,
            sql.Count(s => s.StartsWith("DELETE FROM fts_items WHERE item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            0,
            sql.Count(s => s.StartsWith("DELETE FROM fts_items WHERE item_key = $k", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            expectedChunks,
            sql.Count(s => s.Contains("FROM items WHERE zotero_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            expectedChunks,
            sql.Count(s => s.Contains("FROM notes WHERE parent_item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            expectedChunks,
            sql.Count(s => s.Contains("FROM annotations WHERE parent_item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            expectedChunks,
            sql.Count(s => s.Contains("FROM item_tags WHERE item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            expectedFtsInserts,
            sql.Count(s => s.TrimStart().StartsWith("INSERT INTO fts_items", StringComparison.OrdinalIgnoreCase)));
    }

    private static int CountFtsMatches(VaultDatabase db, string matchQuery)
    {
        using var conn = db.OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT COUNT(*) FROM fts_items WHERE fts_items MATCH $q";
        cmd.Parameters.AddWithValue("$q", matchQuery);
        return Convert.ToInt32(cmd.ExecuteScalar());
    }

    [Fact]
    public void BatchMutations_500ItemChunk_BatchDirtyUpdatesAndFtsRebuilds()
    {
        using var db = new VaultDatabase(NewVaultDir("batch-mutations-500"));
        const int itemCount = VaultDatabase.SqliteInChunkSize;
        var keys = SeedBatchItems(db, itemCount, "B500_", collectionKey: "COL_500");

        // 1. OrganizeItems on 500 items -> 1 chunk of dirty update + 1 chunk of FTS5 rebuild
        var orgSql = CaptureProfiledSql(
            db,
            () => db.OrganizeItems(keys, new[] { "COL_500" }, Array.Empty<string>(), new[] { "alphatoken" }, Array.Empty<string>()));

        AssertBatchedDirtyAndFtsQueries(orgSql, expectedChunks: 1, expectedFtsInserts: itemCount);

        var statesAfterOrg = ReadItemsSyncState(db);
        Assert.Equal(itemCount, statesAfterOrg.Count);
        var orgUpdatedAt = statesAfterOrg[keys[0]].UpdatedAt;
        Assert.True(orgUpdatedAt > 1000);
        foreach (var k in keys)
        {
            Assert.Equal("dirty", statesAfterOrg[k].SyncState);
            Assert.Equal(orgUpdatedAt, statesAfterOrg[k].UpdatedAt);
        }
        Assert.Equal(itemCount, CountFtsMatches(db, "alphatoken"));
        Assert.Contains(keys[0], SearchItemKeys(db, $"{keys[0]} alphatoken", 10));
        Assert.Contains(keys[^1], SearchItemKeys(db, $"{keys[^1]} alphatoken", 10));

        // 2. RenameTag on 500 items -> 1 set-based item_tags insert + 1 chunk of dirty update + 1 chunk of FTS5 rebuild
        ResetItemsSyncState(db, 1000);
        var renameSql = CaptureProfiledSql(db, () => db.RenameTag("alphatoken", "betatoken"));

        AssertBatchedDirtyAndFtsQueries(renameSql, expectedChunks: 1, expectedFtsInserts: itemCount);
        Assert.Equal(
            1,
            renameSql.Count(s => s.Contains("INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) SELECT item_key, $to, 0 FROM item_tags WHERE tag_name = $from", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(
            0,
            renameSql.Count(s => s.Contains("INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES", StringComparison.OrdinalIgnoreCase)));

        var statesAfterRename = ReadItemsSyncState(db);
        var renameUpdatedAt = statesAfterRename[keys[0]].UpdatedAt;
        Assert.True(renameUpdatedAt > 1000);
        foreach (var k in keys)
        {
            Assert.Equal("dirty", statesAfterRename[k].SyncState);
            Assert.Equal(renameUpdatedAt, statesAfterRename[k].UpdatedAt);
        }
        Assert.Equal(0, CountFtsMatches(db, "alphatoken"));
        Assert.Empty(SearchItemKeys(db, "alphatoken", 10));
        Assert.Equal(itemCount, CountFtsMatches(db, "betatoken"));
        Assert.Contains(keys[^1], SearchItemKeys(db, $"{keys[^1]} betatoken", 10));

        // 3. DeleteTag on 500 items -> 1 chunk of dirty update + 1 chunk of FTS5 rebuild
        ResetItemsSyncState(db, 1000);
        var deleteSql = CaptureProfiledSql(db, () => db.DeleteTag("betatoken"));

        AssertBatchedDirtyAndFtsQueries(deleteSql, expectedChunks: 1, expectedFtsInserts: itemCount);

        var statesAfterDelete = ReadItemsSyncState(db);
        var deleteUpdatedAt = statesAfterDelete[keys[0]].UpdatedAt;
        Assert.True(deleteUpdatedAt > 1000);
        foreach (var k in keys)
        {
            Assert.Equal("dirty", statesAfterDelete[k].SyncState);
            Assert.Equal(deleteUpdatedAt, statesAfterDelete[k].UpdatedAt);
        }
        Assert.Equal(0, CountFtsMatches(db, "betatoken"));
        Assert.Empty(SearchItemKeys(db, "betatoken", 10));
        Assert.Equal(itemCount, CountFtsMatches(db, "Batch Paper"));
    }

    [Fact]
    public void BatchMutations_MoreThan500Items_SplitsAcrossChunks()
    {
        using var db = new VaultDatabase(NewVaultDir("batch-mutations-525"));
        const int itemCount = VaultDatabase.SqliteInChunkSize + 25;
        var keys = SeedBatchItems(db, itemCount, "B525_", collectionKey: "COL_525");

        var orgSql = CaptureProfiledSql(
            db,
            () => db.OrganizeItems(keys, new[] { "COL_525" }, Array.Empty<string>(), new[] { "chunktagone" }, Array.Empty<string>()));
        AssertBatchedDirtyAndFtsQueries(orgSql, expectedChunks: 2, expectedFtsInserts: itemCount);
        Assert.Equal(itemCount, CountFtsMatches(db, "chunktagone"));
        Assert.Contains(keys[0], SearchItemKeys(db, $"{keys[0]} chunktagone", 10));
        Assert.Contains(keys[500], SearchItemKeys(db, $"{keys[500]} chunktagone", 10));
        Assert.Contains(keys[^1], SearchItemKeys(db, $"{keys[^1]} chunktagone", 10));

        ResetItemsSyncState(db, 1000);
        var renameSql = CaptureProfiledSql(db, () => db.RenameTag("chunktagone", "chunktagtwo"));
        AssertBatchedDirtyAndFtsQueries(renameSql, expectedChunks: 2, expectedFtsInserts: itemCount);
        Assert.Equal(0, CountFtsMatches(db, "chunktagone"));
        Assert.Equal(itemCount, CountFtsMatches(db, "chunktagtwo"));
        Assert.Contains(keys[^1], SearchItemKeys(db, $"{keys[^1]} chunktagtwo", 10));

        var statesAfterRename = ReadItemsSyncState(db);
        Assert.All(keys, k =>
        {
            Assert.Equal("dirty", statesAfterRename[k].SyncState);
            Assert.True(statesAfterRename[k].UpdatedAt > 1000);
        });

        ResetItemsSyncState(db, 1000);
        var deleteSql = CaptureProfiledSql(db, () => db.DeleteTag("chunktagtwo"));
        AssertBatchedDirtyAndFtsQueries(deleteSql, expectedChunks: 2, expectedFtsInserts: itemCount);
        Assert.Equal(0, CountFtsMatches(db, "chunktagtwo"));
        Assert.Equal(itemCount, CountFtsMatches(db, "Batch Paper"));
    }

    [Fact]
    public void BatchMutations_EmptyAndUnchangedItems_SkipDirtyAndFtsUpdates()
    {
        using var db = new VaultDatabase(NewVaultDir("batch-mutations-edge-cases"));
        var keys = SeedBatchItems(db, 4, "EDGE_", collectionKey: "COL_EDGE");

        // Empty itemKeys list returns immediately with 0 SQL statements
        var emptyOrgSql = CaptureProfiledSql(
            db,
            () => db.OrganizeItems(Array.Empty<string>(), new[] { "COL_EDGE" }, Array.Empty<string>(), new[] { "unusedtag" }, Array.Empty<string>()));
        Assert.Empty(emptyOrgSql);

        // Pre-tag first 2 items, then reset sync_state so they are unchanged on a repeat add
        db.OrganizeItems(keys.Take(2).ToList(), Array.Empty<string>(), Array.Empty<string>(), new[] { "sharedtag" }, Array.Empty<string>());
        ResetItemsSyncState(db, 1000);

        // Repeat add on already-tagged items: 0 changed -> 0 dirty updates and 0 FTS rebuilds
        var noOpSql = CaptureProfiledSql(
            db,
            () => db.OrganizeItems(keys.Take(2).ToList(), Array.Empty<string>(), Array.Empty<string>(), new[] { "sharedtag" }, Array.Empty<string>()));
        AssertBatchedDirtyAndFtsQueries(noOpSql, expectedChunks: 0, expectedFtsInserts: 0);
        var statesAfterNoOp = ReadItemsSyncState(db);
        foreach (var k in keys)
        {
            Assert.Equal("synced", statesAfterNoOp[k].SyncState);
            Assert.Equal(1000L, statesAfterNoOp[k].UpdatedAt);
        }

        // Mixed batch: first 2 items already have 'sharedtag' (unchanged), last 2 do not (changed)
        var mixedSql = CaptureProfiledSql(
            db,
            () => db.OrganizeItems(keys, Array.Empty<string>(), Array.Empty<string>(), new[] { "sharedtag" }, Array.Empty<string>()));
        AssertBatchedDirtyAndFtsQueries(mixedSql, expectedChunks: 1, expectedFtsInserts: 2);
        var statesAfterMixed = ReadItemsSyncState(db);
        Assert.Equal("synced", statesAfterMixed[keys[0]].SyncState);
        Assert.Equal(1000L, statesAfterMixed[keys[0]].UpdatedAt);
        Assert.Equal("synced", statesAfterMixed[keys[1]].SyncState);
        Assert.Equal(1000L, statesAfterMixed[keys[1]].UpdatedAt);
        Assert.Equal("dirty", statesAfterMixed[keys[2]].SyncState);
        Assert.True(statesAfterMixed[keys[2]].UpdatedAt > 1000);
        Assert.Equal("dirty", statesAfterMixed[keys[3]].SyncState);
        Assert.True(statesAfterMixed[keys[3]].UpdatedAt > 1000);
        Assert.Equal(4, SearchItemKeys(db, "sharedtag", 20).Count);

        // Empty tag rename & delete: tag exists in tags table with 0 item_tags rows
        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = "INSERT INTO tags (name) VALUES ('orphan-tag')";
            ins.ExecuteNonQuery();
        }
        ResetItemsSyncState(db, 1000);

        var emptyRenameSql = CaptureProfiledSql(db, () => db.RenameTag("orphan-tag", "orphan-renamed"));
        AssertBatchedDirtyAndFtsQueries(emptyRenameSql, expectedChunks: 0, expectedFtsInserts: 0);
        using (var conn = db.OpenReadConnection())
        {
            using var checkOld = conn.CreateCommand();
            checkOld.CommandText = "SELECT COUNT(*) FROM tags WHERE name = 'orphan-tag'";
            Assert.Equal(0L, Convert.ToInt64(checkOld.ExecuteScalar()));

            using var checkNew = conn.CreateCommand();
            checkNew.CommandText = "SELECT COUNT(*) FROM tags WHERE name = 'orphan-renamed'";
            Assert.Equal(1L, Convert.ToInt64(checkNew.ExecuteScalar()));
        }

        var emptyDeleteSql = CaptureProfiledSql(db, () => db.DeleteTag("orphan-renamed"));
        AssertBatchedDirtyAndFtsQueries(emptyDeleteSql, expectedChunks: 0, expectedFtsInserts: 0);
        using (var conn = db.OpenReadConnection())
        {
            using var checkDel = conn.CreateCommand();
            checkDel.CommandText = "SELECT COUNT(*) FROM tags WHERE name = 'orphan-renamed'";
            Assert.Equal(0L, Convert.ToInt64(checkDel.ExecuteScalar()));
        }
    }

    [Fact]
    public void ResolveConflict_OutboxKeepRemote_UsesBatchedRefreshFtsItems()
    {
        using var db = new VaultDatabase(NewVaultDir("resolve-conflict-batched-fts"));
        var keys = SeedBatchItems(db, 1, "CONF_");
        var itemKey = keys[0];

        var conflictPayload = JsonSerializer.Serialize(new
        {
            reason = "version_conflict",
            serverRow = new
            {
                zotero_key = itemKey,
                item_type = "journalArticle",
                title = "Remote Conflict Resolved Title",
                creators_json = "[]",
                @abstract = "remote abstract",
                folder_rel_path = $"library/{itemKey}",
                raw_zotero_json = "{}",
                seq = 5L,
                created_at = 1000L,
                updated_at = 2500L,
                deleted = false
            }
        });

        long outboxId;
        lock (db.SyncRoot)
        {
            using var ins = db.Connection.CreateCommand();
            ins.CommandText = @"
INSERT INTO sync_outbox (entity_type, entity_key, operation, payload_json, write_token, created_at, last_error)
VALUES ('item', $k, 'upsert', '{}', 'tok-conflict-1', 2000, $err);
SELECT last_insert_rowid();";
            ins.Parameters.AddWithValue("$k", itemKey);
            ins.Parameters.AddWithValue("$err", "conflict:" + conflictPayload);
            outboxId = Convert.ToInt64(ins.ExecuteScalar());
        }

        var sql = CaptureProfiledSql(db, () => db.ResolveConflict($"outbox:{outboxId}", "keepRemote", null));

        Assert.Equal(1, sql.Count(s => s.StartsWith("DELETE FROM fts_items WHERE item_key IN", StringComparison.OrdinalIgnoreCase)));
        Assert.Equal(0, sql.Count(s => s.StartsWith("DELETE FROM fts_items WHERE item_key = $k", StringComparison.OrdinalIgnoreCase)));
        Assert.Contains(itemKey, SearchItemKeys(db, "Remote Conflict Resolved Title", 10));
    }
}
