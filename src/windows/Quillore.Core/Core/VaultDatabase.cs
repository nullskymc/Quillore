using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Core;

/// <summary>
/// In-process SQLite (WAL + FTS5) vault store matching Packages/QuilloreCore/Storage/DatabaseStore.swift.
/// Replaces the removed Rust app-server / Named Pipe layer on Windows.
/// </summary>
public sealed class VaultDatabase : IDisposable
{
    public string VaultRoot { get; }
    public string DbPath { get; }
    private readonly SqliteConnection _conn;
    private readonly string _readConnectionString;
    private readonly object _lock = new();
    private readonly object _versionLock = new();
    private SqliteConnection? _versionConn;
    private long _localWriteGeneration;
    private volatile bool _disposed;

    public VaultDatabase(string vaultRoot)
    {
        VaultRoot = Path.GetFullPath(vaultRoot);
        var metaDir = Path.Combine(VaultRoot, ".quillore");
        Directory.CreateDirectory(metaDir);
        DbPath = Path.Combine(metaDir, "library.sqlite");

        var writeCs = new SqliteConnectionStringBuilder
        {
            DataSource = DbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        _readConnectionString = new SqliteConnectionStringBuilder
        {
            DataSource = DbPath,
            Mode = SqliteOpenMode.ReadOnly,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        _conn = new SqliteConnection(writeCs);
        _conn.Open();
        if (_conn.Handle is not null)
        {
            SQLitePCL.raw.sqlite3_commit_hook(_conn.Handle, OnSqliteCommit, null);
        }
        ApplySchema();
    }

    private int OnSqliteCommit(object userData)
    {
        Interlocked.Increment(ref _localWriteGeneration);
        return 0;
    }

    internal void IncrementWriteGeneration() =>
        Interlocked.Increment(ref _localWriteGeneration);

    public SqliteConnection OpenReadConnection()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        var conn = new SqliteConnection(_readConnectionString);
        try
        {
            conn.Open();
            using var pragma = conn.CreateCommand();
            pragma.CommandText = "PRAGMA query_only = ON; PRAGMA busy_timeout = 5000;";
            pragma.ExecuteNonQuery();
            return conn;
        }
        catch
        {
            conn.Dispose();
            throw;
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        lock (_versionLock)
        {
            if (_versionConn is not null)
            {
                _versionConn.Dispose();
                _versionConn = null;
            }
        }

        lock (_lock)
        {
            if (_conn.Handle is not null)
            {
                SQLitePCL.raw.sqlite3_commit_hook(_conn.Handle, null, null);
            }
            _conn.Dispose();
            SqliteConnection.ClearPool(_conn);
        }

        using var readPoolProbe = new SqliteConnection(_readConnectionString);
        SqliteConnection.ClearPool(readPoolProbe);
    }

    public string ResolveSafePath(string relPath)
    {
        if (string.IsNullOrWhiteSpace(relPath))
        {
            throw new UnauthorizedAccessException("Path cannot be empty.");
        }

        if (relPath.StartsWith(@"\\", StringComparison.Ordinal)
            || relPath.StartsWith("//", StringComparison.Ordinal)
            || (relPath.Length >= 2 && relPath[1] == ':' && char.IsAsciiLetter(relPath[0])))
        {
            throw new UnauthorizedAccessException($"Absolute path escapes vault root: {relPath}");
        }

        var normalized = relPath
            .Replace('\\', Path.DirectorySeparatorChar)
            .Replace('/', Path.DirectorySeparatorChar)
            .TrimStart(Path.DirectorySeparatorChar);
        var full = Path.GetFullPath(Path.Combine(VaultRoot, normalized));
        var rootWithSep = Path.EndsInDirectorySeparator(VaultRoot)
            ? VaultRoot
            : VaultRoot + Path.DirectorySeparatorChar;
        if (!full.StartsWith(rootWithSep, StringComparison.OrdinalIgnoreCase))
        {
            throw new UnauthorizedAccessException($"Path escapes vault root: {relPath}");
        }
        return full;
    }

    public string ResolveSafeFigurePath(string? annKey) =>
        WebViewAssetPolicy.ResolveSafeFigurePath(VaultRoot, annKey);

    private const int CurrentSchemaVersion = 1;

    private void ApplySchema()
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS sync_state (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_outbox (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_type TEXT NOT NULL,
    entity_key TEXT NOT NULL,
    operation TEXT NOT NULL,
    write_token TEXT NOT NULL,
    payload_json TEXT,
    attempts INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS collections (
    zotero_key TEXT PRIMARY KEY,
    parent_key TEXT REFERENCES collections(zotero_key) ON DELETE SET NULL,
    name TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS items (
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

CREATE TABLE IF NOT EXISTS collection_items (
    collection_key TEXT NOT NULL REFERENCES collections(zotero_key) ON DELETE CASCADE,
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    PRIMARY KEY (collection_key, item_key)
);

CREATE TABLE IF NOT EXISTS tags (
    name TEXT PRIMARY KEY
);

CREATE TABLE IF NOT EXISTS item_tags (
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    tag_name TEXT NOT NULL REFERENCES tags(name) ON DELETE CASCADE,
    tag_type INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (item_key, tag_name)
);

CREATE TABLE IF NOT EXISTS attachments (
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
    title TEXT,
    url TEXT,
    linked_path TEXT,
    last_read_page INTEGER,
    last_read_scale REAL,
    last_read_zoom_mode TEXT,
    last_read_dest_y REAL,
    auto_crop INTEGER,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_accessed_at INTEGER,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS notes (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    title TEXT,
    markdown TEXT NOT NULL DEFAULT '',
    html_raw TEXT,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS annotations (
    zotero_key TEXT PRIMARY KEY,
    attachment_key TEXT NOT NULL REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    annotation_type TEXT NOT NULL,
    color TEXT NOT NULL DEFAULT '#ffd400',
    page_index INTEGER NOT NULL,
    text TEXT,
    comment TEXT,
    position_json TEXT NOT NULL,
    sort_index TEXT,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS chunks (
    chunk_id TEXT PRIMARY KEY,
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    attachment_key TEXT NOT NULL REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    attachment_sha256 TEXT NOT NULL,
    page_num INTEGER NOT NULL,
    chunk_index INTEGER NOT NULL,
    text_content TEXT NOT NULL,
    embedding BLOB NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_chunks_item ON chunks(item_key);
CREATE INDEX IF NOT EXISTS idx_chunks_attachment ON chunks(attachment_key);

CREATE TABLE IF NOT EXISTS attachment_index (
    attachment_key TEXT PRIMARY KEY REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    content_sha256 TEXT NOT NULL,
    embedder_id TEXT NOT NULL,
    indexed_at INTEGER NOT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS fts_items USING fts5(
    item_key UNINDEXED,
    title,
    creators,
    abstract,
    notes,
    tags,
    tokenize = 'unicode61'
);

CREATE VIRTUAL TABLE IF NOT EXISTS fts_chunks USING fts5(
    chunk_id UNINDEXED,
    item_key UNINDEXED,
    text_segmented,
    tokenize = 'unicode61'
);

CREATE TRIGGER IF NOT EXISTS trg_chunks_after_delete
AFTER DELETE ON chunks
BEGIN
    DELETE FROM fts_chunks WHERE rowid = old.rowid;
END;
";
            cmd.ExecuteNonQuery();
            MigrateSchema();
        }
    }

    private void MigrateSchema()
    {
        long version;
        using (var verCmd = _conn.CreateCommand())
        {
            verCmd.CommandText = "PRAGMA user_version;";
            version = Convert.ToInt64(verCmd.ExecuteScalar() ?? 0L);
        }

        if (version < 1)
        {
            using var tx = _conn.BeginTransaction();
            using (var mig = _conn.CreateCommand())
            {
                mig.Transaction = tx;
                mig.CommandText = $@"
CREATE INDEX IF NOT EXISTS idx_attachments_parent ON attachments(parent_item_key);
CREATE INDEX IF NOT EXISTS idx_notes_parent ON notes(parent_item_key);
CREATE INDEX IF NOT EXISTS idx_annotations_attachment ON annotations(attachment_key);
CREATE INDEX IF NOT EXISTS idx_annotations_parent ON annotations(parent_item_key);
CREATE INDEX IF NOT EXISTS idx_collection_items_item ON collection_items(item_key);
CREATE INDEX IF NOT EXISTS idx_item_tags_tag ON item_tags(tag_name);
CREATE INDEX IF NOT EXISTS idx_items_trashed_sync ON items(trashed_at, sync_state);
PRAGMA user_version = {CurrentSchemaVersion};
";
                mig.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public SqliteConnection Connection => _conn;
    public object SyncRoot => _lock;

    public static string NewZoteroKey()
    {
        const string alphabet = "23456789ABCDEFGHIJKLMNPQRSTUVWXYZ";
        Span<byte> buf = stackalloc byte[8];
        RandomNumberGenerator.Fill(buf);
        var chars = new char[8];
        for (int i = 0; i < 8; i++) chars[i] = alphabet[buf[i] % alphabet.Length];
        return new string(chars);
    }

    public static long NowMs() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public string GetSyncState(string key, string fallback = "")
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT value FROM sync_state WHERE key = $k";
        cmd.Parameters.AddWithValue("$k", key);
        return cmd.ExecuteScalar() as string ?? fallback;
    }

    public void SetSyncState(string key, string value)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
INSERT INTO sync_state (key, value, updated_at) VALUES ($k, $v, $t)
ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$v", value);
            cmd.Parameters.AddWithValue("$t", NowMs());
            cmd.ExecuteNonQuery();
        }
    }

    public void RefreshFtsItem(SqliteTransaction? tx, string itemKey)
    {
        using var del = _conn.CreateCommand();
        del.Transaction = tx;
        del.CommandText = "DELETE FROM fts_items WHERE item_key = $k";
        del.Parameters.AddWithValue("$k", itemKey);
        del.ExecuteNonQuery();

        string? title = null, creatorsJson = "[]", abs = "";
        using (var sel = _conn.CreateCommand())
        {
            sel.Transaction = tx;
            sel.CommandText = "SELECT title, creators_json, abstract FROM items WHERE zotero_key = $k";
            sel.Parameters.AddWithValue("$k", itemKey);
            using var r = sel.ExecuteReader();
            if (!r.Read()) return;
            title = r.GetString(0);
            creatorsJson = r.IsDBNull(1) ? "[]" : r.GetString(1);
            abs = r.IsDBNull(2) ? "" : r.GetString(2);
        }

        var creators = ExtractCreatorNames(creatorsJson);
        var notesParts = new List<string>();
        using (var ns = _conn.CreateCommand())
        {
            ns.Transaction = tx;
            ns.CommandText = "SELECT markdown FROM notes WHERE parent_item_key = $k";
            ns.Parameters.AddWithValue("$k", itemKey);
            using var r = ns.ExecuteReader();
            while (r.Read()) notesParts.Add(r.GetString(0));
        }
        using (var ans = _conn.CreateCommand())
        {
            ans.Transaction = tx;
            ans.CommandText = "SELECT text, comment FROM annotations WHERE parent_item_key = $k";
            ans.Parameters.AddWithValue("$k", itemKey);
            using var r = ans.ExecuteReader();
            while (r.Read())
            {
                if (!r.IsDBNull(0)) notesParts.Add(r.GetString(0));
                if (!r.IsDBNull(1)) notesParts.Add(r.GetString(1));
            }
        }
        var tags = new List<string>();
        using (var ts = _conn.CreateCommand())
        {
            ts.Transaction = tx;
            ts.CommandText = "SELECT tag_name FROM item_tags WHERE item_key = $k";
            ts.Parameters.AddWithValue("$k", itemKey);
            using var r = ts.ExecuteReader();
            while (r.Read()) tags.Add(r.GetString(0));
        }

        using var ins = _conn.CreateCommand();
        ins.Transaction = tx;
        ins.CommandText = @"
INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
VALUES ($k, $ti, $cr, $ab, $no, $ta)";
        ins.Parameters.AddWithValue("$k", itemKey);
        ins.Parameters.AddWithValue("$ti", SearchTextTokenizer.TokenizeForIndex(title));
        ins.Parameters.AddWithValue("$cr", SearchTextTokenizer.TokenizeForIndex(string.Join(" ", creators)));
        ins.Parameters.AddWithValue("$ab", SearchTextTokenizer.TokenizeForIndex(abs));
        ins.Parameters.AddWithValue("$no", SearchTextTokenizer.TokenizeForIndex(string.Join("\n", notesParts)));
        ins.Parameters.AddWithValue("$ta", SearchTextTokenizer.TokenizeForIndex(string.Join(" ", tags)));
        ins.ExecuteNonQuery();
    }

    public long GetDataVersion()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        long pragmaVersion;
        lock (_versionLock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            _versionConn ??= OpenReadConnection();
            using var cmd = _versionConn.CreateCommand();
            cmd.CommandText = "PRAGMA data_version";
            var val = cmd.ExecuteScalar();
            pragmaVersion = val is long l ? l : Convert.ToInt64(val ?? 0L);
        }
        long localGen = Interlocked.Read(ref _localWriteGeneration);
        return ((pragmaVersion & 0x7FFFFFFFL) << 32) | (localGen & 0xFFFFFFFFL);
    }

    public string? GetPrimaryAttachmentKey(string itemKey)
    {
        using var conn = OpenReadConnection();
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT primary_attachment_key FROM items WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", itemKey);
            if (cmd.ExecuteScalar() is string pk && !string.IsNullOrEmpty(pk))
            {
                return pk;
            }
        }
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT zotero_key FROM attachments
WHERE parent_item_key = $k AND (LOWER(content_type) = 'application/pdf' OR LOWER(filename) LIKE '%.pdf')
ORDER BY zotero_key
LIMIT 1";
            cmd.Parameters.AddWithValue("$k", itemKey);
            return cmd.ExecuteScalar() as string;
        }
    }

    public static string BuildNotePreview(string? markdown, int maxLength = 200)
    {
        if (string.IsNullOrWhiteSpace(markdown)) return "";
        var sb = new System.Text.StringBuilder(Math.Min(markdown.Length, maxLength + 16));
        bool inSpace = true;
        int i = 0;
        int len = markdown.Length;
        while (i < len && sb.Length < maxLength + 1)
        {
            char c = markdown[i];
            if (c == '\r' || c == '\n' || c == '\t' || c == ' ')
            {
                if (!inSpace && sb.Length > 0)
                {
                    sb.Append(' ');
                    inSpace = true;
                }
                i++;
                continue;
            }
            if (c == '#' || c == '>' || c == '*' || c == '`' || c == '~')
            {
                i++;
                continue;
            }
            if (c == '[')
            {
                int closeBracket = markdown.IndexOf(']', i + 1);
                if (closeBracket > i + 1 && closeBracket + 1 < len && markdown[closeBracket + 1] == '(')
                {
                    int closeParen = markdown.IndexOf(')', closeBracket + 2);
                    if (closeParen > closeBracket + 1)
                    {
                        for (int j = i + 1; j < closeBracket && sb.Length < maxLength + 1; j++)
                        {
                            sb.Append(markdown[j]);
                        }
                        inSpace = false;
                        i = closeParen + 1;
                        continue;
                    }
                }
            }
            sb.Append(c);
            inSpace = false;
            i++;
        }
        var text = sb.ToString().Trim();
        if (text.Length > maxLength)
        {
            return text[..maxLength].TrimEnd() + "…";
        }
        return text;
    }

    private static string FormatNoteTimestamp(long raw)
    {
        var ts = raw > 10_000_000_000
            ? DateTimeOffset.FromUnixTimeMilliseconds(raw)
            : DateTimeOffset.FromUnixTimeSeconds(raw);
        return ts.ToString("O");
    }

    public object? GetNote(string noteKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT zotero_key, parent_item_key, title, markdown, updated_at FROM notes WHERE zotero_key = $k LIMIT 1";
        cmd.Parameters.AddWithValue("$k", noteKey);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return null;
        var md = r.IsDBNull(3) ? "" : r.GetString(3);
        return new
        {
            key = r.GetString(0),
            itemKey = r.GetString(1),
            title = r.IsDBNull(2) ? "Note" : r.GetString(2),
            markdown = md,
            preview = BuildNotePreview(md),
            updatedAt = FormatNoteTimestamp(r.GetInt64(4)),
        };
    }

    public string? GetNoteParentItemKey(string noteKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT parent_item_key FROM notes WHERE zotero_key = $k LIMIT 1";
        cmd.Parameters.AddWithValue("$k", noteKey);
        return cmd.ExecuteScalar() as string;
    }

    public object? GetCollection(string key)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT zotero_key, name, parent_key FROM collections WHERE zotero_key = $k LIMIT 1";
        cmd.Parameters.AddWithValue("$k", key);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return null;
        return new
        {
            key = r.GetString(0),
            name = r.GetString(1),
            parentKey = r.IsDBNull(2) ? null : r.GetString(2),
        };
    }

    public List<string> GetChildCollectionKeys(string parentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT zotero_key FROM collections WHERE parent_key = $p ORDER BY name, zotero_key";
        cmd.Parameters.AddWithValue("$p", parentKey);
        var keys = new List<string>();
        using var r = cmd.ExecuteReader();
        while (r.Read()) keys.Add(r.GetString(0));
        return keys;
    }

    public object? GetLibraryItem(string itemKey)
    {
        var items = GetLibraryItems(new[] { itemKey });
        return items.Count > 0 ? items[0] : null;
    }

    public List<object> GetLibraryItems(IEnumerable<string> itemKeys)
    {
        var distinctKeys = itemKeys
            .Where(k => !string.IsNullOrWhiteSpace(k))
            .Distinct(StringComparer.Ordinal)
            .ToList();
        if (distinctKeys.Count == 0) return new List<object>();

        using var conn = OpenReadConnection();
        using var tx = conn.BeginTransaction(deferred: true);
        return ReadLibraryItems(conn, tx, distinctKeys);
    }

    public object BuildItemUpsertDelta(string itemKey)
    {
        var item = GetLibraryItem(itemKey);
        return new
        {
            upsertItems = item is not null ? new[] { item } : Array.Empty<object>(),
        };
    }

    public object BuildItemsUpsertDelta(IEnumerable<string> itemKeys)
    {
        var items = GetLibraryItems(itemKeys);
        return new
        {
            upsertItems = items,
        };
    }

    private List<object> ReadLibraryItems(SqliteConnection conn, SqliteTransaction tx, IReadOnlyList<string>? filterKeys)
    {
        string? inClause = null;
        if (filterKeys is not null)
        {
            if (filterKeys.Count == 0) return new List<object>();
            inClause = string.Join(", ", Enumerable.Range(0, filterKeys.Count).Select(i => $"$k{i}"));
        }

        void BindFilterKeys(SqliteCommand cmd)
        {
            if (filterKeys is null) return;
            for (int i = 0; i < filterKeys.Count; i++)
            {
                cmd.Parameters.AddWithValue($"$k{i}", filterKeys[i]);
            }
        }

        var colMap = new Dictionary<string, List<string>>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            cmd.CommandText = inClause is null
                ? "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key"
                : $"SELECT item_key, collection_key FROM collection_items WHERE item_key IN ({inClause}) ORDER BY item_key, collection_key";
            BindFilterKeys(cmd);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var ik = r.GetString(0);
                if (!colMap.TryGetValue(ik, out var list)) colMap[ik] = list = new();
                list.Add(r.GetString(1));
            }
        }

        var tagMap = new Dictionary<string, List<string>>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            cmd.CommandText = inClause is null
                ? "SELECT item_key, tag_name FROM item_tags ORDER BY item_key, tag_name"
                : $"SELECT item_key, tag_name FROM item_tags WHERE item_key IN ({inClause}) ORDER BY item_key, tag_name";
            BindFilterKeys(cmd);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var ik = r.GetString(0);
                if (!tagMap.TryGetValue(ik, out var list)) tagMap[ik] = list = new();
                list.Add(r.GetString(1));
            }
        }

        var annCounts = new Dictionary<string, int>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            cmd.CommandText = inClause is null
                ? "SELECT attachment_key, COUNT(*) FROM annotations GROUP BY attachment_key"
                : $"SELECT attachment_key, COUNT(*) FROM annotations WHERE parent_item_key IN ({inClause}) GROUP BY attachment_key";
            BindFilterKeys(cmd);
            using var r = cmd.ExecuteReader();
            while (r.Read()) annCounts[r.GetString(0)] = r.GetInt32(1);
        }

        var attMap = new Dictionary<string, List<object>>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            var whereAtt = inClause is null ? "" : $"WHERE parent_item_key IN ({inClause}) ";
            cmd.CommandText = $@"
SELECT zotero_key, parent_item_key, title, filename, content_type, zotero_link_mode,
       local_state, remote_backend, url, size_bytes, page_count, last_read_page,
       last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop
FROM attachments {whereAtt}ORDER BY parent_item_key, filename, zotero_key";
            BindFilterKeys(cmd);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var ak = r.GetString(0);
                var pk = r.GetString(1);
                if (!attMap.TryGetValue(pk, out var list)) attMap[pk] = list = new();
                var fn = r.GetString(3);
                list.Add(new
                {
                    key = ak,
                    title = r.IsDBNull(2) ? fn : r.GetString(2),
                    filename = fn,
                    contentType = r.IsDBNull(4) ? "application/pdf" : r.GetString(4),
                    linkMode = r.IsDBNull(5) ? "imported_file" : r.GetString(5),
                    localState = r.IsDBNull(6) ? "missing" : r.GetString(6),
                    remoteBackend = r.IsDBNull(7) ? null : r.GetString(7),
                    url = r.IsDBNull(8) ? null : r.GetString(8),
                    sizeBytes = r.IsDBNull(9) ? (long?)null : r.GetInt64(9),
                    pageCount = r.IsDBNull(10) ? (int?)null : r.GetInt32(10),
                    annotationCount = annCounts.GetValueOrDefault(ak),
                    lastReadPage = r.IsDBNull(11) ? (int?)null : r.GetInt32(11),
                    lastReadScale = r.IsDBNull(12) ? (double?)null : r.GetDouble(12),
                    lastReadZoomMode = r.IsDBNull(13) ? null : r.GetString(13),
                    lastReadDestY = r.IsDBNull(14) ? (double?)null : r.GetDouble(14),
                    autoCrop = r.IsDBNull(15) ? (bool?)null : r.GetInt32(15) != 0,
                });
            }
        }

        var noteMap = new Dictionary<string, List<object>>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            var whereNote = inClause is null ? "" : $"WHERE parent_item_key IN ({inClause}) ";
            cmd.CommandText = $"SELECT parent_item_key, zotero_key, title, markdown, updated_at FROM notes {whereNote}ORDER BY parent_item_key, updated_at, zotero_key";
            BindFilterKeys(cmd);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var pk = r.GetString(0);
                if (!noteMap.TryGetValue(pk, out var list)) noteMap[pk] = list = new();
                var md = r.IsDBNull(3) ? "" : r.GetString(3);
                list.Add(new
                {
                    key = r.GetString(1),
                    title = r.IsDBNull(2) ? "Note" : r.GetString(2),
                    preview = BuildNotePreview(md),
                    updatedAt = FormatNoteTimestamp(r.GetInt64(4)),
                });
            }
        }

        var items = new List<object>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            var whereItem = inClause is null ? "" : $"WHERE zotero_key IN ({inClause}) ";
            cmd.CommandText = $@"
SELECT zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id,
       abstract, url, date_raw, starred, read_status, trashed_at,
       cover_annotation_key, primary_attachment_key, created_at, updated_at
FROM items
{whereItem}ORDER BY CASE WHEN year IS NULL THEN 1 ELSE 0 END, year DESC, title ASC, zotero_key ASC";
            BindFilterKeys(cmd);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var key = r.GetString(0);
                items.Add(new
                {
                    key,
                    title = r.GetString(2),
                    authors = ExtractCreatorNames(r.IsDBNull(3) ? "[]" : r.GetString(3)),
                    year = r.IsDBNull(4) ? 0 : r.GetInt32(4),
                    venue = r.IsDBNull(5) ? "" : r.GetString(5),
                    kind = r.GetString(1),
                    doi = r.IsDBNull(6) ? null : r.GetString(6),
                    arxiv = r.IsDBNull(7) ? null : r.GetString(7),
                    abstractText = r.IsDBNull(8) ? "" : r.GetString(8),
                    @abstract = r.IsDBNull(8) ? "" : r.GetString(8),
                    url = r.IsDBNull(9) ? null : r.GetString(9),
                    dateRaw = r.IsDBNull(10) ? null : r.GetString(10),
                    starred = !r.IsDBNull(11) && r.GetInt32(11) != 0,
                    readStatus = r.IsDBNull(12) ? "unread" : r.GetString(12),
                    trashedAt = r.IsDBNull(13) ? (long?)null : r.GetInt64(13),
                    coverAnnotationKey = r.IsDBNull(14) ? null : r.GetString(14),
                    primaryAttachmentKey = r.IsDBNull(15) ? null : r.GetString(15),
                    collectionKeys = colMap.GetValueOrDefault(key) ?? new List<string>(),
                    tags = tagMap.GetValueOrDefault(key) ?? new List<string>(),
                    attachments = attMap.GetValueOrDefault(key) ?? new List<object>(),
                    notes = noteMap.GetValueOrDefault(key) ?? new List<object>(),
                });
            }
        }

        return items;
    }

    public object GetLibrarySnapshot()
    {
        using var conn = OpenReadConnection();
        using var tx = conn.BeginTransaction(deferred: true);

        var collections = new List<object>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.Transaction = tx;
            cmd.CommandText = "SELECT zotero_key, name, parent_key FROM collections ORDER BY name, zotero_key";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                collections.Add(new
                {
                    key = r.GetString(0),
                    name = r.GetString(1),
                    parentKey = r.IsDBNull(2) ? null : r.GetString(2),
                });
            }
        }

        var items = ReadLibraryItems(conn, tx, null);

        return new
        {
            vaultRoot = VaultRoot,
            collections,
            items,
        };
    }

    public object SearchFts(string query, int limit = 40)
    {
        var trimmed = (query ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed)) return new { hits = Array.Empty<object>() };
        var terms = trimmed.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
            .Select(t => "\"" + t.Replace("\"", "\"\"") + "\"");
        var matchExpr = string.Join(" OR ", terms);
        using var conn = OpenReadConnection();
        var hits = new List<object>();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT f.item_key, i.title, i.venue, i.year, bm25(fts_items) AS score
FROM fts_items f
JOIN items i ON i.zotero_key = f.item_key
WHERE fts_items MATCH $q AND i.trashed_at IS NULL
ORDER BY score ASC
LIMIT $lim";
        cmd.Parameters.AddWithValue("$q", matchExpr);
        cmd.Parameters.AddWithValue("$lim", Math.Clamp(limit, 1, 200));
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            hits.Add(new
            {
                itemKey = r.GetString(0),
                title = r.GetString(1),
                venue = r.IsDBNull(2) ? "" : r.GetString(2),
                year = r.IsDBNull(3) ? 0 : r.GetInt32(3),
                score = r.GetDouble(4),
            });
        }
        return new { hits, mode = "fts5" };
    }

    public List<object> ListAnnotations(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        var list = new List<object>();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT zotero_key, annotation_type, color, page_index, text, comment, position_json, sort_index, sync_state, updated_at
FROM annotations WHERE attachment_key = $ak ORDER BY page_index, sort_index, zotero_key";
        cmd.Parameters.AddWithValue("$ak", attachmentKey);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            var posJson = r.IsDBNull(6) ? "{}" : r.GetString(6);
            object? rects = Array.Empty<object>();
            string pageLabel = (r.GetInt32(3) + 1).ToString();
            try
            {
                using var doc = JsonDocument.Parse(posJson);
                if (doc.RootElement.TryGetProperty("rects", out var rv)) rects = rv.Clone();
                if (doc.RootElement.TryGetProperty("pageLabel", out var lv) && lv.ValueKind == JsonValueKind.String)
                    pageLabel = lv.GetString() ?? pageLabel;
            }
            catch { }
            list.Add(new
            {
                key = r.GetString(0),
                type = r.GetString(1),
                color = r.GetString(2),
                pageIndex = r.GetInt32(3),
                text = r.IsDBNull(4) ? "" : r.GetString(4),
                comment = r.IsDBNull(5) ? "" : r.GetString(5),
                rects,
                pageLabel,
                sortIndex = r.IsDBNull(7) ? "" : r.GetString(7),
                syncState = r.GetString(8),
                updatedAt = r.GetInt64(9),
            });
        }
        return list;
    }

    public object CreateAnnotation(JsonElement p)
    {
        var key = NewZoteroKey();
        var attKey = p.GetProperty("attachmentKey").GetString()!;
        var itemKey = p.TryGetProperty("parentItemKey", out var pik) ? pik.GetString() ?? "" : "";
        var type = p.TryGetProperty("annotationType", out var at) ? at.GetString() ?? "highlight" : "highlight";
        var color = p.TryGetProperty("color", out var cl) ? cl.GetString() ?? "#ffd400" : "#ffd400";
        var pageIndex = p.TryGetProperty("pageIndex", out var pi) ? pi.GetInt32() : 0;
        var pageLabel = p.TryGetProperty("pageLabel", out var pl) ? pl.GetString() ?? (pageIndex + 1).ToString() : (pageIndex + 1).ToString();
        var text = p.TryGetProperty("text", out var tx) && tx.ValueKind == JsonValueKind.String ? tx.GetString() : null;
        var comment = p.TryGetProperty("comment", out var cm) && cm.ValueKind == JsonValueKind.String ? cm.GetString() : null;
        var rectsJson = p.TryGetProperty("rects", out var rv) ? rv.GetRawText() : "[]";
        var posJson = JsonSerializer.Serialize(new { pageIndex, pageLabel, rects = JsonDocument.Parse(rectsJson).RootElement });
        var now = NowMs();
        var sortIndex = $"{Math.Clamp(pageIndex, 0, 99999):D5}|000000|00000";

        lock (_lock)
        {
            using var transaction = _conn.BeginTransaction();
            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = transaction;
                cmd.CommandText = @"
INSERT INTO annotations (zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment, position_json, sort_index, version, sync_state, updated_at)
VALUES ($k, $ak, $pk, $ty, $co, $pi, $tx, $cm, $po, $si, 0, 'dirty', $t)";
                cmd.Parameters.AddWithValue("$k", key);
                cmd.Parameters.AddWithValue("$ak", attKey);
                cmd.Parameters.AddWithValue("$pk", itemKey);
                cmd.Parameters.AddWithValue("$ty", type);
                cmd.Parameters.AddWithValue("$co", color);
                cmd.Parameters.AddWithValue("$pi", pageIndex);
                cmd.Parameters.AddWithValue("$tx", (object?)text ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$cm", (object?)comment ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$po", posJson);
                cmd.Parameters.AddWithValue("$si", sortIndex);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }
            RefreshFtsItem(transaction, itemKey);
            transaction.Commit();
        }
        return new { key, type, color, pageIndex, pageLabel, text = text ?? "", comment = comment ?? "", rects = JsonDocument.Parse(rectsJson).RootElement, sortIndex, syncState = "dirty", updatedAt = now };
    }

    public object SaveNote(JsonElement p)
    {
        var itemKey = p.GetProperty("itemKey").GetString()!;
        var noteKey = p.TryGetProperty("noteKey", out var nk) && nk.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(nk.GetString())
            ? nk.GetString()!
            : NewZoteroKey();
        var markdown = p.TryGetProperty("markdown", out var md) ? md.GetString() ?? "" : "";
        var title = markdown.Split('\n').FirstOrDefault()?.TrimStart('#', ' ').Trim();
        if (string.IsNullOrEmpty(title)) title = "Note";
        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ($k, $pk, $ti, $md, 0, 'dirty', $t)
ON CONFLICT(zotero_key) DO UPDATE SET title = excluded.title, markdown = excluded.markdown, sync_state = 'dirty', updated_at = excluded.updated_at";
                cmd.Parameters.AddWithValue("$k", noteKey);
                cmd.Parameters.AddWithValue("$pk", itemKey);
                cmd.Parameters.AddWithValue("$ti", title);
                cmd.Parameters.AddWithValue("$md", markdown);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }
            RefreshFtsItem(tx, itemKey);
            tx.Commit();
        }
        return new
        {
            key = noteKey,
            noteKey,
            itemKey,
            title,
            markdown,
            preview = BuildNotePreview(markdown),
            updatedAt = DateTimeOffset.FromUnixTimeMilliseconds(now).ToString("O"),
            delta = BuildItemUpsertDelta(itemKey),
        };
    }

    public void DeleteEntity(string table, string outboxType, string key)
    {
        var (deleteSql, parentLookupSql) = table switch
        {
            "items" => ("DELETE FROM items WHERE zotero_key = $k", (string?)null),
            "collections" => ("DELETE FROM collections WHERE zotero_key = $k", (string?)null),
            "attachments" => ("DELETE FROM attachments WHERE zotero_key = $k", "SELECT parent_item_key FROM attachments WHERE zotero_key = $k"),
            "notes" => ("DELETE FROM notes WHERE zotero_key = $k", "SELECT parent_item_key FROM notes WHERE zotero_key = $k"),
            "annotations" => ("DELETE FROM annotations WHERE zotero_key = $k", "SELECT parent_item_key FROM annotations WHERE zotero_key = $k"),
            _ => throw new ArgumentException($"Unsupported entity table: '{table}'.", nameof(table)),
        };

        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();

            string? parentItemKey = null;
            if (parentLookupSql is not null)
            {
                using var sel = _conn.CreateCommand();
                sel.Transaction = tx;
                sel.CommandText = parentLookupSql;
                sel.Parameters.AddWithValue("$k", key);
                parentItemKey = sel.ExecuteScalar() as string;
            }

            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = deleteSql;
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }

            if (table == "items")
            {
                using var ftsDel = _conn.CreateCommand();
                ftsDel.Transaction = tx;
                ftsDel.CommandText = "DELETE FROM fts_items WHERE item_key = $k";
                ftsDel.Parameters.AddWithValue("$k", key);
                ftsDel.ExecuteNonQuery();
            }
            else if (!string.IsNullOrEmpty(parentItemKey))
            {
                RefreshFtsItem(tx, parentItemKey);
            }

            using (var ob = _conn.CreateCommand())
            {
                ob.Transaction = tx;
                ob.CommandText = "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ($et, $ek, 'delete', $wt, $t)";
                ob.Parameters.AddWithValue("$et", outboxType);
                ob.Parameters.AddWithValue("$ek", key);
                ob.Parameters.AddWithValue("$wt", Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant());
                ob.Parameters.AddWithValue("$t", now);
                ob.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public string? GetAttachmentRelPath(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT rel_path FROM attachments WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", attachmentKey);
        return cmd.ExecuteScalar() as string;
    }

    public (string? relPath, string? remoteObjectKey, string? remoteProviderId, string? sha256) GetAttachmentBlobInfo(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT rel_path, remote_object_key, remote_provider_id, sha256 FROM attachments WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", attachmentKey);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return (null, null, null, null);
        return (
            r.IsDBNull(0) ? null : r.GetString(0),
            r.IsDBNull(1) ? null : r.GetString(1),
            r.IsDBNull(2) ? null : r.GetString(2),
            r.IsDBNull(3) ? null : r.GetString(3));
    }

    public (string Key, string Name, string? ParentKey) CreateCollectionTuple(string name, string? parentKey)
    {
        var key = NewZoteroKey();
        var now = NowMs();
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at) VALUES ($k, $p, $n, 0, 'dirty', $t)";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$p", (object?)parentKey ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$n", name);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.ExecuteNonQuery();
        }
        return (key, name, parentKey);
    }

    public object CreateCollection(string name, string? parentKey)
    {
        var (key, n, p) = CreateCollectionTuple(name, parentKey);
        return new
        {
            key,
            collectionKey = key,
            name = n,
            parentKey = p,
            delta = new
            {
                upsertCollections = new object[]
                {
                    new { key, name = n, parentKey = p },
                },
            },
        };
    }

    public void RenameCollection(string key, string name)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE collections SET name = $n, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$n", name);
            cmd.Parameters.AddWithValue("$t", NowMs());
            cmd.ExecuteNonQuery();
        }
    }

    public object CreateItem(JsonElement p)
    {
        var key = NewZoteroKey();
        var title = p.TryGetProperty("title", out var ti) ? ti.GetString() ?? "" : "";
        var itemType = p.TryGetProperty("kind", out var kd) ? kd.GetString() ?? "journalArticle" : "journalArticle";
        int? year = p.TryGetProperty("year", out var yr) && yr.ValueKind == JsonValueKind.Number ? yr.GetInt32() : null;
        var venue = p.TryGetProperty("venue", out var ve) && ve.ValueKind == JsonValueKind.String ? ve.GetString() : null;
        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, venue, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, $it, $ti, '[]', $yr, $ve, $fp, '{}', 0, 'dirty', $t, $t)";
                cmd.Parameters.AddWithValue("$k", key);
                cmd.Parameters.AddWithValue("$it", itemType);
                cmd.Parameters.AddWithValue("$ti", title);
                cmd.Parameters.AddWithValue("$yr", (object?)year ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ve", (object?)venue ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$fp", $"library/{key}");
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }
            RefreshFtsItem(tx, key);
            tx.Commit();
        }
        return new
        {
            key,
            itemKey = key,
            title,
            kind = itemType,
            year = year ?? 0,
            venue = venue ?? "",
            delta = BuildItemUpsertDelta(key),
        };
    }

    public void UpdateItemState(JsonElement p)
    {
        var key = p.TryGetProperty("itemKey", out var ik) && ik.ValueKind == JsonValueKind.String
            ? ik.GetString()!
            : p.GetProperty("key").GetString()!;
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            if (p.TryGetProperty("starred", out var st) && (st.ValueKind == JsonValueKind.True || st.ValueKind == JsonValueKind.False))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET starred = $s, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$s", st.GetBoolean() ? 1 : 0);
                cmd.Parameters.AddWithValue("$t", NowMs());
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            if (p.TryGetProperty("readStatus", out var rs) && rs.ValueKind == JsonValueKind.String)
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET read_status = $r, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$r", rs.GetString()!);
                cmd.Parameters.AddWithValue("$t", NowMs());
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            if (p.TryGetProperty("coverAnnotationKey", out var cak))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET cover_annotation_key = $c, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$c", cak.ValueKind == JsonValueKind.String ? cak.GetString()! : (object)DBNull.Value);
                cmd.Parameters.AddWithValue("$t", NowMs());
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public void TrashItem(string key)
    {
        var now = NowMs();
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE items SET trashed_at = $tr, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$tr", now);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.Parameters.AddWithValue("$k", key);
            cmd.ExecuteNonQuery();
        }
    }

    public void RestoreItem(string key)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE items SET trashed_at = NULL, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$t", NowMs());
            cmd.Parameters.AddWithValue("$k", key);
            cmd.ExecuteNonQuery();
        }
    }

    public void UpdateAnnotation(JsonElement p)
    {
        var key = p.GetProperty("key").GetString()!;
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE annotations SET color = COALESCE($c, color), comment = COALESCE($m, comment), sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$c", p.TryGetProperty("color", out var cl) && cl.ValueKind == JsonValueKind.String ? cl.GetString()! : (object)DBNull.Value);
                cmd.Parameters.AddWithValue("$m", p.TryGetProperty("comment", out var cm) && cm.ValueKind == JsonValueKind.String ? cm.GetString()! : (object)DBNull.Value);
                cmd.Parameters.AddWithValue("$t", NowMs());
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }

            string? parentItemKey;
            using (var sel = _conn.CreateCommand())
            {
                sel.Transaction = tx;
                sel.CommandText = "SELECT parent_item_key FROM annotations WHERE zotero_key = $k";
                sel.Parameters.AddWithValue("$k", key);
                parentItemKey = sel.ExecuteScalar() as string;
            }
            if (!string.IsNullOrEmpty(parentItemKey))
            {
                RefreshFtsItem(tx, parentItemKey);
            }
            tx.Commit();
        }
    }

    public void MarkAttachmentLocal(string attachmentKey)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET local_state = 'local', last_accessed_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$t", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public string ImportLocalPdf(string itemKey, string sourceFilePath)
    {
        var attKey = NewZoteroKey();
        var fileName = Path.GetFileName(sourceFilePath);
        var relPath = $"library/{itemKey}/{fileName}";
        var dest = ResolveSafePath(relPath);
        Directory.CreateDirectory(Path.GetDirectoryName(dest)!);
        File.Copy(sourceFilePath, dest, overwrite: true);
        var info = new FileInfo(dest);
        using var sha = SHA256.Create();
        using var fs = File.OpenRead(dest);
        var hash = Convert.ToHexString(sha.ComputeHash(fs)).ToLowerInvariant();
        var now = NowMs();

        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($k, $pk, $fn, 'application/pdf', $rp, $sh, $sz, 'local', 'imported_file', 0, 'dirty', $t)";
            cmd.Parameters.AddWithValue("$k", attKey);
            cmd.Parameters.AddWithValue("$pk", itemKey);
            cmd.Parameters.AddWithValue("$fn", fileName);
            cmd.Parameters.AddWithValue("$rp", relPath);
            cmd.Parameters.AddWithValue("$sh", hash);
            cmd.Parameters.AddWithValue("$sz", info.Length);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.ExecuteNonQuery();
        }
        return attKey;
    }

    private static List<string> ExtractCreatorNames(string creatorsJson)
    {
        var result = new List<string>();
        try
        {
            using var doc = JsonDocument.Parse(creatorsJson);
            if (doc.RootElement.ValueKind != JsonValueKind.Array) return result;
            foreach (var c in doc.RootElement.EnumerateArray())
            {
                if (c.TryGetProperty("name", out var n) && n.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(n.GetString()))
                {
                    result.Add(n.GetString()!);
                }
                else
                {
                    var fn = c.TryGetProperty("firstName", out var f) ? f.GetString() ?? "" : "";
                    var ln = c.TryGetProperty("lastName", out var l) ? l.GetString() ?? "" : "";
                    var full = $"{fn} {ln}".Trim();
                    if (!string.IsNullOrEmpty(full)) result.Add(full);
                }
            }
        }
        catch { }
        return result;
    }
}
