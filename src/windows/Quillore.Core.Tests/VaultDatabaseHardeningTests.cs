using System.Collections.Concurrent;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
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
                Assert.Equal(1L, Convert.ToInt64(verCmd.ExecuteScalar()));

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
                Assert.Equal(1L, Convert.ToInt64(verCmd.ExecuteScalar()));

                // Simulate a future schema version and ensure reopening does not downgrade it.
                using var bumpCmd = reopened.Connection.CreateCommand();
                bumpCmd.CommandText = "PRAGMA user_version = 2;";
                bumpCmd.ExecuteNonQuery();
            }
        }

        using (var futureReopened = new VaultDatabase(vaultDir))
        {
            lock (futureReopened.SyncRoot)
            {
                using var verCmd = futureReopened.Connection.CreateCommand();
                verCmd.CommandText = "PRAGMA user_version;";
                Assert.Equal(2L, Convert.ToInt64(verCmd.ExecuteScalar()));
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
}
