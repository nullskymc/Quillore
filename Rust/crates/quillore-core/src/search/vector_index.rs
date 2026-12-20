use crate::error::{CoreError, Result};
use crate::search::embedder::l2_normalize;
use memmap2::Mmap;
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::Write;
use std::path::Path;

const MAGIC: &[u8; 4] = b"QVEC";
const VERSION: u32 = 1;
const HEADER_LEN: usize = 16; // magic(4) + version(4) + dim(4) + count(4)

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VectorEntryMeta {
    pub chunk_id: String,
    pub item_key: String,
    pub page_num: usize,
    pub chunk_index: usize,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VectorHit {
    pub chunk_id: String,
    pub item_key: String,
    pub page_num: usize,
    pub chunk_index: usize,
    pub score: f32,
}

/// Builds and persists an L2-normalized `f32` vector matrix to disk for `mmap` reading.
#[derive(Debug, Clone)]
pub struct VectorIndexBuilder {
    dim: usize,
    entries: Vec<VectorEntryMeta>,
    vectors: Vec<f32>,
}

impl VectorIndexBuilder {
    pub fn new(dim: usize) -> Result<Self> {
        if dim == 0 {
            return Err(CoreError::InvalidArgument("vector dim must be > 0".into()));
        }
        Ok(Self {
            dim,
            entries: Vec::new(),
            vectors: Vec::new(),
        })
    }

    pub fn push(&mut self, meta: VectorEntryMeta, mut vector: Vec<f32>) -> Result<()> {
        if vector.len() != self.dim {
            return Err(CoreError::InvalidArgument(format!(
                "vector dim mismatch: expected {}, got {}",
                self.dim,
                vector.len()
            )));
        }
        l2_normalize(&mut vector);
        self.entries.push(meta);
        self.vectors.extend_from_slice(&vector);
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn save(&self, path: &Path) -> Result<()> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let tmp = path.with_extension("qvec.tmp");
        let mut f = File::create(&tmp)?;
        f.write_all(MAGIC)?;
        f.write_all(&VERSION.to_le_bytes())?;
        f.write_all(&(self.dim as u32).to_le_bytes())?;
        f.write_all(&(self.entries.len() as u32).to_le_bytes())?;
        for &v in &self.vectors {
            f.write_all(&v.to_le_bytes())?;
        }
        let meta_bytes = serde_json::to_vec(&self.entries)?;
        f.write_all(&(meta_bytes.len() as u64).to_le_bytes())?;
        f.write_all(&meta_bytes)?;
        f.sync_all()?;
        fs::rename(&tmp, path)?;
        Ok(())
    }
}

/// Memory-mapped (`memmap2::Mmap`) L2-normalized `f32` vector matrix for fast cosine/dot-product search.
pub struct MmapVectorIndex {
    mmap: Mmap,
    dim: usize,
    count: usize,
    entries: Vec<VectorEntryMeta>,
}

impl MmapVectorIndex {
    pub fn open(path: &Path) -> Result<Self> {
        let file = File::open(path)?;
        let mmap = unsafe { Mmap::map(&file)? };
        if mmap.len() < HEADER_LEN + 8 {
            return Err(CoreError::InvalidArgument("vector index file too small".into()));
        }
        if &mmap[0..4] != MAGIC {
            return Err(CoreError::InvalidArgument("invalid vector index magic".into()));
        }
        let version = u32::from_le_bytes(mmap[4..8].try_into().unwrap());
        if version != VERSION {
            return Err(CoreError::InvalidArgument(format!(
                "unsupported vector index version: {version}"
            )));
        }
        let dim = u32::from_le_bytes(mmap[8..12].try_into().unwrap()) as usize;
        let count = u32::from_le_bytes(mmap[12..16].try_into().unwrap()) as usize;
        let vec_bytes = count
            .checked_mul(dim)
            .and_then(|n| n.checked_mul(4))
            .ok_or_else(|| CoreError::InvalidArgument("vector index size overflow".into()))?;
        let meta_len_off = HEADER_LEN + vec_bytes;
        if mmap.len() < meta_len_off + 8 {
            return Err(CoreError::InvalidArgument("truncated vector index".into()));
        }
        let meta_len = u64::from_le_bytes(
            mmap[meta_len_off..meta_len_off + 8].try_into().unwrap(),
        ) as usize;
        let meta_start = meta_len_off + 8;
        if mmap.len() < meta_start + meta_len {
            return Err(CoreError::InvalidArgument("truncated vector metadata".into()));
        }
        let entries: Vec<VectorEntryMeta> =
            serde_json::from_slice(&mmap[meta_start..meta_start + meta_len])?;
        if entries.len() != count {
            return Err(CoreError::InvalidArgument(
                "vector metadata count mismatch".into(),
            ));
        }
        Ok(Self {
            mmap,
            dim,
            count,
            entries,
        })
    }

    pub fn dim(&self) -> usize {
        self.dim
    }

    pub fn len(&self) -> usize {
        self.count
    }

    pub fn is_empty(&self) -> bool {
        self.count == 0
    }

    fn dot_at(&self, row: usize, query: &[f32]) -> f32 {
        let base = HEADER_LEN + row * self.dim * 4;
        let mut acc = 0.0_f32;
        for j in 0..self.dim {
            let off = base + j * 4;
            let val = f32::from_le_bytes(self.mmap[off..off + 4].try_into().unwrap());
            acc += val * query[j];
        }
        acc
    }

    pub fn search(&self, query_vec: &[f32], top_k: usize) -> Result<Vec<VectorHit>> {
        if query_vec.len() != self.dim {
            return Err(CoreError::InvalidArgument(format!(
                "query dim mismatch: expected {}, got {}",
                self.dim,
                query_vec.len()
            )));
        }
        let mut q = query_vec.to_vec();
        l2_normalize(&mut q);
        let mut scored: Vec<(usize, f32)> = (0..self.count)
            .map(|row| (row, self.dot_at(row, &q)))
            .collect();
        scored.sort_by(|a, b| {
            b.1.total_cmp(&a.1)
                .then_with(|| self.entries[a.0].chunk_id.cmp(&self.entries[b.0].chunk_id))
        });
        scored.truncate(top_k);
        Ok(scored
            .into_iter()
            .map(|(row, score)| {
                let m = &self.entries[row];
                VectorHit {
                    chunk_id: m.chunk_id.clone(),
                    item_key: m.item_key.clone(),
                    page_num: m.page_num,
                    chunk_index: m.chunk_index,
                    score,
                }
            })
            .collect())
    }
}
