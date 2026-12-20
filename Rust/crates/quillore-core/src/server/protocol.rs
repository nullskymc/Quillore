use crate::error::{CoreError, Result};
use crate::ingest::export_vault_bibtex;
use crate::search::{HybridSearchEngine, RrfConfig};
use crate::storage::{
    Creator, ItemPatch, NewAnnotation, NewItem, Vault, VaultSettings,
};
use crate::sync::{BlobMetadataSyncEngine, LocalBlobStore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{BufRead, Write};

pub const PROTOCOL_SCHEMA_VERSION: u32 = 1;
pub const PROTOCOL_VERSION: u32 = 1;
pub const IDENTITY_FINGERPRINT: &str =
    "7536d55ebcbd3839ca93e07c69c22023911cbce8721d54fcd4ffc47f41191a88";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RpcError {
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Envelope {
    pub sequence: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub params: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ok: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcError>,
}

impl Envelope {
    pub fn ok_reply(sequence: i64, result: Value) -> Self {
        Self {
            sequence,
            method: None,
            params: None,
            ok: Some(true),
            result: Some(result),
            error: None,
        }
    }

    pub fn err_reply(sequence: i64, message: impl Into<String>, category: Option<&str>) -> Self {
        Self {
            sequence,
            method: None,
            params: None,
            ok: Some(false),
            result: None,
            error: Some(RpcError {
                message: message.into(),
                category: category.map(|s| s.to_string()),
            }),
        }
    }

    pub fn feed(method: &str, params: Value) -> Self {
        Self {
            sequence: -1,
            method: Some(method.to_string()),
            params: Some(params),
            ok: None,
            result: None,
            error: None,
        }
    }

    pub fn reverse_request(sequence: i64, method: &str, params: Value) -> Self {
        debug_assert!(sequence <= -2);
        Self {
            sequence,
            method: Some(method.to_string()),
            params: Some(params),
            ok: None,
            result: None,
            error: None,
        }
    }
}

/// Validates a 32-byte hex-encoded authentication token (64 hex chars).
pub fn validate_hex_token(token: &str) -> bool {
    let t = token.trim();
    t.len() == 64 && t.bytes().all(|b| b.is_ascii_hexdigit())
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionExit {
    ClientDisconnected,
    AuthFailed,
    ShutdownRequested,
}

pub struct RpcSession<'a> {
    vault: &'a Vault,
    expected_token: String,
    next_reverse_seq: i64,
}

impl<'a> RpcSession<'a> {
    pub fn new(vault: &'a Vault, expected_token: impl Into<String>) -> Self {
        Self {
            vault,
            expected_token: expected_token.into().trim().to_ascii_lowercase(),
            next_reverse_seq: -2,
        }
    }

    fn write_envelope<W: Write>(writer: &mut W, env: &Envelope) -> Result<()> {
        let mut line = serde_json::to_string(env)?;
        line.push('\n');
        writer.write_all(line.as_bytes())?;
        writer.flush()?;
        Ok(())
    }

    /// Runs a full JSON-Lines session on `reader` / `writer`:
    /// 1. Reads first-line 32B hex token (caller sets 5s read timeout on socket).
    /// 2. Sends handshake envelope containing `identity` fingerprint.
    /// 3. Dispatches `sequence == 0` notifications, `sequence > 0` RPCs, `sequence == -1` feeds,
    ///    and `sequence <= -2` reverse requests.
    pub fn serve<R: BufRead, W: Write>(
        &mut self,
        reader: &mut R,
        writer: &mut W,
        clear_auth_timeout: impl FnOnce(),
    ) -> Result<SessionExit> {
        let mut token_line = String::new();
        let n = match reader.read_line(&mut token_line) {
            Ok(n) => n,
            Err(_) => return Ok(SessionExit::AuthFailed),
        };
        if n == 0 {
            return Ok(SessionExit::AuthFailed);
        }
        let provided = token_line.trim().to_ascii_lowercase();
        if !validate_hex_token(&provided)
            || !constant_time_eq(provided.as_bytes(), self.expected_token.as_bytes())
        {
            return Ok(SessionExit::AuthFailed);
        }

        clear_auth_timeout();

        let handshake = Envelope {
            sequence: 0,
            method: Some("handshake".to_string()),
            params: None,
            ok: Some(true),
            result: Some(json!({
                "protocolVersion": PROTOCOL_VERSION,
                "schemaVersion": PROTOCOL_SCHEMA_VERSION,
                "identity": IDENTITY_FINGERPRINT,
            })),
            error: None,
        };
        Self::write_envelope(writer, &handshake)?;

        let mut line = String::new();
        loop {
            line.clear();
            let bytes = reader.read_line(&mut line)?;
            if bytes == 0 {
                return Ok(SessionExit::ClientDisconnected);
            }
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let env: Envelope = match serde_json::from_str(trimmed) {
                Ok(e) => e,
                Err(err) => {
                    Self::write_envelope(
                        writer,
                        &Envelope::err_reply(0, format!("invalid JSON: {err}"), Some("invalidFormat")),
                    )?;
                    continue;
                }
            };

            // sequence == 0: one-way notifications
            if env.sequence == 0 {
                match env.method.as_deref() {
                    Some("shutdown") => return Ok(SessionExit::ShutdownRequested),
                    Some("vault.changed") | Some("cancel") => continue,
                    _ => continue,
                }
            }

            // sequence > 0: RPC request/response
            if env.sequence > 0 {
                let method = env.method.as_deref().unwrap_or("");
                let params = env.params.unwrap_or_else(|| json!({}));
                let reply = self.dispatch_rpc(env.sequence, method, params, reader, writer)?;
                Self::write_envelope(writer, &reply)?;
            }
        }
    }

    fn call_reverse<R: BufRead, W: Write>(
        &mut self,
        method: &str,
        params: Value,
        reader: &mut R,
        writer: &mut W,
    ) -> Result<Value> {
        let seq = self.next_reverse_seq;
        self.next_reverse_seq -= 1;
        Self::write_envelope(writer, &Envelope::reverse_request(seq, method, params))?;

        let mut line = String::new();
        loop {
            line.clear();
            let n = reader.read_line(&mut line)?;
            if n == 0 {
                return Err(CoreError::Sync("client disconnected during reverse request".into()));
            }
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let reply: Envelope = serde_json::from_str(trimmed)?;
            if reply.sequence == seq {
                if reply.ok == Some(true) {
                    return Ok(reply.result.unwrap_or(Value::Null));
                }
                let msg = reply
                    .error
                    .map(|e| e.message)
                    .unwrap_or_else(|| "reverse request failed".into());
                return Err(CoreError::Sync(msg));
            }
        }
    }

    fn dispatch_rpc<R: BufRead, W: Write>(
        &mut self,
        seq: i64,
        method: &str,
        params: Value,
        reader: &mut R,
        writer: &mut W,
    ) -> Result<Envelope> {
        let res: Result<Value> = match method {
            "ping" => Ok(json!({ "pong": true })),
            "version" => Ok(json!({
                "version": env!("CARGO_PKG_VERSION"),
                "protocolVersion": PROTOCOL_VERSION,
                "identity": IDENTITY_FINGERPRINT,
            })),
            "library.status" | "status" => Ok(serde_json::to_value(self.vault.status()?)?),
            "library.snapshot" => Ok(library_snapshot(self.vault)?),
            "items.list" => {
                let col = params.get("collectionKey").and_then(|v| v.as_str());
                let tag = params.get("tag").and_then(|v| v.as_str());
                let limit = params.get("limit").and_then(|v| v.as_u64()).map(|v| v as usize);
                Ok(serde_json::to_value(self.vault.list_items(col, tag, limit)?)?)
            }
            "items.get" => {
                let key = params
                    .get("key")
                    .or_else(|| params.get("itemKey"))
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing item key".into()))?;
                let Some(item) = self.vault.get_item(key)? else {
                    return Ok(Envelope::err_reply(seq, format!("item not found: {key}"), Some("notFound")));
                };
                let notes = self.vault.list_notes(key)?;
                let attachments = self.vault.list_attachments(key)?;
                Ok(json!({ "item": item, "notes": notes, "attachments": attachments }))
            }
            "items.create" => {
                let title = params
                    .get("title")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing title".into()))?
                    .to_string();
                let item_type = params
                    .get("itemType")
                    .and_then(|v| v.as_str())
                    .unwrap_or("journalArticle")
                    .to_string();
                let creators: Vec<Creator> = params
                    .get("creators")
                    .cloned()
                    .and_then(|v| serde_json::from_value(v).ok())
                    .unwrap_or_default();
                let year = params.get("year").and_then(|v| v.as_i64()).map(|v| v as i32);
                let venue = params.get("venue").and_then(|v| v.as_str()).map(String::from);
                let tags: Vec<String> = params
                    .get("tags")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                    .unwrap_or_default();
                let created = self.vault.create_item(NewItem {
                    item_type,
                    title,
                    creators,
                    year,
                    venue,
                    tags,
                    ..Default::default()
                })?;
                Ok(serde_json::to_value(created)?)
            }
            "items.update" => {
                let key = params
                    .get("key")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing key".into()))?;
                let patch: ItemPatch = serde_json::from_value(
                    params.get("patch").cloned().unwrap_or_else(|| json!({})),
                )?;
                Ok(serde_json::to_value(self.vault.update_item(key, patch)?)?)
            }
            "items.delete" | "items.purge" => {
                let key = params
                    .get("key")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing key".into()))?;
                Ok(json!({ "deleted": self.vault.delete_item(key)? }))
            }
            "collections.list" => Ok(serde_json::to_value(self.vault.list_collections()?)?),
            "collections.create" => {
                let name = params
                    .get("name")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing name".into()))?;
                let parent = params.get("parentKey").and_then(|v| v.as_str());
                Ok(serde_json::to_value(
                    self.vault.create_collection(None, name, parent)?,
                )?)
            }
            "collections.delete" => {
                let key = params
                    .get("key")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing key".into()))?;
                Ok(json!({ "deleted": self.vault.delete_collection(key)? }))
            }
            "notes.list" => {
                let item_key = params
                    .get("itemKey")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing itemKey".into()))?;
                Ok(serde_json::to_value(self.vault.list_notes(item_key)?)?)
            }
            "notes.create" => {
                let item_key = params
                    .get("itemKey")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing itemKey".into()))?;
                let title = params.get("title").and_then(|v| v.as_str());
                let md = params.get("markdown").and_then(|v| v.as_str()).unwrap_or("");
                Ok(serde_json::to_value(
                    self.vault.create_note(None, item_key, title, md)?,
                )?)
            }
            "attachments.add" => {
                let item_key = params
                    .get("itemKey")
                    .or_else(|| params.get("key"))
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing itemKey".into()))?;
                let path_str = params
                    .get("path")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing path".into()))?;
                let page_count = params
                    .get("pageCount")
                    .and_then(|v| v.as_i64())
                    .map(|v| v as i32);
                let att = self.vault.add_attachment_from_file(
                    item_key,
                    std::path::Path::new(path_str),
                    page_count,
                )?;
                Ok(serde_json::to_value(att)?)
            }
            "annotations.list" => {
                let att_key = params
                    .get("attachmentKey")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing attachmentKey".into()))?;
                Ok(serde_json::to_value(self.vault.list_annotations(att_key)?)?)
            }
            "annotations.create" => {
                let ann: NewAnnotation = serde_json::from_value(params)?;
                Ok(serde_json::to_value(self.vault.create_annotation(ann)?)?)
            }
            "search.query" => {
                let query = params.get("query").and_then(|v| v.as_str()).unwrap_or("");
                let limit = params.get("limit").and_then(|v| v.as_u64()).unwrap_or(20) as usize;
                let hits = HybridSearchEngine::search(
                    self.vault,
                    None,
                    None,
                    query,
                    limit,
                    RrfConfig::default(),
                )?;
                Ok(json!({ "hits": hits }))
            }
            "sync.status" => {
                Self::write_envelope(
                    writer,
                    &Envelope::feed("sync.status", json!({ "state": "idle", "pending": 0 })),
                )?;
                Ok(json!({ "state": "idle", "pending": 0 }))
            }
            "sync.run" => {
                let root = params
                    .get("localRoot")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| CoreError::InvalidArgument("missing localRoot".into()))?;
                let device = params
                    .get("deviceId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("app-server");
                Self::write_envelope(
                    writer,
                    &Envelope::feed("sync.status", json!({ "state": "syncing" })),
                )?;
                let store = LocalBlobStore::new(root)?;
                let engine = BlobMetadataSyncEngine::new(self.vault, &store, device);
                let report = engine.sync()?;
                Self::write_envelope(
                    writer,
                    &Envelope::feed("sync.status", json!({ "state": "idle", "report": report })),
                )?;
                Ok(serde_json::to_value(report)?)
            }
            "export.bibtex" => {
                let col = params.get("collectionKey").and_then(|v| v.as_str());
                Ok(json!({ "bibtex": export_vault_bibtex(self.vault, col)? }))
            }
            "settings.get" => Ok(serde_json::to_value(self.vault.settings()?)?),
            "settings.set" => {
                let s: VaultSettings = serde_json::from_value(params)?;
                self.vault.set_settings(&s)?;
                Ok(serde_json::to_value(s)?)
            }
            "embed.request" => {
                // Triggers bidirectional reverse request (sequence <= -2) to the host shell (e.g. CoreML ANE)
                let texts = params.get("texts").cloned().unwrap_or_else(|| json!([]));
                let shell_resp = self.call_reverse(
                    "embed.compute",
                    json!({ "texts": texts }),
                    reader,
                    writer,
                )?;
                Ok(shell_resp)
            }
            other => {
                return Ok(Envelope::err_reply(
                    seq,
                    format!("Unknown method: {other}"),
                    Some("invalidFormat"),
                ));
            }
        };

        match res {
            Ok(val) => Ok(Envelope::ok_reply(seq, val)),
            Err(CoreError::NotFound(msg)) => Ok(Envelope::err_reply(seq, msg, Some("notFound"))),
            Err(CoreError::InvalidArgument(msg)) => {
                Ok(Envelope::err_reply(seq, msg, Some("invalidFormat")))
            }
            Err(err) => Ok(Envelope::err_reply(seq, err.to_string(), Some("unexpected"))),
        }
    }
}

/// `library.snapshot`: the same shape the macOS `LibraryStore.appSnapshot()` returns and
/// `WebApp/src/library-data.ts` `parseLibrarySnapshot` reads:
/// `{ vaultRoot, collections: [{key,name,parentKey}], items: [{ key, title, authors, year, venue,
/// kind, ..., collectionKeys, attachments: [...], notes: [...] }] }`.
/// `vaultPath` mirrors `vaultRoot` for hosts that used that name; notes/attachments are nested per item
/// (where the WebApp reads them) and are also listed flat at the top level.
fn library_snapshot(vault: &Vault) -> Result<Value> {
    use std::collections::{HashMap, HashSet};

    let conn = vault.connection();
    let mut root = vault.root().to_string_lossy().to_string();
    if root.len() > 1 {
        root = root.trim_end_matches(['/', '\\']).to_string();
    }

    let mut collections = Vec::new();
    let mut known: HashSet<String> = HashSet::new();
    {
        let mut stmt =
            conn.prepare("SELECT zotero_key, parent_key, name FROM collections ORDER BY name, zotero_key")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            let (key, parent, name) = row?;
            known.insert(key.clone());
            let parent = parent.filter(|p| !p.is_empty());
            collections.push(json!({ "key": key, "name": name, "parentKey": parent }));
        }
    }

    let mut collection_keys: HashMap<String, Vec<String>> = HashMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key",
        )?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows {
            let (item, col) = row?;
            if known.contains(&col) {
                collection_keys.entry(item).or_default().push(col);
            }
        }
    }

    let mut tags: HashMap<String, Vec<String>> = HashMap::new();
    {
        let mut stmt =
            conn.prepare("SELECT item_key, tag_name FROM item_tags ORDER BY item_key, tag_name")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows {
            let (item, tag) = row?;
            tags.entry(item).or_default().push(tag);
        }
    }

    let mut attachments: HashMap<String, Vec<Value>> = HashMap::new();
    let mut flat_attachments = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT a.parent_item_key, a.zotero_key, a.filename, a.content_type, a.local_state,
                    a.size_bytes, a.page_count, a.zotero_link_mode, a.remote_backend,
                    a.title, a.url, a.last_read_page, a.last_read_scale, a.last_read_zoom_mode,
                    a.last_read_dest_y, a.auto_crop, a.last_accessed_at, a.rel_path,
                    (SELECT COUNT(*) FROM annotations an WHERE an.attachment_key = a.zotero_key)
             FROM attachments a
             ORDER BY a.parent_item_key, a.zotero_key",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, Option<i64>>(5)?,
                r.get::<_, Option<i64>>(6)?,
                r.get::<_, String>(7)?,
                r.get::<_, Option<String>>(8)?,
                r.get::<_, Option<String>>(9)?,
                r.get::<_, Option<String>>(10)?,
                r.get::<_, Option<i64>>(11)?,
                r.get::<_, Option<f64>>(12)?,
                r.get::<_, Option<String>>(13)?,
                r.get::<_, Option<f64>>(14)?,
                r.get::<_, Option<i64>>(15)?,
                r.get::<_, Option<i64>>(16)?,
                r.get::<_, String>(17)?,
                r.get::<_, i64>(18)?,
            ))
        })?;
        for row in rows {
            let (
                parent, key, filename, content_type, local_state, size, pages, link_mode, remote,
                title, url, last_page, last_scale, last_zoom, last_dest_y, auto_crop, accessed,
                rel_path,
                ann_count,
            ) = row?;
            let trimmed = filename.trim().to_string();
            let display_title = non_empty(title.as_deref())
                .map(str::to_string)
                .unwrap_or_else(|| trimmed.clone());
            let url_out = if link_mode == "imported_url" || link_mode == "linked_url" {
                non_empty(url.as_deref()).map(str::to_string)
            } else {
                None
            };
            let value = json!({
                "key": key,
                "parentItemKey": parent,
                "title": display_title,
                "filename": if trimmed.is_empty() { None } else { Some(trimmed) },
                "contentType": content_type,
                "linkMode": link_mode,
                "localState": local_state,
                "remoteBackend": non_empty(remote.as_deref()),
                "url": url_out,
                "sizeBytes": size,
                "pageCount": pages,
                "annotationCount": ann_count,
                "lastReadPage": last_page,
                "lastReadScale": last_scale,
                "lastReadZoomMode": non_empty(last_zoom.as_deref()),
                "lastReadDestY": last_dest_y,
                "autoCrop": auto_crop.map(|v| v != 0),
                "lastAccessedAt": accessed,
                "relPath": rel_path,
            });
            flat_attachments.push(value.clone());
            attachments.entry(parent).or_default().push(value);
        }
    }

    let mut notes: HashMap<String, Vec<Value>> = HashMap::new();
    let mut flat_notes = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT parent_item_key, zotero_key, title, markdown, updated_at
             FROM notes ORDER BY parent_item_key, updated_at, zotero_key",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, Option<String>>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, i64>(4)?,
            ))
        })?;
        for row in rows {
            let (parent, key, title, markdown, updated) = row?;
            let value = json!({
                "key": key,
                "parentItemKey": parent,
                "title": non_empty(title.as_deref()).unwrap_or("笔记"),
                "markdown": markdown,
                "updatedAt": iso_date(updated),
            });
            flat_notes.push(value.clone());
            notes.entry(parent).or_default().push(value);
        }
    }

    let recent_after = Vault::now_unix() - 30 * 24 * 60 * 60;
    let mut items = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT i.zotero_key, i.item_type, i.title, i.creators_json, i.year, i.date_raw, i.venue,
                    i.doi, i.arxiv_id, i.url, i.abstract, i.created_at, i.updated_at,
                    i.starred, i.read_status, i.trashed_at, i.cover_annotation_key, i.primary_attachment_key,
                    (SELECT MAX(ax.last_accessed_at) FROM attachments ax WHERE ax.parent_item_key = i.zotero_key)
             FROM items i
             ORDER BY CASE WHEN i.year IS NULL THEN 1 ELSE 0 END, i.year DESC, i.title ASC, i.zotero_key ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, Option<i64>>(4)?,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<String>>(6)?,
                r.get::<_, Option<String>>(7)?,
                r.get::<_, Option<String>>(8)?,
                r.get::<_, Option<String>>(9)?,
                r.get::<_, Option<String>>(10)?,
                r.get::<_, Option<i64>>(11)?,
                r.get::<_, Option<i64>>(12)?,
                r.get::<_, Option<i64>>(13)?,
                r.get::<_, Option<String>>(14)?,
                r.get::<_, Option<i64>>(15)?,
                r.get::<_, Option<String>>(16)?,
                r.get::<_, Option<String>>(17)?,
                r.get::<_, Option<i64>>(18)?,
            ))
        })?;
        for row in rows {
            let (
                key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv, url,
                abstract_text, created, updated, starred, read_status, trashed, cover, primary,
                opened,
            ) = row?;
            let creators: Vec<Creator> = serde_json::from_str(&creators_json).unwrap_or_default();
            let authors: Vec<String> = creators
                .iter()
                .map(|c| c.display_name())
                .filter(|n| !n.is_empty())
                .collect();
            let item_attachments = attachments.get(&key).cloned().unwrap_or_default();
            let item_notes = notes.get(&key).cloned().unwrap_or_default();
            let explicit = non_empty(read_status.as_deref()).map(str::to_string);
            let effective = match explicit.as_deref() {
                Some(s @ ("inbox" | "reading" | "read")) => s.to_string(),
                _ => {
                    let progress = item_attachments
                        .iter()
                        .any(|a| a["lastReadPage"].as_i64().unwrap_or(0) >= 2);
                    let annotated = item_attachments
                        .iter()
                        .any(|a| a["annotationCount"].as_i64().unwrap_or(0) > 0);
                    if progress || annotated { "reading" } else { "inbox" }.to_string()
                }
            };
            items.push(json!({
                "key": key,
                "title": title,
                "authors": authors,
                "year": year.unwrap_or(0),
                "venue": non_empty(venue.as_deref()).unwrap_or(""),
                "kind": item_type,
                "doi": non_empty(doi.as_deref()),
                "arxiv": non_empty(arxiv.as_deref()),
                "abstract": abstract_text.unwrap_or_default(),
                "tags": tags.get(&key).cloned().unwrap_or_default(),
                "collectionKeys": collection_keys.get(&key).cloned().unwrap_or_default(),
                "attachments": item_attachments,
                "notes": item_notes,
                "recent": opened.map(|o| o >= recent_after).unwrap_or(false),
                "lastOpenedAt": opened.map(|o| o * 1000),
                "url": non_empty(url.as_deref()),
                "dateRaw": non_empty(date_raw.as_deref()),
                "createdAt": created.filter(|v| *v > 0).map(|v| v * 1000),
                "updatedAt": updated.filter(|v| *v > 0).map(|v| v * 1000),
                "starred": starred.unwrap_or(0) != 0,
                "readStatus": explicit,
                "effectiveReadStatus": effective,
                "trashedAt": trashed.filter(|v| *v > 0).map(|v| v * 1000),
                "coverAnnotationKey": non_empty(cover.as_deref()),
                "primaryAttachmentKey": non_empty(primary.as_deref()),
            }));
        }
    }

    Ok(json!({
        "vaultRoot": root,
        "vaultPath": root,
        "collections": collections,
        "items": items,
        "notes": flat_notes,
        "attachments": flat_attachments,
    }))
}

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|v| !v.is_empty())
}

/// Unix seconds -> `yyyy-MM-dd` in UTC, matching the macOS snapshot note dates.
fn iso_date(unix: i64) -> String {
    chrono::DateTime::from_timestamp(unix, 0)
        .map(|dt| dt.format("%Y-%m-%d").to_string())
        .unwrap_or_default()
}
