use crate::error::Result;
use crate::search::{Embedder, HashEmbedder, HybridSearchEngine, RrfConfig};
use crate::storage::Vault;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::time::{Duration, Instant};

#[derive(Debug, Clone)]
pub struct HttpServeConfig {
    pub vault_path: PathBuf,
    pub bind: String,
    pub idle_timeout_secs: u64,
    pub bearer_token: Option<String>,
}

fn write_http_response(stream: &mut TcpStream, status: &str, body: &Value) -> Result<()> {
    let payload = serde_json::to_vec(body)?;
    let header = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        payload.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(&payload)?;
    stream.flush()?;
    Ok(())
}

/// Lightweight HTTP JSON-RPC server (`quillore serve`) with idle-timeout auto-unload.
pub fn run_http_serve(config: HttpServeConfig) -> Result<()> {
    let vault = Vault::open(&config.vault_path)?;
    let embedder = HashEmbedder::new(128);
    let listener = TcpListener::bind(&config.bind)?;
    listener.set_nonblocking(true)?;
    let bound_addr = listener.local_addr()?;
    eprintln!("SERVING http://{bound_addr}");

    let idle_limit = Duration::from_secs(config.idle_timeout_secs.max(1));
    let mut last_activity = Instant::now();

    loop {
        match listener.accept() {
            Ok((mut stream, _)) => {
                last_activity = Instant::now();
                let _ = stream.set_nonblocking(false);
                let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
                let shutdown = handle_http_connection(&mut stream, &vault, &embedder, &config)?;
                if shutdown {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if last_activity.elapsed() >= idle_limit {
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(e) => return Err(e.into()),
        }
    }

    Ok(())
}

fn handle_http_connection(
    stream: &mut TcpStream,
    vault: &Vault,
    embedder: &HashEmbedder,
    config: &HttpServeConfig,
) -> Result<bool> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut req_line = String::new();
    if reader.read_line(&mut req_line)? == 0 {
        return Ok(false);
    }
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("/");

    let mut content_length = 0usize;
    let mut auth_header: Option<String> = None;
    loop {
        let mut h = String::new();
        if reader.read_line(&mut h)? == 0 || h == "\r\n" || h == "\n" {
            break;
        }
        if let Some((k, v)) = h.split_once(':') {
            let kl = k.trim().to_ascii_lowercase();
            let vv = v.trim().to_string();
            if kl == "content-length" {
                content_length = vv.parse().unwrap_or(0);
            } else if kl == "authorization" {
                auth_header = Some(vv);
            }
        }
    }

    if let Some(expected) = &config.bearer_token {
        let want = format!("Bearer {expected}");
        if auth_header.as_deref() != Some(want.as_str()) {
            write_http_response(stream, "401 Unauthorized", &json!({ "error": "unauthorized" }))?;
            return Ok(false);
        }
    }

    if method == "GET" && path == "/health" {
        write_http_response(
            stream,
            "200 OK",
            &json!({
                "ok": true,
                "vault": vault.root().display().to_string(),
                "idleTimeoutSecs": config.idle_timeout_secs,
            }),
        )?;
        return Ok(false);
    }

    if method == "POST" && path == "/rpc" {
        let mut body_buf = vec![0u8; content_length.min(4 * 1024 * 1024)];
        reader.read_exact(&mut body_buf)?;
        let req: Value = serde_json::from_slice(&body_buf).unwrap_or_else(|_| json!({}));
        let id = req.get("id").cloned().unwrap_or(json!(1));
        let rpc_method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
        let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

        match rpc_method {
            "status" => {
                let st = vault.status()?;
                write_http_response(
                    stream,
                    "200 OK",
                    &json!({ "jsonrpc": "2.0", "id": id, "result": st }),
                )?;
            }
            "search" => {
                let q = params.get("query").and_then(|v| v.as_str()).unwrap_or("");
                let lim = params.get("limit").and_then(|v| v.as_u64()).unwrap_or(20) as usize;
                let hits = HybridSearchEngine::search(vault, None, None, q, lim, RrfConfig::default())?;
                write_http_response(
                    stream,
                    "200 OK",
                    &json!({ "jsonrpc": "2.0", "id": id, "result": { "hits": hits } }),
                )?;
            }
            "embed" => {
                let texts: Vec<String> = params
                    .get("texts")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                    .unwrap_or_default();
                let vecs = embedder.embed_passages(&texts)?;
                write_http_response(
                    stream,
                    "200 OK",
                    &json!({ "jsonrpc": "2.0", "id": id, "result": { "embeddings": vecs } }),
                )?;
            }
            "shutdown" => {
                write_http_response(
                    stream,
                    "200 OK",
                    &json!({ "jsonrpc": "2.0", "id": id, "result": { "shutdown": true } }),
                )?;
                return Ok(true);
            }
            other => {
                write_http_response(
                    stream,
                    "200 OK",
                    &json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32601, "message": format!("Method not found: {other}") } }),
                )?;
            }
        }
        return Ok(false);
    }

    write_http_response(stream, "404 Not Found", &json!({ "error": "not found" }))?;
    Ok(false)
}
