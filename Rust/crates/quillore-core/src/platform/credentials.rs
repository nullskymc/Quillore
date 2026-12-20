#[cfg(any(target_os = "macos", windows))]
use crate::error::CoreError;
use crate::error::Result;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

/// Platform-agnostic secret storage for sync backends and API tokens.
pub trait CredentialStore: Send + Sync {
    fn get(&self, service: &str, account: &str) -> Result<Option<String>>;
    fn set(&self, service: &str, account: &str, secret: &str) -> Result<()>;
    fn delete(&self, service: &str, account: &str) -> Result<()>;
    fn list_accounts(&self, service: &str) -> Result<Vec<String>>;
}

/// JSON file-backed credential store for Linux, CI, and development environments.
/// On Unix platforms, the file is written with 0600 permissions.
#[derive(Debug, Clone)]
pub struct FileCredentialStore {
    path: PathBuf,
}

impl FileCredentialStore {
    pub fn new(path: impl AsRef<Path>) -> Self {
        Self {
            path: path.as_ref().to_path_buf(),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn load_map(&self) -> Result<BTreeMap<String, BTreeMap<String, String>>> {
        if !self.path.exists() {
            return Ok(BTreeMap::new());
        }
        let raw = fs::read_to_string(&self.path)?;
        if raw.trim().is_empty() {
            return Ok(BTreeMap::new());
        }
        let map = serde_json::from_str(&raw)?;
        Ok(map)
    }

    fn save_map(&self, map: &BTreeMap<String, BTreeMap<String, String>>) -> Result<()> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent)?;
        }
        let bytes = serde_json::to_vec_pretty(map)?;
        fs::write(&self.path, bytes)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let perms = fs::Permissions::from_mode(0o600);
            fs::set_permissions(&self.path, perms)?;
        }
        Ok(())
    }
}

impl CredentialStore for FileCredentialStore {
    fn get(&self, service: &str, account: &str) -> Result<Option<String>> {
        let map = self.load_map()?;
        Ok(map.get(service).and_then(|s| s.get(account)).cloned())
    }

    fn set(&self, service: &str, account: &str, secret: &str) -> Result<()> {
        let mut map = self.load_map()?;
        map.entry(service.to_string())
            .or_default()
            .insert(account.to_string(), secret.to_string());
        self.save_map(&map)
    }

    fn delete(&self, service: &str, account: &str) -> Result<()> {
        let mut map = self.load_map()?;
        if let Some(svc) = map.get_mut(service) {
            svc.remove(account);
            if svc.is_empty() {
                map.remove(service);
            }
        }
        self.save_map(&map)
    }

    fn list_accounts(&self, service: &str) -> Result<Vec<String>> {
        let map = self.load_map()?;
        Ok(map
            .get(service)
            .map(|s| s.keys().cloned().collect())
            .unwrap_or_default())
    }
}

/// macOS Keychain hook (uses `/usr/bin/security` generic-password items when compiled on macOS).
#[cfg(target_os = "macos")]
#[derive(Debug, Default, Clone)]
pub struct MacOsKeychainStore;

#[cfg(target_os = "macos")]
impl CredentialStore for MacOsKeychainStore {
    fn get(&self, service: &str, account: &str) -> Result<Option<String>> {
        let out = std::process::Command::new("/usr/bin/security")
            .args(["find-generic-password", "-s", service, "-a", account, "-w"])
            .output()?;
        if out.status.success() {
            Ok(Some(
                String::from_utf8_lossy(&out.stdout).trim_end_matches('\n').to_string(),
            ))
        } else {
            Ok(None)
        }
    }

    fn set(&self, service: &str, account: &str, secret: &str) -> Result<()> {
        let out = std::process::Command::new("/usr/bin/security")
            .args([
                "add-generic-password",
                "-U",
                "-s",
                service,
                "-a",
                account,
                "-w",
                secret,
            ])
            .output()?;
        if out.status.success() {
            Ok(())
        } else {
            Err(CoreError::Credential(
                String::from_utf8_lossy(&out.stderr).into_owned(),
            ))
        }
    }

    fn delete(&self, service: &str, account: &str) -> Result<()> {
        let _ = std::process::Command::new("/usr/bin/security")
            .args(["delete-generic-password", "-s", service, "-a", account])
            .output()?;
        Ok(())
    }

    fn list_accounts(&self, _service: &str) -> Result<Vec<String>> {
        Ok(Vec::new())
    }
}

/// Windows DPAPI-encrypted file store hook when compiled on Windows.
#[cfg(windows)]
#[derive(Debug, Clone)]
pub struct WindowsDpapiCredentialStore {
    inner: FileCredentialStore,
}

#[cfg(windows)]
impl WindowsDpapiCredentialStore {
    pub fn new(path: impl AsRef<Path>) -> Self {
        Self {
            inner: FileCredentialStore::new(path),
        }
    }

    fn protect(plaintext: &[u8]) -> Result<String> {
        use windows_sys::Win32::Foundation::LocalFree;
        use windows_sys::Win32::Security::Cryptography::{CryptProtectData, CRYPT_INTEGER_BLOB};
        let mut input = CRYPT_INTEGER_BLOB {
            cbData: plaintext.len() as u32,
            pbData: plaintext.as_ptr() as *mut u8,
        };
        let mut output = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: std::ptr::null_mut(),
        };
        let ok = unsafe {
            CryptProtectData(
                &mut input,
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null(),
                0,
                &mut output,
            )
        };
        if ok == 0 {
            return Err(CoreError::Credential("CryptProtectData failed".into()));
        }
        let slice = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) };
        let encoded = hex::encode(slice);
        unsafe { LocalFree(output.pbData as _) };
        Ok(encoded)
    }

    fn unprotect(hex_cipher: &str) -> Result<String> {
        use windows_sys::Win32::Foundation::LocalFree;
        use windows_sys::Win32::Security::Cryptography::{CryptUnprotectData, CRYPT_INTEGER_BLOB};
        let bytes = hex::decode(hex_cipher)
            .map_err(|e| CoreError::Credential(format!("invalid dpapi hex: {e}")))?;
        let mut input = CRYPT_INTEGER_BLOB {
            cbData: bytes.len() as u32,
            pbData: bytes.as_ptr() as *mut u8,
        };
        let mut output = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: std::ptr::null_mut(),
        };
        let ok = unsafe {
            CryptUnprotectData(
                &mut input,
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null(),
                0,
                &mut output,
            )
        };
        if ok == 0 {
            return Err(CoreError::Credential("CryptUnprotectData failed".into()));
        }
        let slice = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) };
        let plain = String::from_utf8(slice.to_vec())
            .map_err(|e| CoreError::Credential(format!("invalid utf8: {e}")))?;
        unsafe { LocalFree(output.pbData as _) };
        Ok(plain)
    }
}

#[cfg(windows)]
impl CredentialStore for WindowsDpapiCredentialStore {
    fn get(&self, service: &str, account: &str) -> Result<Option<String>> {
        match self.inner.get(service, account)? {
            Some(cipher) => Ok(Some(Self::unprotect(&cipher)?)),
            None => Ok(None),
        }
    }

    fn set(&self, service: &str, account: &str, secret: &str) -> Result<()> {
        let cipher = Self::protect(secret.as_bytes())?;
        self.inner.set(service, account, &cipher)
    }

    fn delete(&self, service: &str, account: &str) -> Result<()> {
        self.inner.delete(service, account)
    }

    fn list_accounts(&self, service: &str) -> Result<Vec<String>> {
        self.inner.list_accounts(service)
    }
}

/// Returns the default credential store for the current platform, using `fallback_path` when file-backed.
pub fn default_credential_store(fallback_path: impl AsRef<Path>) -> Box<dyn CredentialStore> {
    #[cfg(target_os = "macos")]
    {
        let _ = fallback_path;
        Box::new(MacOsKeychainStore)
    }
    #[cfg(windows)]
    {
        Box::new(WindowsDpapiCredentialStore::new(fallback_path))
    }
    #[cfg(all(not(target_os = "macos"), not(windows)))]
    {
        Box::new(FileCredentialStore::new(fallback_path))
    }
}
