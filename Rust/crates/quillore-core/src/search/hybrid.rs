use crate::error::Result;
use crate::search::embedder::Embedder;
use crate::search::tokenizer::UnifiedTokenizer;
use crate::search::vector_index::MmapVectorIndex;
use crate::storage::Vault;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashMap};

#[derive(Debug, Clone, Copy)]
pub struct RrfConfig {
    pub k: f64,
    pub dense_weight: f64,
    pub body_bm25_weight: f64,
    pub meta_bm25_weight: f64,
}

impl Default for RrfConfig {
    fn default() -> Self {
        Self {
            k: 4.0,
            dense_weight: 1.0,
            body_bm25_weight: 0.18,
            meta_bm25_weight: 0.10,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RrfRankedItem {
    pub item_key: String,
    pub score: f64,
}

/// Reciprocal Rank Fusion matching `HybridSearch.swift` and `protocol/fixtures/search-chunker.json`.
pub fn fuse_rrf(
    dense_ranks: &HashMap<String, usize>,
    body_ranks: &HashMap<String, usize>,
    meta_ranks: &HashMap<String, usize>,
    config: RrfConfig,
) -> Vec<RrfRankedItem> {
    let mut keys: BTreeSet<&str> = BTreeSet::new();
    for k in dense_ranks.keys() {
        keys.insert(k.as_str());
    }
    for k in body_ranks.keys() {
        keys.insert(k.as_str());
    }
    for k in meta_ranks.keys() {
        keys.insert(k.as_str());
    }

    let mut rows: Vec<RrfRankedItem> = keys
        .into_iter()
        .map(|key| {
            let d = dense_ranks
                .get(key)
                .map(|&r| config.dense_weight / (config.k + r as f64))
                .unwrap_or(0.0);
            let b = body_ranks
                .get(key)
                .map(|&r| config.body_bm25_weight / (config.k + r as f64))
                .unwrap_or(0.0);
            let m = meta_ranks
                .get(key)
                .map(|&r| config.meta_bm25_weight / (config.k + r as f64))
                .unwrap_or(0.0);
            let rounded = ((d + b + m) * 1e12).round() / 1e12;
            RrfRankedItem {
                item_key: key.to_string(),
                score: rounded,
            }
        })
        .collect();

    rows.sort_by(|a, b| {
        b.score
            .total_cmp(&a.score)
            .then_with(|| a.item_key.cmp(&b.item_key))
    });
    rows
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HybridSearchHit {
    pub item_key: String,
    pub title: String,
    pub year: Option<i32>,
    pub venue: Option<String>,
    pub score: f64,
    pub dense_rank: Option<usize>,
    pub meta_rank: Option<usize>,
}

pub struct HybridSearchEngine;

impl HybridSearchEngine {
    /// Runs RRF hybrid search combining SQLite FTS5 metadata BM25 ranks with optional mmap dense vector ranks.
    pub fn search(
        vault: &Vault,
        vector_index: Option<&MmapVectorIndex>,
        embedder: Option<&dyn Embedder>,
        query: &str,
        limit: usize,
        config: RrfConfig,
    ) -> Result<Vec<HybridSearchHit>> {
        if query.trim().is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        let mut meta_ranks: HashMap<String, usize> = HashMap::new();
        let segmented_query = UnifiedTokenizer::new().tokenize_for_index(query);
        if !segmented_query.is_empty() {
            let fts_hits = vault.search_fts(&segmented_query, limit.max(50))?;
            for (idx, h) in fts_hits.iter().enumerate() {
                meta_ranks.entry(h.item_key.clone()).or_insert(idx + 1);
            }
        }

        let mut dense_ranks: HashMap<String, usize> = HashMap::new();
        if let (Some(idx), Some(emb)) = (vector_index, embedder) {
            if !idx.is_empty() {
                let qvec = emb.embed_query(query)?;
                let vhits = idx.search(&qvec, limit.max(100))?;
                let mut rank = 0usize;
                for vh in vhits {
                    if !dense_ranks.contains_key(&vh.item_key) {
                        // Skip deleted or trashed ghost items so they never pollute dense ranks.
                        if let Some(item) = vault.get_item(&vh.item_key)? {
                            if item.trashed_at.is_none() {
                                rank += 1;
                                dense_ranks.insert(vh.item_key, rank);
                            }
                        }
                    }
                }
            }
        }

        let body_ranks: HashMap<String, usize> = HashMap::new();
        let fused = fuse_rrf(&dense_ranks, &body_ranks, &meta_ranks, config);
        let mut out = Vec::new();
        for row in fused {
            if out.len() >= limit {
                break;
            }
            if let Some(item) = vault.get_item(&row.item_key)? {
                if item.trashed_at.is_some() {
                    continue;
                }
                out.push(HybridSearchHit {
                    item_key: item.key,
                    title: item.title,
                    year: item.year,
                    venue: item.venue,
                    score: row.score,
                    dense_rank: dense_ranks.get(&row.item_key).copied(),
                    meta_rank: meta_ranks.get(&row.item_key).copied(),
                });
            }
        }
        Ok(out)
    }
}
