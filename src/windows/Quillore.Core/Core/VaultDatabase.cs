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
    private static readonly StringComparison PathComparison = OperatingSystem.IsWindows()
        ? StringComparison.OrdinalIgnoreCase
        : StringComparison.Ordinal;

    public string VaultRoot { get; }
    public string DbPath { get; }
    public bool IsReadOnly { get; }
    private readonly string _canonicalVaultRoot;
    private readonly string _rawLibraryRoot;
    private readonly string _rawLibraryRootWithSep;
    private volatile string? _canonicalLibraryRoot;
    private readonly SqliteConnection? _writeConn;
    private SqliteConnection _conn => _writeConn
        ?? throw new InvalidOperationException("Cannot access write connection on a read-only VaultDatabase.");
    private readonly string _readConnectionString;
    private readonly object _lock = new();
    private readonly object _versionLock = new();
    private SqliteConnection? _versionConn;
    private long _localWriteGeneration;
    private volatile bool _disposed;

    public VaultDatabase(string vaultRoot, bool readOnly = false)
    {
        VaultRoot = Path.GetFullPath(vaultRoot);
        _rawLibraryRoot = WebViewAssetPolicy.NormalizePath(Path.Combine(VaultRoot, "library"));
        _rawLibraryRootWithSep = WebViewAssetPolicy.EnsureTrailingSeparator(_rawLibraryRoot);
        IsReadOnly = readOnly;
        var metaDir = Path.Combine(VaultRoot, ".quillore");
        DbPath = Path.Combine(metaDir, "library.sqlite");

        _readConnectionString = new SqliteConnectionStringBuilder
        {
            DataSource = DbPath,
            Mode = SqliteOpenMode.ReadOnly,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        if (readOnly)
        {
            using var probe = OpenReadConnection();
            _canonicalVaultRoot = WebViewAssetPolicy.ResolveCanonicalPath(VaultRoot);
            return;
        }

        Directory.CreateDirectory(metaDir);
        _canonicalVaultRoot = WebViewAssetPolicy.ResolveCanonicalPath(VaultRoot);

        var writeCs = new SqliteConnectionStringBuilder
        {
            DataSource = DbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
        }.ToString();

        _writeConn = new SqliteConnection(writeCs);
        _writeConn.Open();
        if (_writeConn.Handle is not null)
        {
            SQLitePCL.raw.sqlite3_commit_hook(_writeConn.Handle, OnSqliteCommit, null);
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

    internal Action<SqliteConnection>? OnReadConnectionOpened { get; set; }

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
            OnReadConnectionOpened?.Invoke(conn);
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
            if (_writeConn is not null)
            {
                if (_writeConn.Handle is not null)
                {
                    SQLitePCL.raw.sqlite3_commit_hook(_writeConn.Handle, null, null);
                }
                _writeConn.Dispose();
                SqliteConnection.ClearPool(_writeConn);
            }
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
            throw new UnauthorizedAccessException($"Absolute path escapes library root: {relPath}");
        }

        var normalized = relPath
            .Replace('\\', Path.DirectorySeparatorChar)
            .Replace('/', Path.DirectorySeparatorChar)
            .TrimStart(Path.DirectorySeparatorChar);

        var lexicalFull = WebViewAssetPolicy.NormalizePath(Path.Combine(VaultRoot, normalized));

        if (!lexicalFull.StartsWith(_rawLibraryRootWithSep, PathComparison))
        {
            throw new UnauthorizedAccessException($"Path escapes library root: {relPath}");
        }

        var relativeUnderLibrary = Path.GetRelativePath(_rawLibraryRoot, lexicalFull);
        var canonicalLibraryRoot = GetCanonicalLibraryRoot();
        return WebViewAssetPolicy.ResolveConfinedSubpath(canonicalLibraryRoot, relativeUnderLibrary, relPath);
    }

    private string GetCanonicalLibraryRoot()
    {
        var cached = _canonicalLibraryRoot;
        if (cached is not null)
        {
            return cached;
        }

        var candidateLibraryRoot = WebViewAssetPolicy.NormalizePath(Path.Combine(_canonicalVaultRoot, "library"));
        var inspection = FileSystemSafety.InspectPath(candidateLibraryRoot);
        if (!inspection.Exists)
        {
            // Do not cache while library does not exist on disk yet so vaults populated
            // after VaultDatabase construction still canonicalize it once created.
            return candidateLibraryRoot;
        }

        var canonical = candidateLibraryRoot;
        if (inspection.IsLinkReparsePoint)
        {
            FileSystemInfo? target = (inspection.Attributes & FileAttributes.Directory) != 0
                ? new DirectoryInfo(candidateLibraryRoot).ResolveLinkTarget(returnFinalTarget: true)
                : new FileInfo(candidateLibraryRoot).ResolveLinkTarget(returnFinalTarget: true);
            if (target is not null)
            {
                canonical = WebViewAssetPolicy.ResolveCanonicalPath(target.FullName);
            }
        }

        _canonicalLibraryRoot = canonical;
        return canonical;
    }

    public string ResolveSafeFigurePath(string? annKey) =>
        WebViewAssetPolicy.ResolveSafeFigurePathFromCanonicalRoot(_canonicalVaultRoot, annKey);

    private const string NoteConflictPrefix = "notes.conflict-";
    private const string NoteConflictSuffix = ".md";
    private static readonly char[] ForbiddenConflictFileNameChars = ['/', '\\', ':', '<', '>', '"', '|', '?', '*'];

    /// <summary>
    /// Validates that <paramref name="fileName"/> is a bare note conflict filename matching
    /// <c>notes.conflict-&lt;non-empty&gt;.md</c> with no path separators, traversal segments,
    /// drive/ADS colons, control characters, or invalid filename characters.
    /// </summary>
    internal static bool IsValidNoteConflictFileName(string? fileName)
    {
        if (string.IsNullOrWhiteSpace(fileName))
        {
            return false;
        }

        if (fileName.Length <= NoteConflictPrefix.Length + NoteConflictSuffix.Length
            || !fileName.StartsWith(NoteConflictPrefix, StringComparison.Ordinal)
            || !fileName.EndsWith(NoteConflictSuffix, StringComparison.Ordinal))
        {
            return false;
        }

        var token = fileName[NoteConflictPrefix.Length..^NoteConflictSuffix.Length];
        if (string.IsNullOrWhiteSpace(token))
        {
            return false;
        }

        if (fileName.Contains("..", StringComparison.Ordinal)
            || fileName.IndexOfAny(ForbiddenConflictFileNameChars) >= 0
            || fileName.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0
            || Path.IsPathRooted(fileName))
        {
            return false;
        }

        foreach (var ch in fileName)
        {
            if (ch < 0x20)
            {
                return false;
            }
        }

        return string.Equals(Path.GetFileName(fileName), fileName, StringComparison.Ordinal);
    }

    /// <summary>
    /// Validates <paramref name="fileName"/> as a bare note conflict filename and confines its
    /// resolved path strictly inside the canonical item directory <paramref name="folderPath"/>,
    /// rejecting symlinks and NTFS reparse points via <see cref="WebViewAssetPolicy.ResolveConfinedSubpath"/>.
    /// </summary>
    internal static string ResolveSafeNoteConflictPath(string folderPath, string fileName)
    {
        if (string.IsNullOrWhiteSpace(folderPath))
        {
            throw new UnauthorizedAccessException("Item folder path cannot be empty.");
        }

        if (!IsValidNoteConflictFileName(fileName))
        {
            throw new RpcException($"Invalid note conflict filename: {fileName}", "invalidFormat");
        }

        var canonicalFolder = WebViewAssetPolicy.ResolveCanonicalPath(folderPath);
        return WebViewAssetPolicy.ResolveConfinedSubpath(canonicalFolder, fileName, fileName);
    }

    private const int CurrentSchemaVersion = 2;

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
    local_mtime INTEGER,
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
    indexed_at INTEGER NOT NULL,
    file_size_bytes INTEGER,
    file_mtime_ms INTEGER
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

CREATE TABLE IF NOT EXISTS cache_versions (
    name TEXT PRIMARY KEY,
    generation INTEGER NOT NULL DEFAULT 0
);

INSERT OR IGNORE INTO cache_versions (name, generation) VALUES ('chunks', 0);

CREATE TRIGGER IF NOT EXISTS trg_chunks_gen_insert
AFTER INSERT ON chunks
BEGIN
    UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
END;

CREATE TRIGGER IF NOT EXISTS trg_chunks_gen_update
AFTER UPDATE ON chunks
BEGIN
    UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
END;

CREATE TRIGGER IF NOT EXISTS trg_chunks_gen_delete
AFTER DELETE ON chunks
BEGIN
    UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
END;

CREATE TABLE IF NOT EXISTS pending_blob_deletes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    attachment_key TEXT NOT NULL,
    remote_backend TEXT NOT NULL,
    remote_object_key TEXT NOT NULL,
    remote_provider_id TEXT,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS note_conflicts (
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    file_name TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (item_key, file_name)
);

CREATE INDEX IF NOT EXISTS idx_notes_sync_state ON notes(sync_state);

UPDATE attachments SET local_state = 'present' WHERE local_state = 'local';
";
            cmd.ExecuteNonQuery();
            MigrateSchema();
        }
    }

    private static readonly (string Table, string Column, string Definition)[] AddedColumns =
    {
        ("attachments", "title", "TEXT"),
        ("attachments", "url", "TEXT"),
        ("attachments", "linked_path", "TEXT"),
        ("items", "starred", "INTEGER NOT NULL DEFAULT 0"),
        ("items", "read_status", "TEXT"),
        ("items", "trashed_at", "INTEGER"),
        ("items", "cover_annotation_key", "TEXT"),
        ("items", "primary_attachment_key", "TEXT"),
        ("attachments", "last_read_page", "INTEGER"),
        ("attachments", "last_read_scale", "REAL"),
        ("attachments", "last_read_zoom_mode", "TEXT"),
        ("attachments", "last_read_dest_y", "REAL"),
        ("attachments", "auto_crop", "INTEGER"),
        ("attachments", "local_mtime", "INTEGER"),
    };

    private void MigrateSchema()
    {
        var tableColumns = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
        foreach (var table in AddedColumns.Select(c => c.Table).Distinct(StringComparer.OrdinalIgnoreCase))
        {
            var cols = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            using var infoCmd = _conn.CreateCommand();
            infoCmd.CommandText = $"PRAGMA table_info({table});";
            using var reader = infoCmd.ExecuteReader();
            while (reader.Read())
            {
                cols.Add(reader.GetString(1));
            }
            tableColumns[table] = cols;
        }

        var missingColumns = AddedColumns
            .Where(c => tableColumns.TryGetValue(c.Table, out var cols) && !cols.Contains(c.Column))
            .ToList();

        if (missingColumns.Count > 0)
        {
            using var colTx = _conn.BeginTransaction();
            foreach (var (table, column, definition) in missingColumns)
            {
                using var alterCmd = _conn.CreateCommand();
                alterCmd.Transaction = colTx;
                alterCmd.CommandText = $"ALTER TABLE {table} ADD COLUMN {column} {definition};";
                alterCmd.ExecuteNonQuery();
            }
            colTx.Commit();
        }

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
                mig.CommandText = @"
CREATE INDEX IF NOT EXISTS idx_attachments_parent ON attachments(parent_item_key);
CREATE INDEX IF NOT EXISTS idx_notes_parent ON notes(parent_item_key);
CREATE INDEX IF NOT EXISTS idx_annotations_attachment ON annotations(attachment_key);
CREATE INDEX IF NOT EXISTS idx_annotations_parent ON annotations(parent_item_key);
CREATE INDEX IF NOT EXISTS idx_collection_items_item ON collection_items(item_key);
CREATE INDEX IF NOT EXISTS idx_item_tags_tag ON item_tags(tag_name);
CREATE INDEX IF NOT EXISTS idx_items_trashed_sync ON items(trashed_at, sync_state);
";
                mig.ExecuteNonQuery();
            }
            tx.Commit();
        }

        using (var pbd = _conn.CreateCommand())
        {
            pbd.CommandText = @"
CREATE TABLE IF NOT EXISTS pending_blob_deletes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    attachment_key TEXT NOT NULL,
    remote_backend TEXT NOT NULL,
    remote_object_key TEXT NOT NULL,
    remote_provider_id TEXT,
    created_at INTEGER NOT NULL
);";
            pbd.ExecuteNonQuery();
        }

        if (version < 2)
        {
            using var tx = _conn.BeginTransaction();
            using (var mig = _conn.CreateCommand())
            {
                mig.Transaction = tx;
                mig.CommandText = @"
CREATE TABLE IF NOT EXISTS note_conflicts (
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    file_name TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (item_key, file_name)
);
CREATE INDEX IF NOT EXISTS idx_notes_sync_state ON notes(sync_state);
";
                mig.ExecuteNonQuery();
            }
            tx.Commit();
        }

        EnsureAttachmentIndexMetadataColumns();
        EnsureNoteConflictsBackfill();

        using (var trg = _conn.CreateCommand())
        {
            trg.CommandText = @"
CREATE TRIGGER IF NOT EXISTS trg_items_trash_chunks_gen
AFTER UPDATE OF trashed_at ON items
WHEN (old.trashed_at IS NULL) != (new.trashed_at IS NULL)
BEGIN
    UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
END;";
            trg.ExecuteNonQuery();
        }

        if (version < CurrentSchemaVersion)
        {
            using var setVer = _conn.CreateCommand();
            setVer.CommandText = $"PRAGMA user_version = {CurrentSchemaVersion};";
            setVer.ExecuteNonQuery();
        }
    }

    private const string NoteConflictsBackfilledKey = "note_conflicts_backfilled";

    private void EnsureNoteConflictsBackfill()
    {
        using (var checkCmd = _conn.CreateCommand())
        {
            checkCmd.CommandText = "SELECT value FROM sync_state WHERE key = $k";
            checkCmd.Parameters.AddWithValue("$k", NoteConflictsBackfilledKey);
            if (string.Equals(checkCmd.ExecuteScalar() as string, "1", StringComparison.Ordinal))
            {
                return;
            }
        }

        var items = new List<(string Key, string FolderRel)>();
        using (var sel = _conn.CreateCommand())
        {
            sel.CommandText = "SELECT zotero_key, folder_rel_path FROM items WHERE trashed_at IS NULL";
            using var r = sel.ExecuteReader();
            while (r.Read())
            {
                items.Add((r.GetString(0), r.IsDBNull(1) ? "" : r.GetString(1)));
            }
        }

        var discovered = new List<(string ItemKey, string FileName, long UpdatedAt)>();
        foreach (var (key, folderRel) in items)
        {
            if (string.IsNullOrWhiteSpace(folderRel)) continue;
            string folderPath;
            try { folderPath = ResolveSafePath(folderRel); }
            catch { continue; }
            if (!Directory.Exists(folderPath)) continue;

            foreach (var file in Directory.GetFiles(folderPath, "notes.conflict-*.md"))
            {
                var fileName = Path.GetFileName(file);
                var mtime = new DateTimeOffset(File.GetLastWriteTimeUtc(file)).ToUnixTimeSeconds();
                discovered.Add((key, fileName, mtime));
            }
        }

        var nowMs = NowMs();
        using var tx = _conn.BeginTransaction();
        foreach (var (itemKey, fileName, updatedAt) in discovered)
        {
            using var ins = _conn.CreateCommand();
            ins.Transaction = tx;
            ins.CommandText = @"
INSERT INTO note_conflicts (item_key, file_name, updated_at)
VALUES ($ik, $fn, $t)
ON CONFLICT(item_key, file_name) DO UPDATE SET updated_at = excluded.updated_at";
            ins.Parameters.AddWithValue("$ik", itemKey);
            ins.Parameters.AddWithValue("$fn", fileName);
            ins.Parameters.AddWithValue("$t", updatedAt);
            ins.ExecuteNonQuery();
        }
        using (var mark = _conn.CreateCommand())
        {
            mark.Transaction = tx;
            mark.CommandText = @"
INSERT INTO sync_state (key, value, updated_at)
VALUES ($k, '1', $t)
ON CONFLICT(key) DO UPDATE SET value = '1', updated_at = excluded.updated_at";
            mark.Parameters.AddWithValue("$k", NoteConflictsBackfilledKey);
            mark.Parameters.AddWithValue("$t", nowMs);
            mark.ExecuteNonQuery();
        }
        tx.Commit();
    }

    private void EnsureAttachmentIndexMetadataColumns()
    {
        var columns = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        using (var infoCmd = _conn.CreateCommand())
        {
            infoCmd.CommandText = "PRAGMA table_info(attachment_index);";
            using var reader = infoCmd.ExecuteReader();
            while (reader.Read())
            {
                columns.Add(reader.GetString(1));
            }
        }

        bool needsFileSize = !columns.Contains("file_size_bytes");
        bool needsFileMtime = !columns.Contains("file_mtime_ms");
        if (!needsFileSize && !needsFileMtime)
        {
            return;
        }

        using var tx = _conn.BeginTransaction();
        if (needsFileSize)
        {
            using var alter = _conn.CreateCommand();
            alter.Transaction = tx;
            alter.CommandText = "ALTER TABLE attachment_index ADD COLUMN file_size_bytes INTEGER;";
            alter.ExecuteNonQuery();
        }

        if (needsFileMtime)
        {
            using var alter = _conn.CreateCommand();
            alter.Transaction = tx;
            alter.CommandText = "ALTER TABLE attachment_index ADD COLUMN file_mtime_ms INTEGER;";
            alter.ExecuteNonQuery();
        }

        tx.Commit();
    }

    private bool HasColumn(string tableName, string columnName)
    {
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = $"PRAGMA table_info({tableName});";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            if (string.Equals(r.GetString(1), columnName, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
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

    internal const int SqliteInChunkSize = 500;

    public void RefreshFtsItems(SqliteTransaction? tx, IReadOnlyCollection<string> itemKeys)
    {
        ArgumentNullException.ThrowIfNull(itemKeys);
        if (itemKeys.Count == 0) return;

        var uniqueKeys = new List<string>(itemKeys.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var key in itemKeys)
        {
            if (seen.Add(key)) uniqueKeys.Add(key);
        }

        for (int offset = 0; offset < uniqueKeys.Count; offset += SqliteInChunkSize)
        {
            var chunkCount = Math.Min(SqliteInChunkSize, uniqueKeys.Count - offset);
            var inClause = string.Join(", ", Enumerable.Range(0, chunkCount).Select(i => $"$k{i}"));

            void BindChunkKeys(SqliteCommand cmd)
            {
                for (int i = 0; i < chunkCount; i++)
                {
                    cmd.Parameters.AddWithValue($"$k{i}", uniqueKeys[offset + i]);
                }
            }

            using (var del = _conn.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = $"DELETE FROM fts_items WHERE item_key IN ({inClause})";
                BindChunkKeys(del);
                del.ExecuteNonQuery();
            }

            var itemsInChunk = new List<(string Key, string Title, string CreatorsJson, string Abstract)>(chunkCount);
            using (var sel = _conn.CreateCommand())
            {
                sel.Transaction = tx;
                sel.CommandText = $"SELECT zotero_key, title, creators_json, abstract FROM items WHERE zotero_key IN ({inClause})";
                BindChunkKeys(sel);
                using var r = sel.ExecuteReader();
                while (r.Read())
                {
                    itemsInChunk.Add((
                        Key: r.GetString(0),
                        Title: r.GetString(1),
                        CreatorsJson: r.IsDBNull(2) ? "[]" : r.GetString(2),
                        Abstract: r.IsDBNull(3) ? "" : r.GetString(3)));
                }
            }

            if (itemsInChunk.Count == 0) continue;

            var notesPartsByItem = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            using (var ns = _conn.CreateCommand())
            {
                ns.Transaction = tx;
                ns.CommandText = $"SELECT parent_item_key, markdown FROM notes WHERE parent_item_key IN ({inClause})";
                BindChunkKeys(ns);
                using var r = ns.ExecuteReader();
                while (r.Read())
                {
                    var pk = r.GetString(0);
                    if (!notesPartsByItem.TryGetValue(pk, out var parts))
                    {
                        parts = new List<string>();
                        notesPartsByItem[pk] = parts;
                    }
                    parts.Add(r.GetString(1));
                }
            }

            using (var ans = _conn.CreateCommand())
            {
                ans.Transaction = tx;
                ans.CommandText = $"SELECT parent_item_key, text, comment FROM annotations WHERE parent_item_key IN ({inClause})";
                BindChunkKeys(ans);
                using var r = ans.ExecuteReader();
                while (r.Read())
                {
                    var pk = r.GetString(0);
                    var hasText = !r.IsDBNull(1);
                    var hasComment = !r.IsDBNull(2);
                    if (!hasText && !hasComment) continue;
                    if (!notesPartsByItem.TryGetValue(pk, out var parts))
                    {
                        parts = new List<string>();
                        notesPartsByItem[pk] = parts;
                    }
                    if (hasText) parts.Add(r.GetString(1));
                    if (hasComment) parts.Add(r.GetString(2));
                }
            }

            var tagsByItem = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            using (var ts = _conn.CreateCommand())
            {
                ts.Transaction = tx;
                ts.CommandText = $"SELECT item_key, tag_name FROM item_tags WHERE item_key IN ({inClause})";
                BindChunkKeys(ts);
                using var r = ts.ExecuteReader();
                while (r.Read())
                {
                    var ik = r.GetString(0);
                    if (!tagsByItem.TryGetValue(ik, out var tags))
                    {
                        tags = new List<string>();
                        tagsByItem[ik] = tags;
                    }
                    tags.Add(r.GetString(1));
                }
            }

            using var ins = _conn.CreateCommand();
            ins.Transaction = tx;
            ins.CommandText = @"
INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
VALUES ($k, $ti, $cr, $ab, $no, $ta)";
            var pKey = ins.Parameters.Add("$k", SqliteType.Text);
            var pTitle = ins.Parameters.Add("$ti", SqliteType.Text);
            var pCreators = ins.Parameters.Add("$cr", SqliteType.Text);
            var pAbstract = ins.Parameters.Add("$ab", SqliteType.Text);
            var pNotes = ins.Parameters.Add("$no", SqliteType.Text);
            var pTags = ins.Parameters.Add("$ta", SqliteType.Text);
            ins.Prepare();

            foreach (var item in itemsInChunk)
            {
                var creators = ExtractCreatorNames(item.CreatorsJson);
                notesPartsByItem.TryGetValue(item.Key, out var notesParts);
                tagsByItem.TryGetValue(item.Key, out var tags);

                pKey.Value = item.Key;
                pTitle.Value = SearchTextTokenizer.TokenizeForIndex(item.Title);
                pCreators.Value = SearchTextTokenizer.TokenizeForIndex(string.Join(" ", creators));
                pAbstract.Value = SearchTextTokenizer.TokenizeForIndex(item.Abstract);
                pNotes.Value = SearchTextTokenizer.TokenizeForIndex(notesParts is null ? "" : string.Join("\n", notesParts));
                pTags.Value = SearchTextTokenizer.TokenizeForIndex(tags is null ? "" : string.Join(" ", tags));
                ins.ExecuteNonQuery();
            }
        }
    }

    private void MarkItemsDirty(SqliteTransaction? tx, IReadOnlyCollection<string> itemKeys, long updatedAt)
    {
        ArgumentNullException.ThrowIfNull(itemKeys);
        if (itemKeys.Count == 0) return;

        var uniqueKeys = new List<string>(itemKeys.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var key in itemKeys)
        {
            if (seen.Add(key)) uniqueKeys.Add(key);
        }

        for (int offset = 0; offset < uniqueKeys.Count; offset += SqliteInChunkSize)
        {
            var chunkCount = Math.Min(SqliteInChunkSize, uniqueKeys.Count - offset);
            var inClause = string.Join(", ", Enumerable.Range(0, chunkCount).Select(i => $"$k{i}"));

            using var upd = _conn.CreateCommand();
            upd.Transaction = tx;
            upd.CommandText = $"UPDATE items SET sync_state = 'dirty', updated_at = $t WHERE zotero_key IN ({inClause})";
            upd.Parameters.AddWithValue("$t", updatedAt);
            for (int i = 0; i < chunkCount; i++)
            {
                upd.Parameters.AddWithValue($"$k{i}", uniqueKeys[offset + i]);
            }
            upd.ExecuteNonQuery();
        }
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

    public long GetChunkGeneration()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        lock (_versionLock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            _versionConn ??= OpenReadConnection();
            using var cmd = _versionConn.CreateCommand();
            cmd.CommandText = "SELECT generation FROM cache_versions WHERE name = 'chunks'";
            var val = cmd.ExecuteScalar();
            return val is long l ? l : Convert.ToInt64(val ?? 0L);
        }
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

    internal static Dictionary<string, string> GetPrimaryAttachmentKeys(
        SqliteConnection conn,
        IReadOnlyCollection<string> itemKeys)
    {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        if (itemKeys.Count == 0) return result;

        var distinct = itemKeys.Distinct(StringComparer.Ordinal).ToList();
        const int batchSize = 400;

        for (int i = 0; i < distinct.Count; i += batchSize)
        {
            int count = Math.Min(batchSize, distinct.Count - i);
            using var cmd = conn.CreateCommand();
            var placeholders = new string[count];
            for (int j = 0; j < count; j++)
            {
                placeholders[j] = $"$k{j}";
                cmd.Parameters.AddWithValue(placeholders[j], distinct[i + j]);
            }
            cmd.CommandText = $@"
SELECT parent_item_key, MIN(zotero_key)
FROM attachments
WHERE parent_item_key IN ({string.Join(", ", placeholders)})
  AND (LOWER(content_type) = 'application/pdf' OR LOWER(filename) LIKE '%.pdf')
GROUP BY parent_item_key";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                if (!r.IsDBNull(1))
                {
                    result[r.GetString(0)] = r.GetString(1);
                }
            }
        }

        return result;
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

    public string? GetAttachmentParentItemKey(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT parent_item_key FROM attachments WHERE zotero_key = $k LIMIT 1";
        cmd.Parameters.AddWithValue("$k", attachmentKey);
        return cmd.ExecuteScalar() as string;
    }

    public List<string> GetItemKeysWithTag(string tag)
    {
        var trimmed = tag.Trim();
        if (string.IsNullOrEmpty(trimmed)) return new List<string>();
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT DISTINCT item_key FROM item_tags WHERE tag_name = $tag ORDER BY item_key";
        cmd.Parameters.AddWithValue("$tag", trimmed);
        var keys = new List<string>();
        using var r = cmd.ExecuteReader();
        while (r.Read()) keys.Add(r.GetString(0));
        return keys;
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

    public object BuildItemsRemoveDelta(IEnumerable<string> itemKeys)
    {
        var distinctKeys = itemKeys
            .Where(k => !string.IsNullOrWhiteSpace(k))
            .Distinct(StringComparer.Ordinal)
            .ToArray();
        return new
        {
            removeItemKeys = distinctKeys,
        };
    }

    public object BuildCollectionUpsertDelta(string collectionKey)
    {
        var collection = GetCollection(collectionKey);
        return new
        {
            upsertCollections = collection is not null ? new[] { collection } : Array.Empty<object>(),
        };
    }

    public object BuildCollectionDeleteDelta(string collectionKey, IReadOnlyList<string>? previousChildKeys = null)
    {
        var reparented = new List<object>();
        if (previousChildKeys is not null)
        {
            foreach (var childKey in previousChildKeys)
            {
                var col = GetCollection(childKey);
                if (col is not null) reparented.Add(col);
            }
        }

        if (reparented.Count > 0)
        {
            return new
            {
                removeCollectionKeys = new[] { collectionKey },
                upsertCollections = reparented,
            };
        }

        return new
        {
            removeCollectionKeys = new[] { collectionKey },
        };
    }

    private const int FilterKeyBatchSize = 500;

    private List<object> ReadLibraryItems(SqliteConnection conn, SqliteTransaction tx, IReadOnlyList<string>? filterKeys)
    {
        if (filterKeys is not null && filterKeys.Count == 0)
        {
            return new List<object>();
        }

        var batches = new List<IReadOnlyList<string>?>();
        if (filterKeys is null)
        {
            batches.Add(null);
        }
        else
        {
            for (int offset = 0; offset < filterKeys.Count; offset += FilterKeyBatchSize)
            {
                var count = Math.Min(FilterKeyBatchSize, filterKeys.Count - offset);
                var batch = new string[count];
                for (int i = 0; i < count; i++) batch[i] = filterKeys[offset + i];
                batches.Add(batch);
            }
        }

        static string? BuildInClause(IReadOnlyList<string>? batch) =>
            batch is null ? null : string.Join(", ", Enumerable.Range(0, batch.Count).Select(i => $"$k{i}"));

        static void BindBatchKeys(SqliteCommand cmd, IReadOnlyList<string>? batch)
        {
            if (batch is null) return;
            for (int i = 0; i < batch.Count; i++)
            {
                cmd.Parameters.AddWithValue($"$k{i}", batch[i]);
            }
        }

        var colMap = new Dictionary<string, List<string>>();
        foreach (var batch in batches)
        {
            var inClause = BuildInClause(batch);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = inClause is null
                ? "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key"
                : $"SELECT item_key, collection_key FROM collection_items WHERE item_key IN ({inClause}) ORDER BY item_key, collection_key";
            BindBatchKeys(cmd, batch);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var ik = r.GetString(0);
                if (!colMap.TryGetValue(ik, out var list)) colMap[ik] = list = new();
                list.Add(r.GetString(1));
            }
        }

        var tagMap = new Dictionary<string, List<string>>();
        foreach (var batch in batches)
        {
            var inClause = BuildInClause(batch);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = inClause is null
                ? "SELECT item_key, tag_name FROM item_tags ORDER BY item_key, tag_name"
                : $"SELECT item_key, tag_name FROM item_tags WHERE item_key IN ({inClause}) ORDER BY item_key, tag_name";
            BindBatchKeys(cmd, batch);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var ik = r.GetString(0);
                if (!tagMap.TryGetValue(ik, out var list)) tagMap[ik] = list = new();
                list.Add(r.GetString(1));
            }
        }

        var annCounts = new Dictionary<string, int>();
        foreach (var batch in batches)
        {
            var inClause = BuildInClause(batch);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = inClause is null
                ? "SELECT attachment_key, COUNT(*) FROM annotations GROUP BY attachment_key"
                : $"SELECT attachment_key, COUNT(*) FROM annotations WHERE parent_item_key IN ({inClause}) GROUP BY attachment_key";
            BindBatchKeys(cmd, batch);
            using var r = cmd.ExecuteReader();
            while (r.Read()) annCounts[r.GetString(0)] = r.GetInt32(1);
        }

        var attMap = new Dictionary<string, List<object>>();
        foreach (var batch in batches)
        {
            var inClause = BuildInClause(batch);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            var whereAtt = inClause is null ? "" : $"WHERE parent_item_key IN ({inClause}) ";
            cmd.CommandText = $@"
SELECT zotero_key, parent_item_key, title, filename, content_type, zotero_link_mode,
       local_state, remote_backend, url, size_bytes, page_count, last_read_page,
       last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop
FROM attachments {whereAtt}ORDER BY parent_item_key, filename, zotero_key";
            BindBatchKeys(cmd, batch);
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
        foreach (var batch in batches)
        {
            var inClause = BuildInClause(batch);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            var whereNote = inClause is null ? "" : $"WHERE parent_item_key IN ({inClause}) ";
            cmd.CommandText = $"SELECT parent_item_key, zotero_key, title, substr(markdown, 1, 1024), updated_at FROM notes {whereNote}ORDER BY parent_item_key, updated_at, zotero_key";
            BindBatchKeys(cmd, batch);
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

        var itemRows = new List<(int? Year, string Title, string Key, object Item)>();
        foreach (var batch in batches)
        {
            var inClause = BuildInClause(batch);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = tx;
            var whereItem = inClause is null ? "" : $"WHERE zotero_key IN ({inClause}) ";
            cmd.CommandText = $@"
SELECT zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id,
       abstract, url, date_raw, starred, read_status, trashed_at,
       cover_annotation_key, primary_attachment_key, created_at, updated_at
FROM items
{whereItem}ORDER BY CASE WHEN year IS NULL THEN 1 ELSE 0 END, year DESC, title ASC, zotero_key ASC";
            BindBatchKeys(cmd, batch);
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var key = r.GetString(0);
                var title = r.GetString(2);
                int? rawYear = r.IsDBNull(4) ? null : r.GetInt32(4);
                var item = new
                {
                    key,
                    title,
                    authors = ExtractCreatorNames(r.IsDBNull(3) ? "[]" : r.GetString(3)),
                    year = rawYear ?? 0,
                    venue = r.IsDBNull(5) ? "" : r.GetString(5),
                    kind = r.GetString(1),
                    doi = r.IsDBNull(6) ? null : r.GetString(6),
                    arxiv = r.IsDBNull(7) ? null : r.GetString(7),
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
                };
                itemRows.Add((rawYear, title, key, item));
            }
        }

        if (batches.Count > 1)
        {
            itemRows.Sort((a, b) =>
            {
                if (a.Year.HasValue != b.Year.HasValue) return a.Year.HasValue ? -1 : 1;
                if (a.Year.HasValue && a.Year.Value != b.Year!.Value) return b.Year.Value.CompareTo(a.Year.Value);
                var titleCmp = StringComparer.Ordinal.Compare(a.Title, b.Title);
                return titleCmp != 0 ? titleCmp : StringComparer.Ordinal.Compare(a.Key, b.Key);
            });
        }

        return itemRows.Select(x => x.Item).ToList();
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
        JsonElement rectsElement;
        using (var rectsDoc = JsonDocument.Parse(rectsJson))
        {
            rectsElement = rectsDoc.RootElement.Clone();
        }
        var posJson = JsonSerializer.Serialize(new { pageIndex, pageLabel, rects = rectsElement });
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
        return new { key, type, color, pageIndex, pageLabel, text = text ?? "", comment = comment ?? "", rects = rectsElement, sortIndex, syncState = "dirty", updatedAt = now };
    }

    public object SaveNote(JsonElement p)
    {
        var itemKey = RequireString(p, "itemKey", "Missing itemKey.");
        var noteKey = p.TryGetProperty("noteKey", out var nk) && nk.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(nk.GetString())
            ? nk.GetString()!.Trim()
            : NewZoteroKey();
        var markdown = p.TryGetProperty("markdown", out var md) && md.ValueKind == JsonValueKind.String ? md.GetString() ?? "" : "";
        var title = markdown.Split('\n').FirstOrDefault()?.TrimStart('#', ' ').Trim();
        if (string.IsNullOrEmpty(title)) title = "Note";
        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            using (var check = _conn.CreateCommand())
            {
                check.Transaction = tx;
                check.CommandText = "SELECT parent_item_key FROM notes WHERE zotero_key = $k";
                check.Parameters.AddWithValue("$k", noteKey);
                var existingParent = check.ExecuteScalar() as string;
                if (existingParent is not null && !string.Equals(existingParent, itemKey, StringComparison.Ordinal))
                {
                    throw new RpcException($"Note {noteKey} belongs to a different item and cannot be updated under item {itemKey}.", "invalidFormat");
                }
            }
            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ($k, $pk, $ti, $md, 0, 'dirty', $t)
ON CONFLICT(zotero_key) DO UPDATE SET title = excluded.title, markdown = excluded.markdown, sync_state = 'dirty', updated_at = excluded.updated_at
WHERE notes.parent_item_key = excluded.parent_item_key";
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

    private List<string> QueryKeys(SqliteTransaction tx, string sql, string paramName, string paramValue)
    {
        var keys = new List<string>();
        using var cmd = _conn.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = sql;
        cmd.Parameters.AddWithValue(paramName, paramValue);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            keys.Add(r.GetString(0));
        }
        return keys;
    }

    private void EnqueueOutboxDelete(SqliteTransaction tx, string entityType, string entityKey, long now)
    {
        using var ob = _conn.CreateCommand();
        ob.Transaction = tx;
        ob.CommandText = "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ($et, $ek, 'delete', $wt, $t)";
        ob.Parameters.AddWithValue("$et", entityType);
        ob.Parameters.AddWithValue("$ek", entityKey);
        ob.Parameters.AddWithValue("$wt", Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant());
        ob.Parameters.AddWithValue("$t", now);
        ob.ExecuteNonQuery();
    }

    public void DeleteEntity(string table, string outboxType, string key)
    {
        if (table == "items")
        {
            PurgeItems(new[] { key });
            return;
        }

        var (deleteSql, parentLookupSql) = table switch
        {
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

            List<string>? childAnnotationKeys = null;
            if (table == "attachments")
            {
                childAnnotationKeys = QueryKeys(tx, "SELECT zotero_key FROM annotations WHERE attachment_key = $k", "$k", key);
            }

            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = deleteSql;
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }

            if (!string.IsNullOrEmpty(parentItemKey))
            {
                RefreshFtsItem(tx, parentItemKey);
            }

            if (childAnnotationKeys is not null)
            {
                foreach (var annKey in childAnnotationKeys)
                {
                    EnqueueOutboxDelete(tx, "annotation", annKey, now);
                }
            }
            EnqueueOutboxDelete(tx, outboxType, key, now);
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

    public (string? relPath, string? remoteObjectKey, string? remoteProviderId, string? sha256, string? remoteBackend) GetAttachmentBlobInfo(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT rel_path, remote_object_key, remote_provider_id, sha256, remote_backend FROM attachments WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", attachmentKey);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return (null, null, null, null, null);
        return (
            r.IsDBNull(0) ? null : r.GetString(0),
            r.IsDBNull(1) ? null : r.GetString(1),
            r.IsDBNull(2) ? null : r.GetString(2),
            r.IsDBNull(3) ? null : r.GetString(3),
            r.IsDBNull(4) ? null : r.GetString(4));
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
        var title = RequireString(p, "title", "Title is required.");
        var key = NewZoteroKey();
        var itemType = ReadOptionalString(p, "itemType")
            ?? ReadOptionalString(p, "kind")
            ?? "journalArticle";
        var authors = ReadStringList(p, "authors");
        var creatorsJson = SerializeCreators(authors);
        var dateRaw = ReadOptionalString(p, "dateRaw");
        int? year = ReadOptionalInt(p, "year");
        if (!year.HasValue && !string.IsNullOrWhiteSpace(dateRaw) && dateRaw.Length >= 4 && int.TryParse(dateRaw[..4], out var parsedYear))
        {
            year = parsedYear;
        }
        var venue = ReadOptionalString(p, "venue");
        var doi = LibraryCliService.NormalizeDoi(ReadOptionalString(p, "doi"));
        var arxiv = LibraryCliService.NormalizeArxivId(ReadOptionalString(p, "arxiv") ?? ReadOptionalString(p, "arxivID"));
        var url = ReadOptionalString(p, "url");
        var abs = ReadOptionalString(p, "abstract");
        var collectionKeys = ReadStringList(p, "collectionKeys");
        var tags = ReadStringList(p, "tags");
        var rawZoteroJson = BuildRawBibJson(null, p);
        var now = NowMs();

        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            using (var cmd = _conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url, abstract, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, $it, $ti, $cr, $yr, $dr, $ve, $doi, $ax, $ur, $ab, $fp, $rz, 0, 'dirty', $t, $t)";
                cmd.Parameters.AddWithValue("$k", key);
                cmd.Parameters.AddWithValue("$it", itemType);
                cmd.Parameters.AddWithValue("$ti", title);
                cmd.Parameters.AddWithValue("$cr", creatorsJson);
                cmd.Parameters.AddWithValue("$yr", (object?)year ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$dr", (object?)dateRaw ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ve", (object?)venue ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$doi", (object?)doi ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ax", (object?)arxiv ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ur", (object?)url ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$ab", (object?)abs ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$fp", $"library/{key}");
                cmd.Parameters.AddWithValue("$rz", rawZoteroJson);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }

            foreach (var ck in collectionKeys.Distinct(StringComparer.Ordinal))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES ($ck, $ik)";
                cmd.Parameters.AddWithValue("$ck", ck);
                cmd.Parameters.AddWithValue("$ik", key);
                cmd.ExecuteNonQuery();
            }

            foreach (var tag in tags.Distinct(StringComparer.OrdinalIgnoreCase))
            {
                using (var tCmd = _conn.CreateCommand())
                {
                    tCmd.Transaction = tx;
                    tCmd.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($n)";
                    tCmd.Parameters.AddWithValue("$n", tag);
                    tCmd.ExecuteNonQuery();
                }
                using (var itCmd = _conn.CreateCommand())
                {
                    itCmd.Transaction = tx;
                    itCmd.CommandText = "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $n, 0)";
                    itCmd.Parameters.AddWithValue("$ik", key);
                    itCmd.Parameters.AddWithValue("$n", tag);
                    itCmd.ExecuteNonQuery();
                }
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

    public string UpdateItem(JsonElement p)
    {
        var key = ReadFirstString(p, "itemKey", "key")
            ?? throw new RpcException("Missing itemKey.", "invalidFormat");
        var now = NowMs();

        lock (_lock)
        {
            string? existingRawJson;
            using (var check = _conn.CreateCommand())
            {
                check.CommandText = "SELECT raw_zotero_json FROM items WHERE zotero_key = $k";
                check.Parameters.AddWithValue("$k", key);
                var scalar = check.ExecuteScalar();
                if (scalar is null || scalar == DBNull.Value)
                {
                    throw new RpcException($"Item not found: {key}", "notFound");
                }
                existingRawJson = scalar as string;
            }

            var updates = new List<string>();
            using var tx = _conn.BeginTransaction();
            using var cmd = _conn.CreateCommand();
            cmd.Transaction = tx;

            if (p.TryGetProperty("title", out var tiEl) && tiEl.ValueKind == JsonValueKind.String)
            {
                var t = tiEl.GetString()?.Trim();
                if (!string.IsNullOrEmpty(t))
                {
                    updates.Add("title = $ti");
                    cmd.Parameters.AddWithValue("$ti", t);
                }
            }
            if (p.TryGetProperty("itemType", out var itEl) && itEl.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(itEl.GetString()))
            {
                updates.Add("item_type = $it");
                cmd.Parameters.AddWithValue("$it", itEl.GetString()!.Trim());
            }
            else if (p.TryGetProperty("kind", out var kdEl) && kdEl.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(kdEl.GetString()))
            {
                updates.Add("item_type = $it");
                cmd.Parameters.AddWithValue("$it", kdEl.GetString()!.Trim());
            }
            if (p.TryGetProperty("authors", out var auEl) && auEl.ValueKind == JsonValueKind.Array)
            {
                updates.Add("creators_json = $cr");
                cmd.Parameters.AddWithValue("$cr", SerializeCreators(ReadStringList(p, "authors")));
            }
            if (p.TryGetProperty("year", out var yrEl))
            {
                updates.Add("year = $yr");
                int? y = yrEl.ValueKind == JsonValueKind.Number && yrEl.TryGetInt32(out var yi) ? yi
                    : yrEl.ValueKind == JsonValueKind.String && int.TryParse(yrEl.GetString(), out var ys) ? ys
                    : null;
                cmd.Parameters.AddWithValue("$yr", (object?)y ?? DBNull.Value);
            }
            if (p.TryGetProperty("dateRaw", out var drEl))
            {
                updates.Add("date_raw = $dr");
                var dr = drEl.ValueKind == JsonValueKind.String ? NullIfEmpty(drEl.GetString()) : null;
                cmd.Parameters.AddWithValue("$dr", (object?)dr ?? DBNull.Value);
            }
            if (p.TryGetProperty("venue", out var veEl))
            {
                updates.Add("venue = $ve");
                var ve = veEl.ValueKind == JsonValueKind.String ? NullIfEmpty(veEl.GetString()) : null;
                cmd.Parameters.AddWithValue("$ve", (object?)ve ?? DBNull.Value);
            }
            if (p.TryGetProperty("doi", out var doiEl))
            {
                updates.Add("doi = $doi");
                var d = doiEl.ValueKind == JsonValueKind.String ? LibraryCliService.NormalizeDoi(doiEl.GetString()) : null;
                cmd.Parameters.AddWithValue("$doi", (object?)d ?? DBNull.Value);
            }
            if (p.TryGetProperty("arxiv", out var axEl) || p.TryGetProperty("arxivID", out axEl))
            {
                updates.Add("arxiv_id = $ax");
                var ax = axEl.ValueKind == JsonValueKind.String ? LibraryCliService.NormalizeArxivId(axEl.GetString()) : null;
                cmd.Parameters.AddWithValue("$ax", (object?)ax ?? DBNull.Value);
            }
            if (p.TryGetProperty("url", out var urEl))
            {
                updates.Add("url = $ur");
                var u = urEl.ValueKind == JsonValueKind.String ? NullIfEmpty(urEl.GetString()) : null;
                cmd.Parameters.AddWithValue("$ur", (object?)u ?? DBNull.Value);
            }
            if (p.TryGetProperty("abstract", out var abEl))
            {
                updates.Add("abstract = $ab");
                var ab = abEl.ValueKind == JsonValueKind.String ? abEl.GetString()?.Trim() : null;
                cmd.Parameters.AddWithValue("$ab", (object?)ab ?? DBNull.Value);
            }

            var updatedRawJson = BuildRawBibJson(existingRawJson, p);
            if (!string.Equals(updatedRawJson, existingRawJson ?? "{}", StringComparison.Ordinal))
            {
                updates.Add("raw_zotero_json = $rz");
                cmd.Parameters.AddWithValue("$rz", updatedRawJson);
            }

            updates.Add("sync_state = 'dirty'");
            updates.Add("updated_at = $t");
            cmd.Parameters.AddWithValue("$t", now);
            cmd.Parameters.AddWithValue("$k", key);
            cmd.CommandText = $"UPDATE items SET {string.Join(", ", updates)} WHERE zotero_key = $k";
            cmd.ExecuteNonQuery();
            RefreshFtsItem(tx, key);
            tx.Commit();
        }
        return key;
    }

    public string UpdateItemState(JsonElement p)
    {
        var key = ReadFirstString(p, "itemKey", "key")
            ?? throw new RpcException("Missing itemKey.", "invalidFormat");
        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            if (p.TryGetProperty("starred", out var st) && (st.ValueKind == JsonValueKind.True || st.ValueKind == JsonValueKind.False))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET starred = $s, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$s", st.GetBoolean() ? 1 : 0);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            if (p.TryGetProperty("readStatus", out var rs))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET read_status = $r, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                var val = rs.ValueKind == JsonValueKind.String ? NullIfEmpty(rs.GetString()) : null;
                cmd.Parameters.AddWithValue("$r", (object?)val ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            if (p.TryGetProperty("coverAnnotationKey", out var cov))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET cover_annotation_key = $c, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                var val = cov.ValueKind == JsonValueKind.String ? NullIfEmpty(cov.GetString()) : null;
                cmd.Parameters.AddWithValue("$c", (object?)val ?? DBNull.Value);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }
        return key;
    }

    public void TrashItems(IReadOnlyList<string> keys)
    {
        if (keys.Count == 0) return;
        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            foreach (var key in keys.Distinct(StringComparer.Ordinal))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET trashed_at = $tr, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$tr", now);
                cmd.Parameters.AddWithValue("$t", now);
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public void RestoreItem(string key) => RestoreItems(new[] { key });

    public void RestoreItems(IReadOnlyList<string> keys)
    {
        if (keys.Count == 0) return;
        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            foreach (var key in keys.Distinct(StringComparer.Ordinal))
            {
                using var cmd = _conn.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE items SET trashed_at = NULL, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
                cmd.Parameters.AddWithValue("$t", now);
                cmd.Parameters.AddWithValue("$k", key);
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public void PurgeItems(IReadOnlyList<string> keys)
    {
        if (keys.Count == 0) return;
        var now = NowMs();
        var localPathsToDelete = new List<string>();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            foreach (var key in keys.Distinct(StringComparer.Ordinal))
            {
                var childAttachmentKeys = new List<string>();
                using (var attSel = _conn.CreateCommand())
                {
                    attSel.Transaction = tx;
                    attSel.CommandText = "SELECT zotero_key, rel_path, remote_backend, remote_object_key, remote_provider_id FROM attachments WHERE parent_item_key = $k";
                    attSel.Parameters.AddWithValue("$k", key);
                    using var r = attSel.ExecuteReader();
                    while (r.Read())
                    {
                        var attKey = r.GetString(0);
                        childAttachmentKeys.Add(attKey);
                        var relPath = r.IsDBNull(1) ? null : r.GetString(1);
                        var remoteBackend = r.IsDBNull(2) ? null : r.GetString(2);
                        var remoteObjectKey = r.IsDBNull(3) ? null : r.GetString(3);
                        var remoteProviderId = r.IsDBNull(4) ? null : r.GetString(4);
                        if (!string.IsNullOrWhiteSpace(relPath))
                            localPathsToDelete.Add(relPath);
                        if (!string.IsNullOrWhiteSpace(remoteObjectKey))
                            EnqueuePendingBlobDelete(tx, attKey, remoteBackend ?? "", remoteObjectKey, remoteProviderId, now);
                    }
                }
                var childNoteKeys = QueryKeys(tx, "SELECT zotero_key FROM notes WHERE parent_item_key = $k", "$k", key);
                var childAnnotationKeys = QueryKeys(
                    tx,
                    "SELECT DISTINCT zotero_key FROM annotations WHERE parent_item_key = $k OR attachment_key IN (SELECT zotero_key FROM attachments WHERE parent_item_key = $k)",
                    "$k",
                    key);
                using (var fts = _conn.CreateCommand())
                {
                    fts.Transaction = tx;
                    fts.CommandText = "DELETE FROM fts_items WHERE item_key = $k";
                    fts.Parameters.AddWithValue("$k", key);
                    fts.ExecuteNonQuery();
                }
                using (var cmd = _conn.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = "DELETE FROM items WHERE zotero_key = $k";
                    cmd.Parameters.AddWithValue("$k", key);
                    cmd.ExecuteNonQuery();
                }
                foreach (var annKey in childAnnotationKeys)
                {
                    EnqueueOutboxDelete(tx, "annotation", annKey, now);
                }
                foreach (var noteKey in childNoteKeys)
                {
                    EnqueueOutboxDelete(tx, "note", noteKey, now);
                }
                foreach (var attKey in childAttachmentKeys)
                {
                    EnqueueOutboxDelete(tx, "attachment", attKey, now);
                }
                EnqueueOutboxDelete(tx, "item", key, now);
            }
            tx.Commit();
        }

        foreach (var relPath in localPathsToDelete)
        {
            try
            {
                var full = ResolveSafePath(relPath);
                if (File.Exists(full)) File.Delete(full);
            }
            catch { }
        }
    }

    public void OrganizeItems(
        IReadOnlyList<string> itemKeys,
        IReadOnlyList<string> addCollections,
        IReadOnlyList<string> removeCollections,
        IReadOnlyList<string> addTags,
        IReadOnlyList<string> removeTags)
    {
        if (itemKeys.Count == 0) return;
        var now = NowMs();
        var cleanAddCols = addCollections.Where(s => !string.IsNullOrWhiteSpace(s)).Select(s => s.Trim()).Distinct(StringComparer.Ordinal).ToList();
        var cleanRmCols = removeCollections.Where(s => !string.IsNullOrWhiteSpace(s)).Select(s => s.Trim()).Distinct(StringComparer.Ordinal).ToList();
        var cleanAddTags = addTags.Where(s => !string.IsNullOrWhiteSpace(s)).Select(s => s.Trim()).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        var cleanRmTags = removeTags.Where(s => !string.IsNullOrWhiteSpace(s)).Select(s => s.Trim()).Distinct(StringComparer.OrdinalIgnoreCase).ToList();

        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            foreach (var tag in cleanAddTags)
            {
                using var tCmd = _conn.CreateCommand();
                tCmd.Transaction = tx;
                tCmd.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($n)";
                tCmd.Parameters.AddWithValue("$n", tag);
                tCmd.ExecuteNonQuery();
            }

            var changedItems = new List<string>();
            foreach (var itemKey in itemKeys.Distinct(StringComparer.Ordinal))
            {
                bool changed = false;
                foreach (var ck in cleanAddCols)
                {
                    using var cmd = _conn.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES ($ck, $ik)";
                    cmd.Parameters.AddWithValue("$ck", ck);
                    cmd.Parameters.AddWithValue("$ik", itemKey);
                    if (cmd.ExecuteNonQuery() > 0) changed = true;
                }
                foreach (var ck in cleanRmCols)
                {
                    using var cmd = _conn.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = "DELETE FROM collection_items WHERE collection_key = $ck AND item_key = $ik";
                    cmd.Parameters.AddWithValue("$ck", ck);
                    cmd.Parameters.AddWithValue("$ik", itemKey);
                    if (cmd.ExecuteNonQuery() > 0) changed = true;
                }
                foreach (var tag in cleanAddTags)
                {
                    using var cmd = _conn.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $n, 0)";
                    cmd.Parameters.AddWithValue("$ik", itemKey);
                    cmd.Parameters.AddWithValue("$n", tag);
                    if (cmd.ExecuteNonQuery() > 0) changed = true;
                }
                foreach (var tag in cleanRmTags)
                {
                    using var cmd = _conn.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = "DELETE FROM item_tags WHERE item_key = $ik AND tag_name = $n COLLATE NOCASE";
                    cmd.Parameters.AddWithValue("$ik", itemKey);
                    cmd.Parameters.AddWithValue("$n", tag);
                    if (cmd.ExecuteNonQuery() > 0) changed = true;
                }
                if (changed)
                {
                    changedItems.Add(itemKey);
                }
            }
            if (changedItems.Count > 0)
            {
                MarkItemsDirty(tx, changedItems, now);
                RefreshFtsItems(tx, changedItems);
            }
            tx.Commit();
        }
    }

    public object GetItemMembership(string itemKey)
    {
        using var conn = OpenReadConnection();
        var collectionKeys = new List<string>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT collection_key FROM collection_items WHERE item_key = $k ORDER BY collection_key";
            cmd.Parameters.AddWithValue("$k", itemKey);
            using var r = cmd.ExecuteReader();
            while (r.Read()) collectionKeys.Add(r.GetString(0));
        }
        var tags = new List<string>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = "SELECT tag_name FROM item_tags WHERE item_key = $k ORDER BY tag_name";
            cmd.Parameters.AddWithValue("$k", itemKey);
            using var r = cmd.ExecuteReader();
            while (r.Read()) tags.Add(r.GetString(0));
        }
        return new
        {
            itemKey,
            collectionKeys,
            tags,
            delta = BuildItemUpsertDelta(itemKey),
        };
    }

    public void RenameTag(string from, string to)
    {
        var src = from.Trim();
        var dst = to.Trim();
        if (string.IsNullOrEmpty(src) || string.IsNullOrEmpty(dst))
            throw new RpcException("Tag names must not be empty.", "invalidFormat");
        if (string.Equals(src, dst, StringComparison.Ordinal)) return;

        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            var affectedItems = new List<string>();
            using (var sel = _conn.CreateCommand())
            {
                sel.Transaction = tx;
                sel.CommandText = "SELECT item_key FROM item_tags WHERE tag_name = $from";
                sel.Parameters.AddWithValue("$from", src);
                using var r = sel.ExecuteReader();
                while (r.Read()) affectedItems.Add(r.GetString(0));
            }

            using (var ins = _conn.CreateCommand())
            {
                ins.Transaction = tx;
                ins.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($to)";
                ins.Parameters.AddWithValue("$to", dst);
                ins.ExecuteNonQuery();
            }

            if (affectedItems.Count > 0)
            {
                using var insMap = _conn.CreateCommand();
                insMap.Transaction = tx;
                insMap.CommandText = "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) SELECT item_key, $to, 0 FROM item_tags WHERE tag_name = $from";
                insMap.Parameters.AddWithValue("$to", dst);
                insMap.Parameters.AddWithValue("$from", src);
                insMap.ExecuteNonQuery();
            }

            using (var delMap = _conn.CreateCommand())
            {
                delMap.Transaction = tx;
                delMap.CommandText = "DELETE FROM item_tags WHERE tag_name = $from";
                delMap.Parameters.AddWithValue("$from", src);
                delMap.ExecuteNonQuery();
            }
            using (var delTag = _conn.CreateCommand())
            {
                delTag.Transaction = tx;
                delTag.CommandText = "DELETE FROM tags WHERE name = $from";
                delTag.Parameters.AddWithValue("$from", src);
                delTag.ExecuteNonQuery();
            }

            if (affectedItems.Count > 0)
            {
                MarkItemsDirty(tx, affectedItems, now);
                RefreshFtsItems(tx, affectedItems);
            }

            tx.Commit();
        }
    }

    public void DeleteTag(string tag)
    {
        var trimmed = tag.Trim();
        if (string.IsNullOrEmpty(trimmed))
            throw new RpcException("Tag name must not be empty.", "invalidFormat");

        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            var affectedItems = new List<string>();
            using (var sel = _conn.CreateCommand())
            {
                sel.Transaction = tx;
                sel.CommandText = "SELECT item_key FROM item_tags WHERE tag_name = $tag";
                sel.Parameters.AddWithValue("$tag", trimmed);
                using var r = sel.ExecuteReader();
                while (r.Read()) affectedItems.Add(r.GetString(0));
            }

            using (var delMap = _conn.CreateCommand())
            {
                delMap.Transaction = tx;
                delMap.CommandText = "DELETE FROM item_tags WHERE tag_name = $tag";
                delMap.Parameters.AddWithValue("$tag", trimmed);
                delMap.ExecuteNonQuery();
            }
            using (var delTag = _conn.CreateCommand())
            {
                delTag.Transaction = tx;
                delTag.CommandText = "DELETE FROM tags WHERE name = $tag";
                delTag.Parameters.AddWithValue("$tag", trimmed);
                delTag.ExecuteNonQuery();
            }

            if (affectedItems.Count > 0)
            {
                MarkItemsDirty(tx, affectedItems, now);
                RefreshFtsItems(tx, affectedItems);
            }

            tx.Commit();
        }
    }

    public void UpdateAnnotation(JsonElement p)
    {
        var key = RequireString(p, "key", "Missing annotation key.");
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

    public void MarkAttachmentLocal(string attachmentKey, string localState = "present")
    {
        var normalizedState = string.Equals(localState, "dirty", StringComparison.Ordinal) ? "dirty" : "present";
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET local_state = $ls, last_accessed_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$ls", normalizedState);
            cmd.Parameters.AddWithValue("$t", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public string? GetAttachmentLocalState(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT local_state FROM attachments WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", attachmentKey);
        return cmd.ExecuteScalar() as string;
    }

    public static bool HasPdfMagicHeader(string filePath)
    {
        using var fs = File.OpenRead(filePath);
        Span<byte> header = stackalloc byte[5];
        int totalRead = 0;
        while (totalRead < header.Length)
        {
            int read = fs.Read(header[totalRead..]);
            if (read == 0) return false;
            totalRead += read;
        }
        return header[0] == (byte)'%'
            && header[1] == (byte)'P'
            && header[2] == (byte)'D'
            && header[3] == (byte)'F'
            && header[4] == (byte)'-';
    }

    public string ImportLocalPdf(string itemKey, string sourceFilePath)
    {
        if (!File.Exists(sourceFilePath))
            throw new RpcException($"Source file not found: {sourceFilePath}", "notFound");

        if (!HasPdfMagicHeader(sourceFilePath))
            throw new RpcException($"Not a valid PDF file (missing %PDF- header): {sourceFilePath}", "invalidFormat");

        return ImportLocalFile(itemKey, sourceFilePath, "application/pdf", null);
    }

    public string ImportLocalFile(string itemKey, string sourceFilePath, string? contentType = null, string? title = null)
    {
        if (!File.Exists(sourceFilePath))
            throw new RpcException($"Source file not found: {sourceFilePath}", "notFound");

        var attKey = NewZoteroKey();
        var fileName = Path.GetFileName(sourceFilePath);
        var relPath = $"library/{itemKey}/{fileName}";
        var dest = ResolveSafePath(relPath);
        if (File.Exists(dest))
        {
            var stem = Path.GetFileNameWithoutExtension(fileName);
            var ext = Path.GetExtension(fileName);
            fileName = $"{stem}-{attKey}{ext}";
            relPath = $"library/{itemKey}/{fileName}";
            dest = ResolveSafePath(relPath);
        }
        Directory.CreateDirectory(Path.GetDirectoryName(dest)!);
        File.Copy(sourceFilePath, dest, overwrite: true);
        var info = new FileInfo(dest);
        using var sha = SHA256.Create();
        using var fs = File.OpenRead(dest);
        var hash = Convert.ToHexString(sha.ComputeHash(fs)).ToLowerInvariant();
        var resolvedContentType = string.IsNullOrWhiteSpace(contentType) ? InferContentType(fileName) : contentType.Trim();
        var resolvedTitle = string.IsNullOrWhiteSpace(title) ? fileName : title.Trim();
        var now = NowMs();

        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, zotero_link_mode, title, version, sync_state, updated_at)
VALUES ($k, $pk, $fn, $ct, $rp, $sh, $sz, 'dirty', 'imported_file', $ti, 0, 'dirty', $t)";
            cmd.Parameters.AddWithValue("$k", attKey);
            cmd.Parameters.AddWithValue("$pk", itemKey);
            cmd.Parameters.AddWithValue("$fn", fileName);
            cmd.Parameters.AddWithValue("$ct", resolvedContentType);
            cmd.Parameters.AddWithValue("$rp", relPath);
            cmd.Parameters.AddWithValue("$sh", hash);
            cmd.Parameters.AddWithValue("$sz", info.Length);
            cmd.Parameters.AddWithValue("$ti", resolvedTitle);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.ExecuteNonQuery();
        }
        return attKey;
    }

    public string AddLinkAttachment(string itemKey, string url, string? title)
    {
        if (!Uri.TryCreate(url.Trim(), UriKind.Absolute, out var uri)
            || (!uri.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                && !uri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
        {
            throw new RpcException("Only http:// and https:// URLs are supported.", "invalidFormat");
        }

        var attKey = NewZoteroKey();
        var resolvedTitle = !string.IsNullOrWhiteSpace(title) ? title.Trim() : uri.Host;
        var now = NowMs();
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, title, url, version, sync_state, updated_at)
VALUES ($k, $pk, '', 'text/html', '', 'present', 'linked_url', $ti, $ur, 0, 'dirty', $t)";
            cmd.Parameters.AddWithValue("$k", attKey);
            cmd.Parameters.AddWithValue("$pk", itemKey);
            cmd.Parameters.AddWithValue("$ti", resolvedTitle);
            cmd.Parameters.AddWithValue("$ur", uri.AbsoluteUri);
            cmd.Parameters.AddWithValue("$t", now);
            cmd.ExecuteNonQuery();
        }
        return attKey;
    }

    public void RenameAttachment(string attachmentKey, string title)
    {
        var trimmed = title.Trim();
        if (string.IsNullOrEmpty(trimmed))
            throw new RpcException("Attachment title is required.", "invalidFormat");

        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET title = $ti, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$ti", trimmed);
            cmd.Parameters.AddWithValue("$t", NowMs());
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            if (cmd.ExecuteNonQuery() == 0)
                throw new RpcException($"Attachment not found: {attachmentKey}", "notFound");
        }
    }

    public void SetPrimaryAttachment(string itemKey, string attachmentKey)
    {
        lock (_lock)
        {
            using (var check = _conn.CreateCommand())
            {
                check.CommandText = "SELECT COUNT(*) FROM attachments WHERE zotero_key = $ak AND parent_item_key = $ik";
                check.Parameters.AddWithValue("$ak", attachmentKey);
                check.Parameters.AddWithValue("$ik", itemKey);
                var count = Convert.ToInt64(check.ExecuteScalar() ?? 0L);
                if (count == 0)
                    throw new RpcException($"Attachment {attachmentKey} not found on item {itemKey}.", "notFound");
            }
            using (var cmd = _conn.CreateCommand())
            {
                cmd.CommandText = "UPDATE items SET primary_attachment_key = $ak, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $ik";
                cmd.Parameters.AddWithValue("$ak", attachmentKey);
                cmd.Parameters.AddWithValue("$t", NowMs());
                cmd.Parameters.AddWithValue("$ik", itemKey);
                cmd.ExecuteNonQuery();
            }
        }
    }

    public void DeleteAttachment(string attachmentKey)
    {
        string? relPath = null;
        string? parentItemKey = null;
        string? remoteBackend = null;
        string? remoteObjectKey = null;
        string? remoteProviderId = null;
        var now = NowMs();

        lock (_lock)
        {
            using (var sel = _conn.CreateCommand())
            {
                sel.CommandText = "SELECT parent_item_key, rel_path, remote_backend, remote_object_key, remote_provider_id FROM attachments WHERE zotero_key = $k";
                sel.Parameters.AddWithValue("$k", attachmentKey);
                using var r = sel.ExecuteReader();
                if (!r.Read())
                    throw new RpcException($"Attachment not found: {attachmentKey}", "notFound");
                parentItemKey = r.GetString(0);
                relPath = r.IsDBNull(1) ? null : r.GetString(1);
                remoteBackend = r.IsDBNull(2) ? null : r.GetString(2);
                remoteObjectKey = r.IsDBNull(3) ? null : r.GetString(3);
                remoteProviderId = r.IsDBNull(4) ? null : r.GetString(4);
            }

            using var tx = _conn.BeginTransaction();
            var childAnnotationKeys = QueryKeys(tx, "SELECT zotero_key FROM annotations WHERE attachment_key = $k", "$k", attachmentKey);
            if (!string.IsNullOrEmpty(parentItemKey))
            {
                using var clr = _conn.CreateCommand();
                clr.Transaction = tx;
                clr.CommandText = "UPDATE items SET primary_attachment_key = NULL, sync_state = 'dirty', updated_at = $t WHERE zotero_key = $ik AND primary_attachment_key = $ak";
                clr.Parameters.AddWithValue("$t", now);
                clr.Parameters.AddWithValue("$ik", parentItemKey);
                clr.Parameters.AddWithValue("$ak", attachmentKey);
                clr.ExecuteNonQuery();
            }
            if (!string.IsNullOrWhiteSpace(remoteObjectKey))
            {
                EnqueuePendingBlobDelete(tx, attachmentKey, remoteBackend ?? "", remoteObjectKey, remoteProviderId, now);
            }
            using (var del = _conn.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = "DELETE FROM attachments WHERE zotero_key = $k";
                del.Parameters.AddWithValue("$k", attachmentKey);
                del.ExecuteNonQuery();
            }
            if (!string.IsNullOrEmpty(parentItemKey))
            {
                RefreshFtsItem(tx, parentItemKey);
            }
            foreach (var annKey in childAnnotationKeys)
            {
                EnqueueOutboxDelete(tx, "annotation", annKey, now);
            }
            EnqueueOutboxDelete(tx, "attachment", attachmentKey, now);
            tx.Commit();
        }

        if (!string.IsNullOrWhiteSpace(relPath))
        {
            try
            {
                var full = ResolveSafePath(relPath);
                if (File.Exists(full)) File.Delete(full);
            }
            catch { }
        }
    }

    public sealed record AttachmentSyncRecord(
        string Key,
        string ParentItemKey,
        string Filename,
        string? Title,
        string ContentType,
        string RelPath,
        string? Sha256,
        long? SizeBytes,
        long? LocalMtime,
        string LocalState,
        string? RemoteBackend,
        string? RemoteObjectKey,
        string? RemoteProviderId,
        string? RemoteEtag,
        string LinkMode,
        long? LastAccessedAt);

    public sealed record PendingBlobDelete(
        long Id,
        string AttachmentKey,
        string RemoteBackend,
        string RemoteObjectKey,
        string? RemoteProviderId,
        long CreatedAt);

    public List<AttachmentSyncRecord> FetchAttachmentsForSync()
    {
        var list = new List<AttachmentSyncRecord>();
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT zotero_key, parent_item_key, filename, title, content_type, rel_path, sha256, size_bytes,
       local_mtime, local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag,
       zotero_link_mode, last_accessed_at
FROM attachments
ORDER BY zotero_key";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            list.Add(new AttachmentSyncRecord(
                Key: r.GetString(0),
                ParentItemKey: r.GetString(1),
                Filename: r.IsDBNull(2) ? "" : r.GetString(2),
                Title: r.IsDBNull(3) ? null : r.GetString(3),
                ContentType: r.IsDBNull(4) ? "" : r.GetString(4),
                RelPath: r.IsDBNull(5) ? "" : r.GetString(5),
                Sha256: r.IsDBNull(6) ? null : r.GetString(6),
                SizeBytes: r.IsDBNull(7) ? null : r.GetInt64(7),
                LocalMtime: r.IsDBNull(8) ? null : r.GetInt64(8),
                LocalState: r.IsDBNull(9) ? "missing" : r.GetString(9),
                RemoteBackend: r.IsDBNull(10) ? null : r.GetString(10),
                RemoteObjectKey: r.IsDBNull(11) ? null : r.GetString(11),
                RemoteProviderId: r.IsDBNull(12) ? null : r.GetString(12),
                RemoteEtag: r.IsDBNull(13) ? null : r.GetString(13),
                LinkMode: r.IsDBNull(14) ? "linked_url" : r.GetString(14),
                LastAccessedAt: r.IsDBNull(15) ? null : r.GetInt64(15)));
        }
        return list;
    }

    public void MarkAttachmentUploaded(
        string attachmentKey,
        string backend,
        BlobDescriptor descriptor,
        string sha256,
        long sizeBytes,
        long? localMtime,
        long nowMs)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
UPDATE attachments SET
    local_state = 'present',
    remote_backend = $rb,
    remote_object_key = $rk,
    remote_provider_id = $rp,
    remote_etag = $re,
    sha256 = $sh,
    size_bytes = $sz,
    local_mtime = $mt,
    sync_state = 'dirty',
    updated_at = $t
WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$rb", backend);
            cmd.Parameters.AddWithValue("$rk", descriptor.ObjectKey);
            cmd.Parameters.AddWithValue("$rp", (object?)descriptor.ProviderId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$re", (object?)descriptor.Etag ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sh", sha256.ToLowerInvariant());
            cmd.Parameters.AddWithValue("$sz", sizeBytes);
            cmd.Parameters.AddWithValue("$mt", (object?)localMtime ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$t", nowMs);
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public void UpdateAttachmentLocalMetadata(string attachmentKey, long sizeBytes, long? localMtime)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET size_bytes = $sz, local_mtime = $mt, local_state = 'present' WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$sz", sizeBytes);
            cmd.Parameters.AddWithValue("$mt", (object?)localMtime ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public void MarkAttachmentMoved(string attachmentKey, BlobDescriptor descriptor, long nowMs) =>
        MarkAttachmentMoved(attachmentKey, null, descriptor, nowMs);

    public void MarkAttachmentMoved(string attachmentKey, string? backend, BlobDescriptor descriptor, long nowMs)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = backend is null
                ? @"
UPDATE attachments SET
    remote_object_key = $rk,
    remote_provider_id = COALESCE($rp, remote_provider_id),
    remote_etag = COALESCE($re, remote_etag),
    sync_state = 'dirty',
    updated_at = $t
WHERE zotero_key = $k"
                : @"
UPDATE attachments SET
    remote_backend = $rb,
    remote_object_key = $rk,
    remote_provider_id = CASE WHEN LOWER(COALESCE(remote_backend, '')) = LOWER($rb) THEN COALESCE($rp, remote_provider_id) ELSE $rp END,
    remote_etag = COALESCE($re, remote_etag),
    sync_state = 'dirty',
    updated_at = $t
WHERE zotero_key = $k";
            if (backend is not null)
                cmd.Parameters.AddWithValue("$rb", backend);
            cmd.Parameters.AddWithValue("$rk", descriptor.ObjectKey);
            cmd.Parameters.AddWithValue("$rp", (object?)descriptor.ProviderId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$re", (object?)descriptor.Etag ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$t", nowMs);
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public void MarkAttachmentDiscovered(string attachmentKey, string backend, BlobDescriptor descriptor, long nowMs)
    {
        var adoptedFilename = descriptor.ObjectKey.Split('/').LastOrDefault() ?? descriptor.ObjectKey;
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
UPDATE attachments SET
    filename = CASE WHEN local_state = 'missing' THEN $fn ELSE filename END,
    rel_path = CASE WHEN local_state = 'missing' THEN $rk ELSE rel_path END,
    remote_backend = $rb,
    remote_object_key = $rk,
    remote_provider_id = $rp,
    remote_etag = COALESCE($re, remote_etag),
    sha256 = COALESCE($sh, sha256),
    size_bytes = $sz,
    updated_at = $t
WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$fn", adoptedFilename);
            cmd.Parameters.AddWithValue("$rb", backend);
            cmd.Parameters.AddWithValue("$rk", descriptor.ObjectKey);
            cmd.Parameters.AddWithValue("$rp", (object?)descriptor.ProviderId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$re", (object?)descriptor.Etag ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sh", (object?)descriptor.Sha256 ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sz", descriptor.SizeBytes);
            cmd.Parameters.AddWithValue("$t", nowMs);
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public void MarkAttachmentDownloaded(
        string attachmentKey,
        string backend,
        BlobDescriptor descriptor,
        string sha256,
        long sizeBytes,
        long? localMtime,
        long nowSec,
        long nowMs)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = @"
UPDATE attachments SET
    local_state = 'present',
    remote_backend = $rb,
    remote_object_key = $rk,
    remote_provider_id = $rp,
    remote_etag = COALESCE($re, remote_etag),
    sha256 = $sh,
    size_bytes = $sz,
    local_mtime = $mt,
    last_accessed_at = $la,
    updated_at = $t
WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$rb", backend);
            cmd.Parameters.AddWithValue("$rk", descriptor.ObjectKey);
            cmd.Parameters.AddWithValue("$rp", (object?)descriptor.ProviderId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$re", (object?)descriptor.Etag ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sh", sha256.ToLowerInvariant());
            cmd.Parameters.AddWithValue("$sz", sizeBytes);
            cmd.Parameters.AddWithValue("$mt", (object?)localMtime ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$la", nowSec);
            cmd.Parameters.AddWithValue("$t", nowMs);
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public void MarkAttachmentMissing(string attachmentKey, long nowMs)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE attachments SET local_state = 'missing', local_mtime = NULL, updated_at = $t WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$t", nowMs);
            cmd.Parameters.AddWithValue("$k", attachmentKey);
            cmd.ExecuteNonQuery();
        }
    }

    public List<PendingBlobDelete> ListPendingBlobDeletes()
    {
        var list = new List<PendingBlobDelete>();
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT id, attachment_key, remote_backend, remote_object_key, remote_provider_id, created_at FROM pending_blob_deletes ORDER BY id";
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            list.Add(new PendingBlobDelete(
                Id: r.GetInt64(0),
                AttachmentKey: r.GetString(1),
                RemoteBackend: r.GetString(2),
                RemoteObjectKey: r.GetString(3),
                RemoteProviderId: r.IsDBNull(4) ? null : r.GetString(4),
                CreatedAt: r.GetInt64(5)));
        }
        return list;
    }

    public void RemovePendingBlobDelete(long id)
    {
        lock (_lock)
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "DELETE FROM pending_blob_deletes WHERE id = $id";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.ExecuteNonQuery();
        }
    }

    public bool HasAttachmentReferencingRemoteKey(string remoteObjectKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT COUNT(*) FROM attachments WHERE remote_object_key = $rk";
        cmd.Parameters.AddWithValue("$rk", remoteObjectKey);
        return Convert.ToInt64(cmd.ExecuteScalar() ?? 0L) > 0;
    }

    private void EnqueuePendingBlobDelete(
        SqliteTransaction tx,
        string attachmentKey,
        string remoteBackend,
        string remoteObjectKey,
        string? remoteProviderId,
        long nowMs)
    {
        using var cmd = _conn.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = @"
INSERT INTO pending_blob_deletes (attachment_key, remote_backend, remote_object_key, remote_provider_id, created_at)
VALUES ($ak, $rb, $rk, $rp, $t)";
        cmd.Parameters.AddWithValue("$ak", attachmentKey);
        cmd.Parameters.AddWithValue("$rb", remoteBackend);
        cmd.Parameters.AddWithValue("$rk", remoteObjectKey);
        cmd.Parameters.AddWithValue("$rp", (object?)remoteProviderId ?? DBNull.Value);
        cmd.Parameters.AddWithValue("$t", nowMs);
        cmd.ExecuteNonQuery();
    }

    public sealed record AttachmentTargetInfo(
        string Key,
        string LinkMode,
        string RelPath,
        string ContentType,
        string Filename,
        string LocalState,
        string? Url);

    public AttachmentTargetInfo? GetAttachmentTarget(string attachmentKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT zotero_key, zotero_link_mode, rel_path, content_type, filename, local_state, url
FROM attachments WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", attachmentKey);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return null;
        return new AttachmentTargetInfo(
            Key: r.GetString(0),
            LinkMode: r.IsDBNull(1) ? "imported_file" : r.GetString(1),
            RelPath: r.IsDBNull(2) ? "" : r.GetString(2),
            ContentType: r.IsDBNull(3) ? "application/octet-stream" : r.GetString(3),
            Filename: r.IsDBNull(4) ? "" : r.GetString(4),
            LocalState: r.IsDBNull(5) ? "missing" : r.GetString(5),
            Url: r.IsDBNull(6) ? null : r.GetString(6));
    }

    public string? GetItemFolderRelPath(string itemKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT folder_rel_path FROM items WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", itemKey);
        return cmd.ExecuteScalar() as string;
    }

    public sealed record ItemRefreshSnapshot(
        string Key,
        string Title,
        string ItemType,
        List<string> Authors,
        int? Year,
        string? Venue,
        string? Doi,
        string? ArxivId,
        string? Url,
        string? Abstract);

    public ItemRefreshSnapshot? GetItemRefreshSnapshot(string itemKey)
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT zotero_key, title, item_type, creators_json, year, venue, doi, arxiv_id, url, abstract
FROM items WHERE zotero_key = $k";
        cmd.Parameters.AddWithValue("$k", itemKey);
        using var r = cmd.ExecuteReader();
        if (!r.Read()) return null;
        return new ItemRefreshSnapshot(
            Key: r.GetString(0),
            Title: r.IsDBNull(1) ? "" : r.GetString(1),
            ItemType: r.IsDBNull(2) ? "journalArticle" : r.GetString(2),
            Authors: ExtractCreatorNames(r.IsDBNull(3) ? "[]" : r.GetString(3)),
            Year: r.IsDBNull(4) ? null : r.GetInt32(4),
            Venue: r.IsDBNull(5) ? null : r.GetString(5),
            Doi: r.IsDBNull(6) ? null : r.GetString(6),
            ArxivId: r.IsDBNull(7) ? null : r.GetString(7),
            Url: r.IsDBNull(8) ? null : r.GetString(8),
            Abstract: r.IsDBNull(9) ? null : r.GetString(9));
    }

    public sealed record SyncConflictEntry(
        string id,
        string kind,
        string entityKey,
        string itemKey,
        string title,
        string localSummary,
        string remoteSummary,
        string localContent,
        string remoteContent,
        long updatedAt);

    public int CountPendingSyncChanges()
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT
  (SELECT COUNT(*) FROM collections WHERE sync_state IN ('dirty', 'local')) +
  (SELECT COUNT(*) FROM items WHERE sync_state IN ('dirty', 'local')) +
  (SELECT COUNT(*) FROM attachments WHERE sync_state IN ('dirty', 'local')) +
  (SELECT COUNT(*) FROM notes WHERE sync_state IN ('dirty', 'local')) +
  (SELECT COUNT(*) FROM annotations WHERE sync_state IN ('dirty', 'local')) +
  (SELECT COUNT(*) FROM sync_outbox WHERE operation = 'delete' AND (last_error IS NULL OR last_error NOT LIKE 'conflict:%'))";
        return Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
    }

    public int CountConflicts()
    {
        using var conn = OpenReadConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
SELECT
  (SELECT COUNT(*) FROM sync_outbox WHERE last_error LIKE 'conflict:%') +
  (SELECT COUNT(*) FROM (
     SELECT nc.item_key AS item_key
     FROM note_conflicts nc
     JOIN items i ON i.zotero_key = nc.item_key
     WHERE i.trashed_at IS NULL
     UNION
     SELECT n.parent_item_key AS item_key
     FROM notes n
     JOIN items i ON i.zotero_key = n.parent_item_key
     WHERE n.sync_state = 'conflict'
       AND i.trashed_at IS NULL
       AND NOT EXISTS (
         SELECT 1 FROM sync_outbox o
         WHERE o.entity_type = 'note' AND o.entity_key = n.zotero_key AND o.last_error LIKE 'conflict:%'
       )
  ))";
        return Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
    }

    public void ReconcileNoteConflicts()
    {
        var items = new List<(string Key, string FolderRel)>();
        using (var conn = OpenReadConnection())
        using (var sel = conn.CreateCommand())
        {
            sel.CommandText = "SELECT zotero_key, folder_rel_path FROM items WHERE trashed_at IS NULL";
            using var r = sel.ExecuteReader();
            while (r.Read())
            {
                items.Add((r.GetString(0), r.IsDBNull(1) ? "" : r.GetString(1)));
            }
        }

        var onDisk = new Dictionary<(string ItemKey, string FileName), long>();
        foreach (var (key, folderRel) in items)
        {
            if (string.IsNullOrWhiteSpace(folderRel)) continue;
            string folderPath;
            try { folderPath = ResolveSafePath(folderRel); }
            catch { continue; }
            if (!Directory.Exists(folderPath)) continue;

            foreach (var file in Directory.GetFiles(folderPath, "notes.conflict-*.md"))
            {
                var fileName = Path.GetFileName(file);
                var mtime = new DateTimeOffset(File.GetLastWriteTimeUtc(file)).ToUnixTimeSeconds();
                onDisk[(key, fileName)] = mtime;
            }
        }

        lock (_lock)
        {
            var existing = new HashSet<(string ItemKey, string FileName)>();
            using (var sel = _conn.CreateCommand())
            {
                sel.CommandText = "SELECT item_key, file_name FROM note_conflicts";
                using var r = sel.ExecuteReader();
                while (r.Read())
                {
                    existing.Add((r.GetString(0), r.GetString(1)));
                }
            }

            var toDelete = existing.Where(k => !onDisk.ContainsKey(k)).ToList();
            var toUpsert = onDisk.Where(kv => !existing.Contains(kv.Key)).ToList();
            if (toDelete.Count == 0 && toUpsert.Count == 0)
            {
                return;
            }

            using var tx = _conn.BeginTransaction();
            foreach (var (itemKey, fileName) in toDelete)
            {
                using var del = _conn.CreateCommand();
                del.Transaction = tx;
                del.CommandText = "DELETE FROM note_conflicts WHERE item_key = $ik AND file_name = $fn";
                del.Parameters.AddWithValue("$ik", itemKey);
                del.Parameters.AddWithValue("$fn", fileName);
                del.ExecuteNonQuery();
            }
            foreach (var ((itemKey, fileName), updatedAt) in toUpsert)
            {
                using var ins = _conn.CreateCommand();
                ins.Transaction = tx;
                ins.CommandText = @"
INSERT INTO note_conflicts (item_key, file_name, updated_at)
VALUES ($ik, $fn, $t)
ON CONFLICT(item_key, file_name) DO UPDATE SET updated_at = excluded.updated_at";
                ins.Parameters.AddWithValue("$ik", itemKey);
                ins.Parameters.AddWithValue("$fn", fileName);
                ins.Parameters.AddWithValue("$t", updatedAt);
                ins.ExecuteNonQuery();
            }
            tx.Commit();
        }
    }

    public List<SyncConflictEntry> ListConflicts(bool reconcile = false)
    {
        if (reconcile)
        {
            ReconcileNoteConflicts();
        }

        var entries = new List<SyncConflictEntry>();
        using var conn = OpenReadConnection();

        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT id, entity_type, entity_key, operation, payload_json, last_error, created_at
FROM sync_outbox
WHERE last_error LIKE 'conflict:%'
ORDER BY id ASC";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var rowId = r.GetInt64(0);
                var entityType = r.GetString(1);
                var entityKey = r.GetString(2);
                var op = r.GetString(3);
                var payload = r.IsDBNull(4) ? "{}" : r.GetString(4);
                var lastErr = r.IsDBNull(5) ? "" : r.GetString(5);
                var (remoteSummary, remoteContent, _) = ParseConflictError(lastErr);
                var createdAt = r.GetInt64(6);
                entries.Add(new SyncConflictEntry(
                    id: $"outbox:{rowId}",
                    kind: "outbox",
                    entityKey: entityKey,
                    itemKey: entityType == "item" ? entityKey : "",
                    title: LookupEntityTitle(conn, entityType, entityKey) ?? entityKey,
                    localSummary: $"{entityType} {op}",
                    remoteSummary: remoteSummary,
                    localContent: payload,
                    remoteContent: remoteContent,
                    updatedAt: createdAt));
            }
        }

        var indexedByItem = new Dictionary<string, List<string>>(StringComparer.Ordinal);
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
SELECT nc.item_key, nc.file_name
FROM note_conflicts nc
JOIN items i ON i.zotero_key = nc.item_key
WHERE i.trashed_at IS NULL
ORDER BY nc.item_key ASC, nc.file_name DESC";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var ik = r.GetString(0);
                var fn = r.GetString(1);
                if (!indexedByItem.TryGetValue(ik, out var list))
                {
                    list = new List<string>();
                    indexedByItem[ik] = list;
                }
                list.Add(fn);
            }
        }

        var candidateItems = new List<(string Key, string Title, string FolderRel, bool HasConflictFlag)>();
        using (var cmd = conn.CreateCommand())
        {
            cmd.CommandText = @"
WITH candidate_keys(item_key) AS (
    SELECT nc.item_key
    FROM note_conflicts nc
    UNION
    SELECT n.parent_item_key
    FROM notes n
    WHERE n.sync_state = 'conflict'
      AND NOT EXISTS (
        SELECT 1 FROM sync_outbox o
        WHERE o.entity_type = 'note' AND o.entity_key = n.zotero_key AND o.last_error LIKE 'conflict:%'
      )
)
SELECT i.zotero_key, i.title, i.folder_rel_path,
       EXISTS(
         SELECT 1 FROM notes n
         WHERE n.parent_item_key = i.zotero_key
           AND n.sync_state = 'conflict'
           AND NOT EXISTS(
             SELECT 1 FROM sync_outbox o
             WHERE o.entity_type = 'note' AND o.entity_key = n.zotero_key AND o.last_error LIKE 'conflict:%'
           )
       ) AS has_flag
FROM candidate_keys ck
JOIN items i ON i.zotero_key = ck.item_key
WHERE i.trashed_at IS NULL
ORDER BY i.zotero_key";
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                candidateItems.Add((
                    r.GetString(0),
                    r.IsDBNull(1) ? "" : r.GetString(1),
                    r.IsDBNull(2) ? "" : r.GetString(2),
                    !r.IsDBNull(3) && r.GetInt32(3) != 0));
            }
        }

        var staleRows = new List<(string ItemKey, string FileName)>();
        var discoveredRows = new List<(string ItemKey, string FileName, long UpdatedAt)>();

        foreach (var item in candidateItems)
        {
            string? folderPath = null;
            if (!string.IsNullOrWhiteSpace(item.FolderRel))
            {
                try { folderPath = ResolveSafePath(item.FolderRel); } catch { }
            }

            var existingFiles = new List<(string FileName, string FullPath)>();
            if (indexedByItem.TryGetValue(item.Key, out var indexedFiles))
            {
                foreach (var fn in indexedFiles)
                {
                    if (folderPath is null)
                    {
                        staleRows.Add((item.Key, fn));
                        continue;
                    }

                    string fullPath;
                    try { fullPath = ResolveSafeNoteConflictPath(folderPath, fn); }
                    catch
                    {
                        staleRows.Add((item.Key, fn));
                        continue;
                    }

                    if (File.Exists(fullPath))
                    {
                        existingFiles.Add((fn, fullPath));
                    }
                    else
                    {
                        staleRows.Add((item.Key, fn));
                    }
                }
            }

            if (existingFiles.Count == 0 && item.HasConflictFlag && folderPath is not null && Directory.Exists(folderPath))
            {
                foreach (var file in Directory.GetFiles(folderPath, "notes.conflict-*.md")
                    .OrderByDescending(Path.GetFileName, StringComparer.Ordinal))
                {
                    var fn = Path.GetFileName(file);
                    string fullPath;
                    try { fullPath = ResolveSafeNoteConflictPath(folderPath, fn); }
                    catch { continue; }
                    existingFiles.Add((fn, fullPath));
                    var mtime = new DateTimeOffset(File.GetLastWriteTimeUtc(fullPath)).ToUnixTimeSeconds();
                    discoveredRows.Add((item.Key, fn, mtime));
                }
            }

            if (existingFiles.Count == 0 && !item.HasConflictFlag) continue;

            var localMarkdown = LoadLocalNotesMarkdown(conn, item.Key, folderPath);
            if (existingFiles.Count > 0)
            {
                var (fileName, filePath) = existingFiles[0];
                string rawRemote;
                long mtime;
                try
                {
                    rawRemote = File.ReadAllText(filePath);
                    mtime = new DateTimeOffset(File.GetLastWriteTimeUtc(filePath)).ToUnixTimeSeconds();
                }
                catch (IOException)
                {
                    staleRows.Add((item.Key, fileName));
                    continue;
                }
                var remoteMarkdown = StripConflictBanner(rawRemote);
                entries.Add(new SyncConflictEntry(
                    id: $"note:{item.Key}:{fileName}",
                    kind: "note",
                    entityKey: item.Key,
                    itemKey: item.Key,
                    title: item.Title,
                    localSummary: "local notes.md",
                    remoteSummary: fileName,
                    localContent: localMarkdown,
                    remoteContent: remoteMarkdown,
                    updatedAt: mtime));
            }
            else if (item.HasConflictFlag)
            {
                entries.Add(new SyncConflictEntry(
                    id: $"note:{item.Key}:",
                    kind: "note",
                    entityKey: item.Key,
                    itemKey: item.Key,
                    title: item.Title,
                    localSummary: "local notes.md",
                    remoteSummary: "sync_state = conflict",
                    localContent: localMarkdown,
                    remoteContent: localMarkdown,
                    updatedAt: DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
            }
        }

        if (staleRows.Count > 0 || discoveredRows.Count > 0)
        {
            lock (_lock)
            {
                using var tx = _conn.BeginTransaction();
                foreach (var (itemKey, fileName) in staleRows)
                {
                    using var del = _conn.CreateCommand();
                    del.Transaction = tx;
                    del.CommandText = "DELETE FROM note_conflicts WHERE item_key = $ik AND file_name = $fn";
                    del.Parameters.AddWithValue("$ik", itemKey);
                    del.Parameters.AddWithValue("$fn", fileName);
                    del.ExecuteNonQuery();
                }
                foreach (var (itemKey, fileName, updatedAt) in discoveredRows)
                {
                    using var ins = _conn.CreateCommand();
                    ins.Transaction = tx;
                    ins.CommandText = @"
INSERT INTO note_conflicts (item_key, file_name, updated_at)
VALUES ($ik, $fn, $t)
ON CONFLICT(item_key, file_name) DO UPDATE SET updated_at = excluded.updated_at";
                    ins.Parameters.AddWithValue("$ik", itemKey);
                    ins.Parameters.AddWithValue("$fn", fileName);
                    ins.Parameters.AddWithValue("$t", updatedAt);
                    ins.ExecuteNonQuery();
                }
                tx.Commit();
            }
        }

        return entries;
    }

    public void ResolveConflict(string id, string strategy, string? mergedContent)
    {
        if (strategy is not ("keepLocal" or "keepRemote" or "merged"))
            throw new RpcException($"Unknown conflict resolution strategy: {strategy}", "invalidFormat");

        if (id.StartsWith("outbox:", StringComparison.Ordinal))
        {
            if (!long.TryParse(id["outbox:".Length..], out var rowId))
                throw new RpcException($"Invalid outbox conflict id: {id}", "invalidFormat");

            lock (_lock)
            {
                using var tx = _conn.BeginTransaction();
                string? entityType = null;
                string? entityKey = null;
                string? operation = null;
                string? lastError = null;
                using (var sel = _conn.CreateCommand())
                {
                    sel.Transaction = tx;
                    sel.CommandText = "SELECT entity_type, entity_key, operation, last_error FROM sync_outbox WHERE id = $id";
                    sel.Parameters.AddWithValue("$id", rowId);
                    using var r = sel.ExecuteReader();
                    if (r.Read())
                    {
                        entityType = r.GetString(0);
                        entityKey = r.GetString(1);
                        operation = r.GetString(2);
                        lastError = r.IsDBNull(3) ? null : r.GetString(3);
                    }
                }

                if (entityType is null || entityKey is null || operation is null)
                {
                    tx.Commit();
                    return;
                }

                var (_, _, serverRow) = ParseConflictError(lastError ?? "");
                long serverSeq = 0;
                long serverUpdatedAt = 0;
                if (serverRow.HasValue && serverRow.Value.ValueKind == JsonValueKind.Object)
                {
                    if (serverRow.Value.TryGetProperty("seq", out var sq) && sq.ValueKind == JsonValueKind.Number)
                        serverSeq = sq.GetInt64();
                    if (serverRow.Value.TryGetProperty("updated_at", out var ua) && ua.ValueKind == JsonValueKind.Number)
                        serverUpdatedAt = ua.GetInt64();
                }

                var table = SqliteTableForEntityType(entityType);
                var resolveNow = NowMs();
                var nextUpdatedAt = Math.Max(resolveNow, serverUpdatedAt + 1);
                var dirtyFts = new HashSet<string>(StringComparer.Ordinal);

                if (strategy == "keepRemote")
                {
                    using (var del = _conn.CreateCommand())
                    {
                        del.Transaction = tx;
                        del.CommandText = "DELETE FROM sync_outbox WHERE id = $id";
                        del.Parameters.AddWithValue("$id", rowId);
                        del.ExecuteNonQuery();
                    }

                    bool appliedServerRow = serverRow.HasValue
                        && PostgresSyncClient.ApplyServerRow(this, tx, entityType, serverRow.Value, dirtyFts);

                    if (!appliedServerRow && table is not null)
                    {
                        using var upd = _conn.CreateCommand();
                        upd.Transaction = tx;
                        upd.CommandText = $"UPDATE {table} SET sync_state = 'synced' WHERE zotero_key = $k AND sync_state = 'conflict'";
                        upd.Parameters.AddWithValue("$k", entityKey);
                        upd.ExecuteNonQuery();
                    }
                }
                else if (strategy == "keepLocal")
                {
                    if (operation == "delete")
                    {
                        var newToken = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
                        using var upd = _conn.CreateCommand();
                        upd.Transaction = tx;
                        upd.CommandText = "UPDATE sync_outbox SET write_token = $wt, last_error = NULL, created_at = $t WHERE id = $id";
                        upd.Parameters.AddWithValue("$wt", newToken);
                        upd.Parameters.AddWithValue("$t", nextUpdatedAt);
                        upd.Parameters.AddWithValue("$id", rowId);
                        upd.ExecuteNonQuery();
                    }
                    else if (table is not null)
                    {
                        using (var upd = _conn.CreateCommand())
                        {
                            upd.Transaction = tx;
                            upd.CommandText = $"UPDATE {table} SET sync_state = 'dirty', version = MAX(version, $seq), updated_at = $t WHERE zotero_key = $k";
                            upd.Parameters.AddWithValue("$seq", serverSeq);
                            upd.Parameters.AddWithValue("$t", nextUpdatedAt);
                            upd.Parameters.AddWithValue("$k", entityKey);
                            upd.ExecuteNonQuery();
                        }
                        using (var del = _conn.CreateCommand())
                        {
                            del.Transaction = tx;
                            del.CommandText = "DELETE FROM sync_outbox WHERE id = $id";
                            del.Parameters.AddWithValue("$id", rowId);
                            del.ExecuteNonQuery();
                        }
                    }
                    else
                    {
                        var newToken = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
                        using var upd = _conn.CreateCommand();
                        upd.Transaction = tx;
                        upd.CommandText = "UPDATE sync_outbox SET write_token = $wt, last_error = NULL WHERE id = $id";
                        upd.Parameters.AddWithValue("$wt", newToken);
                        upd.Parameters.AddWithValue("$id", rowId);
                        upd.ExecuteNonQuery();
                    }
                }
                else // strategy == "merged"
                {
                    if (table is not null)
                    {
                        if (!string.IsNullOrWhiteSpace(mergedContent))
                        {
                            ApplyMergedContentToEntity(tx, entityType, entityKey, mergedContent, dirtyFts);
                        }

                        using (var upd = _conn.CreateCommand())
                        {
                            upd.Transaction = tx;
                            upd.CommandText = $"UPDATE {table} SET sync_state = 'dirty', version = MAX(version, $seq), updated_at = $t WHERE zotero_key = $k";
                            upd.Parameters.AddWithValue("$seq", serverSeq);
                            upd.Parameters.AddWithValue("$t", nextUpdatedAt);
                            upd.Parameters.AddWithValue("$k", entityKey);
                            upd.ExecuteNonQuery();
                        }
                        using (var del = _conn.CreateCommand())
                        {
                            del.Transaction = tx;
                            del.CommandText = "DELETE FROM sync_outbox WHERE id = $id";
                            del.Parameters.AddWithValue("$id", rowId);
                            del.ExecuteNonQuery();
                        }
                    }
                    else
                    {
                        var newToken = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
                        using var upd = _conn.CreateCommand();
                        upd.Transaction = tx;
                        if (!string.IsNullOrWhiteSpace(mergedContent))
                        {
                            upd.CommandText = "UPDATE sync_outbox SET payload_json = $p, write_token = $wt, last_error = NULL WHERE id = $id";
                            upd.Parameters.AddWithValue("$p", mergedContent);
                        }
                        else
                        {
                            upd.CommandText = "UPDATE sync_outbox SET write_token = $wt, last_error = NULL WHERE id = $id";
                        }
                        upd.Parameters.AddWithValue("$wt", newToken);
                        upd.Parameters.AddWithValue("$id", rowId);
                        upd.ExecuteNonQuery();
                    }
                }

                RefreshFtsItems(tx, dirtyFts);
                tx.Commit();
            }
            return;
        }

        if (!id.StartsWith("note:", StringComparison.Ordinal))
            throw new RpcException($"Unknown conflict id: {id}", "invalidFormat");

        var remainder = id["note:".Length..];
        var colon = remainder.IndexOf(':');
        var itemKey = colon >= 0 ? remainder[..colon] : remainder;
        var fileName = colon >= 0 ? remainder[(colon + 1)..] : "";
        if (string.IsNullOrWhiteSpace(itemKey))
            throw new RpcException($"Invalid note conflict id: {id}", "invalidFormat");

        if (!string.IsNullOrEmpty(fileName) && !IsValidNoteConflictFileName(fileName))
            throw new RpcException($"Invalid note conflict filename: {fileName}", "invalidFormat");

        var folderRel = GetItemFolderRelPath(itemKey)
            ?? throw new RpcException($"Item not found: {itemKey}", "notFound");
        var folderPath = ResolveSafePath(folderRel);

        string? conflictPath = null;
        if (!string.IsNullOrEmpty(fileName))
        {
            try
            {
                conflictPath = ResolveSafeNoteConflictPath(folderPath, fileName);
            }
            catch (UnauthorizedAccessException ex)
            {
                throw new RpcException(ex.Message, "invalidFormat");
            }
        }

        string chosenText;
        if (strategy == "keepLocal")
        {
            using var rConn = OpenReadConnection();
            chosenText = LoadLocalNotesMarkdown(rConn, itemKey, folderPath);
        }
        else if (strategy == "keepRemote" && conflictPath is not null)
        {
            chosenText = File.Exists(conflictPath) ? StripConflictBanner(File.ReadAllText(conflictPath)) : "";
        }
        else
        {
            using var rConn = OpenReadConnection();
            chosenText = mergedContent ?? LoadLocalNotesMarkdown(rConn, itemKey, folderPath);
        }

        var now = NowMs();
        lock (_lock)
        {
            using var tx = _conn.BeginTransaction();
            if (strategy != "keepLocal")
            {
                var removedNoteKeys = QueryKeys(tx, "SELECT zotero_key FROM notes WHERE parent_item_key = $k", "$k", itemKey);
                using (var del = _conn.CreateCommand())
                {
                    del.Transaction = tx;
                    del.CommandText = "DELETE FROM notes WHERE parent_item_key = $k";
                    del.Parameters.AddWithValue("$k", itemKey);
                    del.ExecuteNonQuery();
                }
                foreach (var oldNoteKey in removedNoteKeys)
                {
                    EnqueueOutboxDelete(tx, "note", oldNoteKey, now);
                }
                if (!string.IsNullOrWhiteSpace(chosenText))
                {
                    var noteKey = NewZoteroKey();
                    var title = chosenText.Split('\n').FirstOrDefault()?.TrimStart('#', ' ').Trim();
                    if (string.IsNullOrEmpty(title)) title = "Note";
                    using var ins = _conn.CreateCommand();
                    ins.Transaction = tx;
                    ins.CommandText = @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ($k, $pk, $ti, $md, 0, 'dirty', $t)";
                    ins.Parameters.AddWithValue("$k", noteKey);
                    ins.Parameters.AddWithValue("$pk", itemKey);
                    ins.Parameters.AddWithValue("$ti", title);
                    ins.Parameters.AddWithValue("$md", chosenText);
                    ins.Parameters.AddWithValue("$t", now);
                    ins.ExecuteNonQuery();
                }
            }
            else
            {
                using var upd = _conn.CreateCommand();
                upd.Transaction = tx;
                upd.CommandText = "UPDATE notes SET sync_state = 'dirty', updated_at = $t WHERE parent_item_key = $k";
                upd.Parameters.AddWithValue("$t", now);
                upd.Parameters.AddWithValue("$k", itemKey);
                upd.ExecuteNonQuery();
            }
            using (var delConflict = _conn.CreateCommand())
            {
                delConflict.Transaction = tx;
                if (!string.IsNullOrEmpty(fileName))
                {
                    delConflict.CommandText = "DELETE FROM note_conflicts WHERE item_key = $k AND file_name = $fn";
                    delConflict.Parameters.AddWithValue("$k", itemKey);
                    delConflict.Parameters.AddWithValue("$fn", fileName);
                }
                else
                {
                    delConflict.CommandText = "DELETE FROM note_conflicts WHERE item_key = $k";
                    delConflict.Parameters.AddWithValue("$k", itemKey);
                }
                delConflict.ExecuteNonQuery();
            }
            RefreshFtsItem(tx, itemKey);
            tx.Commit();
        }

        if (conflictPath is not null)
        {
            try
            {
                if (File.Exists(conflictPath)) File.Delete(conflictPath);
            }
            catch { }
        }
        else if (Directory.Exists(folderPath))
        {
            foreach (var f in Directory.GetFiles(folderPath, "notes.conflict-*.md"))
            {
                try
                {
                    var fn = Path.GetFileName(f);
                    var safePath = ResolveSafeNoteConflictPath(folderPath, fn);
                    if (File.Exists(safePath)) File.Delete(safePath);
                }
                catch { }
            }
        }
    }

    private static string? SqliteTableForEntityType(string entityType) => entityType switch
    {
        "collection" => "collections",
        "item" => "items",
        "attachment" => "attachments",
        "note" => "notes",
        "annotation" => "annotations",
        _ => null,
    };

    private static (string Summary, string RemoteContent, JsonElement? ServerRow) ParseConflictError(string lastError)
    {
        var raw = lastError.StartsWith("conflict:", StringComparison.OrdinalIgnoreCase)
            ? lastError["conflict:".Length..].Trim()
            : lastError.Trim();

        if (raw.StartsWith('{'))
        {
            try
            {
                using var doc = JsonDocument.Parse(raw);
                var root = doc.RootElement;
                if (root.ValueKind == JsonValueKind.Object)
                {
                    var reason = root.TryGetProperty("reason", out var rEl) && rEl.ValueKind == JsonValueKind.String
                        ? rEl.GetString() ?? "conflict"
                        : "conflict";
                    if (root.TryGetProperty("serverRow", out var srEl) && srEl.ValueKind == JsonValueKind.Object)
                    {
                        var cloned = srEl.Clone();
                        return (reason, cloned.GetRawText(), cloned);
                    }
                    return (reason, raw, null);
                }
            }
            catch (JsonException) { }
        }

        return (raw, raw, null);
    }

    private void ApplyMergedContentToEntity(SqliteTransaction tx, string entityType, string entityKey, string mergedContent, HashSet<string> dirtyFts)
    {
        JsonElement root = default;
        bool isJsonObject = false;
        try
        {
            using var doc = JsonDocument.Parse(mergedContent);
            if (doc.RootElement.ValueKind == JsonValueKind.Object)
            {
                root = doc.RootElement.Clone();
                isJsonObject = true;
            }
        }
        catch (JsonException) { }

        if (!isJsonObject)
        {
            if (entityType == "note")
            {
                using var upd = _conn.CreateCommand();
                upd.Transaction = tx;
                upd.CommandText = "UPDATE notes SET markdown = $md WHERE zotero_key = $k";
                upd.Parameters.AddWithValue("$md", mergedContent);
                upd.Parameters.AddWithValue("$k", entityKey);
                upd.ExecuteNonQuery();
                AddNoteParentToFts(tx, entityKey, dirtyFts);
                return;
            }
            throw new RpcException("Merged content must be a valid JSON object.", "invalidFormat");
        }

        switch (entityType)
        {
            case "collection":
            {
                var sets = new List<string>();
                var args = new List<(string, object?)>();
                if (root.TryGetProperty("name", out var nEl) && nEl.ValueKind == JsonValueKind.String)
                {
                    sets.Add("name = $name");
                    args.Add(("$name", nEl.GetString() ?? ""));
                }
                if (root.TryGetProperty("parent_key", out var pEl))
                {
                    sets.Add("parent_key = $pk");
                    args.Add(("$pk", pEl.ValueKind == JsonValueKind.String ? pEl.GetString() : null));
                }
                ExecUpdateColumns(tx, "collections", entityKey, sets, args);
                break;
            }
            case "item":
            {
                var sets = new List<string>();
                var args = new List<(string, object?)>();
                void StrField(string prop, string col)
                {
                    if (!root.TryGetProperty(prop, out var el)) return;
                    sets.Add($"{col} = ${col}");
                    args.Add(($"${col}", el.ValueKind == JsonValueKind.String ? el.GetString() : null));
                }
                StrField("item_type", "item_type");
                StrField("title", "title");
                StrField("date_raw", "date_raw");
                StrField("venue", "venue");
                StrField("doi", "doi");
                StrField("arxiv_id", "arxiv_id");
                StrField("url", "url");
                StrField("abstract", "abstract");
                StrField("cite_key", "cite_key");
                StrField("folder_rel_path", "folder_rel_path");
                StrField("extra", "extra");
                StrField("read_status", "read_status");
                StrField("cover_annotation_key", "cover_annotation_key");
                StrField("primary_attachment_key", "primary_attachment_key");
                if (root.TryGetProperty("creators_json", out var crEl) && crEl.ValueKind != JsonValueKind.Null)
                {
                    sets.Add("creators_json = $creators_json");
                    args.Add(("$creators_json", crEl.ValueKind == JsonValueKind.String ? crEl.GetString() : crEl.GetRawText()));
                }
                if (root.TryGetProperty("raw_zotero_json", out var rzEl) && rzEl.ValueKind != JsonValueKind.Null)
                {
                    sets.Add("raw_zotero_json = $raw_zotero_json");
                    args.Add(("$raw_zotero_json", rzEl.ValueKind == JsonValueKind.String ? rzEl.GetString() : rzEl.GetRawText()));
                }
                if (root.TryGetProperty("year", out var yrEl))
                {
                    sets.Add("year = $year");
                    args.Add(("$year", yrEl.ValueKind == JsonValueKind.Number ? yrEl.GetInt32() : (object?)null));
                }
                if (root.TryGetProperty("starred", out var stEl))
                {
                    sets.Add("starred = $starred");
                    args.Add(("$starred", stEl.ValueKind == JsonValueKind.True || (stEl.ValueKind == JsonValueKind.Number && stEl.GetInt32() != 0) ? 1 : 0));
                }
                if (root.TryGetProperty("trashed_at", out var trEl))
                {
                    sets.Add("trashed_at = $trashed_at");
                    args.Add(("$trashed_at", trEl.ValueKind == JsonValueKind.Number ? trEl.GetInt64() : (object?)null));
                }
                ExecUpdateColumns(tx, "items", entityKey, sets, args);

                if (root.TryGetProperty("collection_keys", out var cks) && cks.ValueKind == JsonValueKind.Array)
                {
                    using (var del = _conn.CreateCommand())
                    {
                        del.Transaction = tx;
                        del.CommandText = "DELETE FROM collection_items WHERE item_key = $k";
                        del.Parameters.AddWithValue("$k", entityKey);
                        del.ExecuteNonQuery();
                    }
                    foreach (var ck in cks.EnumerateArray())
                    {
                        var ckStr = ck.GetString();
                        if (string.IsNullOrEmpty(ckStr)) continue;
                        using var ins = _conn.CreateCommand();
                        ins.Transaction = tx;
                        ins.CommandText = "INSERT OR IGNORE INTO collection_items (collection_key, item_key) SELECT zotero_key, $ik FROM collections WHERE zotero_key = $ck";
                        ins.Parameters.AddWithValue("$ik", entityKey);
                        ins.Parameters.AddWithValue("$ck", ckStr);
                        ins.ExecuteNonQuery();
                    }
                }

                if (root.TryGetProperty("tags", out var tgs) && tgs.ValueKind == JsonValueKind.Array)
                {
                    using (var del = _conn.CreateCommand())
                    {
                        del.Transaction = tx;
                        del.CommandText = "DELETE FROM item_tags WHERE item_key = $k";
                        del.Parameters.AddWithValue("$k", entityKey);
                        del.ExecuteNonQuery();
                    }
                    foreach (var t in tgs.EnumerateArray())
                    {
                        string? tName = t.ValueKind == JsonValueKind.String ? t.GetString() : (t.TryGetProperty("name", out var nv) ? nv.GetString() : null);
                        int tType = t.ValueKind == JsonValueKind.Object && t.TryGetProperty("type", out var tv) ? tv.GetInt32() : 0;
                        if (string.IsNullOrEmpty(tName)) continue;
                        using (var insT = _conn.CreateCommand())
                        {
                            insT.Transaction = tx;
                            insT.CommandText = "INSERT OR IGNORE INTO tags (name) VALUES ($n)";
                            insT.Parameters.AddWithValue("$n", tName);
                            insT.ExecuteNonQuery();
                        }
                        using (var insIt = _conn.CreateCommand())
                        {
                            insIt.Transaction = tx;
                            insIt.CommandText = "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES ($ik, $n, $ty)";
                            insIt.Parameters.AddWithValue("$ik", entityKey);
                            insIt.Parameters.AddWithValue("$n", tName);
                            insIt.Parameters.AddWithValue("$ty", tType);
                            insIt.ExecuteNonQuery();
                        }
                    }
                }

                dirtyFts.Add(entityKey);
                break;
            }
            case "attachment":
            {
                var sets = new List<string>();
                var args = new List<(string, object?)>();
                void StrField(string prop, string col)
                {
                    if (!root.TryGetProperty(prop, out var el)) return;
                    sets.Add($"{col} = ${col}");
                    args.Add(($"${col}", el.ValueKind == JsonValueKind.String ? el.GetString() : null));
                }
                StrField("filename", "filename");
                StrField("content_type", "content_type");
                StrField("rel_path", "rel_path");
                StrField("sha256", "sha256");
                StrField("remote_backend", "remote_backend");
                StrField("remote_object_key", "remote_object_key");
                StrField("remote_provider_id", "remote_provider_id");
                StrField("remote_etag", "remote_etag");
                StrField("zotero_link_mode", "zotero_link_mode");
                StrField("title", "title");
                StrField("url", "url");
                StrField("linked_path", "linked_path");
                StrField("last_read_zoom_mode", "last_read_zoom_mode");
                if (root.TryGetProperty("size_bytes", out var szEl))
                {
                    sets.Add("size_bytes = $size_bytes");
                    args.Add(("$size_bytes", szEl.ValueKind == JsonValueKind.Number ? szEl.GetInt64() : (object?)null));
                }
                if (root.TryGetProperty("page_count", out var pcEl))
                {
                    sets.Add("page_count = $page_count");
                    args.Add(("$page_count", pcEl.ValueKind == JsonValueKind.Number ? pcEl.GetInt32() : (object?)null));
                }
                if (root.TryGetProperty("last_read_page", out var lrpEl))
                {
                    sets.Add("last_read_page = $last_read_page");
                    args.Add(("$last_read_page", lrpEl.ValueKind == JsonValueKind.Number ? lrpEl.GetInt32() : (object?)null));
                }
                if (root.TryGetProperty("last_read_scale", out var lrsEl))
                {
                    sets.Add("last_read_scale = $last_read_scale");
                    args.Add(("$last_read_scale", lrsEl.ValueKind == JsonValueKind.Number ? lrsEl.GetDouble() : (object?)null));
                }
                if (root.TryGetProperty("last_read_dest_y", out var lrdEl))
                {
                    sets.Add("last_read_dest_y = $last_read_dest_y");
                    args.Add(("$last_read_dest_y", lrdEl.ValueKind == JsonValueKind.Number ? lrdEl.GetDouble() : (object?)null));
                }
                if (root.TryGetProperty("auto_crop", out var acEl))
                {
                    sets.Add("auto_crop = $auto_crop");
                    args.Add(("$auto_crop", acEl.ValueKind == JsonValueKind.True ? 1 : (acEl.ValueKind == JsonValueKind.False ? 0 : (object?)null)));
                }
                ExecUpdateColumns(tx, "attachments", entityKey, sets, args);
                break;
            }
            case "note":
            {
                var sets = new List<string>();
                var args = new List<(string, object?)>();
                if (root.TryGetProperty("title", out var tEl))
                {
                    sets.Add("title = $title");
                    args.Add(("$title", tEl.ValueKind == JsonValueKind.String ? tEl.GetString() : null));
                }
                if (root.TryGetProperty("markdown", out var mEl))
                {
                    sets.Add("markdown = $markdown");
                    args.Add(("$markdown", mEl.ValueKind == JsonValueKind.String ? mEl.GetString() ?? "" : ""));
                }
                if (root.TryGetProperty("html_raw", out var hEl))
                {
                    sets.Add("html_raw = $html_raw");
                    args.Add(("$html_raw", hEl.ValueKind == JsonValueKind.String ? hEl.GetString() : null));
                }
                ExecUpdateColumns(tx, "notes", entityKey, sets, args);
                AddNoteParentToFts(tx, entityKey, dirtyFts);
                break;
            }
            case "annotation":
            {
                var sets = new List<string>();
                var args = new List<(string, object?)>();
                void StrField(string prop, string col)
                {
                    if (!root.TryGetProperty(prop, out var el)) return;
                    sets.Add($"{col} = ${col}");
                    args.Add(($"${col}", el.ValueKind == JsonValueKind.String ? el.GetString() : null));
                }
                StrField("annotation_type", "annotation_type");
                StrField("color", "color");
                StrField("text", "text");
                StrField("comment", "comment");
                StrField("sort_index", "sort_index");
                if (root.TryGetProperty("page_index", out var piEl) && piEl.ValueKind == JsonValueKind.Number)
                {
                    sets.Add("page_index = $page_index");
                    args.Add(("$page_index", piEl.GetInt32()));
                }
                if (root.TryGetProperty("position_json", out var poEl) && poEl.ValueKind != JsonValueKind.Null)
                {
                    sets.Add("position_json = $position_json");
                    args.Add(("$position_json", poEl.ValueKind == JsonValueKind.String ? poEl.GetString() : poEl.GetRawText()));
                }
                ExecUpdateColumns(tx, "annotations", entityKey, sets, args);
                using var sel = _conn.CreateCommand();
                sel.Transaction = tx;
                sel.CommandText = "SELECT parent_item_key FROM annotations WHERE zotero_key = $k";
                sel.Parameters.AddWithValue("$k", entityKey);
                if (sel.ExecuteScalar() is string pk && !string.IsNullOrEmpty(pk)) dirtyFts.Add(pk);
                break;
            }
        }
    }

    private void AddNoteParentToFts(SqliteTransaction tx, string noteKey, HashSet<string> dirtyFts)
    {
        using var sel = _conn.CreateCommand();
        sel.Transaction = tx;
        sel.CommandText = "SELECT parent_item_key FROM notes WHERE zotero_key = $k";
        sel.Parameters.AddWithValue("$k", noteKey);
        if (sel.ExecuteScalar() is string pk && !string.IsNullOrEmpty(pk)) dirtyFts.Add(pk);
    }

    private void ExecUpdateColumns(SqliteTransaction tx, string table, string entityKey, List<string> sets, List<(string Name, object? Value)> args)
    {
        if (sets.Count == 0) return;
        using var cmd = _conn.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = $"UPDATE {table} SET {string.Join(", ", sets)} WHERE zotero_key = $zotero_key";
        foreach (var (name, value) in args) cmd.Parameters.AddWithValue(name, value ?? DBNull.Value);
        cmd.Parameters.AddWithValue("$zotero_key", entityKey);
        cmd.ExecuteNonQuery();
    }

    private static string? LookupEntityTitle(SqliteConnection conn, string entityType, string entityKey)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = entityType switch
        {
            "item" => "SELECT title FROM items WHERE zotero_key = $k",
            "collection" => "SELECT name FROM collections WHERE zotero_key = $k",
            "note" => "SELECT title FROM notes WHERE zotero_key = $k",
            "attachment" => "SELECT COALESCE(NULLIF(title, ''), filename) FROM attachments WHERE zotero_key = $k",
            "annotation" => "SELECT COALESCE(NULLIF(comment, ''), text) FROM annotations WHERE zotero_key = $k",
            _ => "",
        };
        if (string.IsNullOrEmpty(cmd.CommandText)) return entityKey;
        cmd.Parameters.AddWithValue("$k", entityKey);
        return cmd.ExecuteScalar() as string;
    }

    private static string LoadLocalNotesMarkdown(SqliteConnection conn, string itemKey, string? folderPath)
    {
        if (folderPath is not null)
        {
            var diskPath = Path.Combine(folderPath, "notes.md");
            if (File.Exists(diskPath))
            {
                var disk = File.ReadAllText(diskPath);
                if (!string.IsNullOrWhiteSpace(disk)) return disk;
            }
        }
        var parts = new List<string>();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT markdown FROM notes WHERE parent_item_key = $k ORDER BY updated_at ASC, zotero_key ASC";
        cmd.Parameters.AddWithValue("$k", itemKey);
        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            if (!r.IsDBNull(0)) parts.Add(r.GetString(0));
        }
        return string.Join("\n\n", parts);
    }

    private static string StripConflictBanner(string raw)
    {
        var normalized = raw.Replace("\r\n", "\n");
        var idx = normalized.IndexOf('\n');
        if (idx >= 0 && normalized[..idx].Trim().StartsWith("<!-- quillore-conflict:", StringComparison.Ordinal))
        {
            return normalized[(idx + 1)..];
        }
        return raw;
    }

    private static string InferContentType(string fileName) =>
        Path.GetExtension(fileName).ToLowerInvariant() switch
        {
            ".pdf" => "application/pdf",
            ".png" => "image/png",
            ".jpg" or ".jpeg" => "image/jpeg",
            ".gif" => "image/gif",
            ".webp" => "image/webp",
            ".svg" => "image/svg+xml",
            ".txt" => "text/plain",
            ".md" => "text/markdown",
            ".html" or ".htm" => "text/html",
            ".bib" => "application/x-bibtex",
            ".json" => "application/json",
            ".csv" => "text/csv",
            ".zip" => "application/zip",
            _ => "application/octet-stream",
        };

    private static string SerializeCreators(IReadOnlyList<string> authors)
    {
        var list = new List<object>(authors.Count);
        foreach (var raw in authors)
        {
            var trimmed = raw.Trim();
            if (trimmed.Length == 0) continue;
            var parts = trimmed.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length >= 2)
            {
                list.Add(new { creatorType = "author", firstName = string.Join(' ', parts[..^1]), lastName = parts[^1] });
            }
            else
            {
                list.Add(new { creatorType = "author", name = trimmed });
            }
        }
        return JsonSerializer.Serialize(list);
    }

    internal static string BuildRawBibJson(string? existingJson, JsonElement p)
    {
        var dict = new Dictionary<string, string>(StringComparer.Ordinal);
        if (!string.IsNullOrWhiteSpace(existingJson))
        {
            try
            {
                using var doc = JsonDocument.Parse(existingJson);
                if (doc.RootElement.ValueKind == JsonValueKind.Object)
                {
                    foreach (var prop in doc.RootElement.EnumerateObject())
                    {
                        if (prop.Value.ValueKind == JsonValueKind.String)
                            dict[prop.Name] = prop.Value.GetString() ?? "";
                    }
                }
            }
            catch { }
        }

        string[] extraFields = { "publisher", "pages", "volume", "issue", "place", "proceedingsTitle", "conferenceName" };
        foreach (var field in extraFields)
        {
            if (p.ValueKind == JsonValueKind.Object && p.TryGetProperty(field, out var el))
            {
                if (el.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(el.GetString()))
                    dict[field] = el.GetString()!.Trim();
                else
                    dict.Remove(field);
            }
        }

        return dict.Count == 0 ? "{}" : JsonSerializer.Serialize(dict);
    }

    private static string RequireString(JsonElement p, string prop, string errorMessage)
    {
        var val = ReadOptionalString(p, prop);
        if (string.IsNullOrEmpty(val))
            throw new RpcException(errorMessage, "invalidFormat");
        return val;
    }

    private static string? ReadFirstString(JsonElement p, params string[] props)
    {
        foreach (var prop in props)
        {
            var val = ReadOptionalString(p, prop);
            if (!string.IsNullOrEmpty(val)) return val;
        }
        return null;
    }

    private static string? ReadOptionalString(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object
        && p.TryGetProperty(name, out var el)
        && el.ValueKind == JsonValueKind.String
        && !string.IsNullOrWhiteSpace(el.GetString())
            ? el.GetString()!.Trim()
            : null;

    private static int? ReadOptionalInt(JsonElement p, string name)
    {
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el)) return null;
        if (el.ValueKind == JsonValueKind.Number && el.TryGetInt32(out var val)) return val;
        if (el.ValueKind == JsonValueKind.String && int.TryParse(el.GetString(), out var parsed)) return parsed;
        return null;
    }

    private static List<string> ReadStringList(JsonElement p, string name)
    {
        var list = new List<string>();
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el) || el.ValueKind != JsonValueKind.Array)
            return list;
        foreach (var item in el.EnumerateArray())
        {
            if (item.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(item.GetString()))
                list.Add(item.GetString()!.Trim());
        }
        return list;
    }

    private static string? NullIfEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();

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
