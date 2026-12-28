using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace Quillore.Windows.Core;

/// <summary>
/// Direct HTTPS client for the self-hosted PostgreSQL / PostgREST sync RPCs
/// (/rpc/sync_status, /rpc/sync_pull, /rpc/sync_push).
/// </summary>
public sealed class PostgresSyncClient : IDisposable
{
    public const int DefaultPushBatchSize = 200;
    internal const int DefaultPullStageSpillThreshold = 2000;

    internal int PullStageSpillThreshold { get; set; } = DefaultPullStageSpillThreshold;
    internal bool LastPullSpilledToDisk { get; private set; }
    internal string? LastPullSpillPath { get; private set; }

    private readonly HttpClient _http;
    private readonly bool _ownsHttpClient;
    private readonly VaultDatabase _db;
    private int _disposed;

    public PostgresSyncClient(VaultDatabase db, HttpClient? httpClient = null)
    {
        _db = db;
        _ownsHttpClient = httpClient is null;
        _http = httpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromSeconds(30));
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        if (_ownsHttpClient)
        {
            _http.Dispose();
        }
    }

    public async Task<JsonElement> StatusAsync(string endpoint, Func<bool, Task<string>> tokenProvider, bool allowRetryOn401, CancellationToken ct = default)
    {
        return await PostRpcAsync(endpoint, tokenProvider, allowRetryOn401, "rpc/sync_status", new { }, ct);
    }

    public Task<(int pulled, long seq)> PullAsync(string endpoint, Func<bool, Task<string>> tokenProvider, bool allowRetryOn401, CancellationToken ct = default)
    {
        return PullAllAsync(endpoint, tokenProvider, allowRetryOn401, ct);
    }

    public Task<int> PushAsync(
        string endpoint,
        Func<bool, Task<string>> tokenProvider,
        bool allowRetryOn401,
        CancellationToken ct = default,
        bool forceAll = false,
        bool dryRun = false)
    {
        var deviceId = EnsureDeviceId();
        return PushDirtyAsync(endpoint, tokenProvider, allowRetryOn401, deviceId, ct, forceAll, dryRun);
    }

    public long ReadLastSeq()
    {
        var raw = _db.GetSyncState("pg_last_seq", "0");
        return long.TryParse(raw, out var seq) && seq >= 0 ? seq : 0;
    }

    public async Task<object> SyncAsync(string endpoint, Func<bool, Task<string>> tokenProvider, bool allowRetryOn401, CancellationToken ct = default)
    {
        var deviceId = EnsureDeviceId();
        var pushed = await PushDirtyAsync(endpoint, tokenProvider, allowRetryOn401, deviceId, ct);
        var (pulled, nextSeq) = await PullAllAsync(endpoint, tokenProvider, allowRetryOn401, ct);
        return new { ok = true, pulled, pushed, seq = Math.Max(nextSeq, ReadLastSeq()) };
    }

    private string EnsureDeviceId()
    {
        var existing = _db.GetSyncState("pg_device_id");
        if (!string.IsNullOrEmpty(existing)) return existing;
        var created = $"win-{Guid.NewGuid().ToString("N")[..12]}";
        _db.SetSyncState("pg_device_id", created);
        return created;
    }

    private async Task<(int pulled, long seq)> PullAllAsync(string endpoint, Func<bool, Task<string>> tokenProvider, bool allowRetryOn401, CancellationToken ct)
    {
        long initialCursor = ReadLastSeq();
        long pageCursor = initialCursor;
        long finalSeq = initialCursor;

        LastPullSpilledToDisk = false;
        LastPullSpillPath = null;

        using var stage = new PullStageStore(PullStageSpillThreshold);
        try
        {
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                var res = await PostRpcAsync(endpoint, tokenProvider, allowRetryOn401, "rpc/sync_pull", new { p_since_seq = pageCursor, p_limit = 500 }, ct);
                var nextSeq = res.GetProperty("nextSeq").GetInt64();
                var hasMore = res.GetProperty("hasMore").GetBoolean();
                var changes = res.GetProperty("changes");

                stage.StagePage(changes);
                finalSeq = Math.Max(finalSeq, nextSeq);

                if (nextSeq <= pageCursor) break;
                pageCursor = nextSeq;
                if (!hasMore) break;
            }

            ct.ThrowIfCancellationRequested();
            return ApplyStagedChanges(stage, finalSeq, initialCursor);
        }
        finally
        {
            LastPullSpilledToDisk = stage.HasSpilledToDisk;
            LastPullSpillPath = stage.SpillFilePath;
        }
    }

    private (int count, long persistedSeq) ApplyStagedChanges(PullStageStore stage, long finalSeq, long initialCursor)
    {
        int count = 0;
        long? minSkippedSeq = null;
        var dirtyFts = new HashSet<string>(StringComparer.Ordinal);

        // Keep local attachment file presence checks outside the DB write lock so disk I/O does not block database access.
        var attachmentExistsByRelPath = new Dictionary<string, bool>(StringComparer.Ordinal);
        foreach (var rel in stage.GetNonDeletedAttachmentRelPaths())
        {
            if (attachmentExistsByRelPath.ContainsKey(rel)) continue;
            var existsLocally = false;
            try { existsLocally = File.Exists(_db.ResolveSafePath(rel)); } catch { }
            attachmentExistsByRelPath[rel] = existsLocally;
        }

        static void RecordSkipped(ref long? minSeq, JsonElement el)
        {
            if (el.TryGetProperty("seq", out var sv) && sv.ValueKind == JsonValueKind.Number)
            {
                var seq = sv.GetInt64();
                minSeq = minSeq.HasValue ? Math.Min(minSeq.Value, seq) : seq;
            }
        }

        long safeSeq;
        var renamedPriorRelPaths = new HashSet<string>(StringComparer.Ordinal);
        var unreferencedPriorRelPaths = new List<string>();
        lock (_db.SyncRoot)
        {
            using var tx = _db.Connection.BeginTransaction();
            Exec(tx, "PRAGMA defer_foreign_keys = ON;");

            // 1. Upserts in parent-first dependency order:
            //    collections (parents before children) -> items (+ memberships/tags) -> attachments -> notes -> annotations
            stage.ForEachCollectionUpsertParentFirst(col =>
            {
                count++;
                var key = col.GetProperty("zotero_key").GetString()!;
                var affected = ApplyCollectionRow(tx, col, forceOverwrite: false);
                if (affected == 0 && IsRowGuarded(tx, "collections", key))
                {
                    RecordSkipped(ref minSkippedSeq, col);
                }
            });

            stage.ForEachEntity("items", isDeleted: false, item =>
            {
                count++;
                var key = item.GetProperty("zotero_key").GetString()!;
                var affected = ApplyItemRow(tx, item, forceOverwrite: false, dirtyFts);
                if (affected == 0 && IsRowGuarded(tx, "items", key))
                {
                    RecordSkipped(ref minSkippedSeq, item);
                }
            });

            stage.ForEachEntity("attachments", isDeleted: false, att =>
            {
                count++;
                var key = att.GetProperty("zotero_key").GetString()!;
                var affected = ApplyAttachmentRow(_db, tx, att, forceOverwrite: false, attachmentExistsByRelPath, renamedPriorRelPaths);
                if (affected == 0 && IsRowGuarded(tx, "attachments", key))
                {
                    RecordSkipped(ref minSkippedSeq, att);
                }
            });

            stage.ForEachEntity("notes", isDeleted: false, note =>
            {
                count++;
                var key = note.GetProperty("zotero_key").GetString()!;
                var affected = ApplyNoteRow(tx, note, forceOverwrite: false, dirtyFts);
                if (affected == 0 && IsRowGuarded(tx, "notes", key))
                {
                    RecordSkipped(ref minSkippedSeq, note);
                }
            });

            stage.ForEachEntity("annotations", isDeleted: false, ann =>
            {
                count++;
                var key = ann.GetProperty("zotero_key").GetString()!;
                var affected = ApplyAnnotationRow(tx, ann, forceOverwrite: false, dirtyFts);
                if (affected == 0 && IsRowGuarded(tx, "annotations", key))
                {
                    RecordSkipped(ref minSkippedSeq, ann);
                }
            });

            // 2. Deletes in reverse dependency order (children before parents)
            stage.ForEachEntity("annotations", isDeleted: true, ann =>
            {
                count++;
                var key = ann.GetProperty("zotero_key").GetString()!;
                var affected = ApplyAnnotationRow(tx, ann, forceOverwrite: false, dirtyFts);
                if (affected == 0 && IsRowGuarded(tx, "annotations", key))
                {
                    RecordSkipped(ref minSkippedSeq, ann);
                }
            });

            stage.ForEachEntity("notes", isDeleted: true, note =>
            {
                count++;
                var key = note.GetProperty("zotero_key").GetString()!;
                var affected = ApplyNoteRow(tx, note, forceOverwrite: false, dirtyFts);
                if (affected == 0 && IsRowGuarded(tx, "notes", key))
                {
                    RecordSkipped(ref minSkippedSeq, note);
                }
            });

            stage.ForEachEntity("attachments", isDeleted: true, att =>
            {
                count++;
                var key = att.GetProperty("zotero_key").GetString()!;
                var affected = ApplyAttachmentRow(_db, tx, att, forceOverwrite: false, attachmentExistsByRelPath);
                if (affected == 0 && IsRowGuarded(tx, "attachments", key))
                {
                    RecordSkipped(ref minSkippedSeq, att);
                }
            });

            stage.ForEachEntity("items", isDeleted: true, item =>
            {
                count++;
                var key = item.GetProperty("zotero_key").GetString()!;
                var affected = ApplyItemRow(tx, item, forceOverwrite: false, dirtyFts);
                if (affected == 0 && IsRowGuarded(tx, "items", key))
                {
                    RecordSkipped(ref minSkippedSeq, item);
                }
            });

            stage.ForEachEntity("collections", isDeleted: true, col =>
            {
                count++;
                var key = col.GetProperty("zotero_key").GetString()!;
                var affected = ApplyCollectionRow(tx, col, forceOverwrite: false);
                if (affected == 0 && IsRowGuarded(tx, "collections", key))
                {
                    RecordSkipped(ref minSkippedSeq, col);
                }
            });

            _db.RefreshFtsItems(tx, dirtyFts);

            safeSeq = minSkippedSeq.HasValue
                ? Math.Max(initialCursor, minSkippedSeq.Value - 1)
                : Math.Max(initialCursor, finalSeq);

            Exec(tx, @"
INSERT INTO sync_state (key, value, updated_at) VALUES ('pg_last_seq', $v, $t)
ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at",
                ("$v", safeSeq.ToString()), ("$t", VaultDatabase.NowMs()));

            if (renamedPriorRelPaths.Count > 0)
            {
                foreach (var priorRel in renamedPriorRelPaths)
                {
                    if (!IsAttachmentRelPathReferenced(tx, priorRel))
                    {
                        unreferencedPriorRelPaths.Add(priorRel);
                    }
                }
            }

            tx.Commit();
        }

        // Delete orphaned local files from remote renames outside the DB write lock; errors are non-fatal.
        foreach (var priorRel in unreferencedPriorRelPaths)
        {
            try
            {
                var fullPath = _db.ResolveSafePath(priorRel);
                if (File.Exists(fullPath))
                {
                    File.Delete(fullPath);
                }
            }
            catch
            {
                // Locked or inaccessible files on Windows must not fail committed metadata sync.
            }
        }

        return (count, safeSeq);
    }

    internal static bool ApplyServerRow(VaultDatabase db, SqliteTransaction tx, string singularEntityType, JsonElement serverRow, HashSet<string> dirtyFts)
    {
        if (serverRow.ValueKind != JsonValueKind.Object
            || !serverRow.TryGetProperty("zotero_key", out var zk)
            || zk.ValueKind != JsonValueKind.String
            || string.IsNullOrEmpty(zk.GetString()))
        {
            return false;
        }

        switch (singularEntityType)
        {
            case "collection":
                ApplyCollectionRow(tx, serverRow, forceOverwrite: true);
                return true;
            case "item":
                ApplyItemRow(tx, serverRow, forceOverwrite: true, dirtyFts);
                return true;
            case "attachment":
                ApplyAttachmentRow(db, tx, serverRow, forceOverwrite: true);
                return true;
            case "note":
                ApplyNoteRow(tx, serverRow, forceOverwrite: true, dirtyFts);
                return true;
            case "annotation":
                ApplyAnnotationRow(tx, serverRow, forceOverwrite: true, dirtyFts);
                return true;
            default:
                return false;
        }
    }

    private static int ApplyCollectionRow(SqliteTransaction tx, JsonElement col, bool forceOverwrite)
    {
        var key = col.GetProperty("zotero_key").GetString()!;
        var guard = forceOverwrite ? "" : " AND sync_state NOT IN ('dirty', 'local', 'conflict')";
        var upsertGuard = forceOverwrite ? "" : " WHERE collections.sync_state NOT IN ('dirty', 'local', 'conflict')";
        if (IsDeleted(col))
        {
            return Exec(tx, $"DELETE FROM collections WHERE zotero_key = $k{guard}", ("$k", key));
        }

        return Exec(tx, $@"
INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
VALUES ($k, $p, $n, $v, 'synced', $t)
ON CONFLICT(zotero_key) DO UPDATE SET parent_key=excluded.parent_key, name=excluded.name, version=excluded.version, sync_state='synced', updated_at=excluded.updated_at{upsertGuard}",
            ("$k", key), ("$p", Str(col, "parent_key")), ("$n", Str(col, "name") ?? ""), ("$v", LongVal(col, "seq", 0)), ("$t", LongVal(col, "updated_at", VaultDatabase.NowMs())));
    }

    private static int ApplyItemRow(SqliteTransaction tx, JsonElement item, bool forceOverwrite, HashSet<string> dirtyFts)
    {
        var key = item.GetProperty("zotero_key").GetString()!;
        var guard = forceOverwrite ? "" : " AND sync_state NOT IN ('dirty', 'local', 'conflict')";
        var upsertGuard = forceOverwrite ? "" : " WHERE items.sync_state NOT IN ('dirty', 'local', 'conflict')";
        if (IsDeleted(item))
        {
            var deleted = Exec(tx, $"DELETE FROM items WHERE zotero_key = $k{guard}", ("$k", key));
            if (deleted > 0)
            {
                Exec(tx, "DELETE FROM fts_items WHERE item_key = $k", ("$k", key));
            }
            return deleted;
        }

        var now = VaultDatabase.NowMs();
        var affected = Exec(tx, $@"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url, abstract, cite_key, folder_rel_path, extra, raw_zotero_json, starred, read_status, trashed_at, cover_annotation_key, primary_attachment_key, version, sync_state, created_at, updated_at)
VALUES ($k, $it, $ti, $cr, $yr, $dr, $ve, $doi, $ax, $ur, $ab, $ck, $fp, $ex, $rz, $st, $rs, $tr, $ca, $pa, $v, 'synced', $ca2, $ua)
ON CONFLICT(zotero_key) DO UPDATE SET
  item_type=excluded.item_type, title=excluded.title, creators_json=excluded.creators_json, year=excluded.year,
  date_raw=excluded.date_raw, venue=excluded.venue, doi=excluded.doi, arxiv_id=excluded.arxiv_id, url=excluded.url,
  abstract=excluded.abstract, cite_key=excluded.cite_key, folder_rel_path=excluded.folder_rel_path, extra=excluded.extra,
  raw_zotero_json=excluded.raw_zotero_json, starred=excluded.starred, read_status=excluded.read_status,
  trashed_at=excluded.trashed_at, cover_annotation_key=excluded.cover_annotation_key,
  primary_attachment_key=excluded.primary_attachment_key, version=excluded.version, sync_state='synced',
  created_at=excluded.created_at, updated_at=excluded.updated_at{upsertGuard}",
            ("$k", key), ("$it", Str(item, "item_type") ?? "journalArticle"), ("$ti", Str(item, "title") ?? ""),
            ("$cr", Raw(item, "creators_json", "[]")), ("$yr", IntOpt(item, "year")), ("$dr", Str(item, "date_raw")),
            ("$ve", Str(item, "venue")), ("$doi", Str(item, "doi")), ("$ax", Str(item, "arxiv_id")),
            ("$ur", Str(item, "url")), ("$ab", Str(item, "abstract")), ("$ck", Str(item, "cite_key")),
            ("$fp", Str(item, "folder_rel_path") ?? ""), ("$ex", Str(item, "extra")),
            ("$rz", Raw(item, "raw_zotero_json", "{}")),
            ("$st", item.TryGetProperty("starred", out var sv) && sv.ValueKind == JsonValueKind.True ? 1 : 0),
            ("$rs", Str(item, "read_status")), ("$tr", LongOpt(item, "trashed_at")),
            ("$ca", Str(item, "cover_annotation_key")), ("$pa", Str(item, "primary_attachment_key")),
            ("$v", LongVal(item, "seq", 0)), ("$ca2", LongVal(item, "created_at", now)),
            ("$ua", LongVal(item, "updated_at", now)));

        if (affected > 0)
        {
            Exec(tx, "DELETE FROM collection_items WHERE item_key = $k", ("$k", key));
            if (item.TryGetProperty("collection_keys", out var cks) && cks.ValueKind == JsonValueKind.Array)
            {
                foreach (var ck in cks.EnumerateArray())
                {
                    var ckStr = ck.GetString();
                    if (!string.IsNullOrEmpty(ckStr))
                        Exec(tx, "INSERT OR IGNORE INTO collection_items (collection_key, item_key) SELECT zotero_key, $ik FROM collections WHERE zotero_key = $ck", ("$ik", key), ("$ck", ckStr));
                }
            }

            Exec(tx, "DELETE FROM item_tags WHERE item_key = $k", ("$k", key));
            if (item.TryGetProperty("tags", out var tgs) && tgs.ValueKind == JsonValueKind.Array)
            {
                foreach (var t in tgs.EnumerateArray())
                {
                    string? tName = t.ValueKind == JsonValueKind.String ? t.GetString() : (t.TryGetProperty("name", out var nv) ? nv.GetString() : null);
                    int tType = t.ValueKind == JsonValueKind.Object && t.TryGetProperty("type", out var tv) ? tv.GetInt32() : 0;
                    if (string.IsNullOrEmpty(tName)) continue;
                    Exec(tx, "INSERT OR IGNORE INTO tags (name) VALUES ($n)", ("$n", tName));
                    Exec(tx, "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $n, $ty)", ("$ik", key), ("$n", tName), ("$ty", tType));
                }
            }
            dirtyFts.Add(key);
        }

        return affected;
    }

    private static int ApplyAttachmentRow(
        VaultDatabase db,
        SqliteTransaction tx,
        JsonElement att,
        bool forceOverwrite,
        IReadOnlyDictionary<string, bool>? attachmentExistsByRelPath = null,
        HashSet<string>? renamedPriorRelPaths = null)
    {
        var key = att.GetProperty("zotero_key").GetString()!;
        var guard = forceOverwrite ? "" : " AND sync_state NOT IN ('dirty', 'local', 'conflict')";
        var upsertGuard = forceOverwrite ? "" : " WHERE attachments.sync_state NOT IN ('dirty', 'local', 'conflict')";
        if (IsDeleted(att))
        {
            return Exec(tx, $"DELETE FROM attachments WHERE zotero_key = $k{guard}", ("$k", key));
        }

        var rel = Str(att, "rel_path") ?? "";
        string? priorRelPath = null;
        string? priorLocalState = null;
        if (renamedPriorRelPaths is not null)
        {
            using var priorCmd = tx.Connection!.CreateCommand();
            priorCmd.Transaction = tx;
            priorCmd.CommandText = "SELECT rel_path, local_state FROM attachments WHERE zotero_key = $k LIMIT 1";
            priorCmd.Parameters.AddWithValue("$k", key);
            using var reader = priorCmd.ExecuteReader();
            if (reader.Read())
            {
                priorRelPath = reader.IsDBNull(0) ? null : reader.GetString(0);
                priorLocalState = reader.IsDBNull(1) ? null : reader.GetString(1);
            }
        }

        var existsLocally = false;
        if (!string.IsNullOrEmpty(rel))
        {
            if (attachmentExistsByRelPath is not null)
            {
                existsLocally = attachmentExistsByRelPath.TryGetValue(rel, out var exists) && exists;
            }
            else
            {
                try { existsLocally = File.Exists(db.ResolveSafePath(rel)); } catch { }
            }
        }

        const string contentOrPathChanged =
            "(COALESCE(attachments.rel_path, '') <> COALESCE(excluded.rel_path, '') " +
            "OR (TRIM(COALESCE(excluded.sha256, '')) <> '' " +
            "AND LOWER(TRIM(COALESCE(attachments.sha256, ''))) <> LOWER(TRIM(excluded.sha256))))";

        var localStateExpr = forceOverwrite
            ? $@"CASE
    WHEN {contentOrPathChanged} THEN 'missing'
    WHEN attachments.local_state = 'dirty' THEN 'dirty'
    WHEN attachments.local_state IN ('present', 'local') THEN 'present'
    ELSE excluded.local_state
  END"
            : $@"CASE
    WHEN attachments.local_state = 'dirty' THEN 'dirty'
    WHEN {contentOrPathChanged} THEN 'missing'
    WHEN attachments.local_state IN ('present', 'local') THEN 'present'
    ELSE excluded.local_state
  END";

        var localMtimeExpr = forceOverwrite
            ? $@"CASE
    WHEN {contentOrPathChanged} THEN NULL
    ELSE attachments.local_mtime
  END"
            : $@"CASE
    WHEN attachments.local_state = 'dirty' THEN attachments.local_mtime
    WHEN {contentOrPathChanged} THEN NULL
    ELSE attachments.local_mtime
  END";

        var affected = Exec(tx, $@"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count, local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag, zotero_link_mode, title, url, linked_path, last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop, version, sync_state, updated_at)
SELECT $k, $pk, $fn, $ct, $rp, $sh, $sz, $pc, $ls, $rb, $rk, $rp2, $re, $lm, $ti, $ur, $lp, $lrp, $lrs, $lrz, $lrd, $ac, $v, 'synced', $ua
WHERE EXISTS (SELECT 1 FROM items WHERE zotero_key = $pk)
ON CONFLICT(zotero_key) DO UPDATE SET
  parent_item_key=excluded.parent_item_key,
  filename=excluded.filename,
  content_type=excluded.content_type,
  rel_path=excluded.rel_path,
  sha256=excluded.sha256,
  size_bytes=excluded.size_bytes,
  page_count=excluded.page_count,
  local_state={localStateExpr},
  local_mtime={localMtimeExpr},
  remote_backend=excluded.remote_backend,
  remote_object_key=excluded.remote_object_key,
  remote_provider_id=excluded.remote_provider_id,
  remote_etag=excluded.remote_etag,
  zotero_link_mode=excluded.zotero_link_mode,
  title=excluded.title,
  url=excluded.url,
  linked_path=excluded.linked_path,
  last_read_page=excluded.last_read_page,
  last_read_scale=excluded.last_read_scale,
  last_read_zoom_mode=excluded.last_read_zoom_mode,
  last_read_dest_y=excluded.last_read_dest_y,
  auto_crop=excluded.auto_crop,
  version=excluded.version,
  sync_state='synced',
  updated_at=excluded.updated_at{upsertGuard}",
            ("$k", key), ("$pk", Str(att, "parent_item_key") ?? ""), ("$fn", Str(att, "filename") ?? ""),
            ("$ct", Str(att, "content_type") ?? "application/pdf"), ("$rp", rel), ("$sh", Str(att, "sha256")),
            ("$sz", LongOpt(att, "size_bytes")), ("$pc", IntOpt(att, "page_count")), ("$ls", existsLocally ? "present" : "missing"),
            ("$rb", Str(att, "remote_backend")), ("$rk", Str(att, "remote_object_key")),
            ("$rp2", Str(att, "remote_provider_id")), ("$re", Str(att, "remote_etag")),
            ("$lm", Str(att, "zotero_link_mode") ?? "linked_url"), ("$ti", Str(att, "title")),
            ("$ur", Str(att, "url")), ("$lp", Str(att, "linked_path")),
            ("$lrp", IntOpt(att, "last_read_page")), ("$lrs", DblOpt(att, "last_read_scale")),
            ("$lrz", Str(att, "last_read_zoom_mode")), ("$lrd", DblOpt(att, "last_read_dest_y")),
            ("$ac", BoolIntOpt(att, "auto_crop")), ("$v", LongVal(att, "seq", 0)), ("$ua", LongVal(att, "updated_at", VaultDatabase.NowMs())));

        if (affected > 0
            && renamedPriorRelPaths is not null
            && !string.IsNullOrWhiteSpace(priorRelPath)
            && !string.Equals(priorRelPath, rel, StringComparison.Ordinal)
            && (forceOverwrite || !string.Equals(priorLocalState, "dirty", StringComparison.Ordinal)))
        {
            renamedPriorRelPaths.Add(priorRelPath);
        }

        return affected;
    }

    private static bool IsAttachmentRelPathReferenced(SqliteTransaction tx, string relPath)
    {
        using var cmd = tx.Connection!.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = "SELECT 1 FROM attachments WHERE LOWER(rel_path) = LOWER($rp) LIMIT 1";
        cmd.Parameters.AddWithValue("$rp", relPath);
        return cmd.ExecuteScalar() is not null;
    }

    private static int ApplyNoteRow(SqliteTransaction tx, JsonElement note, bool forceOverwrite, HashSet<string> dirtyFts)
    {
        var key = note.GetProperty("zotero_key").GetString()!;
        var pk = Str(note, "parent_item_key") ?? "";
        var guard = forceOverwrite ? "" : " AND sync_state NOT IN ('dirty', 'local', 'conflict')";
        var upsertGuard = forceOverwrite ? "" : " WHERE notes.sync_state NOT IN ('dirty', 'local', 'conflict')";
        int affected;
        if (IsDeleted(note))
        {
            affected = Exec(tx, $"DELETE FROM notes WHERE zotero_key = $k{guard}", ("$k", key));
        }
        else
        {
            affected = Exec(tx, $@"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state, updated_at)
SELECT $k, $pk, $ti, $md, $hr, $v, 'synced', $ua
WHERE EXISTS (SELECT 1 FROM items WHERE zotero_key = $pk)
ON CONFLICT(zotero_key) DO UPDATE SET
  parent_item_key=excluded.parent_item_key,
  title=excluded.title,
  markdown=excluded.markdown,
  html_raw=excluded.html_raw,
  version=excluded.version,
  sync_state='synced',
  updated_at=excluded.updated_at{upsertGuard}",
                ("$k", key), ("$pk", pk), ("$ti", Str(note, "title")), ("$md", Str(note, "markdown") ?? ""),
                ("$hr", Str(note, "html_raw")), ("$v", LongVal(note, "seq", 0)), ("$ua", LongVal(note, "updated_at", VaultDatabase.NowMs())));
        }
        if (affected > 0 && !string.IsNullOrEmpty(pk)) dirtyFts.Add(pk);
        return affected;
    }

    private static int ApplyAnnotationRow(SqliteTransaction tx, JsonElement ann, bool forceOverwrite, HashSet<string> dirtyFts)
    {
        var key = ann.GetProperty("zotero_key").GetString()!;
        var pk = Str(ann, "parent_item_key") ?? "";
        var guard = forceOverwrite ? "" : " AND sync_state NOT IN ('dirty', 'local', 'conflict')";
        var upsertGuard = forceOverwrite ? "" : " WHERE annotations.sync_state NOT IN ('dirty', 'local', 'conflict')";
        int affected;
        if (IsDeleted(ann))
        {
            affected = Exec(tx, $"DELETE FROM annotations WHERE zotero_key = $k{guard}", ("$k", key));
        }
        else
        {
            affected = Exec(tx, $@"
INSERT INTO annotations (zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment, position_json, sort_index, version, sync_state, updated_at)
SELECT $k, $ak, $pk, $ty, $co, $pi, $tx, $cm, $po, $si, $v, 'synced', $ua
WHERE EXISTS (SELECT 1 FROM attachments WHERE zotero_key = $ak) AND EXISTS (SELECT 1 FROM items WHERE zotero_key = $pk)
ON CONFLICT(zotero_key) DO UPDATE SET
  attachment_key=excluded.attachment_key,
  parent_item_key=excluded.parent_item_key,
  annotation_type=excluded.annotation_type,
  color=excluded.color,
  page_index=excluded.page_index,
  text=excluded.text,
  comment=excluded.comment,
  position_json=excluded.position_json,
  sort_index=excluded.sort_index,
  version=excluded.version,
  sync_state='synced',
  updated_at=excluded.updated_at{upsertGuard}",
                ("$k", key), ("$ak", Str(ann, "attachment_key") ?? ""), ("$pk", pk),
                ("$ty", Str(ann, "annotation_type") ?? "highlight"), ("$co", Str(ann, "color") ?? "#ffd400"),
                ("$pi", ann.TryGetProperty("page_index", out var pi) && pi.ValueKind == JsonValueKind.Number ? pi.GetInt32() : 0),
                ("$tx", Str(ann, "text")), ("$cm", Str(ann, "comment")), ("$po", Raw(ann, "position_json", "{}")),
                ("$si", Str(ann, "sort_index")), ("$v", LongVal(ann, "seq", 0)), ("$ua", LongVal(ann, "updated_at", VaultDatabase.NowMs())));
        }
        if (affected > 0 && !string.IsNullOrEmpty(pk)) dirtyFts.Add(pk);
        return affected;
    }

    private static bool IsRowGuarded(SqliteTransaction tx, string table, string key)
    {
        using var cmd = tx.Connection!.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = $"SELECT 1 FROM {table} WHERE zotero_key = $k AND sync_state IN ('dirty', 'local', 'conflict') LIMIT 1";
        cmd.Parameters.AddWithValue("$k", key);
        return cmd.ExecuteScalar() is not null;
    }

    private async Task<int> PushDirtyAsync(
        string endpoint,
        Func<bool, Task<string>> tokenProvider,
        bool allowRetryOn401,
        string deviceId,
        CancellationToken ct,
        bool forceAll = false,
        bool dryRun = false)
    {
        var muts = new List<(object Mutation, (string Entity, string Key)? OutboxDeleteKey)>();
        var pushedUpdatedAt = new Dictionary<(string Entity, string Key), long>();
        var pushedPayloads = new Dictionary<(string Entity, string Key), string>();
        var pushedOutboxDeletes = new Dictionary<(string Entity, string Key), List<long>>();
        var dirtyFilter = forceAll ? "" : "WHERE sync_state IN ('dirty', 'local') ";

        lock (_db.SyncRoot)
        {
            // 1. Collections
            using (var cmd = _db.Connection.CreateCommand())
            {
                cmd.CommandText = $"SELECT zotero_key, parent_key, name, version, updated_at FROM collections {dirtyFilter}ORDER BY zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var key = r.GetString(0);
                    var updatedAt = r.GetInt64(4);
                    var payload = new
                    {
                        parent_key = r.IsDBNull(1) ? null : r.GetString(1),
                        name = r.GetString(2),
                    };
                    pushedUpdatedAt[("collections", key)] = updatedAt;
                    pushedPayloads[("collections", key)] = JsonSerializer.Serialize(payload);
                    muts.Add((new
                    {
                        entity = "collections",
                        key,
                        baseSeq = r.GetInt64(3),
                        updatedAt,
                        deletedAt = (long?)null,
                        payload,
                    }, null));
                }
            }

            // 2. Items (including collection memberships and tags)
            var dirtyItems = new List<(
                string Key,
                string ItemType,
                string Title,
                string CreatorsJson,
                int? Year,
                string? DateRaw,
                string? Venue,
                string? Doi,
                string? ArxivId,
                string? Url,
                string? Abstract,
                string? CiteKey,
                string FolderRelPath,
                string? Extra,
                string RawZoteroJson,
                bool Starred,
                string? ReadStatus,
                long? TrashedAt,
                string? CoverAnnotationKey,
                string? PrimaryAttachmentKey,
                long Version,
                long CreatedAt,
                long UpdatedAt)>();

            using (var cmd = _db.Connection.CreateCommand())
            {
                cmd.CommandText = $@"
SELECT zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url, abstract, cite_key,
       folder_rel_path, extra, raw_zotero_json, starred, read_status, trashed_at, cover_annotation_key,
       primary_attachment_key, version, created_at, updated_at
FROM items
{dirtyFilter}ORDER BY zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    dirtyItems.Add((
                        Key: r.GetString(0),
                        ItemType: r.GetString(1),
                        Title: r.GetString(2),
                        CreatorsJson: r.IsDBNull(3) ? "[]" : r.GetString(3),
                        Year: r.IsDBNull(4) ? null : r.GetInt32(4),
                        DateRaw: r.IsDBNull(5) ? null : r.GetString(5),
                        Venue: r.IsDBNull(6) ? null : r.GetString(6),
                        Doi: r.IsDBNull(7) ? null : r.GetString(7),
                        ArxivId: r.IsDBNull(8) ? null : r.GetString(8),
                        Url: r.IsDBNull(9) ? null : r.GetString(9),
                        Abstract: r.IsDBNull(10) ? null : r.GetString(10),
                        CiteKey: r.IsDBNull(11) ? null : r.GetString(11),
                        FolderRelPath: r.GetString(12),
                        Extra: r.IsDBNull(13) ? null : r.GetString(13),
                        RawZoteroJson: r.IsDBNull(14) ? "{}" : r.GetString(14),
                        Starred: !r.IsDBNull(15) && r.GetInt32(15) != 0,
                        ReadStatus: r.IsDBNull(16) ? null : r.GetString(16),
                        TrashedAt: r.IsDBNull(17) ? null : r.GetInt64(17),
                        CoverAnnotationKey: r.IsDBNull(18) ? null : r.GetString(18),
                        PrimaryAttachmentKey: r.IsDBNull(19) ? null : r.GetString(19),
                        Version: r.GetInt64(20),
                        CreatedAt: r.GetInt64(21),
                        UpdatedAt: r.GetInt64(22)));
                }
            }

            var collectionsByItem = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            var tagsByItem = new Dictionary<string, List<object>>(StringComparer.Ordinal);

            for (int offset = 0; offset < dirtyItems.Count; offset += VaultDatabase.SqliteInChunkSize)
            {
                var chunkCount = Math.Min(VaultDatabase.SqliteInChunkSize, dirtyItems.Count - offset);
                var inClause = string.Join(", ", Enumerable.Range(0, chunkCount).Select(i => $"$k{i}"));

                void BindChunkKeys(SqliteCommand cmd)
                {
                    for (int i = 0; i < chunkCount; i++)
                    {
                        cmd.Parameters.AddWithValue($"$k{i}", dirtyItems[offset + i].Key);
                    }
                }

                using (var colCmd = _db.Connection.CreateCommand())
                {
                    colCmd.CommandText = $"SELECT item_key, collection_key FROM collection_items WHERE item_key IN ({inClause}) ORDER BY item_key, collection_key";
                    BindChunkKeys(colCmd);
                    using var cr = colCmd.ExecuteReader();
                    while (cr.Read())
                    {
                        var ik = cr.GetString(0);
                        if (!collectionsByItem.TryGetValue(ik, out var list))
                        {
                            list = new List<string>();
                            collectionsByItem[ik] = list;
                        }
                        list.Add(cr.GetString(1));
                    }
                }

                using (var tagCmd = _db.Connection.CreateCommand())
                {
                    tagCmd.CommandText = $"SELECT item_key, tag_name, tag_type FROM item_tags WHERE item_key IN ({inClause}) ORDER BY item_key, tag_name";
                    BindChunkKeys(tagCmd);
                    using var tr = tagCmd.ExecuteReader();
                    while (tr.Read())
                    {
                        var ik = tr.GetString(0);
                        if (!tagsByItem.TryGetValue(ik, out var list))
                        {
                            list = new List<object>();
                            tagsByItem[ik] = list;
                        }
                        list.Add(new { name = tr.GetString(1), type = tr.GetInt32(2) });
                    }
                }
            }

            foreach (var it in dirtyItems)
            {
                IReadOnlyList<string> collectionKeys = collectionsByItem.TryGetValue(it.Key, out var ckList)
                    ? ckList
                    : Array.Empty<string>();
                IReadOnlyList<object> tags = tagsByItem.TryGetValue(it.Key, out var tagList)
                    ? tagList
                    : Array.Empty<object>();

                var payload = new
                {
                    item_type = it.ItemType,
                    title = it.Title,
                    creators_json = ParseJsonElement(it.CreatorsJson, JsonValueKind.Array, "[]"),
                    year = it.Year,
                    date_raw = it.DateRaw,
                    venue = it.Venue,
                    doi = it.Doi,
                    arxiv_id = it.ArxivId,
                    url = it.Url,
                    @abstract = it.Abstract,
                    cite_key = it.CiteKey,
                    folder_rel_path = it.FolderRelPath,
                    extra = it.Extra,
                    raw_zotero_json = ParseJsonElement(it.RawZoteroJson, JsonValueKind.Object, "{}"),
                    starred = it.Starred,
                    read_status = it.ReadStatus,
                    trashed_at = it.TrashedAt,
                    cover_annotation_key = it.CoverAnnotationKey,
                    primary_attachment_key = it.PrimaryAttachmentKey,
                    collection_keys = collectionKeys,
                    tags,
                    created_at = it.CreatedAt,
                };
                pushedUpdatedAt[("items", it.Key)] = it.UpdatedAt;
                pushedPayloads[("items", it.Key)] = JsonSerializer.Serialize(payload);
                muts.Add((new
                {
                    entity = "items",
                    key = it.Key,
                    baseSeq = it.Version,
                    updatedAt = it.UpdatedAt,
                    deletedAt = (long?)null,
                    payload,
                }, null));
            }

            // 3. Attachments
            using (var cmd = _db.Connection.CreateCommand())
            {
                cmd.CommandText = $@"
SELECT zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count,
       remote_backend, remote_object_key, remote_provider_id, remote_etag, zotero_link_mode, title, url,
       linked_path, last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop,
       version, updated_at
FROM attachments
{dirtyFilter}ORDER BY zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var key = r.GetString(0);
                    var updatedAt = r.GetInt64(22);
                    var payload = new
                    {
                        parent_item_key = r.GetString(1),
                        filename = r.GetString(2),
                        content_type = r.GetString(3),
                        rel_path = r.GetString(4),
                        sha256 = r.IsDBNull(5) ? null : r.GetString(5),
                        size_bytes = r.IsDBNull(6) ? (long?)null : r.GetInt64(6),
                        page_count = r.IsDBNull(7) ? (int?)null : r.GetInt32(7),
                        remote_backend = r.IsDBNull(8) ? null : r.GetString(8),
                        remote_object_key = r.IsDBNull(9) ? null : r.GetString(9),
                        remote_provider_id = r.IsDBNull(10) ? null : r.GetString(10),
                        remote_etag = r.IsDBNull(11) ? null : r.GetString(11),
                        zotero_link_mode = r.GetString(12),
                        title = r.IsDBNull(13) ? null : r.GetString(13),
                        url = r.IsDBNull(14) ? null : r.GetString(14),
                        linked_path = r.IsDBNull(15) ? null : r.GetString(15),
                        last_read_page = r.IsDBNull(16) ? (int?)null : r.GetInt32(16),
                        last_read_scale = r.IsDBNull(17) ? (double?)null : r.GetDouble(17),
                        last_read_zoom_mode = r.IsDBNull(18) ? null : r.GetString(18),
                        last_read_dest_y = r.IsDBNull(19) ? (double?)null : r.GetDouble(19),
                        auto_crop = r.IsDBNull(20) ? (bool?)null : r.GetInt32(20) != 0,
                    };
                    pushedUpdatedAt[("attachments", key)] = updatedAt;
                    pushedPayloads[("attachments", key)] = JsonSerializer.Serialize(payload);
                    muts.Add((new
                    {
                        entity = "attachments",
                        key,
                        baseSeq = r.GetInt64(21),
                        updatedAt,
                        deletedAt = (long?)null,
                        payload,
                    }, null));
                }
            }

            // 4. Notes
            using (var cmd = _db.Connection.CreateCommand())
            {
                cmd.CommandText = $"SELECT zotero_key, parent_item_key, title, markdown, html_raw, version, updated_at FROM notes {dirtyFilter}ORDER BY zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var key = r.GetString(0);
                    var updatedAt = r.GetInt64(6);
                    var payload = new { parent_item_key = r.GetString(1), title = r.IsDBNull(2) ? null : r.GetString(2), markdown = r.GetString(3), html_raw = r.IsDBNull(4) ? null : r.GetString(4) };
                    pushedUpdatedAt[("notes", key)] = updatedAt;
                    pushedPayloads[("notes", key)] = JsonSerializer.Serialize(payload);
                    muts.Add((new
                    {
                        entity = "notes",
                        key,
                        baseSeq = r.GetInt64(5),
                        updatedAt,
                        deletedAt = (long?)null,
                        payload,
                    }, null));
                }
            }

            // 5. Annotations
            using (var cmd = _db.Connection.CreateCommand())
            {
                cmd.CommandText = $"SELECT zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment, position_json, sort_index, version, updated_at FROM annotations {dirtyFilter}ORDER BY zotero_key";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    var key = r.GetString(0);
                    var updatedAt = r.GetInt64(11);
                    var payload = new
                    {
                        attachment_key = r.GetString(1),
                        parent_item_key = r.GetString(2),
                        annotation_type = r.GetString(3),
                        color = r.GetString(4),
                        page_index = r.GetInt32(5),
                        text = r.IsDBNull(6) ? null : r.GetString(6),
                        comment = r.IsDBNull(7) ? null : r.GetString(7),
                        position_json = ParseJsonElement(r.IsDBNull(8) ? null : r.GetString(8), null, "{}"),
                        sort_index = r.IsDBNull(9) ? null : r.GetString(9),
                    };
                    pushedUpdatedAt[("annotations", key)] = updatedAt;
                    pushedPayloads[("annotations", key)] = JsonSerializer.Serialize(payload);
                    muts.Add((new
                    {
                        entity = "annotations",
                        key,
                        baseSeq = r.GetInt64(10),
                        updatedAt,
                        deletedAt = (long?)null,
                        payload,
                    }, null));
                }
            }

            // 6. Pending deletes from sync_outbox (skip unresolved conflicts)
            var deleteTimestamps = new Dictionary<(string Entity, string Key), long>();
            var deleteOrder = new List<(string Entity, string Key)>();
            using (var cmd = _db.Connection.CreateCommand())
            {
                cmd.CommandText = "SELECT id, entity_type, entity_key, operation, created_at FROM sync_outbox WHERE (last_error IS NULL OR last_error NOT LIKE 'conflict:%') ORDER BY id";
                using var r = cmd.ExecuteReader();
                while (r.Read())
                {
                    if (r.GetString(3) != "delete") continue;
                    var pgEntity = r.GetString(1) switch
                    {
                        "collection" => "collections",
                        "item" => "items",
                        "attachment" => "attachments",
                        "note" => "notes",
                        "annotation" => "annotations",
                        _ => null,
                    };
                    if (pgEntity is null) continue;
                    var outboxId = r.GetInt64(0);
                    var entityKey = r.GetString(2);
                    var t = r.GetInt64(4);
                    var pair = (pgEntity, entityKey);
                    if (!pushedOutboxDeletes.TryGetValue(pair, out var ids))
                    {
                        ids = new List<long>();
                        pushedOutboxDeletes[pair] = ids;
                        deleteOrder.Add(pair);
                        deleteTimestamps[pair] = t;
                    }
                    else if (t > deleteTimestamps[pair])
                    {
                        deleteTimestamps[pair] = t;
                    }
                    ids.Add(outboxId);
                }
            }

            var now = VaultDatabase.NowMs();
            foreach (var pair in deleteOrder)
            {
                var t = Math.Max(deleteTimestamps[pair], now);
                muts.Add((new { entity = pair.Entity, key = pair.Key, baseSeq = 0L, updatedAt = t, deletedAt = t, payload = new { } }, pair));
            }
        }

        if (muts.Count == 0) return 0;
        if (dryRun) return muts.Count;

        int count = 0;
        for (int offset = 0; offset < muts.Count; offset += DefaultPushBatchSize)
        {
            ct.ThrowIfCancellationRequested();
            var chunkSize = Math.Min(DefaultPushBatchSize, muts.Count - offset);
            var chunkMuts = new List<object>(chunkSize);
            HashSet<(string Entity, string Key)>? chunkDeleteKeys = null;
            for (int i = offset; i < offset + chunkSize; i++)
            {
                chunkMuts.Add(muts[i].Mutation);
                if (muts[i].OutboxDeleteKey is { } delKey)
                {
                    chunkDeleteKeys ??= new HashSet<(string Entity, string Key)>();
                    chunkDeleteKeys.Add(delKey);
                }
            }

            var res = await PostRpcAsync(endpoint, tokenProvider, allowRetryOn401, "rpc/sync_push", new { p_device_id = deviceId, p_mutations = chunkMuts }, ct);

            lock (_db.SyncRoot)
            {
                using var tx = _db.Connection.BeginTransaction();
                if (res.TryGetProperty("applied", out var applied) && applied.ValueKind == JsonValueKind.Array)
                {
                    foreach (var a in applied.EnumerateArray())
                    {
                        count++;
                        var entity = a.GetProperty("entity").GetString();
                        var key = a.GetProperty("key").GetString();
                        if (string.IsNullOrEmpty(entity) || string.IsNullOrEmpty(key)) continue;

                        if (entity is "collections" or "items" or "attachments" or "notes" or "annotations"
                            && pushedUpdatedAt.TryGetValue((entity, key), out var expectedUpdatedAt))
                        {
                            Exec(tx, $"UPDATE {entity} SET sync_state = 'synced', version = $v WHERE zotero_key = $k AND updated_at = $ua",
                                ("$v", a.GetProperty("seq").GetInt64()), ("$k", key), ("$ua", expectedUpdatedAt));
                        }

                        if (chunkDeleteKeys is not null
                            && chunkDeleteKeys.Contains((entity, key))
                            && pushedOutboxDeletes.Remove((entity, key), out var outboxIds))
                        {
                            foreach (var id in outboxIds)
                            {
                                Exec(tx, "DELETE FROM sync_outbox WHERE id = $id", ("$id", id));
                            }
                        }
                    }
                }
                if (res.TryGetProperty("conflicts", out var conflicts) && conflicts.ValueKind == JsonValueKind.Array)
                {
                    var now = VaultDatabase.NowMs();
                    foreach (var c in conflicts.EnumerateArray())
                    {
                        var entity = Str(c, "entity");
                        var key = Str(c, "key");
                        if (string.IsNullOrEmpty(entity) || string.IsNullOrEmpty(key)) continue;

                        var singularType = SingularEntityType(entity);
                        if (singularType is null) continue;

                        var reason = Str(c, "reason") ?? "stale_update";
                        var hasServerRow = c.TryGetProperty("serverRow", out var serverRowEl)
                            && serverRowEl.ValueKind == JsonValueKind.Object;
                        var conflictPayload = hasServerRow
                            ? JsonSerializer.Serialize(new { reason, serverRow = serverRowEl })
                            : JsonSerializer.Serialize(new { reason });
                        var lastError = "conflict:" + conflictPayload;

                        if (chunkDeleteKeys is not null
                            && chunkDeleteKeys.Contains((entity, key))
                            && pushedOutboxDeletes.Remove((entity, key), out var outboxIds))
                        {
                            foreach (var id in outboxIds)
                            {
                                Exec(tx, "UPDATE sync_outbox SET attempts = attempts + 1, last_error = $err WHERE id = $id",
                                    ("$err", lastError), ("$id", id));
                            }
                            continue;
                        }

                        var localPayload = pushedPayloads.TryGetValue((entity, key), out var lp) ? lp : "{}";

                        long? existingConflictId = null;
                        using (var findCmd = tx.Connection!.CreateCommand())
                        {
                            findCmd.Transaction = tx;
                            findCmd.CommandText = @"
SELECT id FROM sync_outbox
WHERE entity_type = $et AND entity_key = $ek AND operation = 'upsert' AND last_error LIKE 'conflict:%'
ORDER BY id ASC LIMIT 1";
                            findCmd.Parameters.AddWithValue("$et", singularType);
                            findCmd.Parameters.AddWithValue("$ek", key);
                            var found = findCmd.ExecuteScalar();
                            if (found is not null && found != DBNull.Value)
                            {
                                existingConflictId = Convert.ToInt64(found);
                            }
                        }

                        if (existingConflictId.HasValue)
                        {
                            Exec(tx, @"
UPDATE sync_outbox
SET payload_json = $p, attempts = attempts + 1, last_error = $err, created_at = $t
WHERE id = $id",
                                ("$p", localPayload), ("$err", lastError), ("$t", now), ("$id", existingConflictId.Value));
                        }
                        else
                        {
                            var writeToken = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
                            Exec(tx, @"
INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, attempts, last_error, created_at)
VALUES ($et, $ek, 'upsert', $wt, $p, 1, $err, $t)",
                                ("$et", singularType), ("$ek", key), ("$wt", writeToken), ("$p", localPayload), ("$err", lastError), ("$t", now));
                        }

                        if (pushedUpdatedAt.TryGetValue((entity, key), out var expectedUpdatedAt))
                        {
                            Exec(tx, $"UPDATE {entity} SET sync_state = 'conflict' WHERE zotero_key = $k AND updated_at = $ua",
                                ("$k", key), ("$ua", expectedUpdatedAt));
                        }
                    }
                }
                tx.Commit();
            }
        }
        return count;
    }

    public static Uri ValidateEndpointUri(string endpoint)
    {
        if (string.IsNullOrWhiteSpace(endpoint) || !Uri.TryCreate(endpoint.Trim(), UriKind.Absolute, out var uri))
        {
            throw new ArgumentException($"Invalid PostgreSQL sync endpoint URL: '{endpoint}'.", nameof(endpoint));
        }

        if (!string.IsNullOrEmpty(uri.UserInfo))
        {
            throw new InvalidOperationException("PostgreSQL sync endpoint URL must not contain embedded credentials.");
        }

        if (string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return uri;
        }

        if (string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && IsAllowedLocalDevHost(uri.Host))
        {
            return uri;
        }

        throw new InvalidOperationException(
            $"PostgreSQL sync endpoint must use HTTPS (only http://localhost and http://127.0.0.1 are allowed for local development): '{endpoint}'.");
    }

    private static bool IsAllowedLocalDevHost(string host) =>
        string.Equals(host, "localhost", StringComparison.OrdinalIgnoreCase)
        || string.Equals(host, "127.0.0.1", StringComparison.Ordinal);

    private static string? SingularEntityType(string pgEntity) => pgEntity switch
    {
        "collections" => "collection",
        "items" => "item",
        "attachments" => "attachment",
        "notes" => "note",
        "annotations" => "annotation",
        _ => null,
    };

    private async Task<JsonElement> PostRpcAsync(string endpoint, Func<bool, Task<string>> tokenProvider, bool allowRetryOn401, string path, object body, CancellationToken ct)
    {
        var validatedEndpoint = ValidateEndpointUri(endpoint);
        var url = validatedEndpoint.ToString().TrimEnd('/') + "/" + path;
        var payloadJson = JsonSerializer.Serialize(body);
        var (status, text) = await SendAuthorizedAsync(url, await tokenProvider(false), payloadJson, ct);
        if (status == System.Net.HttpStatusCode.Unauthorized && allowRetryOn401)
            (status, text) = await SendAuthorizedAsync(url, await tokenProvider(true), payloadJson, ct);
        if ((int)status < 200 || (int)status > 299)
            throw new InvalidOperationException($"PostgreSQL sync HTTP {(int)status}: {text}");
        using var doc = JsonDocument.Parse(text);
        return doc.RootElement.Clone();
    }

    private async Task<(System.Net.HttpStatusCode status, string text)> SendAuthorizedAsync(string url, string jwt, string payloadJson, CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Content = new StringContent(payloadJson, Encoding.UTF8, "application/json"),
        };
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", jwt.Trim());
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        using var resp = await _http.SendAsync(req, ct);
        return (resp.StatusCode, await resp.Content.ReadAsStringAsync(ct));
    }

    private static int Exec(SqliteTransaction tx, string sql, params (string name, object? value)[] args)
    {
        using var cmd = tx.Connection!.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = sql;
        foreach (var (name, value) in args) cmd.Parameters.AddWithValue(name, value ?? DBNull.Value);
        return cmd.ExecuteNonQuery();
    }

    private static JsonElement ParseJsonElement(string? raw, JsonValueKind? expectedKind, string fallbackJson)
    {
        if (!string.IsNullOrWhiteSpace(raw))
        {
            try
            {
                using var doc = JsonDocument.Parse(raw);
                if (expectedKind is null
                    ? doc.RootElement.ValueKind != JsonValueKind.Null && doc.RootElement.ValueKind != JsonValueKind.Undefined
                    : doc.RootElement.ValueKind == expectedKind.Value)
                {
                    return doc.RootElement.Clone();
                }
            }
            catch (JsonException) { }
        }
        using var fallbackDoc = JsonDocument.Parse(fallbackJson);
        return fallbackDoc.RootElement.Clone();
    }

    private static bool IsDeleted(JsonElement el) => el.TryGetProperty("deleted_at", out var d) && d.ValueKind == JsonValueKind.Number;
    private static string? Str(JsonElement el, string name) => el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    private static string Raw(JsonElement el, string name, string fallback) => el.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null ? v.GetRawText() : fallback;
    private static object? IntOpt(JsonElement el, string name) => el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetInt32() : null;
    private static object? LongOpt(JsonElement el, string name) => el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetInt64() : null;
    private static long LongVal(JsonElement el, string name, long fallback) => el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetInt64() : fallback;
    private static object? DblOpt(JsonElement el, string name) => el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetDouble() : null;
    private static object? BoolIntOpt(JsonElement el, string name) => el.TryGetProperty(name, out var v) && (v.ValueKind == JsonValueKind.True || v.ValueKind == JsonValueKind.False) ? (v.GetBoolean() ? 1 : 0) : null;
}
