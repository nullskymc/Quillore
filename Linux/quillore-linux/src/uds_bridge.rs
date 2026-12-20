use anyhow::{bail, Context, Result};
use rand::RngCore;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

pub const EXPECTED_IDENTITY: &str =
    "7536d55ebcbd3839ca93e07c69c22023911cbce8721d54fcd4ffc47f41191a88";

fn random_hex(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    rand::thread_rng().fill_bytes(&mut buf);
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

/// Manages a child `quillore app-server` process over a Unix Domain Socket.
pub struct AppServerBridge {
    child: Child,
    socket_path: PathBuf,
    reader: BufReader<UnixStream>,
    writer: UnixStream,
    next_seq: i64,
}

impl AppServerBridge {
    pub fn spawn(quillore_bin: &Path, vault_dir: &Path) -> Result<Self> {
        let token = random_hex(32);
        let socket_path = std::env::temp_dir().join(format!("quillore-linux-{}.sock", random_hex(8)));
        if socket_path.exists() {
            let _ = std::fs::remove_file(&socket_path);
        }

        let mut child = Command::new(quillore_bin)
            .arg("--vault")
            .arg(vault_dir)
            .arg("app-server")
            .arg("--socket")
            .arg(&socket_path)
            .arg("--token")
            .arg(&token)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("failed to spawn {}", quillore_bin.display()))?;

        // Wait up to 5s for the UDS socket to appear.
        let deadline = Instant::now() + Duration::from_secs(5);
        let stream = loop {
            if let Ok(s) = UnixStream::connect(&socket_path) {
                break s;
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                bail!("timed out waiting for app-server socket {}", socket_path.display());
            }
            std::thread::sleep(Duration::from_millis(25));
        };

        let mut writer = stream.try_clone()?;
        let mut reader = BufReader::new(stream);

        // First-line 32B hex token authentication
        writeln!(writer, "{token}")?;
        writer.flush()?;

        let mut hs_line = String::new();
        reader.read_line(&mut hs_line)?;
        let hs: Value = serde_json::from_str(hs_line.trim())
            .context("invalid handshake JSON from app-server")?;
        let identity = hs["result"]["identity"].as_str().unwrap_or("");
        if identity != EXPECTED_IDENTITY {
            bail!("protocol identity mismatch: got {identity}");
        }

        Ok(Self {
            child,
            socket_path,
            reader,
            writer,
            next_seq: 1,
        })
    }

    pub fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        let seq = self.next_seq;
        self.next_seq += 1;
        let frame = json!({ "sequence": seq, "method": method, "params": params });
        writeln!(self.writer, "{}", serde_json::to_string(&frame)?)?;
        self.writer.flush()?;

        let mut line = String::new();
        loop {
            line.clear();
            let n = self.reader.read_line(&mut line)?;
            if n == 0 {
                bail!("app-server disconnected");
            }
            let msg: Value = serde_json::from_str(line.trim())?;
            let msg_seq = msg["sequence"].as_i64().unwrap_or(0);
            if msg_seq == seq {
                if msg["ok"].as_bool() == Some(true) {
                    return Ok(msg["result"].clone());
                }
                let err = msg["error"]["message"].as_str().unwrap_or("rpc error");
                bail!("{err}");
            } else if msg_seq <= -2 {
                // Reverse request from Rust core; Linux shell delegates embeddings to Rust/ONNX
                let reply = json!({
                    "sequence": msg_seq,
                    "ok": false,
                    "error": { "message": "Linux shell delegates embeddings to Rust/ONNX", "category": "unavailable" }
                });
                writeln!(self.writer, "{}", serde_json::to_string(&reply)?)?;
                self.writer.flush()?;
            }
            // sequence == -1 streaming feeds are skipped in synchronous call()
        }
    }

    pub fn shutdown(&mut self) {
        let _ = writeln!(
            self.writer,
            "{}",
            json!({ "sequence": 0, "method": "shutdown", "params": {} })
        );
        let _ = self.writer.flush();
    }
}

impl Drop for AppServerBridge {
    fn drop(&mut self) {
        self.shutdown();
        let _ = self.child.wait();
        let _ = std::fs::remove_file(&self.socket_path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_constant_is_64_hex_chars() {
        assert_eq!(EXPECTED_IDENTITY.len(), 64);
        assert!(EXPECTED_IDENTITY.bytes().all(|b| b.is_ascii_hexdigit()));
    }
}
