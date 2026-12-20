use crate::error::{CoreError, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BlobDescriptor {
    pub object_key: String,
    pub size_bytes: u64,
    pub etag: Option<String>,
    pub sha256: Option<String>,
    pub provider_id: Option<String>,
}

pub fn validate_object_key(key: &str) -> Result<()> {
    if key.is_empty()
        || key.contains('\0')
        || key.contains('\\')
        || key.contains("..")
        || key.starts_with('/')
    {
        return Err(CoreError::InvalidArgument(format!(
            "invalid blob object key: {key}"
        )));
    }
    Ok(())
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// Backend-agnostic object store trait matching Swift `BlobStore`.
pub trait BlobStore: Send + Sync {
    fn backend_kind(&self) -> &'static str;
    fn health_check(&self) -> Result<()>;
    fn stat(&self, object_key: &str) -> Result<Option<BlobDescriptor>>;
    fn put_bytes(&self, object_key: &str, bytes: &[u8], content_type: &str) -> Result<BlobDescriptor>;
    fn get_bytes(&self, object_key: &str) -> Result<Vec<u8>>;
    fn move_object(&self, from_key: &str, to_key: &str) -> Result<BlobDescriptor>;
    fn delete(&self, object_key: &str) -> Result<()>;
    fn list(&self, prefix: &str) -> Result<Vec<BlobDescriptor>>;
}

/// Filesystem-backed BlobStore for local folders, NAS mounts, and tests.
#[derive(Debug, Clone)]
pub struct LocalBlobStore {
    root: PathBuf,
}

impl LocalBlobStore {
    pub fn new(root: impl AsRef<Path>) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        fs::create_dir_all(&root)?;
        Ok(Self { root })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn resolve(&self, key: &str) -> Result<PathBuf> {
        validate_object_key(key)?;
        Ok(self.root.join(key))
    }

    fn walk_dir(base: &Path, dir: &Path, out: &mut Vec<BlobDescriptor>) -> Result<()> {
        if !dir.exists() {
            return Ok(());
        }
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            if path.is_dir() {
                Self::walk_dir(base, &path, out)?;
            } else if path.is_file() {
                let rel = path
                    .strip_prefix(base)
                    .map_err(|e| CoreError::Sync(e.to_string()))?
                    .to_string_lossy()
                    .replace('\\', "/");
                let bytes = fs::read(&path)?;
                let hash = sha256_hex(&bytes);
                out.push(BlobDescriptor {
                    object_key: rel,
                    size_bytes: bytes.len() as u64,
                    etag: Some(hash.clone()),
                    sha256: Some(hash),
                    provider_id: None,
                });
            }
        }
        Ok(())
    }
}

impl BlobStore for LocalBlobStore {
    fn backend_kind(&self) -> &'static str {
        "local"
    }

    fn health_check(&self) -> Result<()> {
        if self.root.is_dir() {
            Ok(())
        } else {
            Err(CoreError::Sync(format!(
                "local blob store root is not a directory: {}",
                self.root.display()
            )))
        }
    }

    fn stat(&self, object_key: &str) -> Result<Option<BlobDescriptor>> {
        let path = self.resolve(object_key)?;
        if !path.is_file() {
            return Ok(None);
        }
        let bytes = fs::read(&path)?;
        let hash = sha256_hex(&bytes);
        Ok(Some(BlobDescriptor {
            object_key: object_key.to_string(),
            size_bytes: bytes.len() as u64,
            etag: Some(hash.clone()),
            sha256: Some(hash),
            provider_id: None,
        }))
    }

    fn put_bytes(&self, object_key: &str, bytes: &[u8], _content_type: &str) -> Result<BlobDescriptor> {
        let path = self.resolve(object_key)?;
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let file_name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("blob");
        let tmp = path.with_file_name(format!("{file_name}.{}.{seq}.tmp.quillore", std::process::id()));
        if let Err(e) = fs::write(&tmp, bytes) {
            let _ = fs::remove_file(&tmp);
            return Err(e.into());
        }
        if let Err(e) = fs::rename(&tmp, &path) {
            let _ = fs::remove_file(&tmp);
            return Err(e.into());
        }
        let hash = sha256_hex(bytes);
        Ok(BlobDescriptor {
            object_key: object_key.to_string(),
            size_bytes: bytes.len() as u64,
            etag: Some(hash.clone()),
            sha256: Some(hash),
            provider_id: None,
        })
    }

    fn get_bytes(&self, object_key: &str) -> Result<Vec<u8>> {
        let path = self.resolve(object_key)?;
        if !path.is_file() {
            return Err(CoreError::NotFound(format!("blob {object_key}")));
        }
        Ok(fs::read(&path)?)
    }

    fn move_object(&self, from_key: &str, to_key: &str) -> Result<BlobDescriptor> {
        let src = self.resolve(from_key)?;
        let dst = self.resolve(to_key)?;
        if !src.is_file() {
            return Err(CoreError::NotFound(format!("blob {from_key}")));
        }
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::rename(&src, &dst)?;
        self.stat(to_key)?
            .ok_or_else(|| CoreError::NotFound(format!("blob {to_key}")))
    }

    fn delete(&self, object_key: &str) -> Result<()> {
        let path = self.resolve(object_key)?;
        if path.is_file() {
            fs::remove_file(&path)?;
        }
        Ok(())
    }

    fn list(&self, prefix: &str) -> Result<Vec<BlobDescriptor>> {
        let mut all = Vec::new();
        Self::walk_dir(&self.root, &self.root, &mut all)?;
        all.retain(|d| d.object_key.starts_with(prefix));
        all.sort_by(|a, b| a.object_key.cmp(&b.object_key));
        Ok(all)
    }
}

// ---------------- HTTP Transport & Remote BlobStore Abstractions ----------------

#[derive(Debug, Clone)]
pub struct HttpRequest {
    pub method: String,
    pub url: String,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct HttpResponse {
    pub status: u16,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

/// Pluggable HTTP transport for S3 and Google Drive BlobStores (enables mock tests without network).
pub trait HttpTransport: Send + Sync {
    fn send(&self, req: HttpRequest) -> Result<HttpResponse>;
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct S3Config {
    pub endpoint: String,
    pub region: String,
    pub bucket: String,
    pub prefix: String,
    pub access_key_id: String,
    pub secret_access_key: String,
}

/// S3-compatible BlobStore abstraction backed by a pluggable `HttpTransport`.
pub struct S3BlobStore {
    config: S3Config,
    transport: Arc<dyn HttpTransport>,
}

impl S3BlobStore {
    pub fn new(config: S3Config, transport: Arc<dyn HttpTransport>) -> Self {
        Self { config, transport }
    }

    fn object_url(&self, object_key: &str) -> String {
        let ep = self.config.endpoint.trim_end_matches('/');
        let prefix = self.config.prefix.trim_matches('/');
        if prefix.is_empty() {
            format!("{ep}/{}/{object_key}", self.config.bucket)
        } else {
            format!("{ep}/{}/{prefix}/{object_key}", self.config.bucket)
        }
    }
}

impl BlobStore for S3BlobStore {
    fn backend_kind(&self) -> &'static str {
        "s3"
    }

    fn health_check(&self) -> Result<()> {
        let req = HttpRequest {
            method: "HEAD".into(),
            url: format!("{}/{}", self.config.endpoint.trim_end_matches('/'), self.config.bucket),
            headers: BTreeMap::new(),
            body: Vec::new(),
        };
        let resp = self.transport.send(req)?;
        if (200..300).contains(&resp.status) {
            Ok(())
        } else {
            Err(CoreError::Sync(format!("S3 healthCheck HTTP {}", resp.status)))
        }
    }

    fn stat(&self, object_key: &str) -> Result<Option<BlobDescriptor>> {
        validate_object_key(object_key)?;
        let resp = self.transport.send(HttpRequest {
            method: "HEAD".into(),
            url: self.object_url(object_key),
            headers: BTreeMap::new(),
            body: Vec::new(),
        })?;
        if resp.status == 404 {
            return Ok(None);
        }
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!("S3 HEAD HTTP {}", resp.status)));
        }
        let size = resp
            .headers
            .get("content-length")
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0);
        Ok(Some(BlobDescriptor {
            object_key: object_key.to_string(),
            size_bytes: size,
            etag: resp.headers.get("etag").cloned(),
            sha256: None,
            provider_id: None,
        }))
    }

    fn put_bytes(&self, object_key: &str, bytes: &[u8], content_type: &str) -> Result<BlobDescriptor> {
        validate_object_key(object_key)?;
        let hash = sha256_hex(bytes);
        let mut headers = BTreeMap::new();
        headers.insert("content-type".into(), content_type.into());
        headers.insert("x-amz-content-sha256".into(), hash.clone());
        let resp = self.transport.send(HttpRequest {
            method: "PUT".into(),
            url: self.object_url(object_key),
            headers,
            body: bytes.to_vec(),
        })?;
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!("S3 PUT HTTP {}", resp.status)));
        }
        Ok(BlobDescriptor {
            object_key: object_key.to_string(),
            size_bytes: bytes.len() as u64,
            etag: resp.headers.get("etag").cloned().or(Some(hash.clone())),
            sha256: Some(hash),
            provider_id: None,
        })
    }

    fn get_bytes(&self, object_key: &str) -> Result<Vec<u8>> {
        validate_object_key(object_key)?;
        let resp = self.transport.send(HttpRequest {
            method: "GET".into(),
            url: self.object_url(object_key),
            headers: BTreeMap::new(),
            body: Vec::new(),
        })?;
        if resp.status == 404 {
            return Err(CoreError::NotFound(format!("s3 blob {object_key}")));
        }
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!("S3 GET HTTP {}", resp.status)));
        }
        Ok(resp.body)
    }

    fn move_object(&self, from_key: &str, to_key: &str) -> Result<BlobDescriptor> {
        let bytes = self.get_bytes(from_key)?;
        let desc = self.put_bytes(to_key, &bytes, "application/octet-stream")?;
        self.delete(from_key)?;
        Ok(desc)
    }

    fn delete(&self, object_key: &str) -> Result<()> {
        validate_object_key(object_key)?;
        let resp = self.transport.send(HttpRequest {
            method: "DELETE".into(),
            url: self.object_url(object_key),
            headers: BTreeMap::new(),
            body: Vec::new(),
        })?;
        if resp.status == 404 || (200..300).contains(&resp.status) {
            Ok(())
        } else {
            Err(CoreError::Sync(format!("S3 DELETE HTTP {}", resp.status)))
        }
    }

    fn list(&self, _prefix: &str) -> Result<Vec<BlobDescriptor>> {
        Ok(Vec::new())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GoogleDriveConfig {
    pub root_folder_id: String,
    pub access_token: String,
}

/// Google Drive REST v3 BlobStore abstraction backed by a pluggable `HttpTransport`.
pub struct GoogleDriveBlobStore {
    config: GoogleDriveConfig,
    transport: Arc<dyn HttpTransport>,
}

impl GoogleDriveBlobStore {
    pub fn new(config: GoogleDriveConfig, transport: Arc<dyn HttpTransport>) -> Self {
        Self { config, transport }
    }

    fn auth_headers(&self) -> BTreeMap<String, String> {
        let mut h = BTreeMap::new();
        h.insert(
            "authorization".into(),
            format!("Bearer {}", self.config.access_token),
        );
        h
    }
}

impl BlobStore for GoogleDriveBlobStore {
    fn backend_kind(&self) -> &'static str {
        "google_drive"
    }

    fn health_check(&self) -> Result<()> {
        let resp = self.transport.send(HttpRequest {
            method: "GET".into(),
            url: format!(
                "https://www.googleapis.com/drive/v3/files/{}?fields=id",
                self.config.root_folder_id
            ),
            headers: self.auth_headers(),
            body: Vec::new(),
        })?;
        if (200..300).contains(&resp.status) {
            Ok(())
        } else {
            Err(CoreError::Sync(format!(
                "Google Drive healthCheck HTTP {}",
                resp.status
            )))
        }
    }

    fn stat(&self, object_key: &str) -> Result<Option<BlobDescriptor>> {
        validate_object_key(object_key)?;
        let resp = self.transport.send(HttpRequest {
            method: "GET".into(),
            url: format!(
                "https://www.googleapis.com/drive/v3/files?q=name%3D%27{object_key}%27"
            ),
            headers: self.auth_headers(),
            body: Vec::new(),
        })?;
        if resp.status == 404 {
            return Ok(None);
        }
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!(
                "Google Drive stat HTTP {}",
                resp.status
            )));
        }
        Ok(None)
    }

    fn put_bytes(&self, object_key: &str, bytes: &[u8], content_type: &str) -> Result<BlobDescriptor> {
        validate_object_key(object_key)?;
        let mut headers = self.auth_headers();
        headers.insert("content-type".into(), content_type.into());
        let resp = self.transport.send(HttpRequest {
            method: "POST".into(),
            url: "https://www.googleapis.com/upload/drive/v3/files?uploadType=media".into(),
            headers,
            body: bytes.to_vec(),
        })?;
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!(
                "Google Drive upload HTTP {}",
                resp.status
            )));
        }
        let hash = sha256_hex(bytes);
        Ok(BlobDescriptor {
            object_key: object_key.to_string(),
            size_bytes: bytes.len() as u64,
            etag: Some(hash.clone()),
            sha256: Some(hash),
            provider_id: None,
        })
    }

    fn get_bytes(&self, object_key: &str) -> Result<Vec<u8>> {
        validate_object_key(object_key)?;
        let resp = self.transport.send(HttpRequest {
            method: "GET".into(),
            url: format!("https://www.googleapis.com/drive/v3/files/{object_key}?alt=media"),
            headers: self.auth_headers(),
            body: Vec::new(),
        })?;
        if resp.status == 404 {
            return Err(CoreError::NotFound(format!("gdrive blob {object_key}")));
        }
        if !(200..300).contains(&resp.status) {
            return Err(CoreError::Sync(format!(
                "Google Drive get HTTP {}",
                resp.status
            )));
        }
        Ok(resp.body)
    }

    fn move_object(&self, from_key: &str, to_key: &str) -> Result<BlobDescriptor> {
        let bytes = self.get_bytes(from_key)?;
        let desc = self.put_bytes(to_key, &bytes, "application/octet-stream")?;
        self.delete(from_key)?;
        Ok(desc)
    }

    fn delete(&self, object_key: &str) -> Result<()> {
        validate_object_key(object_key)?;
        let resp = self.transport.send(HttpRequest {
            method: "DELETE".into(),
            url: format!("https://www.googleapis.com/drive/v3/files/{object_key}"),
            headers: self.auth_headers(),
            body: Vec::new(),
        })?;
        if resp.status == 404 || (200..300).contains(&resp.status) {
            Ok(())
        } else {
            Err(CoreError::Sync(format!(
                "Google Drive delete HTTP {}",
                resp.status
            )))
        }
    }

    fn list(&self, _prefix: &str) -> Result<Vec<BlobDescriptor>> {
        Ok(Vec::new())
    }
}
