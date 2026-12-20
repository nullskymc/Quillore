pub mod error;
pub mod platform;
pub mod storage;

pub use error::{CoreError, Result};
pub use storage::vault::Vault;
