use crate::error::{CoreError, Result};
use crate::server::protocol::{validate_hex_token, RpcSession, SessionExit};
use crate::storage::Vault;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct AppServerConfig {
    pub vault_path: PathBuf,
    pub endpoint: String,
    pub token_hex: String,
}

#[cfg(unix)]
pub fn run_app_server(config: AppServerConfig) -> Result<()> {
    use std::io::BufReader;
    use std::os::unix::net::UnixListener;
    use std::time::Duration;

    if !validate_hex_token(&config.token_hex) {
        return Err(CoreError::InvalidArgument(
            "token must be 32-byte hex (64 hex characters)".into(),
        ));
    }
    let vault = Vault::open(&config.vault_path)?;
    let sock_path = PathBuf::from(&config.endpoint);
    if let Some(parent) = sock_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if sock_path.exists() {
        let _ = std::fs::remove_file(&sock_path);
    }

    let listener = UnixListener::bind(&sock_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o600));
    }
    eprintln!("READY {}", sock_path.display());

    for incoming in listener.incoming() {
        let stream = match incoming {
            Ok(s) => s,
            Err(_) => continue,
        };
        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
        let read_stream = stream.try_clone()?;
        let timeout_stream = stream.try_clone()?;
        let mut reader = BufReader::new(read_stream);
        let mut writer = stream;
        let mut session = RpcSession::new(&vault, config.token_hex.clone());
        let exit = session.serve(&mut reader, &mut writer, || {
            let _ = timeout_stream.set_read_timeout(None);
        })?;
        if exit == SessionExit::ShutdownRequested {
            break;
        }
    }

    let _ = std::fs::remove_file(&sock_path);
    Ok(())
}

#[cfg(windows)]
pub fn run_app_server(config: AppServerConfig) -> Result<()> {
    use std::fs::File;
    use std::io::BufReader;
    use std::os::windows::io::FromRawHandle;
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::PIPE_ACCESS_DUPLEX;
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, PIPE_READMODE_BYTE,
        PIPE_TYPE_BYTE, PIPE_WAIT,
    };

    if !validate_hex_token(&config.token_hex) {
        return Err(CoreError::InvalidArgument(
            "token must be 32-byte hex (64 hex characters)".into(),
        ));
    }
    let vault = Vault::open(&config.vault_path)?;
    let pipe_name: Vec<u16> = config
        .endpoint
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();

    loop {
        let handle = unsafe {
            CreateNamedPipeW(
                pipe_name.as_ptr(),
                PIPE_ACCESS_DUPLEX,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                1,
                65536,
                65536,
                5000,
                std::ptr::null(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(CoreError::Io(std::io::Error::last_os_error()));
        }
        let connected = unsafe { ConnectNamedPipe(handle, std::ptr::null_mut()) };
        if connected == 0 {
            unsafe { CloseHandle(handle) };
            continue;
        }
        let file = unsafe { File::from_raw_handle(handle as _) };
        let read_file = file.try_clone()?;
        let mut reader = BufReader::new(read_file);
        let mut writer = file;
        let mut session = RpcSession::new(&vault, config.token_hex.clone());
        let exit = session.serve(&mut reader, &mut writer, || {})?;
        unsafe { DisconnectNamedPipe(handle) };
        if exit == SessionExit::ShutdownRequested {
            break;
        }
    }
    Ok(())
}
