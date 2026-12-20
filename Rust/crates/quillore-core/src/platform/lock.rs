use crate::error::{CoreError, Result};
use std::fs::{File, OpenOptions};
use std::path::{Path, PathBuf};

/// Cross-platform advisory exclusive file lock (`flock` on Unix, `LockFileEx` on Windows).
pub trait FileLock: Send {
    fn try_lock_exclusive(&mut self) -> Result<bool>;
    fn lock_exclusive(&mut self) -> Result<()>;
    fn unlock(&mut self) -> Result<()>;
}

pub struct OsFileLock {
    path: PathBuf,
    file: File,
    locked: bool,
}

impl OsFileLock {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&path)?;
        Ok(Self {
            path,
            file,
            locked: false,
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[cfg(unix)]
impl FileLock for OsFileLock {
    fn try_lock_exclusive(&mut self) -> Result<bool> {
        use std::os::unix::io::AsRawFd;
        let rc = unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc == 0 {
            self.locked = true;
            Ok(true)
        } else {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::WouldBlock {
                Ok(false)
            } else {
                Err(CoreError::Lock(err.to_string()))
            }
        }
    }

    fn lock_exclusive(&mut self) -> Result<()> {
        use std::os::unix::io::AsRawFd;
        let rc = unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_EX) };
        if rc == 0 {
            self.locked = true;
            Ok(())
        } else {
            Err(CoreError::Lock(std::io::Error::last_os_error().to_string()))
        }
    }

    fn unlock(&mut self) -> Result<()> {
        use std::os::unix::io::AsRawFd;
        if !self.locked {
            return Ok(());
        }
        let rc = unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_UN) };
        if rc == 0 {
            self.locked = false;
            Ok(())
        } else {
            Err(CoreError::Lock(std::io::Error::last_os_error().to_string()))
        }
    }
}

#[cfg(windows)]
impl FileLock for OsFileLock {
    fn try_lock_exclusive(&mut self) -> Result<bool> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Foundation::ERROR_LOCK_VIOLATION;
        use windows_sys::Win32::Storage::FileSystem::{
            LockFileEx, LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY,
        };
        use windows_sys::Win32::System::IO::OVERLAPPED;

        let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
        let ok = unsafe {
            LockFileEx(
                self.file.as_raw_handle() as _,
                LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
                0,
                1,
                0,
                &mut overlapped,
            )
        };
        if ok != 0 {
            self.locked = true;
            Ok(true)
        } else {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(ERROR_LOCK_VIOLATION as i32) {
                Ok(false)
            } else {
                Err(CoreError::Lock(err.to_string()))
            }
        }
    }

    fn lock_exclusive(&mut self) -> Result<()> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::{LockFileEx, LOCKFILE_EXCLUSIVE_LOCK};
        use windows_sys::Win32::System::IO::OVERLAPPED;

        let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
        let ok = unsafe {
            LockFileEx(
                self.file.as_raw_handle() as _,
                LOCKFILE_EXCLUSIVE_LOCK,
                0,
                1,
                0,
                &mut overlapped,
            )
        };
        if ok != 0 {
            self.locked = true;
            Ok(())
        } else {
            Err(CoreError::Lock(std::io::Error::last_os_error().to_string()))
        }
    }

    fn unlock(&mut self) -> Result<()> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::UnlockFileEx;
        use windows_sys::Win32::System::IO::OVERLAPPED;

        if !self.locked {
            return Ok(());
        }
        let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
        let ok = unsafe { UnlockFileEx(self.file.as_raw_handle() as _, 0, 1, 0, &mut overlapped) };
        if ok != 0 {
            self.locked = false;
            Ok(())
        } else {
            Err(CoreError::Lock(std::io::Error::last_os_error().to_string()))
        }
    }
}

impl Drop for OsFileLock {
    fn drop(&mut self) {
        let _ = self.unlock();
    }
}

/// RAII lock guard that acquires an exclusive lock on construction and releases it on drop.
pub struct LockGuard<L: FileLock> {
    lock: L,
}

impl<L: FileLock> LockGuard<L> {
    pub fn acquire(mut lock: L) -> Result<Self> {
        lock.lock_exclusive()?;
        Ok(Self { lock })
    }

    pub fn try_acquire(mut lock: L) -> Result<Option<Self>> {
        if lock.try_lock_exclusive()? {
            Ok(Some(Self { lock }))
        } else {
            Ok(None)
        }
    }
}

impl<L: FileLock> Drop for LockGuard<L> {
    fn drop(&mut self) {
        let _ = self.lock.unlock();
    }
}
