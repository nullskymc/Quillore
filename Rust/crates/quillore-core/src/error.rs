use thiserror::Error;

pub type Result<T> = std::result::Result<T, CoreError>;

#[derive(Debug, Error)]
pub enum CoreError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),

    #[error("io error: {0}")]
    Io(#[from] std::io::Error),

    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),

    #[error("invalid argument: {0}")]
    InvalidArgument(String),

    #[error("not found: {0}")]
    NotFound(String),

    #[error("credential store error: {0}")]
    Credential(String),

    #[error("file lock error: {0}")]
    Lock(String),

    #[error("sync error: {0}")]
    Sync(String),

    #[error("ingest error: {0}")]
    Ingest(String),
}
