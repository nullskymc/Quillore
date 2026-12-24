using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace Quillore.Windows.Core;

/// <summary>
/// Stages rows across all pages of a PostgreSQL <c>rpc/sync_pull</c> response,
/// deduplicating by <c>(entity, zotero_key)</c> so only the latest sequence version
/// of each entity is applied. Stays in memory for small pulls and spills to a
/// disposable temporary SQLite database when the staged row count exceeds the
/// configured threshold so memory usage remains bounded for large libraries.
/// </summary>
internal sealed class PullStageStore : IDisposable
{
    private static readonly string[] EntityNames =
    {
        "collections",
        "items",
        "attachments",
        "notes",
        "annotations",
    };

    private readonly record struct StagedRow(
        string Key,
        long Seq,
        bool IsDeleted,
        string? ParentKey,
        string? RelPath,
        JsonElement Row);

    private readonly int _spillThreshold;
    private readonly Dictionary<string, Dictionary<string, StagedRow>> _inMemory;
    private int _inMemoryCount;
    private SqliteConnection? _spillConn;
    private string? _spillPath;
    private bool _disposed;

    public PullStageStore(int spillThreshold = PostgresSyncClient.DefaultPullStageSpillThreshold)
    {
        _spillThreshold = Math.Max(0, spillThreshold);
        _inMemory = new Dictionary<string, Dictionary<string, StagedRow>>(EntityNames.Length, StringComparer.Ordinal);
        foreach (var entity in EntityNames)
        {
            _inMemory[entity] = new Dictionary<string, StagedRow>(StringComparer.Ordinal);
        }
    }

    public bool HasSpilledToDisk => _spillConn is not null;

    public string? SpillFilePath => _spillPath;

    public void StagePage(JsonElement changes)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (changes.ValueKind != JsonValueKind.Object) return;

        if (_spillConn is not null)
        {
            StagePageToDisk(changes);
            return;
        }

        foreach (var entity in EntityNames)
        {
            if (!changes.TryGetProperty(entity, out var arr) || arr.ValueKind != JsonValueKind.Array)
            {
                continue;
            }

            var bucket = _inMemory[entity];
            foreach (var el in arr.EnumerateArray())
            {
                if (!TryExtractRowMetadata(entity, el, out var key, out var seq, out var isDeleted, out var parentKey, out var relPath))
                {
                    continue;
                }

                if (bucket.TryGetValue(key, out var existing))
                {
                    if (seq >= existing.Seq)
                    {
                        bucket[key] = new StagedRow(key, seq, isDeleted, parentKey, relPath, el.Clone());
                    }
                }
                else
                {
                    bucket[key] = new StagedRow(key, seq, isDeleted, parentKey, relPath, el.Clone());
                    _inMemoryCount++;
                }
            }
        }

        if (_inMemoryCount > _spillThreshold)
        {
            SpillToDisk();
        }
    }

    public IEnumerable<string> GetNonDeletedAttachmentRelPaths()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (_spillConn is null)
        {
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var row in _inMemory["attachments"].Values)
            {
                if (row.IsDeleted || string.IsNullOrEmpty(row.RelPath)) continue;
                if (seen.Add(row.RelPath))
                {
                    yield return row.RelPath;
                }
            }
            yield break;
        }

        using var cmd = _spillConn.CreateCommand();
        cmd.CommandText = @"
SELECT DISTINCT rel_path
FROM staged_rows
WHERE entity = 'attachments' AND is_deleted = 0 AND rel_path IS NOT NULL AND rel_path != ''";
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            var rel = reader.GetString(0);
            if (!string.IsNullOrEmpty(rel))
            {
                yield return rel;
            }
        }
    }

    public void ForEachCollectionUpsertParentFirst(Action<JsonElement> action)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (_spillConn is null)
        {
            var upserts = _inMemory["collections"].Values
                .Where(r => !r.IsDeleted)
                .OrderBy(r => r.Seq)
                .ThenBy(r => r.Key, StringComparer.Ordinal)
                .ToList();

            if (upserts.Count == 0) return;

            var byKey = new Dictionary<string, StagedRow>(upserts.Count, StringComparer.Ordinal);
            foreach (var col in upserts)
            {
                byKey[col.Key] = col;
            }

            foreach (var key in ComputeParentFirstOrder(upserts.Select(c => (c.Key, c.ParentKey)).ToList()))
            {
                if (byKey.TryGetValue(key, out var col))
                {
                    action(col.Row);
                }
            }
            return;
        }

        var keyParentPairs = new List<(string Key, string? ParentKey)>();
        using (var listCmd = _spillConn.CreateCommand())
        {
            listCmd.CommandText = @"
SELECT zotero_key, parent_key
FROM staged_rows
WHERE entity = 'collections' AND is_deleted = 0
ORDER BY seq ASC, zotero_key ASC";
            using var reader = listCmd.ExecuteReader();
            while (reader.Read())
            {
                keyParentPairs.Add((reader.GetString(0), reader.IsDBNull(1) ? null : reader.GetString(1)));
            }
        }

        if (keyParentPairs.Count == 0) return;

        var orderedKeys = ComputeParentFirstOrder(keyParentPairs);
        using var fetchCmd = _spillConn.CreateCommand();
        fetchCmd.CommandText = "SELECT row_json FROM staged_rows WHERE entity = 'collections' AND zotero_key = $k";
        var keyParam = fetchCmd.Parameters.Add("$k", SqliteType.Text);
        fetchCmd.Prepare();

        foreach (var key in orderedKeys)
        {
            keyParam.Value = key;
            var rawJson = fetchCmd.ExecuteScalar() as string;
            if (string.IsNullOrEmpty(rawJson)) continue;
            using var doc = JsonDocument.Parse(rawJson);
            action(doc.RootElement);
        }
    }

    public void ForEachEntity(string entity, bool isDeleted, Action<JsonElement> action)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (_spillConn is null)
        {
            if (!_inMemory.TryGetValue(entity, out var bucket) || bucket.Count == 0) return;

            var ordered = bucket.Values
                .Where(r => r.IsDeleted == isDeleted)
                .OrderBy(r => r.Seq)
                .ThenBy(r => r.Key, StringComparer.Ordinal);

            foreach (var row in ordered)
            {
                action(row.Row);
            }
            return;
        }

        using var cmd = _spillConn.CreateCommand();
        cmd.CommandText = @"
SELECT row_json
FROM staged_rows
WHERE entity = $e AND is_deleted = $d
ORDER BY seq ASC, zotero_key ASC";
        cmd.Parameters.AddWithValue("$e", entity);
        cmd.Parameters.AddWithValue("$d", isDeleted ? 1 : 0);

        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            var rawJson = reader.GetString(0);
            using var doc = JsonDocument.Parse(rawJson);
            action(doc.RootElement);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        foreach (var bucket in _inMemory.Values)
        {
            bucket.Clear();
        }
        _inMemoryCount = 0;

        if (_spillConn is not null)
        {
            try { _spillConn.Dispose(); } catch { }
            _spillConn = null;
        }

        if (!string.IsNullOrEmpty(_spillPath))
        {
            TryDeleteFile(_spillPath);
            TryDeleteFile(_spillPath + "-journal");
            TryDeleteFile(_spillPath + "-wal");
            TryDeleteFile(_spillPath + "-shm");
        }
    }

    private void SpillToDisk()
    {
        var path = Path.Combine(Path.GetTempPath(), $"quillore-pull-stage-{Guid.NewGuid():N}.sqlite");
        var cs = new SqliteConnectionStringBuilder
        {
            DataSource = path,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Pooling = false,
        }.ToString();

        var conn = new SqliteConnection(cs);
        try
        {
            conn.Open();
            using (var initCmd = conn.CreateCommand())
            {
                initCmd.CommandText = @"
PRAGMA journal_mode = OFF;
PRAGMA synchronous = OFF;
PRAGMA temp_store = FILE;

CREATE TABLE staged_rows (
    entity TEXT NOT NULL,
    zotero_key TEXT NOT NULL,
    seq INTEGER NOT NULL,
    is_deleted INTEGER NOT NULL,
    parent_key TEXT,
    rel_path TEXT,
    row_json TEXT NOT NULL,
    PRIMARY KEY (entity, zotero_key)
);

CREATE INDEX idx_staged_entity_del ON staged_rows (entity, is_deleted, seq, zotero_key);";
                initCmd.ExecuteNonQuery();
            }

            using (var tx = conn.BeginTransaction())
            using (var cmd = CreateUpsertCommand(conn, tx, out var pEntity, out var pKey, out var pSeq, out var pDel, out var pParent, out var pRel, out var pJson))
            {
                foreach (var (entity, bucket) in _inMemory)
                {
                    foreach (var row in bucket.Values)
                    {
                        pEntity.Value = entity;
                        pKey.Value = row.Key;
                        pSeq.Value = row.Seq;
                        pDel.Value = row.IsDeleted ? 1 : 0;
                        pParent.Value = (object?)row.ParentKey ?? DBNull.Value;
                        pRel.Value = (object?)row.RelPath ?? DBNull.Value;
                        pJson.Value = row.Row.GetRawText();
                        cmd.ExecuteNonQuery();
                    }
                    bucket.Clear();
                }
                tx.Commit();
            }

            _inMemoryCount = 0;
            _spillConn = conn;
            _spillPath = path;
        }
        catch
        {
            try { conn.Dispose(); } catch { }
            TryDeleteFile(path);
            throw;
        }
    }

    private void StagePageToDisk(JsonElement changes)
    {
        using var tx = _spillConn!.BeginTransaction();
        using var cmd = CreateUpsertCommand(_spillConn, tx, out var pEntity, out var pKey, out var pSeq, out var pDel, out var pParent, out var pRel, out var pJson);

        foreach (var entity in EntityNames)
        {
            if (!changes.TryGetProperty(entity, out var arr) || arr.ValueKind != JsonValueKind.Array)
            {
                continue;
            }

            foreach (var el in arr.EnumerateArray())
            {
                if (!TryExtractRowMetadata(entity, el, out var key, out var seq, out var isDeleted, out var parentKey, out var relPath))
                {
                    continue;
                }

                pEntity.Value = entity;
                pKey.Value = key;
                pSeq.Value = seq;
                pDel.Value = isDeleted ? 1 : 0;
                pParent.Value = (object?)parentKey ?? DBNull.Value;
                pRel.Value = (object?)relPath ?? DBNull.Value;
                pJson.Value = el.GetRawText();
                cmd.ExecuteNonQuery();
            }
        }

        tx.Commit();
    }

    private static SqliteCommand CreateUpsertCommand(
        SqliteConnection conn,
        SqliteTransaction tx,
        out SqliteParameter pEntity,
        out SqliteParameter pKey,
        out SqliteParameter pSeq,
        out SqliteParameter pDel,
        out SqliteParameter pParent,
        out SqliteParameter pRel,
        out SqliteParameter pJson)
    {
        var cmd = conn.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = @"
INSERT INTO staged_rows (entity, zotero_key, seq, is_deleted, parent_key, rel_path, row_json)
VALUES ($e, $k, $s, $d, $p, $rp, $j)
ON CONFLICT(entity, zotero_key) DO UPDATE SET
    seq = excluded.seq,
    is_deleted = excluded.is_deleted,
    parent_key = excluded.parent_key,
    rel_path = excluded.rel_path,
    row_json = excluded.row_json
WHERE excluded.seq >= staged_rows.seq";
        pEntity = cmd.Parameters.Add("$e", SqliteType.Text);
        pKey = cmd.Parameters.Add("$k", SqliteType.Text);
        pSeq = cmd.Parameters.Add("$s", SqliteType.Integer);
        pDel = cmd.Parameters.Add("$d", SqliteType.Integer);
        pParent = cmd.Parameters.Add("$p", SqliteType.Text);
        pRel = cmd.Parameters.Add("$rp", SqliteType.Text);
        pJson = cmd.Parameters.Add("$j", SqliteType.Text);
        cmd.Prepare();
        return cmd;
    }

    private static bool TryExtractRowMetadata(
        string entity,
        JsonElement el,
        out string key,
        out long seq,
        out bool isDeleted,
        out string? parentKey,
        out string? relPath)
    {
        key = "";
        seq = 0;
        isDeleted = false;
        parentKey = null;
        relPath = null;

        if (el.ValueKind != JsonValueKind.Object
            || !el.TryGetProperty("zotero_key", out var zk)
            || zk.ValueKind != JsonValueKind.String)
        {
            return false;
        }

        var keyStr = zk.GetString();
        if (string.IsNullOrEmpty(keyStr)) return false;

        key = keyStr;
        seq = el.TryGetProperty("seq", out var sv) && sv.ValueKind == JsonValueKind.Number ? sv.GetInt64() : 0;
        isDeleted = el.TryGetProperty("deleted_at", out var dv) && dv.ValueKind == JsonValueKind.Number;

        if (entity == "collections"
            && el.TryGetProperty("parent_key", out var pk)
            && pk.ValueKind == JsonValueKind.String)
        {
            parentKey = pk.GetString();
        }
        else if (entity == "attachments"
            && el.TryGetProperty("rel_path", out var rp)
            && rp.ValueKind == JsonValueKind.String)
        {
            relPath = rp.GetString();
        }

        return true;
    }

    private static List<string> ComputeParentFirstOrder(List<(string Key, string? ParentKey)> rows)
    {
        if (rows.Count <= 1) return rows.Select(r => r.Key).ToList();

        var parentByKey = new Dictionary<string, string?>(rows.Count, StringComparer.Ordinal);
        foreach (var (key, parentKey) in rows)
        {
            parentByKey[key] = parentKey;
        }

        var ordered = new List<string>(rows.Count);
        var visited = new HashSet<string>(StringComparer.Ordinal);
        var visiting = new HashSet<string>(StringComparer.Ordinal);

        void Visit(string key)
        {
            if (visited.Contains(key) || visiting.Contains(key)) return;
            if (!parentByKey.TryGetValue(key, out var parentKey)) return;
            visiting.Add(key);
            if (!string.IsNullOrEmpty(parentKey) && parentByKey.ContainsKey(parentKey))
            {
                Visit(parentKey);
            }
            visiting.Remove(key);
            visited.Add(key);
            ordered.Add(key);
        }

        foreach (var (key, _) in rows)
        {
            Visit(key);
        }

        return ordered;
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch
        {
        }
    }
}
