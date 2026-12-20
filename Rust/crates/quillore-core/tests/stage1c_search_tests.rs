use quillore_core::search::chunker::{estimate_tokens, Chunker};
use quillore_core::search::{
    fuse_rrf, verify_cross_engine_alignment, Embedder, HashEmbedder, HybridSearchEngine,
    MmapVectorIndex, RemoteSearchClient, RemoteSearchConfig, RrfConfig, UnifiedTokenizer,
    VectorEntryMeta, VectorIndexBuilder,
};
use quillore_core::storage::{NewItem, Vault};
use quillore_core::sync::{HttpRequest, HttpResponse, HttpTransport};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;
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
fn golden_search_chunker_fixture() {
    let raw = fs::read_to_string(fixtures_dir().join("search-chunker.json"))
        .expect("read search-chunker.json");
    let doc: Value = serde_json::from_str(&raw).expect("parse search-chunker.json");

    // 1. Token estimate cases
    for tc in doc["chunker"]["tokenEstimateCases"].as_array().unwrap() {
        let text = tc["text"].as_str().unwrap();
        let expected = tc["expected"].as_u64().unwrap() as usize;
        assert_eq!(estimate_tokens(text), expected, "token estimate mismatch for {text:?}");
    }

    // 2. Chunker cases (chunk IDs, page numbers, chunk indices, text, embedText, estimatedTokens, ref skipping)
    for case in doc["chunker"]["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let title = case["title"].as_str().map(|s| s.to_string());
        let att_key = case["attachmentKey"].as_str().unwrap();
        let pages: Vec<String> = case["pages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();

        let chunks = Chunker::with_defaults(title).chunk(&pages, att_key);
        let expected_chunks = case["expectedChunks"].as_array().unwrap();
        assert_eq!(chunks.len(), expected_chunks.len(), "chunk count mismatch in {name}");

        for (actual, exp) in chunks.iter().zip(expected_chunks.iter()) {
            assert_eq!(actual.chunk_id, exp["chunkID"].as_str().unwrap(), "chunkID in {name}");
            assert_eq!(actual.page_number, exp["pageNumber"].as_u64().unwrap() as usize);
            assert_eq!(actual.chunk_index, exp["chunkIndex"].as_u64().unwrap() as usize);
            assert_eq!(actual.text, exp["text"].as_str().unwrap(), "text in {name}");
            assert_eq!(actual.embed_text, exp["embedText"].as_str().unwrap(), "embedText in {name}");
            assert_eq!(actual.estimated_tokens, exp["estimatedTokens"].as_u64().unwrap() as usize);
            assert!(actual.estimated_tokens <= 127);
        }

        if let Some(checks) = case.get("expectedContains").and_then(|v| v.as_array()) {
            let joined = chunks
                .iter()
                .map(|c| c.text.as_str())
                .collect::<Vec<_>>()
                .join("\n");
            for chk in checks {
                let needle = chk["text"].as_str().unwrap();
                let want = chk["present"].as_bool().unwrap();
                assert_eq!(joined.contains(needle), want, "contains({needle:?}) in {name}");
            }
        }
    }

    // 3. Hybrid RRF ranking expectations
    let cfg = RrfConfig::default();
    for case in doc["hybridRRF"]["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let to_map = |val: &Value| -> HashMap<String, usize> {
            val.as_object()
                .unwrap()
                .iter()
                .map(|(k, v)| (k.clone(), v.as_u64().unwrap() as usize))
                .collect()
        };
        let dense = to_map(&case["denseRanks"]);
        let body = to_map(&case["bodyRanks"]);
        let meta = to_map(&case["metaRanks"]);
        let ranked = fuse_rrf(&dense, &body, &meta, cfg);
        let expected = case["expectedRanking"].as_array().unwrap();
        assert_eq!(ranked.len(), expected.len(), "RRF len in {name}");
        for (a, e) in ranked.iter().zip(expected.iter()) {
            assert_eq!(a.item_key, e["itemKey"].as_str().unwrap(), "RRF itemKey in {name}");
            let exp_score = e["score"].as_f64().unwrap();
            assert!((a.score - exp_score).abs() < 1e-9, "RRF score in {name}");
        }
    }
}

#[test]
fn jieba_tokenizer_cjk_and_english() {
    let tok = UnifiedTokenizer::new();
    let tokens = tok.tokenize("Tent: 测试时自适应方法与 Entropy Minimization 2024");
    assert!(tokens.contains(&"tent".to_string()));
    assert!(tokens.contains(&"entropy".to_string()));
    assert!(tokens.contains(&"2024".to_string()));
    assert!(tokens.iter().any(|t| t.contains("自适应") || t == "方法"));
}

#[test]
fn mmap_vector_index_and_hybrid_search() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let it1 = vault
        .create_item(NewItem {
            item_type: "conferencePaper".into(),
            title: "Tent: Entropy Minimization for Test-Time Adaptation".into(),
            year: Some(2021),
            ..Default::default()
        })
        .unwrap();
    let it2 = vault
        .create_item(NewItem {
            item_type: "journalArticle".into(),
            title: "Contrastive Learning of Visual Representations".into(),
            year: Some(2020),
            ..Default::default()
        })
        .unwrap();

    let emb = HashEmbedder::new(64);
    let vecs = emb
        .embed_passages(&[it1.title.clone(), it2.title.clone()])
        .unwrap();

    let mut builder = VectorIndexBuilder::new(64).unwrap();
    builder
        .push(
            VectorEntryMeta {
                chunk_id: "c1".into(),
                item_key: it1.key.clone(),
                page_num: 1,
                chunk_index: 0,
            },
            vecs[0].clone(),
        )
        .unwrap();
    builder
        .push(
            VectorEntryMeta {
                chunk_id: "c2".into(),
                item_key: it2.key.clone(),
                page_num: 1,
                chunk_index: 0,
            },
            vecs[1].clone(),
        )
        .unwrap();

    let idx_path = tmp.path().join(".quillore").join("vectors.qvec");
    builder.save(&idx_path).unwrap();

    let mmap_idx = MmapVectorIndex::open(&idx_path).unwrap();
    assert_eq!(mmap_idx.dim(), 64);
    assert_eq!(mmap_idx.len(), 2);

    let q = emb.embed_query("entropy minimization adaptation").unwrap();
    let vhits = mmap_idx.search(&q, 2).unwrap();
    assert_eq!(vhits[0].item_key, it1.key);

    let hhits = HybridSearchEngine::search(
        &vault,
        Some(&mmap_idx),
        Some(&emb),
        "entropy minimization",
        5,
        RrfConfig::default(),
    )
    .unwrap();
    assert!(!hhits.is_empty());
    assert_eq!(hhits[0].item_key, it1.key);
}

#[test]
fn cross_engine_cosine_alignment_over_0999() {
    let emb = HashEmbedder::new(128);
    let reference = emb
        .embed_passages(&[
            "Test-time adaptation by entropy minimization".into(),
            "无源域自适应与伪标签去噪".into(),
        ])
        .unwrap();
    // Simulate tiny float16/ANE vs float32/ONNX rounding drift (~1e-4)
    let candidate: Vec<Vec<f32>> = reference
        .iter()
        .map(|v| {
            let mut c: Vec<f32> = v.iter().enumerate().map(|(i, &x)| x + if i % 2 == 0 { 1e-4 } else { -1e-4 }).collect();
            quillore_core::search::l2_normalize(&mut c);
            c
        })
        .collect();
    let report = verify_cross_engine_alignment(&reference, &candidate, 0.999).unwrap();
    assert!(report.passed, "expected min_cosine > 0.999, got {}", report.min_cosine);
    assert!(report.min_cosine > 0.999);
}

struct MockRemoteTransport;

impl HttpTransport for MockRemoteTransport {
    fn send(&self, req: HttpRequest) -> quillore_core::Result<HttpResponse> {
        if req.url.ends_with("/health") {
            return Ok(HttpResponse {
                status: 200,
                headers: BTreeMap::new(),
                body: b"{\"ok\":true}".to_vec(),
            });
        }
        let body: Value = serde_json::from_slice(&req.body)?;
        let texts = body["params"]["texts"].as_array().unwrap();
        let emb = HashEmbedder::new(16);
        let inputs: Vec<String> = texts.iter().map(|v| v.as_str().unwrap().to_string()).collect();
        let vecs = emb.embed_passages(&inputs)?;
        Ok(HttpResponse {
            status: 200,
            headers: BTreeMap::new(),
            body: serde_json::to_vec(&serde_json::json!({
                "jsonrpc": "2.0",
                "id": 1,
                "result": { "embeddings": vecs }
            }))?,
        })
    }
}

#[test]
fn remote_search_client_embed_and_health() {
    let client = RemoteSearchClient::new(
        RemoteSearchConfig {
            endpoint: "http://127.0.0.1:7420".into(),
            bearer_token: Some("secret".into()),
            dim: 16,
        },
        Arc::new(MockRemoteTransport),
    );
    assert!(client.health().unwrap());
    let vecs = client.embed_passages(&["hello world".into()]).unwrap();
    assert_eq!(vecs.len(), 1);
    assert_eq!(vecs[0].len(), 16);
}
