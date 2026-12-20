use quillore_core::search::{
    cosine_similarity, l2_normalize, Chunker, ChunkerConfig, Embedder, HashEmbedder,
    HybridSearchEngine, MmapVectorIndex, RrfConfig, VectorEntryMeta, VectorIndexBuilder,
};
use quillore_core::server::protocol::RpcSession;
use quillore_core::storage::{Creator, ItemPatch, NewItem, Vault, VaultPath};
use quillore_core::sync::metadata_sync::SyncCollectionRecord;
use quillore_core::sync::{
    should_apply, BlobMetadataSyncEngine, BlobStore, HybridLogicalClock, LocalBlobStore,
    SyncSnapshot,
};
use serde_json::Value;
use std::fs;
use std::io::{BufReader, Cursor};
use tempfile::TempDir;

#[test]
fn hlc_strict_monotonicity_at_counter_boundary_and_tiebreak() {
    let near_max = "0001765850000000:9999:devA";
    let next = HybridLogicalClock::tick(Some(near_max), 1765850000000, "devA");
    assert_eq!(next, "0001765850000001:0000:devA");
    assert!(next.as_str() > near_max);

    let obs = HybridLogicalClock::observe(Some(near_max), near_max, 1765850000000, "devB");
    assert_eq!(obs, "0001765850000001:0000:devB");

    // Reject negative wall_millis and counter > 9999
    assert!(HybridLogicalClock::parse("-1:0000:devA").is_none());
    assert!(HybridLogicalClock::parse("0001765850000000:10000:devA").is_none());

    // Deterministic LWW tie-break on device_id
    assert!(should_apply(
        Some("0001765850000000:0001:devA"),
        "0001765850000000:0001:devB",
        None,
        100
    ));
    assert!(!should_apply(
        Some("0001765850000000:0001:devB"),
        "0001765850000000:0001:devA",
        None,
        100
    ));
}

#[test]
fn two_device_sync_tombstone_no_resurrection_and_collection_removal() {
    let tmp_a = TempDir::new().unwrap();
    let tmp_b = TempDir::new().unwrap();
    let tmp_blob = TempDir::new().unwrap();

    let vault_a = Vault::open(tmp_a.path()).unwrap();
    let vault_b = Vault::open(tmp_b.path()).unwrap();
    let store = LocalBlobStore::new(tmp_blob.path()).unwrap();
    let sync_a = BlobMetadataSyncEngine::new(&vault_a, &store, "devA");
    let sync_b = BlobMetadataSyncEngine::new(&vault_b, &store, "devB");

    let col = vault_a.create_collection(None, "AI Papers", None).unwrap();
    let item = vault_a
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Original Title".into(),
            creators: vec![Creator::parse_author("Vaswani, Ashish")],
            year: Some(2017),
            collections: vec![col.key.clone()],
            ..Default::default()
        })
        .unwrap();
    vault_a
        .create_note(None, &item.key, Some("Note 1"), "Initial markdown")
        .unwrap();

    // A -> BlobStore -> B
    sync_a.sync().unwrap();
    let old_snapshot_bytes = store.get_bytes("meta/snapshot.json").unwrap();
    sync_b.sync().unwrap();
    assert_eq!(
        vault_b.get_item(&item.key).unwrap().unwrap().collections,
        vec![col.key.clone()]
    );

    // Same-second edit + collection removal on A
    vault_a
        .remove_item_from_collection(&col.key, &item.key)
        .unwrap();
    vault_a
        .update_item(
            &item.key,
            ItemPatch {
                title: Some("Updated Same-Second Title".into()),
                ..Default::default()
            },
        )
        .unwrap();
    sync_a.sync().unwrap();
    sync_b.sync().unwrap();

    let b_item = vault_b.get_item(&item.key).unwrap().unwrap();
    assert_eq!(b_item.title, "Updated Same-Second Title");
    assert!(
        b_item.collections.is_empty(),
        "removed collection must sync to B"
    );

    // Local delete on A (without manual record_tombstone) -> auto-tombstoned on sync -> propagates to B
    assert!(vault_a.delete_item(&item.key).unwrap());
    sync_a.sync().unwrap();
    let rep_b = sync_b.sync().unwrap();
    assert!(rep_b.applied_tombstones >= 1);
    assert!(vault_b.get_item(&item.key).unwrap().is_none());

    // Replay stale snapshot (out-of-order replay): deleted item MUST NOT resurrect!
    store
        .put_bytes("meta/snapshot.json", &old_snapshot_bytes, "application/json")
        .unwrap();
    sync_b.sync().unwrap();
    assert!(
        vault_b.get_item(&item.key).unwrap().is_none(),
        "stale snapshot replay must not resurrect tombstoned item"
    );

    // Idempotent duplicate replay
    let rep_dup = sync_b.sync().unwrap();
    assert_eq!(rep_dup.pulled_items, 0);
}

#[test]
fn sync_parent_before_child_collections_out_of_order() {
    let tmp_v = TempDir::new().unwrap();
    let tmp_b = TempDir::new().unwrap();
    let vault = Vault::open(tmp_v.path()).unwrap();
    let store = LocalBlobStore::new(tmp_b.path()).unwrap();

    // Child appears BEFORE parent in snapshot JSON
    let snap = SyncSnapshot {
        schema_version: 1,
        collections: vec![
            SyncCollectionRecord {
                key: "CHILD001".into(),
                parent_key: Some("PARENT01".into()),
                name: "Child".into(),
                updated_at: 100,
                hlc: "0001765850000001:0000:devX".into(),
            },
            SyncCollectionRecord {
                key: "PARENT01".into(),
                parent_key: None,
                name: "Parent".into(),
                updated_at: 100,
                hlc: "0001765850000001:0001:devX".into(),
            },
        ],
        items: vec![],
        notes: vec![],
        tombstones: vec![],
    };
    store
        .put_bytes(
            "meta/snapshot.json",
            &serde_json::to_vec(&snap).unwrap(),
            "application/json",
        )
        .unwrap();

    let engine = BlobMetadataSyncEngine::new(&vault, &store, "devLocal");
    let rep = engine.sync().unwrap();
    assert_eq!(rep.pulled_collections, 2);
    let cols = vault.list_collections().unwrap();
    let child = cols.iter().find(|c| c.key == "CHILD001").unwrap();
    assert_eq!(child.parent_key.as_deref(), Some("PARENT01"));
}

#[test]
fn attachment_blob_sha256_verification_and_path_normalization() {
    assert_eq!(
        VaultPath::normalize_rel_path(r"library\2026_Paper\paper.pdf").unwrap(),
        "library/2026_Paper/paper.pdf"
    );
    assert!(VaultPath::normalize_rel_path("../escape.pdf").is_err());
    assert!(VaultPath::normalize_rel_path("library/../../etc/passwd").is_err());
    assert!(VaultPath::normalize_rel_path("/abs/path.pdf").is_err());
    assert!(VaultPath::normalize_rel_path(r"C:\Windows\system32").is_err());

    let tmp_a = TempDir::new().unwrap();
    let tmp_b = TempDir::new().unwrap();
    let tmp_blob = TempDir::new().unwrap();

    let vault_a = Vault::open(tmp_a.path()).unwrap();
    let vault_b = Vault::open(tmp_b.path()).unwrap();
    let store = LocalBlobStore::new(tmp_blob.path()).unwrap();

    let item = vault_a
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Binary Sync Test".into(),
            ..Default::default()
        })
        .unwrap();
    let pdf_src = tmp_a.path().join("test.pdf");
    fs::write(&pdf_src, b"%PDF-1.4\nhello binary blob\n%%EOF\n").unwrap();
    let att = vault_a
        .add_attachment_from_file(&item.key, &pdf_src, Some(1))
        .unwrap();
    assert!(!att.rel_path.contains('\\'));

    let eng_a = BlobMetadataSyncEngine::new(&vault_a, &store, "devA");
    let eng_b = BlobMetadataSyncEngine::new(&vault_b, &store, "devB");

    let obj_key = eng_a.push_attachment_blob(&att.key).unwrap();
    let expected_sha = att.sha256.as_deref().unwrap();

    // Valid pull succeeds
    let pulled = eng_b
        .pull_attachment_blob(&obj_key, expected_sha, &att.rel_path)
        .unwrap();
    assert!(pulled.is_file());

    // Corrupted blob rejected without clobbering
    store
        .put_bytes(&obj_key, b"CORRUPTED_BYTES", "application/octet-stream")
        .unwrap();
    let corrupt_err = eng_b.pull_attachment_blob(&obj_key, expected_sha, "library/bad/out.pdf");
    assert!(corrupt_err.is_err());
    assert!(!tmp_b.path().join("library/bad/out.pdf").exists());

    // Missing blob returns clean error
    assert!(eng_b
        .pull_attachment_blob("blobs/nonexistent.bin", expected_sha, "library/miss/out.pdf")
        .is_err());
}

#[test]
fn vault_open_readonly_allows_reads_and_blocks_writes() {
    let tmp = TempDir::new().unwrap();
    {
        let rw = Vault::open(tmp.path()).unwrap();
        rw.create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Readonly WAL Test".into(),
            ..Default::default()
        })
        .unwrap();
    }
    let ro = Vault::open_readonly(tmp.path()).unwrap();
    assert_eq!(ro.list_items(None, None, None).unwrap().len(), 1);
    assert_eq!(ro.search_fts("Readonly", 10).unwrap().len(), 1);
    assert!(ro
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Should Fail".into(),
            ..Default::default()
        })
        .is_err());
}

#[test]
fn fts5_cjk_and_special_char_injection_never_errors() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Transformer-XL: 量子计算与注意力机制".into(),
            ..Default::default()
        })
        .unwrap();

    let tricky = [
        "",
        "   ",
        "\"\"\"",
        "---",
        ":::",
        "AND",
        "OR",
        "NOT",
        "NEAR",
        "title:nonexistent",
        "foo-bar",
        "C++ (2026) * ^",
        "\"unterminated quote",
        "量子计算",
        "Transformer-XL",
    ];
    for q in tricky {
        let res = vault.search_fts(q, 20);
        assert!(res.is_ok(), "FTS5 failed on query {q:?}: {:?}", res.err());
    }
    assert_eq!(vault.search_fts("Transformer-XL", 10).unwrap().len(), 1);
    assert_eq!(vault.search_fts("量子计算", 10).unwrap().len(), 1);
}

#[test]
fn chunker_v2_multibyte_cjk_emoji_stress() {
    let cjk_para = "深度学习与大模型向量检索系统🚀🧪📄在跨平台同步中必须保证UTF-8字符边界绝对安全。".repeat(40);
    let pages = vec![
        format!("{cjk_para}\r\n\r\n段落二：混合English和中文测试🔬\r单回车测试\n结束"),
        "🚀".repeat(500),
    ];
    let chunker = Chunker::new(Some("多语言测试文档🚀".to_string()), ChunkerConfig::default());
    let chunks = chunker.chunk(&pages, "ATT00001");
    assert!(!chunks.is_empty());
    for c in &chunks {
        assert!(!c.text.is_empty());
    }
}

#[test]
fn qvec_corruption_numerical_safety_ghost_filtering_and_windows_safe_reload() {
    let tmp = TempDir::new().unwrap();
    let bad_path = tmp.path().join("bad.qvec");

    // 1. Truncated / bad magic / dim=0 / overflow meta_len
    fs::write(&bad_path, b"QV").unwrap();
    assert!(MmapVectorIndex::open(&bad_path).is_err());

    fs::write(&bad_path, b"BADM000000000000000000000000").unwrap();
    assert!(MmapVectorIndex::open(&bad_path).is_err());

    let mut dim0 = Vec::new();
    dim0.extend_from_slice(b"QVEC");
    dim0.extend_from_slice(&1u32.to_le_bytes());
    dim0.extend_from_slice(&0u32.to_le_bytes()); // dim = 0
    dim0.extend_from_slice(&0u32.to_le_bytes());
    dim0.extend_from_slice(&2u64.to_le_bytes());
    dim0.extend_from_slice(b"[]");
    fs::write(&bad_path, &dim0).unwrap();
    assert!(MmapVectorIndex::open(&bad_path).is_err());

    let mut overflow = Vec::new();
    overflow.extend_from_slice(b"QVEC");
    overflow.extend_from_slice(&1u32.to_le_bytes());
    overflow.extend_from_slice(&4u32.to_le_bytes());
    overflow.extend_from_slice(&0u32.to_le_bytes());
    overflow.extend_from_slice(&u64::MAX.to_le_bytes()); // meta_len overflow
    fs::write(&bad_path, &overflow).unwrap();
    assert!(MmapVectorIndex::open(&bad_path).is_err());

    // 2. NaN / Inf / zero-norm numerical safety
    let mut nan_v = vec![f32::NAN, f32::INFINITY, 1.0, 0.0];
    l2_normalize(&mut nan_v);
    assert!(nan_v.iter().all(|v| v.is_finite()));
    let cos = cosine_similarity(&[f32::NAN, 1.0], &[1.0, f32::INFINITY]).unwrap();
    assert!(cos.is_finite());

    let mut builder = VectorIndexBuilder::new(8).unwrap();
    assert!(builder
        .push(
            VectorEntryMeta {
                chunk_id: "bad".into(),
                item_key: "BAD00001".into(),
                page_num: 1,
                chunk_index: 0,
            },
            vec![f32::NAN; 8],
        )
        .is_err());

    // 3. Delete-then-search (no ghost hits) + Windows-safe MmapVectorIndex::replace
    let vault = Vault::open(tmp.path()).unwrap();
    let emb = HashEmbedder::new(16);
    let dead = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Quantum Ghost Paper".into(),
            ..Default::default()
        })
        .unwrap();
    let live = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Quantum Live Paper".into(),
            ..Default::default()
        })
        .unwrap();

    let mut b1 = VectorIndexBuilder::new(16).unwrap();
    for (k, txt) in [
        (&dead.key, "Quantum Ghost Paper"),
        (&live.key, "Quantum Live Paper"),
    ] {
        let v = emb.embed_passages(&[txt.to_string()]).unwrap().remove(0);
        b1.push(
            VectorEntryMeta {
                chunk_id: format!("{k}:1:0"),
                item_key: k.clone(),
                page_num: 1,
                chunk_index: 0,
            },
            v,
        )
        .unwrap();
    }
    let idx_path = tmp.path().join(".quillore").join("vectors.qvec");
    let mut slot: Option<MmapVectorIndex> = None;
    MmapVectorIndex::replace(&mut slot, &idx_path, &b1).unwrap();

    // Zero-norm query returns empty, no NaN
    assert!(slot
        .as_ref()
        .unwrap()
        .search(&vec![0.0; 16], 5)
        .unwrap()
        .is_empty());

    // Delete dead item: hybrid search MUST NOT return ghost item even when limit=1
    vault.delete_item(&dead.key).unwrap();
    let hits = HybridSearchEngine::search(
        &vault,
        slot.as_ref(),
        Some(&emb),
        "Quantum",
        1,
        RrfConfig::default(),
    )
    .unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].item_key, live.key);

    // Replace again while previously opened (drops Mmap before saving)
    let mut b2 = VectorIndexBuilder::new(16).unwrap();
    let v = emb
        .embed_passages(&["Quantum Live Paper".into()])
        .unwrap()
        .remove(0);
    b2.push(
        VectorEntryMeta {
            chunk_id: format!("{}:1:0", live.key),
            item_key: live.key.clone(),
            page_num: 1,
            chunk_index: 0,
        },
        v,
    )
    .unwrap();
    MmapVectorIndex::replace(&mut slot, &idx_path, &b2).unwrap();
    assert_eq!(slot.as_ref().unwrap().len(), 1);
}

#[test]
fn rpc_attachments_add_sets_imported_file_and_posix_path() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let item = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "RPC Attach Test".into(),
            ..Default::default()
        })
        .unwrap();
    let pdf = tmp.path().join("rpc_paper.pdf");
    fs::write(&pdf, b"%PDF-1.4\n%%EOF\n").unwrap();

    let token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    let mut session = RpcSession::new(&vault, token);
    let req = serde_json::json!({
        "sequence": 1,
        "method": "attachments.add",
        "params": {
            "itemKey": item.key,
            "path": pdf.to_string_lossy(),
            "pageCount": 7
        }
    });
    let script = format!("{token}\n{req}\n{{\"sequence\":0,\"method\":\"shutdown\"}}\n");
    let mut input = BufReader::new(Cursor::new(script.into_bytes()));
    let mut out = Vec::new();
    session.serve(&mut input, &mut out, || {}).unwrap();

    let reply = String::from_utf8(out)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .find(|v| v["sequence"] == 1)
        .unwrap();
    assert_eq!(reply["ok"], true, "{reply}");
    assert_eq!(reply["result"]["pageCount"], 7);
    let rel = reply["result"]["relPath"].as_str().unwrap();
    assert!(!rel.contains('\\'));
}
