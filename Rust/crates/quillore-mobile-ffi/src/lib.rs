use quillore_core::storage::{AnnotationGeometry, NewItem, Vault};
use quillore_core::sync::{BlobStore, LocalBlobStore, SyncSnapshot};
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::Mutex;

pub struct QuilloreMobileHandle {
    vault: Mutex<Vault>,
    cache_dir: PathBuf,
    last_remote_root: Mutex<Option<PathBuf>>,
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

fn to_c_json(val: Value) -> *mut c_char {
    let s = serde_json::to_string(&val).unwrap_or_else(|_| "{\"ok\":false}".to_string());
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

fn err_json(msg: impl Into<String>) -> *mut c_char {
    to_c_json(json!({ "ok": false, "error": msg.into() }))
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_open_readonly(
    vault_path: *const c_char,
    cache_dir: *const c_char,
) -> *mut QuilloreMobileHandle {
    let Some(vpath) = cstr_to_str(vault_path) else {
        return std::ptr::null_mut();
    };
    let Some(cdir) = cstr_to_str(cache_dir) else {
        return std::ptr::null_mut();
    };
    if fs::create_dir_all(cdir).is_err() {
        return std::ptr::null_mut();
    }
    let Ok(vault) = Vault::open(vpath) else {
        return std::ptr::null_mut();
    };
    Box::into_raw(Box::new(QuilloreMobileHandle {
        vault: Mutex::new(vault),
        cache_dir: PathBuf::from(cdir),
        last_remote_root: Mutex::new(None),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_sync_pull(
    handle: *mut QuilloreMobileHandle,
    remote_root_or_config_json: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return err_json("null handle");
    }
    let Some(raw) = cstr_to_str(remote_root_or_config_json) else {
        return err_json("null remote config");
    };
    let remote_root = if raw.trim_start().starts_with('{') {
        match serde_json::from_str::<Value>(raw)
            .ok()
            .and_then(|v| v.get("localRoot").and_then(|s| s.as_str()).map(String::from))
        {
            Some(p) => PathBuf::from(p),
            None => return err_json("missing localRoot in config JSON"),
        }
    } else {
        PathBuf::from(raw.trim())
    };

    let h = &*handle;
    let Ok(store) = LocalBlobStore::new(&remote_root) else {
        return err_json("failed to open remote blob store");
    };
    *h.last_remote_root.lock().unwrap() = Some(remote_root);

    let bytes = match store.get_bytes("meta/snapshot.json") {
        Ok(b) => b,
        Err(e) => return err_json(format!("failed to read remote snapshot: {e}")),
    };
    let snap: SyncSnapshot = match serde_json::from_slice(&bytes) {
        Ok(s) => s,
        Err(e) => return err_json(format!("invalid snapshot JSON: {e}")),
    };

    // Read-only pull: apply remote entities into local reader cache without pushing back.
    let vault = h.vault.lock().unwrap();
    let mut pulled_items = 0usize;
    let mut pulled_notes = 0usize;
    let mut pulled_collections = 0usize;

    for rc in &snap.collections {
        let _ = vault.create_collection(Some(rc.key.clone()), &rc.name, rc.parent_key.as_deref());
        pulled_collections += 1;
    }
    for ri in &snap.items {
        if vault.get_item(&ri.key).ok().flatten().is_none() {
            if vault
                .create_item(NewItem {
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
                })
                .is_ok()
            {
                pulled_items += 1;
            }
        }
    }
    for rn in &snap.notes {
        if vault
            .create_note(
                Some(rn.key.clone()),
                &rn.parent_item_key,
                rn.title.as_deref(),
                &rn.markdown,
            )
            .is_ok()
        {
            pulled_notes += 1;
        }
    }

    to_c_json(json!({
        "ok": true,
        "readOnly": true,
        "pulledCollections": pulled_collections,
        "pulledItems": pulled_items,
        "pulledNotes": pulled_notes,
    }))
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_fetch_pdf_blob(
    handle: *mut QuilloreMobileHandle,
    item_key: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return err_json("null handle");
    }
    let Some(key) = cstr_to_str(item_key) else {
        return err_json("null item_key");
    };
    let h = &*handle;
    let vault = h.vault.lock().unwrap();
    let Ok(Some(item)) = vault.get_item(key) else {
        return err_json(format!("item not found: {key}"));
    };

    // 1. Check local vault attachments first
    if let Ok(atts) = vault.list_attachments(key) {
        if let Some(att) = atts.first() {
            let src = vault.root().join(&att.rel_path);
            if src.is_file() {
                let dst = h.cache_dir.join(format!("{key}_{}", att.filename));
                if fs::copy(&src, &dst).is_ok() {
                    return to_c_json(json!({
                        "ok": true,
                        "cached": true,
                        "path": dst.display().to_string(),
                    }));
                }
            }
        }
    }

    // 2. Fallback: fetch from remote BlobStore under blobs/<item_key>.pdf or <folder>/paper.pdf
    if let Some(remote_root) = h.last_remote_root.lock().unwrap().clone() {
        if let Ok(store) = LocalBlobStore::new(&remote_root) {
            let candidates = [
                format!("blobs/{key}.pdf"),
                format!("{}/paper.pdf", item.folder_rel_path),
            ];
            for obj_key in &candidates {
                if let Ok(bytes) = store.get_bytes(obj_key) {
                    let dst = h.cache_dir.join(format!("{key}.pdf"));
                    if fs::write(&dst, &bytes).is_ok() {
                        return to_c_json(json!({
                            "ok": true,
                            "cached": true,
                            "objectKey": obj_key,
                            "path": dst.display().to_string(),
                        }));
                    }
                }
            }
        }
    }

    err_json(format!("no PDF blob found for item {key}"))
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_list_items(
    handle: *mut QuilloreMobileHandle,
    query_json: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return err_json("null handle");
    }
    let h = &*handle;
    let q: Value = cstr_to_str(query_json)
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_else(|| json!({}));
    let col = q.get("collectionKey").and_then(|v| v.as_str());
    let tag = q.get("tag").and_then(|v| v.as_str());
    let limit = q.get("limit").and_then(|v| v.as_u64()).map(|v| v as usize);

    let vault = h.vault.lock().unwrap();
    match vault.list_items(col, tag, limit) {
        Ok(items) => to_c_json(json!({ "ok": true, "items": items })),
        Err(e) => err_json(e.to_string()),
    }
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_get_item_detail(
    handle: *mut QuilloreMobileHandle,
    item_key: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return err_json("null handle");
    }
    let Some(key) = cstr_to_str(item_key) else {
        return err_json("null item_key");
    };
    let h = &*handle;
    let vault = h.vault.lock().unwrap();
    let item = match vault.get_item(key) {
        Ok(Some(it)) => it,
        Ok(None) => return err_json(format!("item not found: {key}")),
        Err(e) => return err_json(e.to_string()),
    };
    let notes = vault.list_notes(key).unwrap_or_default();
    let attachments = vault.list_attachments(key).unwrap_or_default();
    let mut annotations_out = Vec::new();
    for att in &attachments {
        if let Ok(anns) = vault.list_annotations(&att.key) {
            for ann in anns {
                let unit = AnnotationGeometry::to_unit_rects_top_left(&ann.rects, 612.0, 792.0)
                    .unwrap_or_default();
                annotations_out.push(json!({
                    "annotation": ann,
                    "normalizedUnitRectsTopLeft": unit,
                }));
            }
        }
    }

    to_c_json(json!({
        "ok": true,
        "item": item,
        "notes": notes,
        "attachments": attachments,
        "annotations": annotations_out,
    }))
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_search(
    handle: *mut QuilloreMobileHandle,
    query: *const c_char,
    limit: u32,
) -> *mut c_char {
    if handle.is_null() {
        return err_json("null handle");
    }
    let Some(q) = cstr_to_str(query) else {
        return err_json("null query");
    };
    let h = &*handle;
    let vault = h.vault.lock().unwrap();
    match vault.search_fts(q, (limit as usize).max(1)) {
        Ok(hits) => to_c_json(json!({ "ok": true, "hits": hits })),
        Err(e) => err_json(e.to_string()),
    }
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[no_mangle]
pub unsafe extern "C" fn quillore_mobile_close(handle: *mut QuilloreMobileHandle) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quillore_core::storage::Creator;
    use quillore_core::sync::BlobMetadataSyncEngine;
    use tempfile::TempDir;

    unsafe fn take_json(ptr: *mut c_char) -> Value {
        assert!(!ptr.is_null());
        let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
        quillore_mobile_free_string(ptr);
        serde_json::from_str(&s).unwrap()
    }

    #[test]
    fn mobile_ffi_full_readonly_lifecycle() {
        let remote_dir = TempDir::new().unwrap();
        let desktop_dir = TempDir::new().unwrap();
        let mobile_vault_dir = TempDir::new().unwrap();
        let mobile_cache_dir = TempDir::new().unwrap();

        // Desktop creates an item + note and pushes to LocalBlobStore + PDF blob
        let desktop_vault = Vault::open(desktop_dir.path()).unwrap();
        let item = desktop_vault
            .create_item(NewItem {
                item_type: "conferencePaper".into(),
                title: "Tent: Fully Test-Time Adaptation".into(),
                creators: vec![Creator::parse_author("Wang, Dequan")],
                year: Some(2021),
                venue: Some("ICLR".into()),
                ..Default::default()
            })
            .unwrap();
        desktop_vault
            .create_note(None, &item.key, Some("Mobile Note"), "Key entropy result.")
            .unwrap();
        let store = LocalBlobStore::new(remote_dir.path()).unwrap();
        BlobMetadataSyncEngine::new(&desktop_vault, &store, "desktop")
            .sync()
            .unwrap();
        store
            .put_bytes(
                &format!("blobs/{}.pdf", item.key),
                b"%PDF-1.4
%%EOF
",
                "application/pdf",
            )
            .unwrap();

        // Mobile FFI lifecycle: open -> sync pull -> list -> search -> detail -> fetch PDF -> close
        unsafe {
            let v_c = CString::new(mobile_vault_dir.path().to_str().unwrap()).unwrap();
            let c_c = CString::new(mobile_cache_dir.path().to_str().unwrap()).unwrap();
            let handle = quillore_mobile_open_readonly(v_c.as_ptr(), c_c.as_ptr());
            assert!(!handle.is_null());

            let cfg = CString::new(
                json!({ "localRoot": remote_dir.path().to_str().unwrap() }).to_string(),
            )
            .unwrap();
            let pull = take_json(quillore_mobile_sync_pull(handle, cfg.as_ptr()));
            assert_eq!(pull["ok"], true);
            assert_eq!(pull["readOnly"], true);
            assert_eq!(pull["pulledItems"], 1);
            assert_eq!(pull["pulledNotes"], 1);

            let empty_q = CString::new("{}").unwrap();
            let listed = take_json(quillore_mobile_list_items(handle, empty_q.as_ptr()));
            assert_eq!(listed["ok"], true);
            assert_eq!(listed["items"].as_array().unwrap().len(), 1);

            let sq = CString::new("entropy").unwrap();
            let hits = take_json(quillore_mobile_search(handle, sq.as_ptr(), 10));
            assert_eq!(hits["ok"], true);
            assert_eq!(hits["hits"].as_array().unwrap().len(), 1);

            let k_c = CString::new(item.key.as_str()).unwrap();
            let detail = take_json(quillore_mobile_get_item_detail(handle, k_c.as_ptr()));
            assert_eq!(detail["ok"], true);
            assert_eq!(detail["item"]["title"], "Tent: Fully Test-Time Adaptation");
            assert_eq!(detail["notes"].as_array().unwrap().len(), 1);

            let pdf = take_json(quillore_mobile_fetch_pdf_blob(handle, k_c.as_ptr()));
            assert_eq!(pdf["ok"], true);
            let cached_path = PathBuf::from(pdf["path"].as_str().unwrap());
            assert!(cached_path.is_file());

            quillore_mobile_close(handle);
        }
    }
}
