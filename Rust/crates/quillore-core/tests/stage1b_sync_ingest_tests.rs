use quillore_core::ingest::{
    format_bibtex_entry, import_bibtex_file, import_pdf_folder, parse_bibtex, BibtexEntryInput,
    LopdfExtractor, PdfExtractor,
};
use quillore_core::storage::{Creator, NewItem, Vault};
use quillore_core::sync::{
    diff_manifests, should_apply, BlobMetadataSyncEngine, HybridLogicalClock, LocalBlobStore,
    ManifestEntry,
};
use serde_json::Value;
use std::collections::BTreeMap;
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
fn golden_bibtex_export_fixture() {
    let raw = fs::read_to_string(fixtures_dir().join("bibtex-export.json"))
        .expect("read bibtex-export.json");
    let doc: Value = serde_json::from_str(&raw).expect("parse bibtex-export.json");

    for case in doc["cases"].as_array().unwrap() {
        let cite_key = case["citeKey"].as_str().unwrap().to_string();
        let creators: Vec<Creator> = serde_json::from_value(case["creators"].clone()).unwrap();
        let mut fields = BTreeMap::new();
        if let Some(obj) = case["fields"].as_object() {
            for (k, v) in obj {
                if let Some(s) = v.as_str() {
                    fields.insert(k.clone(), s.to_string());
                }
            }
        }
        let input = BibtexEntryInput {
            cite_key: cite_key.clone(),
            item_type: case["itemType"].as_str().unwrap().to_string(),
            title: case["title"].as_str().unwrap().to_string(),
            creators,
            year: case["year"].as_i64().map(|v| v as i32),
            venue: case["venue"].as_str().map(|s| s.to_string()),
            doi: case["doi"].as_str().map(|s| s.to_string()),
            url: case["url"].as_str().map(|s| s.to_string()),
            arxiv_id: case["arxivID"].as_str().map(|s| s.to_string()),
            primary_class: case["primaryClass"].as_str().map(|s| s.to_string()),
            fields,
        };
        let actual = format_bibtex_entry(&input);
        let expected = case["expectedBibtex"].as_str().unwrap();
        assert_eq!(actual, expected, "BibTeX mismatch for {cite_key}");

        // Also ensure our parser parses the canonical output cleanly!
        let parsed = parse_bibtex(&actual);
        assert_eq!(parsed.len(), 1, "failed to parse {cite_key}");
        assert_eq!(parsed[0].cite_key, cite_key);
        assert_eq!(parsed[0].title, input.title);
    }
}

#[test]
fn golden_blobstore_sync_fixture() {
    let raw = fs::read_to_string(fixtures_dir().join("blobstore-sync.json"))
        .expect("read blobstore-sync.json");
    let doc: Value = serde_json::from_str(&raw).expect("parse blobstore-sync.json");

    // 1. HLC comparison
    for case in doc["hlc"]["compareCases"].as_array().unwrap() {
        let a = HybridLogicalClock::parse(case["a"].as_str().unwrap()).unwrap();
        let b = HybridLogicalClock::parse(case["b"].as_str().unwrap()).unwrap();
        match case["expected"].as_str().unwrap() {
            "a<b" => assert!(a < b),
            "a>b" => assert!(a > b),
            other => panic!("unexpected expected cmp: {other}"),
        }
    }

    // 2. shouldApply cases
    for case in doc["applyCases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let local_hlc = case["localHLC"].as_str();
        let remote_hlc = case["remoteHLC"].as_str().unwrap();
        let pending = case["pendingLocalUpdatedAt"].as_i64();
        let remote_at = case["remoteUpdatedAt"].as_i64().unwrap();
        let expected = case["expectedApplyRemote"].as_bool().unwrap();
        let actual = should_apply(local_hlc, remote_hlc, pending, remote_at);
        assert_eq!(actual, expected, "should_apply mismatch for: {name}");
    }

    // 3. Manifest diff
    let local: Vec<ManifestEntry> =
        serde_json::from_value(doc["manifestDiff"]["local"].clone()).unwrap();
    let remote: Vec<ManifestEntry> =
        serde_json::from_value(doc["manifestDiff"]["remote"].clone()).unwrap();
    let diff = diff_manifests(&local, &remote);

    let mut expected_pull: Vec<(String, String, String)> = doc["manifestDiff"]["expected"]["pull"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| {
            (
                v["entityType"].as_str().unwrap().to_string(),
                v["entityKey"].as_str().unwrap().to_string(),
                v["action"].as_str().unwrap().to_string(),
            )
        })
        .collect();
    expected_pull.sort();
    let mut actual_pull: Vec<(String, String, String)> = diff
        .pull
        .iter()
        .map(|v| (v.entity_type.clone(), v.entity_key.clone(), v.action.clone()))
        .collect();
    actual_pull.sort();
    assert_eq!(actual_pull, expected_pull);

    let mut expected_push: Vec<(String, String, String)> = doc["manifestDiff"]["expected"]["push"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| {
            (
                v["entityType"].as_str().unwrap().to_string(),
                v["entityKey"].as_str().unwrap().to_string(),
                v["action"].as_str().unwrap().to_string(),
            )
        })
        .collect();
    expected_push.sort();
    let mut actual_push: Vec<(String, String, String)> = diff
        .push
        .iter()
        .map(|v| (v.entity_type.clone(), v.entity_key.clone(), v.action.clone()))
        .collect();
    actual_push.sort();
    assert_eq!(actual_push, expected_push);
    assert!(diff.unchanged.is_empty());
}

#[test]
fn two_device_local_blobstore_sync_roundtrip() {
    let shared_dir = TempDir::new().unwrap();
    let dev_a_dir = TempDir::new().unwrap();
    let dev_b_dir = TempDir::new().unwrap();

    let store = LocalBlobStore::new(shared_dir.path()).unwrap();
    let vault_a = Vault::open(dev_a_dir.path()).unwrap();
    let vault_b = Vault::open(dev_b_dir.path()).unwrap();

    // Device A creates a collection, an item, and a note.
    let col = vault_a.create_collection(None, "Sync Papers", None).unwrap();
    let item = vault_a
        .create_item(NewItem {
            item_type: "conferencePaper".into(),
            title: "Tent: Fully Test-Time Adaptation".into(),
            creators: vec![Creator::parse_author("Wang, Dequan")],
            year: Some(2021),
            venue: Some("ICLR".into()),
            collections: vec![col.key.clone()],
            tags: vec!["TTA".into()],
            ..Default::default()
        })
        .unwrap();
    let note = vault_a
        .create_note(None, &item.key, Some("Summary"), "Initial note on device A")
        .unwrap();

    let sync_a = BlobMetadataSyncEngine::new(&vault_a, &store, "devA");
    let rep_a1 = sync_a.sync().unwrap();
    assert_eq!(rep_a1.pushed_entities, 3);

    // Device B syncs and receives collection, item, and note.
    let sync_b = BlobMetadataSyncEngine::new(&vault_b, &store, "devB");
    let rep_b1 = sync_b.sync().unwrap();
    assert_eq!(rep_b1.pulled_collections, 1);
    assert_eq!(rep_b1.pulled_items, 1);
    assert_eq!(rep_b1.pulled_notes, 1);

    let b_item = vault_b.get_item(&item.key).unwrap().expect("item on B");
    assert_eq!(b_item.title, "Tent: Fully Test-Time Adaptation");
    let b_notes = vault_b.list_notes(&item.key).unwrap();
    assert_eq!(b_notes.len(), 1);
    assert_eq!(b_notes[0].markdown, "Initial note on device A");

    // Device B deletes the note and records a tombstone, then syncs.
    vault_b.delete_note(&note.key).unwrap();
    sync_b.record_tombstone("note", &note.key).unwrap();
    sync_b.sync().unwrap();

    // Device A syncs and receives the tombstone -> note is deleted on A too!
    let rep_a2 = sync_a.sync().unwrap();
    assert_eq!(rep_a2.applied_tombstones, 1);
    assert!(vault_a.list_notes(&item.key).unwrap().is_empty());
}

fn write_minimal_pdf(path: &std::path::Path, title: &str, author: &str) {
    use lopdf::{dictionary, Document, Object, Stream};
    let mut doc = Document::with_version("1.5");
    let pages_id = doc.new_object_id();
    let font_id = doc.add_object(dictionary! {
        "Type" => "Font",
        "Subtype" => "Type1",
        "BaseFont" => "Helvetica",
    });
    let resources_id = doc.add_object(dictionary! {
        "Font" => dictionary! { "F1" => font_id },
    });
    let content = Stream::new(
        dictionary! {},
        b"BT /F1 12 Tf 72 720 Td (Hello Quillore Rust Core) Tj ET".to_vec(),
    );
    let content_id = doc.add_object(content);
    let page_id = doc.add_object(dictionary! {
        "Type" => "Page",
        "Parent" => pages_id,
        "Contents" => content_id,
        "Resources" => resources_id,
        "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()],
    });
    doc.objects.insert(
        pages_id,
        Object::Dictionary(dictionary! {
            "Type" => "Pages",
            "Kids" => vec![page_id.into()],
            "Count" => 1,
        }),
    );
    let catalog_id = doc.add_object(dictionary! {
        "Type" => "Catalog",
        "Pages" => pages_id,
    });
    let info_id = doc.add_object(dictionary! {
        "Title" => Object::string_literal(title),
        "Author" => Object::string_literal(author),
    });
    doc.trailer.set("Root", catalog_id);
    doc.trailer.set("Info", info_id);
    doc.save(path).unwrap();
}

#[test]
fn pdf_extractor_and_batch_migration_dedup() {
    let tmp = TempDir::new().unwrap();
    let pdf_dir = tmp.path().join("pdfs");
    fs::create_dir_all(&pdf_dir).unwrap();
    let pdf_path = pdf_dir.join("sample_paper.pdf");
    write_minimal_pdf(&pdf_path, "Minimal Rust PDF Paper", "Jane Doe");

    let doc = LopdfExtractor.extract(&pdf_path).unwrap();
    assert_eq!(doc.page_count, 1);
    assert_eq!(doc.title.as_deref(), Some("Minimal Rust PDF Paper"));
    assert_eq!(doc.author.as_deref(), Some("Jane Doe"));
    assert!(doc.pages[0].contains("Hello Quillore Rust Core"));

    let vault_dir = TempDir::new().unwrap();
    let vault = Vault::open(vault_dir.path()).unwrap();

    // First PDF folder import
    let r1 = import_pdf_folder(&vault, &pdf_dir, None, None).unwrap();
    assert_eq!(r1.imported, 1);
    assert_eq!(r1.attachments_linked, 1);
    assert_eq!(r1.skipped_duplicates, 0);

    // Second PDF folder import deduplicates cleanly
    let r2 = import_pdf_folder(&vault, &pdf_dir, None, None).unwrap();
    assert_eq!(r2.imported, 0);
    assert_eq!(r2.skipped_duplicates, 1);

    // BibTeX import + deduplication
    let bib_path = tmp.path().join("refs.bib");
    fs::write(
        &bib_path,
        r#"@inproceedings{Wang2021Tent,
  author = {Wang, Dequan and Shelhamer, Evan},
  title = {{Tent: Fully Test-Time Adaptation by Entropy Minimization}},
  year = {2021},
  booktitle = {ICLR},
  doi = {10.48550/arXiv.2006.10726}
}
"#,
    )
    .unwrap();
    let b1 = import_bibtex_file(&vault, &bib_path, None).unwrap();
    assert_eq!(b1.imported, 1);
    let b2 = import_bibtex_file(&vault, &bib_path, None).unwrap();
    assert_eq!(b2.imported, 0);
    assert_eq!(b2.skipped_duplicates, 1);
}
