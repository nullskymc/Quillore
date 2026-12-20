pub mod chunker;
pub mod embedder;
pub mod hybrid;
pub mod tokenizer;
pub mod vector_index;

pub use chunker::{Chunker, ChunkerConfig, TextChunk};
pub use embedder::{
    cosine_similarity, l2_normalize, verify_cross_engine_alignment, AlignmentReport, Embedder,
    HashEmbedder, RemoteSearchClient, RemoteSearchConfig,
};
pub use hybrid::{fuse_rrf, HybridSearchEngine, HybridSearchHit, RrfConfig, RrfRankedItem};
pub use tokenizer::UnifiedTokenizer;
pub use vector_index::{MmapVectorIndex, VectorEntryMeta, VectorHit, VectorIndexBuilder};
