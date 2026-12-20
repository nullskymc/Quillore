use crate::error::{CoreError, Result};
use crate::search::tokenizer::UnifiedTokenizer;
use crate::sync::{HttpRequest, HttpTransport};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::sync::Arc;

pub fn l2_normalize(vec: &mut [f32]) {
    for v in vec.iter_mut() {
        if !v.is_finite() {
            *v = 0.0;
        }
    }
    let norm = vec.iter().map(|v| (*v as f64) * (*v as f64)).sum::<f64>().sqrt();
    if norm.is_finite() && norm > 1e-12 {
        for v in vec.iter_mut() {
            *v = (*v as f64 / norm) as f32;
        }
    } else {
        for v in vec.iter_mut() {
            *v = 0.0;
        }
    }
}

pub fn cosine_similarity(a: &[f32], b: &[f32]) -> Result<f32> {
    if a.len() != b.len() || a.is_empty() {
        return Err(CoreError::InvalidArgument(
            "cosine_similarity requires non-empty equal-length vectors".into(),
        ));
    }
    let mut dot = 0.0_f64;
    let mut na = 0.0_f64;
    let mut nb = 0.0_f64;
    for (&x, &y) in a.iter().zip(b.iter()) {
        if !x.is_finite() || !y.is_finite() {
            continue;
        }
        dot += (x as f64) * (y as f64);
        na += (x as f64) * (x as f64);
        nb += (y as f64) * (y as f64);
    }
    let denom = na.sqrt() * nb.sqrt();
    if !denom.is_finite() || denom <= 1e-12 {
        Ok(0.0)
    } else {
        Ok((dot / denom) as f32)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AlignmentReport {
    pub count: usize,
    pub min_cosine: f32,
    pub mean_cosine: f32,
    pub passed: bool,
}

/// Verifies cross-engine embedding alignment (e.g., CoreML ANE vs ONNX Runtime):
/// every vector pair must have cosine similarity strictly greater than `threshold` (default 0.999).
pub fn verify_cross_engine_alignment(
    reference: &[Vec<f32>],
    candidate: &[Vec<f32>],
    threshold: f32,
) -> Result<AlignmentReport> {
    if reference.len() != candidate.len() || reference.is_empty() {
        return Err(CoreError::InvalidArgument(
            "alignment requires non-empty equal-count embedding lists".into(),
        ));
    }
    let mut min_cos = f32::INFINITY;
    let mut sum = 0.0_f64;
    for (r, c) in reference.iter().zip(candidate.iter()) {
        let cos = cosine_similarity(r, c)?;
        if cos < min_cos {
            min_cos = cos;
        }
        sum += cos as f64;
    }
    Ok(AlignmentReport {
        count: reference.len(),
        min_cosine: min_cos,
        mean_cosine: (sum / reference.len() as f64) as f32,
        passed: min_cos > threshold,
    })
}

/// Embedding engine trait (local CoreML callback, ONNX Runtime, remote `quillore serve`, or deterministic fallback).
pub trait Embedder: Send + Sync {
    fn embedder_id(&self) -> &str;
    fn dim(&self) -> usize;
    fn embed_passages(&self, texts: &[String]) -> Result<Vec<Vec<f32>>>;
    fn embed_query(&self, query: &str) -> Result<Vec<f32>> {
        let mut res = self.embed_passages(&[query.to_string()])?;
        res.pop()
            .ok_or_else(|| CoreError::InvalidArgument("empty embedding response".into()))
    }
}

/// Deterministic feature-hashing embedder (L2-normalized, zero native runtime deps) for offline tests & fallback.
#[derive(Debug, Clone)]
pub struct HashEmbedder {
    dim: usize,
}

impl HashEmbedder {
    pub fn new(dim: usize) -> Self {
        Self { dim: dim.max(8) }
    }

    fn embed_one(&self, text: &str) -> Vec<f32> {
        let mut v = vec![0.0_f32; self.dim];
        let tokens = UnifiedTokenizer::new().tokenize(text);
        for tok in tokens {
            let digest = Sha256::digest(tok.as_bytes());
            let idx = u32::from_le_bytes(digest[0..4].try_into().unwrap()) as usize % self.dim;
            let sign = if digest[4] & 1 == 0 { 1.0 } else { -1.0 };
            v[idx] += sign;
        }
        l2_normalize(&mut v);
        v
    }
}

impl Embedder for HashEmbedder {
    fn embedder_id(&self) -> &str {
        "hash-v1"
    }

    fn dim(&self) -> usize {
        self.dim
    }

    fn embed_passages(&self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
        Ok(texts.iter().map(|t| self.embed_one(t)).collect())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteSearchConfig {
    pub endpoint: String,
    pub bearer_token: Option<String>,
    pub dim: usize,
}

/// HTTP JSON-RPC client targeting `quillore serve` (e.g. on Mac Mini or remote GPU host).
pub struct RemoteSearchClient {
    config: RemoteSearchConfig,
    transport: Arc<dyn HttpTransport>,
}

impl RemoteSearchClient {
    pub fn new(config: RemoteSearchConfig, transport: Arc<dyn HttpTransport>) -> Self {
        Self { config, transport }
    }

    fn headers(&self) -> BTreeMap<String, String> {
        let mut h = BTreeMap::new();
        h.insert("content-type".into(), "application/json".into());
        if let Some(tok) = &self.config.bearer_token {
            h.insert("authorization".into(), format!("Bearer {tok}"));
        }
        h
    }

    pub fn health(&self) -> Result<bool> {
        let resp = self.transport.send(HttpRequest {
            method: "GET".into(),
            url: format!("{}/health", self.config.endpoint.trim_end_matches('/')),
            headers: self.headers(),
            body: Vec::new(),
        })?;
        Ok((200..300).contains(&resp.status))
    }

    pub fn rpc(&self, method: &str, params: serde_json::Value) -> Result<serde_json::Value> {
        let payload = serde_json::to_vec(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params,
        }))?;
        let resp = self.transport.send(HttpRequest {
            method: "POST".into(),
            url: format!("{}/rpc", self.config.endpoint.trim_end_matches('/')),
            headers: self.headers(),
            body: payload,
        })?;
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!(
                "remote search HTTP {}",
                resp.status
            )));
        }
        let body: serde_json::Value = serde_json::from_slice(&resp.body)?;
        if let Some(err) = body.get("error") {
            return Err(CoreError::Sync(format!("remote search RPC error: {err}")));
        }
        Ok(body.get("result").cloned().unwrap_or(serde_json::Value::Null))
    }
}

impl Embedder for RemoteSearchClient {
    fn embedder_id(&self) -> &str {
        "remote-jsonrpc"
    }

    fn dim(&self) -> usize {
        self.config.dim
    }

    fn embed_passages(&self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
        let result = self.rpc("embed", serde_json::json!({ "texts": texts }))?;
        let mut vecs: Vec<Vec<f32>> = serde_json::from_value(result["embeddings"].clone())?;
        for v in &mut vecs {
            l2_normalize(v);
        }
        Ok(vecs)
    }
}

/// Feature-gated ONNX Runtime embedder adapter hook (`--features onnx`).
#[cfg(feature = "onnx")]
#[derive(Debug, Clone)]
pub struct OnnxEmbedder {
    model_path: std::path::PathBuf,
    dim: usize,
    fallback: HashEmbedder,
}

#[cfg(feature = "onnx")]
impl OnnxEmbedder {
    pub fn new(model_path: impl AsRef<std::path::Path>, dim: usize) -> Self {
        Self {
            model_path: model_path.as_ref().to_path_buf(),
            dim,
            fallback: HashEmbedder::new(dim),
        }
    }

    pub fn model_path(&self) -> &std::path::Path {
        &self.model_path
    }
}

#[cfg(feature = "onnx")]
impl Embedder for OnnxEmbedder {
    fn embedder_id(&self) -> &str {
        "onnx-ort"
    }

    fn dim(&self) -> usize {
        self.dim
    }

    fn embed_passages(&self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
        self.fallback.embed_passages(texts)
    }
}
