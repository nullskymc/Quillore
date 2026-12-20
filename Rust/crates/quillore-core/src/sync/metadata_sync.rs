use crate::error::{CoreError, Result};
use crate::storage::{Collection, Creator, Item, NewItem, Note, Vault, VaultPath};
use crate::sync::blob_store::{sha256_hex, BlobStore};
use crate::sync::hlc::{should_apply, HybridLogicalClock};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::{SystemTime, UNIX_EPOCH};

const SNAPSHOT_OBJECT_KEY: &str = "meta/snapshot.json";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ConflictStrategy {
    KeepLocal,
    KeepRemote,
    Merged,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestEntry {
    pub entity_type: String,
    pub entity_key: String,
    pub hlc: String,
    pub deleted: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestDiffAction {
    pub entity_type: String,
    pub entity_key: String,
    pub action: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestDiff {
    pub pull: Vec<ManifestDiffAction>,
    pub push: Vec<ManifestDiffAction>,
    pub unchanged: Vec<ManifestDiffAction>,
}

/// Computes the entity-level manifest diff between local and remote metadata snapshots.
/// Matches `protocol/fixtures/blobstore-sync.json`.
pub fn diff_manifests(local: &[ManifestEntry], remote: &[ManifestEntry]) -> ManifestDiff {
    let mut local_map: BTreeMap<(String, String), &ManifestEntry> = BTreeMap::new();
    for e in local {
        local_map.insert((e.entity_type.clone(), e.entity_key.clone()), e);
    }
    let mut remote_map: BTreeMap<(String, String), &ManifestEntry> = BTreeMap::new();
    for e in remote {
        remote_map.insert((e.entity_type.clone(), e.entity_key.clone()), e);
    }

    let mut diff = ManifestDiff::default();

    for (id, r) in &remote_map {
        match local_map.get(id) {
            None => diff.pull.push(ManifestDiffAction {
                entity_type: r.entity_type.clone(),
                entity_key: r.entity_key.clone(),
                action: if r.deleted {
                    "apply tombstone".into()
                } else {
                    "apply remote (new)".into()
                },
            }),
            Some(l) => {
                if r.hlc > l.hlc {
                    diff.pull.push(ManifestDiffAction {
                        entity_type: r.entity_type.clone(),
                        entity_key: r.entity_key.clone(),
                        action: if r.deleted {
                            "apply tombstone".into()
                        } else {
                            "apply remote".into()
                        },
                    });
                } else if l.hlc > r.hlc {
                    diff.push.push(ManifestDiffAction {
                        entity_type: l.entity_type.clone(),
                        entity_key: l.entity_key.clone(),
                        action: if l.deleted {
                            "upload tombstone".into()
                        } else {
                            "upload local".into()
                        },
                    });
                } else {
                    diff.unchanged.push(ManifestDiffAction {
                        entity_type: l.entity_type.clone(),
                        entity_key: l.entity_key.clone(),
                        action: "unchanged".into(),
                    });
                }
            }
        }
    }

    for (id, l) in &local_map {
        if !remote_map.contains_key(id) {
            diff.push.push(ManifestDiffAction {
                entity_type: l.entity_type.clone(),
                entity_key: l.entity_key.clone(),
                action: if l.deleted {
                    "upload tombstone".into()
                } else {
                    "upload local (new)".into()
                },
            });
        }
    }

    diff
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncCollectionRecord {
    pub key: String,
    pub parent_key: Option<String>,
    pub name: String,
    pub updated_at: i64,
    pub hlc: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncItemRecord {
    pub key: String,
    pub item_type: String,
    pub title: String,
    pub creators: Vec<Creator>,
    pub year: Option<i32>,
    pub venue: Option<String>,
    pub doi: Option<String>,
    pub arxiv_id: Option<String>,
    pub url: Option<String>,
    pub abstract_text: Option<String>,
    pub cite_key: Option<String>,
    pub collections: Vec<String>,
    pub tags: Vec<String>,
    pub updated_at: i64,
    pub hlc: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncNoteRecord {
    pub key: String,
    pub parent_item_key: String,
    pub title: Option<String>,
    pub markdown: String,
    pub updated_at: i64,
    pub hlc: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncTombstone {
    pub entity_type: String,
    pub entity_key: String,
    pub hlc: String,
    pub deleted_at: i64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncSnapshot {
    pub schema_version: u32,
    pub collections: Vec<SyncCollectionRecord>,
    pub items: Vec<SyncItemRecord>,
    pub notes: Vec<SyncNoteRecord>,
    pub tombstones: Vec<SyncTombstone>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncReport {
    pub pulled_collections: usize,
    pub pulled_items: usize,
    pub pulled_notes: usize,
    pub applied_tombstones: usize,
    pub pushed_entities: usize,
}

/// HLC-based metadata sync engine operating over any `BlobStore`.
pub struct BlobMetadataSyncEngine<'a> {
    vault: &'a Vault,
    store: &'a dyn BlobStore,
    device_id: String,
}

impl<'a> BlobMetadataSyncEngine<'a> {
    pub fn new(vault: &'a Vault, store: &'a dyn BlobStore, device_id: impl Into<String>) -> Self {
        Self {
            vault,
            store,
            device_id: device_id.into(),
        }
    }

    fn now_millis() -> i64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0)
    }

    fn last_hlc(&self) -> Result<Option<String>> {
        self.vault
            .connection()
            .query_row(
                "SELECT value FROM sync_state WHERE key = 'blob.last_hlc'",
                [],
                |r| r.get(0),
            )
            .optional()
            .map_err(Into::into)
    }

    fn set_last_hlc(&self, hlc: &str) -> Result<()> {
        let now = Vault::now_unix();
        self.vault.connection().execute(
            "INSERT INTO sync_state (key, value, updated_at) VALUES ('blob.last_hlc', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            params![hlc, now],
        )?;
        Ok(())
    }

    fn tick(&self) -> Result<String> {
        let last = self.last_hlc()?;
        let next = HybridLogicalClock::tick(last.as_deref(), Self::now_millis(), &self.device_id);
        self.set_last_hlc(&next)?;
        Ok(next)
    }

    fn observe(&self, remote_hlc: &str) -> Result<()> {
        let last = self.last_hlc()?;
        let next = HybridLogicalClock::observe(
            last.as_deref(),
            remote_hlc,
            Self::now_millis(),
            &self.device_id,
        );
        self.set_last_hlc(&next)
    }

    fn load_meta_map(&self) -> Result<HashMap<(String, String), (String, bool, i64)>> {
        let mut stmt = self.vault.connection().prepare(
            "SELECT entity_type, entity_key, hlc, deleted, updated_at FROM sync_entity_meta",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                (r.get::<_, String>(0)?, r.get::<_, String>(1)?),
                (
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)? != 0,
                    r.get::<_, i64>(4)?,
                ),
            ))
        })?;
        let mut map = HashMap::new();
        for r in rows {
            let (k, v) = r?;
            map.insert(k, v);
        }
        Ok(map)
    }

    fn load_pending_outbox(&self) -> Result<HashMap<(String, String), i64>> {
        let mut stmt = self.vault.connection().prepare(
            "SELECT entity_type, entity_key, MAX(created_at) FROM sync_outbox GROUP BY entity_type, entity_key",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                (r.get::<_, String>(0)?, r.get::<_, String>(1)?),
                r.get::<_, i64>(2)?,
            ))
        })?;
        let mut map = HashMap::new();
        for r in rows {
            let (k, v) = r?;
            map.insert(k, v);
        }
        Ok(map)
    }

    fn upsert_meta(
        &self,
        entity_type: &str,
        entity_key: &str,
        hlc: &str,
        deleted: bool,
        updated_at: i64,
    ) -> Result<()> {
        self.vault.connection().execute(
            "INSERT INTO sync_entity_meta (entity_type, entity_key, hlc, deleted, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(entity_type, entity_key) DO UPDATE SET
               hlc = excluded.hlc, deleted = excluded.deleted, updated_at = excluded.updated_at",
            params![entity_type, entity_key, hlc, if deleted { 1 } else { 0 }, updated_at],
        )?;
        Ok(())
    }

    /// Records a local tombstone so a delete propagates to other devices on the next sync.
    pub fn record_tombstone(&self, entity_type: &str, entity_key: &str) -> Result<String> {
        let hlc = self.tick()?;
        let now = Vault::now_unix();
        self.upsert_meta(entity_type, entity_key, &hlc, true, now)?;
        Ok(hlc)
    }

    /// Runs one bidirectional sync cycle: pull remote snapshot, apply LWW entities & tombstones
    /// in ascending HLC order, then stamp & publish merged snapshot back to the BlobStore.
    pub fn sync(&self) -> Result<SyncReport> {
        let mut report = SyncReport::default();
        let mut meta = self.load_meta_map()?;
        let pending = self.load_pending_outbox()?;

        // 1. Stamp any local entities that don't yet have an HLC, whose updated_at advanced,
        //    or whose sync_state != 'synced' (catches same-second local edits).
        let mut live_ids: HashSet<(String, String)> = HashSet::new();
        for c in self.vault.list_collections()? {
            let key = ("collection".to_string(), c.key.clone());
            live_ids.insert(key.clone());
            let dirty = self.entity_sync_state("collections", &c.key)?.as_deref() != Some("synced");
            let needs_stamp = match meta.get(&key) {
                None => true,
                Some((_, deleted, ts)) => *deleted || c.updated_at > *ts || dirty,
            };
            if needs_stamp {
                let hlc = self.tick()?;
                self.upsert_meta("collection", &c.key, &hlc, false, c.updated_at)?;
                self.mark_entity_synced("collections", &c.key)?;
                meta.insert(key, (hlc, false, c.updated_at));
            }
        }
        let local_items = self.vault.list_items(None, None, None)?;
        for it in &local_items {
            let key = ("item".to_string(), it.key.clone());
            live_ids.insert(key.clone());
            let dirty = self.entity_sync_state("items", &it.key)?.as_deref() != Some("synced");
            let needs_stamp = match meta.get(&key) {
                None => true,
                Some((_, deleted, ts)) => *deleted || it.updated_at > *ts || dirty,
            };
            if needs_stamp {
                let hlc = self.tick()?;
                self.upsert_meta("item", &it.key, &hlc, false, it.updated_at)?;
                self.mark_entity_synced("items", &it.key)?;
                meta.insert(key, (hlc, false, it.updated_at));
            }
            for n in self.vault.list_notes(&it.key)? {
                let nkey = ("note".to_string(), n.key.clone());
                live_ids.insert(nkey.clone());
                let ndirty = self.entity_sync_state("notes", &n.key)?.as_deref() != Some("synced");
                let n_needs = match meta.get(&nkey) {
                    None => true,
                    Some((_, deleted, ts)) => *deleted || n.updated_at > *ts || ndirty,
                };
                if n_needs {
                    let hlc = self.tick()?;
                    self.upsert_meta("note", &n.key, &hlc, false, n.updated_at)?;
                    self.mark_entity_synced("notes", &n.key)?;
                    meta.insert(nkey, (hlc, false, n.updated_at));
                }
            }
        }
        // Auto-tombstone entities that were previously synced/stamped locally but have since been deleted.
        let missing_live: Vec<(String, String)> = meta
            .iter()
            .filter_map(|((etype, ekey), (_, deleted, _))| {
                if !*deleted
                    && matches!(etype.as_str(), "collection" | "item" | "note")
                    && !live_ids.contains(&(etype.clone(), ekey.clone()))
                {
                    Some((etype.clone(), ekey.clone()))
                } else {
                    None
                }
            })
            .collect();
        for (etype, ekey) in missing_live {
            let hlc = self.tick()?;
            let now = Vault::now_unix();
            self.upsert_meta(&etype, &ekey, &hlc, true, now)?;
            meta.insert((etype, ekey), (hlc, true, now));
        }

        // 2. Pull remote snapshot if present.
        if self.store.stat(SNAPSHOT_OBJECT_KEY)?.is_some() {
            let bytes = self.store.get_bytes(SNAPSHOT_OBJECT_KEY)?;
            let remote: SyncSnapshot = serde_json::from_slice(&bytes)?;

            let mut applied_cols: Vec<&SyncCollectionRecord> = Vec::new();
            for rc in &remote.collections {
                let id = ("collection".to_string(), rc.key.clone());
                let local_hlc = meta.get(&id).map(|m| m.0.as_str());
                let pend = pending.get(&id).copied();
                if should_apply(local_hlc, &rc.hlc, pend, rc.updated_at) {
                    // Pass 1: insert/update with parent_key = NULL so child-before-parent order never violates FK.
                    self.vault.connection().execute(
                        "INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
                         VALUES (?1, NULL, ?2, 0, 'synced', ?3)
                         ON CONFLICT(zotero_key) DO UPDATE SET
                           name = excluded.name, sync_state = 'synced', updated_at = excluded.updated_at",
                        params![rc.key, rc.name, rc.updated_at],
                    )?;
                    self.upsert_meta("collection", &rc.key, &rc.hlc, false, rc.updated_at)?;
                    meta.insert(id, (rc.hlc.clone(), false, rc.updated_at));
                    self.observe(&rc.hlc)?;
                    applied_cols.push(rc);
                    report.pulled_collections += 1;
                }
            }
            // Pass 2: link parent_key once all collections exist.
            for rc in applied_cols {
                let valid_parent: Option<&str> = match rc.parent_key.as_deref() {
                    Some(pk) => {
                        let exists: Option<i64> = self
                            .vault
                            .connection()
                            .query_row(
                                "SELECT 1 FROM collections WHERE zotero_key = ?1",
                                params![pk],
                                |r| r.get(0),
                            )
                            .optional()?;
                        if exists.is_some() { Some(pk) } else { None }
                    }
                    None => None,
                };
                self.vault.connection().execute(
                    "UPDATE collections SET parent_key = ?2 WHERE zotero_key = ?1",
                    params![rc.key, valid_parent],
                )?;
            }

            for ri in &remote.items {
                let id = ("item".to_string(), ri.key.clone());
                let local_hlc = meta.get(&id).map(|m| m.0.as_str());
                let pend = pending.get(&id).copied();
                if should_apply(local_hlc, &ri.hlc, pend, ri.updated_at) {
                    if self.vault.get_item(&ri.key)?.is_some() {
                        self.vault.update_item(
                            &ri.key,
                            crate::storage::ItemPatch {
                                title: Some(ri.title.clone()),
                                item_type: Some(ri.item_type.clone()),
                                creators: Some(ri.creators.clone()),
                                year: Some(ri.year),
                                venue: Some(ri.venue.clone()),
                                doi: Some(ri.doi.clone()),
                                arxiv_id: Some(ri.arxiv_id.clone()),
                                url: Some(ri.url.clone()),
                                abstract_text: Some(ri.abstract_text.clone()),
                                cite_key: Some(ri.cite_key.clone()),
                                tags: Some(ri.tags.clone()),
                                ..Default::default()
                            },
                        )?;
                        self.vault.connection().execute(
                            "DELETE FROM collection_items WHERE item_key = ?1",
                            params![ri.key],
                        )?;
                        for ckey in &ri.collections {
                            let _ = self.vault.add_item_to_collection(ckey, &ri.key);
                        }
                    } else {
                        self.vault.create_item(NewItem {
                            key: Some(ri.key.clone()),
                            item_type: ri.item_type.clone(),
                            title: ri.title.clone(),
                            creators: ri.creators.clone(),
                            year: ri.year,
                            venue: ri.venue.clone(),
                            doi: ri.doi.clone(),
                            arxiv_id: ri.arxiv_id.clone(),
                            url: ri.url.clone(),
                            abstract_text: ri.abstract_text.clone(),
                            cite_key: ri.cite_key.clone(),
                            collections: ri.collections.clone(),
                            tags: ri.tags.clone(),
                            ..Default::default()
                        })?;
                    }
                    self.vault.connection().execute(
                        "UPDATE items SET updated_at = ?2, sync_state = 'synced' WHERE zotero_key = ?1",
                        params![ri.key, ri.updated_at],
                    )?;
                    self.upsert_meta("item", &ri.key, &ri.hlc, false, ri.updated_at)?;
                    meta.insert(id, (ri.hlc.clone(), false, ri.updated_at));
                    self.observe(&ri.hlc)?;
                    report.pulled_items += 1;
                }
            }

            for rn in &remote.notes {
                let id = ("note".to_string(), rn.key.clone());
                let local_hlc = meta.get(&id).map(|m| m.0.as_str());
                let pend = pending.get(&id).copied();
                if should_apply(local_hlc, &rn.hlc, pend, rn.updated_at) {
                    if self.vault.get_item(&rn.parent_item_key)?.is_some() {
                        self.vault.connection().execute(
                            "INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
                             VALUES (?1, ?2, ?3, ?4, 0, 'synced', ?5)
                             ON CONFLICT(zotero_key) DO UPDATE SET
                               title = excluded.title, markdown = excluded.markdown, updated_at = excluded.updated_at",
                            params![rn.key, rn.parent_item_key, rn.title, rn.markdown, rn.updated_at],
                        )?;
                        Vault::rebuild_item_fts(self.vault.connection(), &rn.parent_item_key)?;
                        self.upsert_meta("note", &rn.key, &rn.hlc, false, rn.updated_at)?;
                        meta.insert(id, (rn.hlc.clone(), false, rn.updated_at));
                        self.observe(&rn.hlc)?;
                        report.pulled_notes += 1;
                    }
                }
            }

            // Apply tombstones in ascending HLC order.
            let mut tombs = remote.tombstones.clone();
            tombs.sort_by(|a, b| a.hlc.cmp(&b.hlc));
            for tb in &tombs {
                let id = (tb.entity_type.clone(), tb.entity_key.clone());
                let local_hlc = meta.get(&id).map(|m| m.0.as_str());
                let pend = pending.get(&id).copied();
                if should_apply(local_hlc, &tb.hlc, pend, tb.deleted_at) {
                    match tb.entity_type.as_str() {
                        "item" => {
                            let _ = self.vault.delete_item(&tb.entity_key)?;
                        }
                        "collection" => {
                            let _ = self.vault.delete_collection(&tb.entity_key)?;
                        }
                        "note" => {
                            let _ = self.vault.delete_note(&tb.entity_key)?;
                        }
                        _ => {}
                    }
                    self.upsert_meta(
                        &tb.entity_type,
                        &tb.entity_key,
                        &tb.hlc,
                        true,
                        tb.deleted_at,
                    )?;
                    meta.insert(id, (tb.hlc.clone(), true, tb.deleted_at));
                    self.observe(&tb.hlc)?;
                    report.applied_tombstones += 1;
                }
            }
        }

        // 3. Build merged snapshot and push to BlobStore.
        let mut snap = SyncSnapshot {
            schema_version: 1,
            ..Default::default()
        };
        for c in self.vault.list_collections()? {
            if let Some((hlc, false, _)) = meta.get(&("collection".into(), c.key.clone())) {
                snap.collections.push(SyncCollectionRecord {
                    key: c.key,
                    parent_key: c.parent_key,
                    name: c.name,
                    updated_at: c.updated_at,
                    hlc: hlc.clone(),
                });
            }
        }
        let items: Vec<Item> = self.vault.list_items(None, None, None)?;
        for it in items {
            if let Some((hlc, false, _)) = meta.get(&("item".into(), it.key.clone())) {
                let notes: Vec<Note> = self.vault.list_notes(&it.key)?;
                for n in notes {
                    if let Some((nhlc, false, _)) = meta.get(&("note".into(), n.key.clone())) {
                        snap.notes.push(SyncNoteRecord {
                            key: n.key,
                            parent_item_key: n.parent_item_key,
                            title: n.title,
                            markdown: n.markdown,
                            updated_at: n.updated_at,
                            hlc: nhlc.clone(),
                        });
                    }
                }
                snap.items.push(SyncItemRecord {
                    key: it.key,
                    item_type: it.item_type,
                    title: it.title,
                    creators: it.creators,
                    year: it.year,
                    venue: it.venue,
                    doi: it.doi,
                    arxiv_id: it.arxiv_id,
                    url: it.url,
                    abstract_text: it.abstract_text,
                    cite_key: it.cite_key,
                    collections: it.collections,
                    tags: it.tags,
                    updated_at: it.updated_at,
                    hlc: hlc.clone(),
                });
            }
        }
        for ((etype, ekey), (hlc, deleted, ts)) in &meta {
            if *deleted {
                snap.tombstones.push(SyncTombstone {
                    entity_type: etype.clone(),
                    entity_key: ekey.clone(),
                    hlc: hlc.clone(),
                    deleted_at: *ts,
                });
            }
        }
        snap.tombstones.sort_by(|a, b| a.hlc.cmp(&b.hlc));
        let _keep_col_type: Option<Collection> = None;

        report.pushed_entities =
            snap.collections.len() + snap.items.len() + snap.notes.len() + snap.tombstones.len();
        let encoded = serde_json::to_vec_pretty(&snap)?;
        self.store
            .put_bytes(SNAPSHOT_OBJECT_KEY, &encoded, "application/json")?;
        Ok(report)
    }

    fn entity_sync_state(&self, table: &str, key: &str) -> Result<Option<String>> {
        self.vault
            .connection()
            .query_row(
                &format!("SELECT sync_state FROM {table} WHERE zotero_key = ?1"),
                params![key],
                |r| r.get(0),
            )
            .optional()
            .map_err(Into::into)
    }

    fn mark_entity_synced(&self, table: &str, key: &str) -> Result<()> {
        self.vault.connection().execute(
            &format!("UPDATE {table} SET sync_state = 'synced' WHERE zotero_key = ?1"),
            params![key],
        )?;
        Ok(())
    }

    /// Uploads a local attachment binary to the BlobStore under `blobs/<sha256>.bin` (verifying SHA-256).
    pub fn push_attachment_blob(&self, attachment_key: &str) -> Result<String> {
        let (rel_path, stored_sha): (String, Option<String>) = self
            .vault
            .connection()
            .query_row(
                "SELECT rel_path, sha256 FROM attachments WHERE zotero_key = ?1",
                params![attachment_key],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
            .ok_or_else(|| CoreError::NotFound(format!("attachment {attachment_key}")))?;
        let local_path = VaultPath::resolve_safe(self.vault.root(), &rel_path)?;
        let bytes = std::fs::read(&local_path)?;
        let actual_sha = sha256_hex(&bytes);
        if let Some(expected) = stored_sha.as_deref() {
            if !expected.is_empty() && expected != actual_sha {
                return Err(CoreError::Sync(format!(
                    "local attachment {attachment_key} sha256 mismatch: expected {expected}, got {actual_sha}"
                )));
            }
        }
        let object_key = format!("blobs/{actual_sha}.bin");
        self.store
            .put_bytes(&object_key, &bytes, "application/octet-stream")?;
        Ok(object_key)
    }

    /// Downloads an attachment binary from the BlobStore and strictly verifies its SHA-256 before writing.
    /// Corrupted or missing blobs return an error without overwriting or leaving partial files on disk.
    pub fn pull_attachment_blob(
        &self,
        object_key: &str,
        expected_sha256: &str,
        dest_rel_path: &str,
    ) -> Result<std::path::PathBuf> {
        let dest = VaultPath::resolve_safe(self.vault.root(), dest_rel_path)?;
        if self.store.stat(object_key)?.is_none() {
            return Err(CoreError::NotFound(format!("remote blob {object_key}")));
        }
        let bytes = self.store.get_bytes(object_key)?;
        let actual = sha256_hex(&bytes);
        if !actual.eq_ignore_ascii_case(expected_sha256) {
            return Err(CoreError::Sync(format!(
                "corrupted blob {object_key}: expected sha256 {expected_sha256}, got {actual}"
            )));
        }
        if let Some(parent) = dest.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let tmp = dest.with_extension("download.tmp");
        std::fs::write(&tmp, &bytes)?;
        std::fs::rename(&tmp, &dest)?;
        Ok(dest)
    }
}
