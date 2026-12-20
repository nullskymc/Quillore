use crate::error::{CoreError, Result};
use crate::search::tokenizer::UnifiedTokenizer;
use crate::storage::annotations::{AnnotationGeometry, AnnotationSortIndex};
use crate::storage::keys::ZoteroKey;
use crate::storage::models::*;
use crate::storage::schema::{apply_schema, configure_connection};
use crate::storage::vault_path::VaultPath;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const KEY_COLLECTIONS_SYMLINKS: &str = "vault.collections_symlinks";

/// Hook for Stage 1C/1D: allows the CLI to probe a warm `app-server` for hybrid/semantic search
/// before falling back to direct SQLite FTS5.
pub trait WarmServerProbe: Send + Sync {
    fn is_warm_server_available(&self, vault_root: &Path) -> bool;
}

#[derive(Debug, Default, Clone, Copy)]
pub struct NoopWarmServerProbe;

impl WarmServerProbe for NoopWarmServerProbe {
    fn is_warm_server_available(&self, _vault_root: &Path) -> bool {
        false
    }
}

pub struct Vault {
    root: PathBuf,
    db_path: PathBuf,
    conn: Connection,
}

impl Vault {
    /// Initializes (or opens) a Quillore Vault at `root`.
    pub fn open(root: impl AsRef<Path>) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        let quillore_dir = root.join(".quillore");
        let library_dir = root.join("library");
        fs::create_dir_all(&quillore_dir)?;
        fs::create_dir_all(&library_dir)?;

        let db_path = quillore_dir.join("library.sqlite");
        let conn = Connection::open(&db_path)?;
        configure_connection(&conn)?;
        apply_schema(&conn)?;

        Ok(Self {
            root,
            db_path,
            conn,
        })
    }

    /// Opens an existing Quillore Vault in strict SQLite read-only mode (safe for concurrent WAL readers / mobile FFI).
    pub fn open_readonly(root: impl AsRef<Path>) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        let db_path = root.join(".quillore").join("library.sqlite");
        if !db_path.is_file() {
            return Err(CoreError::NotFound(format!(
                "vault database not found at {}",
                db_path.display()
            )));
        }
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let conn = Connection::open_with_flags(&db_path, flags)?;
        conn.pragma_update(None, "query_only", "ON")?;
        conn.pragma_update(None, "busy_timeout", 5000)?;
        conn.pragma_update(None, "foreign_keys", "ON")?;
        Ok(Self {
            root,
            db_path,
            conn,
        })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    pub fn connection(&self) -> &Connection {
        &self.conn
    }

    pub fn now_unix() -> i64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0)
    }

    // ---------------- Settings ----------------

    pub fn settings(&self) -> Result<VaultSettings> {
        let mut settings = VaultSettings::default();
        let val: Option<String> = self
            .conn
            .query_row(
                "SELECT value FROM sync_state WHERE key = ?1",
                params![KEY_COLLECTIONS_SYMLINKS],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(v) = val {
            settings.collections_symlinks = matches!(v.as_str(), "1" | "true" | "yes");
        }
        Ok(settings)
    }

    pub fn set_settings(&self, settings: &VaultSettings) -> Result<()> {
        let now = Self::now_unix();
        let val = if settings.collections_symlinks {
            "true"
        } else {
            "false"
        };
        self.conn.execute(
            "INSERT INTO sync_state (key, value, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            params![KEY_COLLECTIONS_SYMLINKS, val, now],
        )?;
        Ok(())
    }

    // ---------------- Status ----------------

    pub fn status(&self) -> Result<VaultStatus> {
        let count = |table: &str| -> Result<usize> {
            let n: i64 =
                self.conn
                    .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))?;
            Ok(n as usize)
        };
        let db_bytes = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(0);
        let settings = self.settings()?;
        Ok(VaultStatus {
            vault_root: self.root.display().to_string(),
            database_path: self.db_path.display().to_string(),
            database_bytes: db_bytes,
            items: count("items")?,
            collections: count("collections")?,
            notes: count("notes")?,
            attachments: count("attachments")?,
            annotations: count("annotations")?,
            collections_symlinks: settings.collections_symlinks,
        })
    }

    // ---------------- Items CRUD ----------------

    pub fn create_item(&self, input: NewItem) -> Result<Item> {
        if input.title.trim().is_empty() {
            return Err(CoreError::InvalidArgument("item title cannot be empty".into()));
        }
        let key = match input.key {
            Some(k) => {
                if k.trim().is_empty() || k.contains('/') || k.contains('\\') {
                    return Err(CoreError::InvalidArgument(format!("invalid item key: {k}")));
                }
                k
            }
            None => self.allocate_unique_key("items")?,
        };
        let item_type = if input.item_type.trim().is_empty() {
            "journalArticle".to_string()
        } else {
            input.item_type.trim().to_string()
        };
        let first_author = input
            .creators
            .iter()
            .find(|c| c.creator_type == "author")
            .or_else(|| input.creators.first())
            .and_then(|c| c.first_author_last_name());
        let folder_rel_path =
            VaultPath::folder_rel_path(input.year, first_author, &input.title, &key);

        let now = Self::now_unix();
        let creators_json = serde_json::to_string(&input.creators)?;
        let raw_json = serde_json::to_string(&serde_json::json!({
            "key": key,
            "itemType": item_type,
            "title": input.title,
            "fields": input.fields,
        }))?;

        let tx = self.conn.unchecked_transaction()?;
        tx.execute(
            "INSERT INTO items (
                zotero_key, item_type, title, creators_json, year, date_raw, venue,
                doi, arxiv_id, url, abstract, cite_key, folder_rel_path, extra,
                raw_zotero_json, version, sync_state, created_at, updated_at
            ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,0,'local',?16,?16)",
            params![
                key,
                item_type,
                input.title,
                creators_json,
                input.year,
                input.date_raw,
                input.venue,
                input.doi,
                input.arxiv_id,
                input.url,
                input.abstract_text,
                input.cite_key,
                folder_rel_path,
                input.extra,
                raw_json,
                now
            ],
        )?;

        for col_key in &input.collections {
            tx.execute(
                "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES (?1, ?2)",
                params![col_key, key],
            )?;
        }

        for tag in &input.tags {
            let t = tag.trim();
            if t.is_empty() {
                continue;
            }
            tx.execute("INSERT OR IGNORE INTO tags (name) VALUES (?1)", params![t])?;
            tx.execute(
                "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?1, ?2, 0)",
                params![key, t],
            )?;
        }

        Self::rebuild_item_fts(&tx, &key)?;
        tx.commit()?;

        fs::create_dir_all(self.root.join(&folder_rel_path))?;
        self.get_item(&key)?
            .ok_or_else(|| CoreError::NotFound(format!("item {key}")))
    }

    pub fn get_item(&self, key: &str) -> Result<Option<Item>> {
        let mut stmt = self.conn.prepare(
            "SELECT zotero_key, item_type, title, creators_json, year, date_raw, venue,
                    doi, arxiv_id, url, abstract, cite_key, folder_rel_path, extra,
                    raw_zotero_json, starred, read_status, trashed_at, created_at, updated_at
             FROM items WHERE zotero_key = ?1",
        )?;
        let row = stmt
            .query_row(params![key], |r| {
                let creators_str: String = r.get(3)?;
                let creators: Vec<Creator> =
                    serde_json::from_str(&creators_str).unwrap_or_default();
                Ok(Item {
                    key: r.get(0)?,
                    item_type: r.get(1)?,
                    title: r.get(2)?,
                    creators,
                    year: r.get(4)?,
                    date_raw: r.get(5)?,
                    venue: r.get(6)?,
                    doi: r.get(7)?,
                    arxiv_id: r.get(8)?,
                    url: r.get(9)?,
                    abstract_text: r.get(10)?,
                    cite_key: r.get(11)?,
                    folder_rel_path: r.get(12)?,
                    extra: r.get(13)?,
                    raw_json: r.get(14)?,
                    starred: r.get::<_, i64>(15)? != 0,
                    read_status: r.get(16)?,
                    trashed_at: r.get(17)?,
                    collections: Vec::new(),
                    tags: Vec::new(),
                    created_at: r.get(18)?,
                    updated_at: r.get(19)?,
                })
            })
            .optional()?;

        let Some(mut item) = row else {
            return Ok(None);
        };
        item.collections = self.item_collections(&item.key)?;
        item.tags = self.item_tags(&item.key)?;
        Ok(Some(item))
    }

    pub fn list_items(
        &self,
        collection_key: Option<&str>,
        tag: Option<&str>,
        limit: Option<usize>,
    ) -> Result<Vec<Item>> {
        let mut keys: Vec<String> = Vec::new();
        let lim = limit.unwrap_or(10_000) as i64;
        if let Some(col) = collection_key {
            let mut stmt = self.conn.prepare(
                "SELECT i.zotero_key FROM items i
                 INNER JOIN collection_items ci ON ci.item_key = i.zotero_key
                 WHERE ci.collection_key = ?1 AND i.trashed_at IS NULL
                 ORDER BY i.updated_at DESC, i.zotero_key ASC LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![col, lim], |r| r.get::<_, String>(0))?;
            for r in rows {
                keys.push(r?);
            }
        } else if let Some(t) = tag {
            let mut stmt = self.conn.prepare(
                "SELECT i.zotero_key FROM items i
                 INNER JOIN item_tags it ON it.item_key = i.zotero_key
                 WHERE it.tag_name = ?1 AND i.trashed_at IS NULL
                 ORDER BY i.updated_at DESC, i.zotero_key ASC LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![t, lim], |r| r.get::<_, String>(0))?;
            for r in rows {
                keys.push(r?);
            }
        } else {
            let mut stmt = self.conn.prepare(
                "SELECT zotero_key FROM items WHERE trashed_at IS NULL
                 ORDER BY updated_at DESC, zotero_key ASC LIMIT ?1",
            )?;
            let rows = stmt.query_map(params![lim], |r| r.get::<_, String>(0))?;
            for r in rows {
                keys.push(r?);
            }
        }

        let mut items = Vec::with_capacity(keys.len());
        for k in keys {
            if let Some(item) = self.get_item(&k)? {
                items.push(item);
            }
        }
        Ok(items)
    }

    pub fn update_item(&self, key: &str, patch: ItemPatch) -> Result<Item> {
        let mut current = self
            .get_item(key)?
            .ok_or_else(|| CoreError::NotFound(format!("item {key}")))?;
        if let Some(title) = patch.title {
            current.title = title;
        }
        if let Some(item_type) = patch.item_type {
            current.item_type = item_type;
        }
        if let Some(creators) = patch.creators {
            current.creators = creators;
        }
        if let Some(year) = patch.year {
            current.year = year;
        }
        if let Some(venue) = patch.venue {
            current.venue = venue;
        }
        if let Some(doi) = patch.doi {
            current.doi = doi;
        }
        if let Some(arxiv_id) = patch.arxiv_id {
            current.arxiv_id = arxiv_id;
        }
        if let Some(url) = patch.url {
            current.url = url;
        }
        if let Some(abstract_text) = patch.abstract_text {
            current.abstract_text = abstract_text;
        }
        if let Some(cite_key) = patch.cite_key {
            current.cite_key = cite_key;
        }
        if let Some(starred) = patch.starred {
            current.starred = starred;
        }
        if let Some(read_status) = patch.read_status {
            current.read_status = read_status;
        }

        let now = Self::now_unix();
        let creators_json = serde_json::to_string(&current.creators)?;
        let tx = self.conn.unchecked_transaction()?;
        tx.execute(
            "UPDATE items SET
                item_type = ?2, title = ?3, creators_json = ?4, year = ?5,
                venue = ?6, doi = ?7, arxiv_id = ?8, url = ?9, abstract = ?10,
                cite_key = ?11, starred = ?12, read_status = ?13, sync_state = 'local', updated_at = ?14
             WHERE zotero_key = ?1",
            params![
                key,
                current.item_type,
                current.title,
                creators_json,
                current.year,
                current.venue,
                current.doi,
                current.arxiv_id,
                current.url,
                current.abstract_text,
                current.cite_key,
                if current.starred { 1 } else { 0 },
                current.read_status,
                now
            ],
        )?;

        if let Some(tags) = patch.tags {
            tx.execute("DELETE FROM item_tags WHERE item_key = ?1", params![key])?;
            for tag in tags {
                let t = tag.trim();
                if t.is_empty() {
                    continue;
                }
                tx.execute("INSERT OR IGNORE INTO tags (name) VALUES (?1)", params![t])?;
                tx.execute(
                    "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?1, ?2, 0)",
                    params![key, t],
                )?;
            }
        }

        Self::rebuild_item_fts(&tx, key)?;
        tx.commit()?;
        self.get_item(key)?
            .ok_or_else(|| CoreError::NotFound(format!("item {key}")))
    }

    pub fn delete_item(&self, key: &str) -> Result<bool> {
        let tx = self.conn.unchecked_transaction()?;
        tx.execute("DELETE FROM fts_items WHERE item_key = ?1", params![key])?;
        let deleted = tx.execute("DELETE FROM items WHERE zotero_key = ?1", params![key])?;
        tx.commit()?;
        Ok(deleted > 0)
    }

    // ---------------- Collections CRUD & Symlink Projection ----------------

    pub fn create_collection(
        &self,
        key: Option<String>,
        name: &str,
        parent_key: Option<&str>,
    ) -> Result<Collection> {
        if name.trim().is_empty() {
            return Err(CoreError::InvalidArgument(
                "collection name cannot be empty".into(),
            ));
        }
        let key = match key {
            Some(k) => {
                if k.trim().is_empty() || k.contains('/') || k.contains('\\') {
                    return Err(CoreError::InvalidArgument(format!(
                        "invalid collection key: {k}"
                    )));
                }
                k
            }
            None => self.allocate_unique_key("collections")?,
        };
        let now = Self::now_unix();
        self.conn.execute(
            "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
             VALUES (?1, ?2, ?3, 0, 'local', ?4)",
            params![key, parent_key, name.trim(), now],
        )?;
        Ok(Collection {
            key,
            parent_key: parent_key.map(|s| s.to_string()),
            name: name.trim().to_string(),
            updated_at: now,
        })
    }

    pub fn list_collections(&self) -> Result<Vec<Collection>> {
        let mut stmt = self.conn.prepare(
            "SELECT zotero_key, parent_key, name, updated_at FROM collections ORDER BY name ASC, zotero_key ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(Collection {
                key: r.get(0)?,
                parent_key: r.get(1)?,
                name: r.get(2)?,
                updated_at: r.get(3)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn delete_collection(&self, key: &str) -> Result<bool> {
        let deleted = self
            .conn
            .execute("DELETE FROM collections WHERE zotero_key = ?1", params![key])?;
        Ok(deleted > 0)
    }

    pub fn add_item_to_collection(&self, collection_key: &str, item_key: &str) -> Result<()> {
        self.conn.execute(
            "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES (?1, ?2)",
            params![collection_key, item_key],
        )?;
        Ok(())
    }

    pub fn remove_item_from_collection(&self, collection_key: &str, item_key: &str) -> Result<()> {
        self.conn.execute(
            "DELETE FROM collection_items WHERE collection_key = ?1 AND item_key = ?2",
            params![collection_key, item_key],
        )?;
        Ok(())
    }

    /// Rebuilds the `collections/` relative-symlink tree when `collections_symlinks` is enabled.
    /// Returns the number of symlinks created (0 when disabled).
    pub fn project_collections(&self) -> Result<usize> {
        let settings = self.settings()?;
        if !settings.collections_symlinks {
            return Ok(0);
        }
        #[cfg(not(unix))]
        {
            return Ok(0);
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;

            let collections = self.list_collections()?;
            let by_key: HashMap<String, &Collection> =
                collections.iter().map(|c| (c.key.clone(), c)).collect();

            let mut stmt = self.conn.prepare(
                "SELECT ci.collection_key, i.folder_rel_path
                 FROM collection_items ci
                 INNER JOIN items i ON i.zotero_key = ci.item_key
                 WHERE i.trashed_at IS NULL",
            )?;
            let pairs: Vec<(String, String)> = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<std::result::Result<Vec<_>, _>>()?;

            let staging = self.root.join(".quillore").join("collections-staging");
            let live = self.root.join("collections");
            if staging.exists() {
                fs::remove_dir_all(&staging)?;
            }
            fs::create_dir_all(&staging)?;

            let mut count = 0usize;
            for (col_key, folder_rel) in pairs {
                let mut components = Vec::new();
                let mut cur = Some(col_key.as_str());
                let mut guard = 0;
                while let Some(k) = cur {
                    if guard > 32 {
                        break;
                    }
                    guard += 1;
                    if let Some(c) = by_key.get(k) {
                        components.push(VaultPath::sanitize_component(&c.name));
                        cur = c.parent_key.as_deref();
                    } else {
                        break;
                    }
                }
                components.reverse();
                if components.is_empty() {
                    continue;
                }
                let mut dir = staging.clone();
                for comp in &components {
                    dir = dir.join(comp);
                }
                fs::create_dir_all(&dir)?;
                let folder_name = Path::new(&folder_rel)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(&folder_rel);
                let depth = components.len() + 1;
                let mut target = PathBuf::new();
                for _ in 0..depth {
                    target.push("..");
                }
                target.push(&folder_rel);
                let link_path = dir.join(folder_name);
                if !link_path.exists() {
                    symlink(&target, &link_path)?;
                    count += 1;
                }
            }

            if live.exists() {
                fs::remove_dir_all(&live)?;
            }
            fs::rename(&staging, &live)?;
            Ok(count)
        }
    }

    // ---------------- Notes CRUD ----------------

    pub fn create_note(
        &self,
        key: Option<String>,
        parent_item_key: &str,
        title: Option<&str>,
        markdown: &str,
    ) -> Result<Note> {
        let key = match key {
            Some(k) => {
                if k.trim().is_empty() || k.contains('/') || k.contains('\\') {
                    return Err(CoreError::InvalidArgument(format!("invalid note key: {k}")));
                }
                k
            }
            None => self.allocate_unique_key("notes")?,
        };
        let now = Self::now_unix();
        let tx = self.conn.unchecked_transaction()?;
        tx.execute(
            "INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
             VALUES (?1, ?2, ?3, ?4, 0, 'local', ?5)",
            params![key, parent_item_key, title, markdown, now],
        )?;
        Self::rebuild_item_fts(&tx, parent_item_key)?;
        tx.commit()?;
        Ok(Note {
            key,
            parent_item_key: parent_item_key.to_string(),
            title: title.map(|s| s.to_string()),
            markdown: markdown.to_string(),
            updated_at: now,
        })
    }

    pub fn list_notes(&self, parent_item_key: &str) -> Result<Vec<Note>> {
        let mut stmt = self.conn.prepare(
            "SELECT zotero_key, parent_item_key, title, markdown, updated_at
             FROM notes WHERE parent_item_key = ?1 ORDER BY updated_at DESC, zotero_key ASC",
        )?;
        let rows = stmt.query_map(params![parent_item_key], |r| {
            Ok(Note {
                key: r.get(0)?,
                parent_item_key: r.get(1)?,
                title: r.get(2)?,
                markdown: r.get(3)?,
                updated_at: r.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn update_note(&self, note_key: &str, markdown: &str) -> Result<Note> {
        let parent_item_key: String = self
            .conn
            .query_row(
                "SELECT parent_item_key FROM notes WHERE zotero_key = ?1",
                params![note_key],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| CoreError::NotFound(format!("note {note_key}")))?;
        let now = Self::now_unix();
        let tx = self.conn.unchecked_transaction()?;
        tx.execute(
            "UPDATE notes SET markdown = ?2, updated_at = ?3 WHERE zotero_key = ?1",
            params![note_key, markdown, now],
        )?;
        Self::rebuild_item_fts(&tx, &parent_item_key)?;
        tx.commit()?;
        let title: Option<String> = self.conn.query_row(
            "SELECT title FROM notes WHERE zotero_key = ?1",
            params![note_key],
            |r| r.get(0),
        )?;
        Ok(Note {
            key: note_key.to_string(),
            parent_item_key,
            title,
            markdown: markdown.to_string(),
            updated_at: now,
        })
    }

    pub fn delete_note(&self, note_key: &str) -> Result<bool> {
        let parent: Option<String> = self
            .conn
            .query_row(
                "SELECT parent_item_key FROM notes WHERE zotero_key = ?1",
                params![note_key],
                |r| r.get(0),
            )
            .optional()?;
        let Some(parent_key) = parent else {
            return Ok(false);
        };
        let tx = self.conn.unchecked_transaction()?;
        tx.execute("DELETE FROM notes WHERE zotero_key = ?1", params![note_key])?;
        Self::rebuild_item_fts(&tx, &parent_key)?;
        tx.commit()?;
        Ok(true)
    }

    // ---------------- Attachments CRUD ----------------

    pub fn add_attachment_from_file(
        &self,
        parent_item_key: &str,
        source_path: &Path,
        page_count: Option<i32>,
    ) -> Result<Attachment> {
        let item = self
            .get_item(parent_item_key)?
            .ok_or_else(|| CoreError::NotFound(format!("item {parent_item_key}")))?;
        let bytes = fs::read(source_path)?;
        let sha256 = hex::encode(Sha256::digest(&bytes));
        let raw_name = source_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("attachment.pdf");
        let filename = VaultPath::sanitize_component(raw_name);
        let rel_path = VaultPath::normalize_rel_path(&format!("{}/{filename}", item.folder_rel_path))?;
        let dest = VaultPath::resolve_safe(&self.root, &rel_path)?;
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&dest, &bytes)?;

        let key = self.allocate_unique_key("attachments")?;
        let now = Self::now_unix();
        let size_bytes = bytes.len() as i64;
        self.conn.execute(
            "INSERT INTO attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path,
                sha256, size_bytes, page_count, local_state, zotero_link_mode, version, sync_state, updated_at
            ) VALUES (?1,?2,?3,'application/pdf',?4,?5,?6,?7,'present','imported_file',0,'local',?8)",
            params![
                key,
                parent_item_key,
                filename,
                rel_path,
                sha256,
                size_bytes,
                page_count,
                now
            ],
        )?;
        Ok(Attachment {
            key,
            parent_item_key: parent_item_key.to_string(),
            filename,
            content_type: "application/pdf".to_string(),
            rel_path,
            sha256: Some(sha256),
            size_bytes: Some(size_bytes),
            page_count,
            local_state: "present".to_string(),
            updated_at: now,
        })
    }

    pub fn list_attachments(&self, parent_item_key: &str) -> Result<Vec<Attachment>> {
        let mut stmt = self.conn.prepare(
            "SELECT zotero_key, parent_item_key, filename, content_type, rel_path,
                    sha256, size_bytes, page_count, local_state, updated_at
             FROM attachments WHERE parent_item_key = ?1 ORDER BY updated_at DESC, zotero_key ASC",
        )?;
        let rows = stmt.query_map(params![parent_item_key], |r| {
            Ok(Attachment {
                key: r.get(0)?,
                parent_item_key: r.get(1)?,
                filename: r.get(2)?,
                content_type: r.get(3)?,
                rel_path: r.get(4)?,
                sha256: r.get(5)?,
                size_bytes: r.get(6)?,
                page_count: r.get(7)?,
                local_state: r.get(8)?,
                updated_at: r.get(9)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    // ---------------- Annotations CRUD ----------------

    pub fn create_annotation(&self, input: NewAnnotation) -> Result<Annotation> {
        if !AnnotationGeometry::is_allowed_type(&input.annotation_type) {
            return Err(CoreError::InvalidArgument(format!(
                "unsupported annotation type: {}",
                input.annotation_type
            )));
        }
        let color = AnnotationGeometry::normalize_color(input.color.as_deref());
        let normalized = AnnotationGeometry::normalize_rects(
            &input.rects,
            &input.annotation_type,
            input.page_height,
        );
        if normalized.is_empty() {
            return Err(CoreError::InvalidArgument(
                "annotation rects are empty".into(),
            ));
        }
        let page_label = input
            .page_label
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
            .unwrap_or_else(|| (input.page_index + 1).to_string());
        let top = input
            .page_height
            .map(|h| AnnotationSortIndex::top(h, &normalized))
            .unwrap_or(0);
        let sort_index =
            AnnotationSortIndex::make(input.page_index, input.text_offset.max(0), top);
        let position_json =
            AnnotationGeometry::position_json(input.page_index, &normalized, &page_label)?;
        let key = match input.key {
            Some(k) => {
                if k.trim().is_empty() || k.contains('/') || k.contains('\\') {
                    return Err(CoreError::InvalidArgument(format!(
                        "invalid annotation key: {k}"
                    )));
                }
                k
            }
            None => self.allocate_unique_key("annotations")?,
        };
        let now = Self::now_unix();
        self.conn.execute(
            "INSERT INTO annotations (
                zotero_key, attachment_key, parent_item_key, annotation_type, color,
                page_index, text, comment, position_json, sort_index, version, sync_state, updated_at
            ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,0,'local',?11)",
            params![
                key,
                input.attachment_key,
                input.parent_item_key,
                input.annotation_type,
                color,
                input.page_index,
                input.text,
                input.comment,
                position_json,
                sort_index,
                now
            ],
        )?;
        Ok(Annotation {
            key,
            attachment_key: input.attachment_key,
            parent_item_key: input.parent_item_key,
            annotation_type: input.annotation_type,
            color,
            page_index: input.page_index,
            page_label,
            text: input.text,
            comment: input.comment,
            rects: normalized,
            position_json,
            sort_index,
            updated_at: now,
        })
    }

    pub fn list_annotations(&self, attachment_key: &str) -> Result<Vec<Annotation>> {
        let mut stmt = self.conn.prepare(
            "SELECT zotero_key, attachment_key, parent_item_key, annotation_type, color,
                    page_index, text, comment, position_json, sort_index, updated_at
             FROM annotations WHERE attachment_key = ?1
             ORDER BY sort_index ASC, zotero_key ASC",
        )?;
        let rows = stmt.query_map(params![attachment_key], |r| {
            let pos_json: String = r.get(8)?;
            let page_index: i32 = r.get(5)?;
            let (_, rects, label) = AnnotationGeometry::parse_position(&pos_json);
            Ok(Annotation {
                key: r.get(0)?,
                attachment_key: r.get(1)?,
                parent_item_key: r.get(2)?,
                annotation_type: r.get(3)?,
                color: r.get(4)?,
                page_index,
                page_label: label.unwrap_or_else(|| (page_index + 1).to_string()),
                text: r.get(6)?,
                comment: r.get(7)?,
                rects,
                position_json: pos_json,
                sort_index: r.get::<_, Option<String>>(9)?.unwrap_or_default(),
                updated_at: r.get(10)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn delete_annotation(&self, annotation_key: &str) -> Result<bool> {
        let deleted = self.conn.execute(
            "DELETE FROM annotations WHERE zotero_key = ?1",
            params![annotation_key],
        )?;
        Ok(deleted > 0)
    }

    // ---------------- FTS5 Search ----------------

    /// Runs a raw SQLite FTS5 `MATCH` expression against `fts_items`, ordered by `bm25(fts_items), item_key`.
    pub fn search_fts_raw(&self, match_expr: &str, limit: usize) -> Result<Vec<SearchHit>> {
        let mut stmt = self.conn.prepare(
            "SELECT f.item_key, i.title, i.year, i.venue, bm25(fts_items) AS score
             FROM fts_items f
             INNER JOIN items i ON i.zotero_key = f.item_key
             WHERE fts_items MATCH ?1 AND i.trashed_at IS NULL
             ORDER BY score ASC, f.item_key ASC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![match_expr, limit as i64], |r| {
            Ok(SearchHit {
                item_key: r.get(0)?,
                title: r.get(1)?,
                year: r.get(2)?,
                venue: r.get(3)?,
                bm25_score: r.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    /// User-facing FTS5 search: safely quotes user tokens so punctuation, quotes, hyphens,
    /// colons, and FTS5 boolean keywords (AND/OR/NOT/NEAR) never cause SQLite FTS5 syntax errors.
    pub fn search_fts(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>> {
        let trimmed = query.trim();
        if trimmed.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        let segmented = UnifiedTokenizer::new().tokenize_for_index(trimmed);
        let source = if segmented.is_empty() { trimmed } else { segmented.as_str() };
        let tokens: Vec<String> = source
            .split_whitespace()
            .filter_map(|tok| {
                let cleaned: String = tok
                    .chars()
                    .filter(|c| *c != '"' && *c != '\0')
                    .collect();
                let cleaned = cleaned.trim();
                if cleaned.is_empty() || !cleaned.chars().any(|c| c.is_alphanumeric()) {
                    None
                } else {
                    Some(format!("\"{cleaned}\""))
                }
            })
            .collect();
        if tokens.is_empty() {
            return Ok(Vec::new());
        }
        let safe_expr = tokens.join(" ");
        match self.search_fts_raw(&safe_expr, limit) {
            Ok(hits) => Ok(hits),
            Err(_) => Ok(Vec::new()),
        }
    }

    // ---------------- Helpers ----------------

    fn allocate_unique_key(&self, table: &str) -> Result<String> {
        for _ in 0..32 {
            let candidate = ZoteroKey::generate();
            let exists: Option<i64> = self
                .conn
                .query_row(
                    &format!("SELECT 1 FROM {table} WHERE zotero_key = ?1"),
                    params![candidate],
                    |r| r.get(0),
                )
                .optional()?;
            if exists.is_none() {
                return Ok(candidate);
            }
        }
        Err(CoreError::InvalidArgument(
            "failed to allocate unique key".into(),
        ))
    }

    fn item_collections(&self, item_key: &str) -> Result<Vec<String>> {
        let mut stmt = self.conn.prepare(
            "SELECT collection_key FROM collection_items WHERE item_key = ?1 ORDER BY collection_key ASC",
        )?;
        let rows = stmt.query_map(params![item_key], |r| r.get::<_, String>(0))?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    fn item_tags(&self, item_key: &str) -> Result<Vec<String>> {
        let mut stmt = self.conn.prepare(
            "SELECT tag_name FROM item_tags WHERE item_key = ?1 ORDER BY tag_name ASC",
        )?;
        let rows = stmt.query_map(params![item_key], |r| r.get::<_, String>(0))?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn rebuild_item_fts(conn: &Connection, item_key: &str) -> Result<()> {
        conn.execute("DELETE FROM fts_items WHERE item_key = ?1", params![item_key])?;
        let row: Option<(String, String, Option<String>)> = conn
            .query_row(
                "SELECT title, creators_json, abstract FROM items WHERE zotero_key = ?1",
                params![item_key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let Some((title, creators_json, abstract_text)) = row else {
            return Ok(());
        };
        let creators: Vec<Creator> = serde_json::from_str(&creators_json).unwrap_or_default();
        let creators_text = creators
            .iter()
            .map(|c| c.display_name())
            .collect::<Vec<_>>()
            .join(" ");

        let mut note_stmt = conn.prepare(
            "SELECT markdown FROM notes WHERE parent_item_key = ?1 ORDER BY zotero_key ASC",
        )?;
        let notes_text = note_stmt
            .query_map(params![item_key], |r| r.get::<_, String>(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?
            .join(" ");

        let mut tag_stmt = conn.prepare(
            "SELECT tag_name FROM item_tags WHERE item_key = ?1 ORDER BY tag_name ASC",
        )?;
        let tags_text = tag_stmt
            .query_map(params![item_key], |r| r.get::<_, String>(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?
            .join(" ");

        let tok = UnifiedTokenizer::new();
        let title_idx = tok.tokenize_for_index(&title);
        let creators_idx = tok.tokenize_for_index(&creators_text);
        let abstract_idx = tok.tokenize_for_index(abstract_text.as_deref().unwrap_or(""));
        let notes_idx = tok.tokenize_for_index(&notes_text);
        let tags_idx = tok.tokenize_for_index(&tags_text);

        conn.execute(
            "INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                item_key,
                if title_idx.is_empty() { title } else { title_idx },
                if creators_idx.is_empty() { creators_text } else { creators_idx },
                abstract_idx,
                notes_idx,
                tags_idx
            ],
        )?;
        Ok(())
    }
}
