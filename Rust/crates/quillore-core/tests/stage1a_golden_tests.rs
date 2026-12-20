use quillore_core::platform::{CredentialStore, FileCredentialStore, FileLock, LockGuard, OsFileLock};
use quillore_core::storage::{
    AnnotationGeometry, AnnotationSortIndex, Creator, ItemPatch, NewAnnotation, NewItem, Vault,
    VaultPath, VaultSettings,
};
use serde_json::Value;
use std::fs;
use std::path::PathBuf;
use tempfile::TempDir;

fn fixtures_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("..")
        .join("protocol")
        .join("fixtures")
}

#[test]
fn golden_storage_vault_fixture() {
    let raw = fs::read_to_string(fixtures_dir().join("storage-vault.json"))
        .expect("read storage-vault.json");
    let doc: Value = serde_json::from_str(&raw).expect("parse storage-vault.json");

    // 1. Folder name rules
    for case in doc["folderNameCases"].as_array().unwrap() {
        let year = case["year"].as_i64().map(|v| v as i32);
        let author = case["firstAuthorLastName"].as_str();
        let title = case["title"].as_str().unwrap();
        let key = case["key"].as_str().unwrap();
        let expected = case["expected"].as_str().unwrap();
        let actual = VaultPath::folder_rel_path(year, author, title, key);
        assert_eq!(actual, expected, "folder name mismatch for key {key}");
    }

    // 2. Populate a real SQLite WAL + FTS5 Vault from the fixture
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();

    for col in doc["collections"].as_array().unwrap() {
        let key = col["collectionKey"].as_str().unwrap().to_string();
        let name = col["name"].as_str().unwrap();
        let parent = col["parentKey"].as_str();
        vault.create_collection(Some(key), name, parent).unwrap();
    }

    for it in doc["items"].as_array().unwrap() {
        let key = it["itemKey"].as_str().unwrap().to_string();
        let creators: Vec<Creator> = serde_json::from_value(it["creators"].clone()).unwrap();
        let collections: Vec<String> = it["collections"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        let tags: Vec<String> = it["tags"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();

        vault
            .create_item(NewItem {
                key: Some(key.clone()),
                item_type: it["itemType"].as_str().unwrap().to_string(),
                title: it["title"].as_str().unwrap().to_string(),
                creators,
                year: it["year"].as_i64().map(|v| v as i32),
                venue: it["venue"].as_str().map(|s| s.to_string()),
                collections,
                tags,
                ..Default::default()
            })
            .unwrap();

        for note in it["notes"].as_array().unwrap() {
            let note_key = note["noteKey"].as_str().unwrap().to_string();
            let md = note["markdown"].as_str().unwrap();
            vault.create_note(Some(note_key), &key, None, md).unwrap();
        }
    }

    // 3. Validate FTS5 expectations
    for fts_case in doc["fts"]["cases"].as_array().unwrap() {
        let match_expr = fts_case["match"].as_str().unwrap();
        let expected: Vec<String> = fts_case["expectedItemKeys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        let hits = vault.search_fts_raw(match_expr, 50).unwrap();
        let actual: Vec<String> = hits.into_iter().map(|h| h.item_key).collect();
        assert_eq!(actual, expected, "FTS5 mismatch for query: {match_expr}");
    }
}

#[test]
fn golden_annotations_normalized_fixture() {
    let raw = fs::read_to_string(fixtures_dir().join("annotations-normalized.json"))
        .expect("read annotations-normalized.json");
    let doc: Value = serde_json::from_str(&raw).expect("parse annotations-normalized.json");

    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let item = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Geometry Test Paper".into(),
            ..Default::default()
        })
        .unwrap();
    let pdf_src = tmp.path().join("sample.pdf");
    fs::write(&pdf_src, b"%PDF-1.4
%%EOF
").unwrap();
    let att = vault
        .add_attachment_from_file(&item.key, &pdf_src, Some(5))
        .unwrap();

    for case in doc["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let kind = case["type"].as_str().unwrap();
        let page_index = case["pageIndex"].as_i64().unwrap() as i32;
        let text_offset = case["textOffset"].as_i64().unwrap() as i32;
        let page_width = case["pageWidth"].as_f64().unwrap();
        let page_height = case["pageHeight"].as_f64().unwrap();
        let input_rects: Vec<[f64; 4]> =
            serde_json::from_value(case["inputRects"].clone()).unwrap();
        let expected_stored: Vec<[f64; 4]> =
            serde_json::from_value(case["expectedStoredRects"].clone()).unwrap();
        let expected_sort = case["expectedSortIndex"].as_str().unwrap();
        let expected_unit: Vec<[f64; 4]> =
            serde_json::from_value(case["derivedUnitRectsTopLeft"].clone()).unwrap();
        let expected_roundtrip: Vec<[f64; 4]> =
            serde_json::from_value(case["roundTripStoredRects"].clone()).unwrap();

        let stored = AnnotationGeometry::normalize_rects(&input_rects, kind, Some(page_height));
        assert_eq!(stored, expected_stored, "stored rects mismatch: {name}");

        let top = AnnotationSortIndex::top(page_height, &stored);
        let sort = AnnotationSortIndex::make(page_index, text_offset, top);
        assert_eq!(sort, expected_sort, "sort index mismatch: {name}");

        let unit =
            AnnotationGeometry::to_unit_rects_top_left(&stored, page_width, page_height).unwrap();
        assert_eq!(unit, expected_unit, "unit rects mismatch: {name}");

        let back =
            AnnotationGeometry::from_unit_rects_top_left(&unit, page_width, page_height).unwrap();
        assert_eq!(back, expected_roundtrip, "round-trip mismatch: {name}");
        for (a, b) in stored.iter().zip(back.iter()) {
            for j in 0..4 {
                assert_eq!(a[j], b[j], "non-zero drift in {name}");
            }
        }

        // Also test full SQLite persistence round-trip
        let saved = vault
            .create_annotation(NewAnnotation {
                key: None,
                attachment_key: att.key.clone(),
                parent_item_key: item.key.clone(),
                annotation_type: kind.to_string(),
                color: None,
                page_index,
                page_label: None,
                text: Some(name.to_string()),
                comment: None,
                rects: input_rects,
                text_offset,
                page_height: Some(page_height),
            })
            .unwrap();
        assert_eq!(saved.rects, expected_stored);
        assert_eq!(saved.sort_index, expected_sort);
    }

    let persisted = vault.list_annotations(&att.key).unwrap();
    assert_eq!(persisted.len(), doc["cases"].as_array().unwrap().len());
}

#[test]
fn vault_crud_and_symlink_toggle() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();

    // Default symlink setting matches platform rule
    let defaults = vault.settings().unwrap();
    assert_eq!(defaults.collections_symlinks, !cfg!(windows));

    let col = vault.create_collection(None, "Deep Learning", None).unwrap();
    let item = vault
        .create_item(NewItem {
            item_type: "conferencePaper".into(),
            title: "Attention Is All You Need".into(),
            creators: vec![Creator::parse_author("Vaswani, Ashish")],
            year: Some(2017),
            venue: Some("NeurIPS".into()),
            collections: vec![col.key.clone()],
            tags: vec!["transformers".into()],
            ..Default::default()
        })
        .unwrap();

    // Disable symlinks -> project_collections is a no-op
    vault
        .set_settings(&VaultSettings {
            collections_symlinks: false,
        })
        .unwrap();
    assert_eq!(vault.project_collections().unwrap(), 0);
    assert!(!tmp.path().join("collections").exists());

    // Enable symlinks -> on Unix, symlink is created
    #[cfg(unix)]
    {
        vault
            .set_settings(&VaultSettings {
                collections_symlinks: true,
            })
            .unwrap();
        assert_eq!(vault.project_collections().unwrap(), 1);
        assert!(tmp.path().join("collections").join("Deep Learning").exists());
    }

    // Update item & search
    let updated = vault
        .update_item(
            &item.key,
            ItemPatch {
                starred: Some(true),
                tags: Some(vec!["transformers".into(), "attention".into()]),
                ..Default::default()
            },
        )
        .unwrap();
    assert!(updated.starred);
    assert_eq!(updated.tags.len(), 2);

    let hits = vault.search_fts("Vaswani", 10).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].item_key, item.key);

    assert!(vault.delete_item(&item.key).unwrap());
    assert!(vault.get_item(&item.key).unwrap().is_none());
}

#[test]
fn platform_credentials_and_file_lock() {
    let tmp = TempDir::new().unwrap();
    let cred_path = tmp.path().join("creds.json");
    let store = FileCredentialStore::new(&cred_path);

    assert_eq!(store.get("s3", "access_key").unwrap(), None);
    store.set("s3", "access_key", "AKIA_TEST").unwrap();
    assert_eq!(
        store.get("s3", "access_key").unwrap().as_deref(),
        Some("AKIA_TEST")
    );
    assert_eq!(store.list_accounts("s3").unwrap(), vec!["access_key"]);
    store.delete("s3", "access_key").unwrap();
    assert_eq!(store.get("s3", "access_key").unwrap(), None);

    let lock_path = tmp.path().join("vault.lock");
    let lock1 = OsFileLock::open(&lock_path).unwrap();
    let guard = LockGuard::try_acquire(lock1).unwrap();
    assert!(guard.is_some());

    let mut lock2 = OsFileLock::open(&lock_path).unwrap();
    assert!(!lock2.try_lock_exclusive().unwrap());

    drop(guard);
    assert!(lock2.try_lock_exclusive().unwrap());
    lock2.unlock().unwrap();
}
