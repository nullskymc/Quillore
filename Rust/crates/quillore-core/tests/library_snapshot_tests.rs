use quillore_core::server::protocol::RpcSession;
use quillore_core::storage::{Creator, NewItem, Vault};
use serde_json::Value;
use std::fs;
use std::io::{BufReader, Cursor};
use tempfile::TempDir;

/// Drives one authenticated app-server session and returns the reply for sequence 1.
fn rpc(vault: &Vault, method: &str) -> Value {
    let token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    let mut session = RpcSession::new(vault, token);
    let script = format!(
        "{token}\n{{\"sequence\":1,\"method\":\"{method}\"}}\n{{\"sequence\":0,\"method\":\"shutdown\"}}\n"
    );
    let mut input = BufReader::new(Cursor::new(script.into_bytes()));
    let mut out = Vec::new();
    session.serve(&mut input, &mut out, || {}).unwrap();
    String::from_utf8(out)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .find(|v| v["sequence"] == 1)
        .expect("reply for sequence 1")
}

#[test]
fn library_snapshot_matches_webapp_shape() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let collection = vault.create_collection(None, "Reading", None).unwrap();
    let item = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Attention Is All You Need".into(),
            creators: vec![Creator::parse_author("Vaswani, Ashish")],
            year: Some(2017),
            venue: Some("NeurIPS".into()),
            tags: vec!["ml".into()],
            ..Default::default()
        })
        .unwrap();
    vault.add_item_to_collection(&collection.key, &item.key).unwrap();
    let pdf = tmp.path().join("paper.pdf");
    fs::write(&pdf, b"%PDF-1.4\n%%EOF\n").unwrap();
    let att = vault.add_attachment_from_file(&item.key, &pdf, Some(11)).unwrap();
    vault.create_note(None, &item.key, Some("Summary"), "hello note").unwrap();

    let reply = rpc(&vault, "library.snapshot");
    assert_eq!(reply["ok"], true, "{reply}");
    let snap = &reply["result"];

    let root = snap["vaultRoot"].as_str().expect("vaultRoot");
    assert!(!root.is_empty());
    assert_eq!(snap["vaultPath"], root);

    let collections = snap["collections"].as_array().unwrap();
    assert_eq!(collections.len(), 1);
    assert_eq!(collections[0]["key"], collection.key);
    assert_eq!(collections[0]["name"], "Reading");
    assert!(collections[0]["parentKey"].is_null());

    let items = snap["items"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    let it = &items[0];
    for key in [
        "key", "title", "authors", "year", "venue", "kind", "doi", "arxiv", "abstract", "tags",
        "collectionKeys", "attachments", "notes", "recent", "lastOpenedAt",
    ] {
        assert!(it.get(key).is_some(), "missing item field {key}");
    }
    assert_eq!(it["key"], item.key);
    assert_eq!(it["title"], "Attention Is All You Need");
    assert_eq!(it["authors"], serde_json::json!(["Ashish Vaswani"]));
    assert_eq!(it["year"], 2017);
    assert_eq!(it["kind"], "journalArticle");
    assert_eq!(it["tags"], serde_json::json!(["ml"]));
    assert_eq!(it["collectionKeys"], serde_json::json!([collection.key]));

    let attachments = it["attachments"].as_array().unwrap();
    assert_eq!(attachments.len(), 1);
    assert_eq!(attachments[0]["key"], att.key);
    assert_eq!(attachments[0]["filename"], "paper.pdf");
    assert_eq!(attachments[0]["pageCount"], 11);
    assert_eq!(attachments[0]["annotationCount"], 0);
    assert_eq!(attachments[0]["linkMode"], "imported_file");

    let notes = it["notes"].as_array().unwrap();
    assert_eq!(notes.len(), 1);
    assert_eq!(notes[0]["title"], "Summary");
    assert_eq!(notes[0]["markdown"], "hello note");
    let updated = notes[0]["updatedAt"].as_str().unwrap();
    assert_eq!(updated.len(), 10, "note updatedAt should be yyyy-MM-dd, got {updated}");

    assert_eq!(snap["notes"].as_array().unwrap().len(), 1);
    assert_eq!(snap["attachments"].as_array().unwrap().len(), 1);
}

#[test]
fn library_snapshot_empty_vault_has_empty_arrays() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let reply = rpc(&vault, "library.snapshot");
    assert_eq!(reply["ok"], true);
    let snap = &reply["result"];
    assert!(snap["vaultRoot"].is_string());
    for key in ["collections", "items", "notes", "attachments"] {
        assert_eq!(snap[key].as_array().map(Vec::len), Some(0), "{key}");
    }
}

#[test]
fn add_attachment_from_file_stores_imported_file_link_mode() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let item = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Local PDF".into(),
            ..Default::default()
        })
        .unwrap();
    let pdf = tmp.path().join("local.pdf");
    fs::write(&pdf, b"%PDF-1.4
%%EOF
").unwrap();
    let att = vault.add_attachment_from_file(&item.key, &pdf, Some(3)).unwrap();

    let link_mode: String = vault
        .connection()
        .query_row(
            "SELECT zotero_link_mode FROM attachments WHERE zotero_key = ?1",
            [&att.key],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(link_mode, "imported_file");

    let reply = rpc(&vault, "library.snapshot");
    assert_eq!(reply["result"]["items"][0]["attachments"][0]["linkMode"], "imported_file");
}
