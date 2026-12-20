pub mod error;
pub mod ingest;
pub mod platform;
pub mod search;
pub mod server;
pub mod storage;
pub mod sync;

pub use error::{CoreError, Result};
pub use storage::vault::Vault;
