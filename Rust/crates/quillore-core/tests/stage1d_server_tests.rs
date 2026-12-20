use quillore_core::server::protocol::{SessionExit, IDENTITY_FINGERPRINT};
use quillore_core::server::{run_http_serve, HttpServeConfig, RpcSession};
use quillore_core::storage::Vault;
use serde_json::Value;
use std::fs;
use std::io::{BufReader, Cursor, Read, Write};
use std::net::TcpStream;
use std::path::PathBuf;
use std::thread;
use std::time::Duration;
use tempfile::TempDir;

#[test]
fn protocol_identity_matches_rpc_schema_json() {
    let schema_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("..")
        .join("protocol")
        .join("rpc-schema.json");
    let raw = fs::read_to_string(schema_path).expect("read protocol/rpc-schema.json");
    let doc: Value = serde_json::from_str(&raw).expect("parse rpc-schema.json");
    let expected = doc["identity"]["fingerprint"].as_str().unwrap();
    assert_eq!(IDENTITY_FINGERPRINT, expected);
}

#[test]
fn rpc_session_auth_and_dispatch() {
    let tmp = TempDir::new().unwrap();
    let vault = Vault::open(tmp.path()).unwrap();
    let token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    // Bad token rejected
    let mut session = RpcSession::new(&vault, token);
    let mut bad_in = BufReader::new(Cursor::new(b"deadbeef\n".to_vec()));
    let mut bad_out = Vec::new();
    let exit = session.serve(&mut bad_in, &mut bad_out, || {}).unwrap();
    assert_eq!(exit, SessionExit::AuthFailed);
    assert!(bad_out.is_empty());

    // Valid token -> handshake + ping + sync.status (emits feed) + shutdown
    let script = format!(
        "{token}\n{{\"sequence\":1,\"method\":\"ping\"}}\n{{\"sequence\":2,\"method\":\"sync.status\"}}\n{{\"sequence\":0,\"method\":\"shutdown\"}}\n"
    );
    let mut ok_in = BufReader::new(Cursor::new(script.into_bytes()));
    let mut ok_out = Vec::new();
    let exit = session.serve(&mut ok_in, &mut ok_out, || {}).unwrap();
    assert_eq!(exit, SessionExit::ShutdownRequested);

    let lines: Vec<Value> = String::from_utf8(ok_out)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 4); // handshake, ping reply, sync.status feed (-1), sync.status reply (2)
    assert_eq!(lines[0]["result"]["identity"], IDENTITY_FINGERPRINT);
    assert_eq!(lines[1]["sequence"], 1);
    assert_eq!(lines[1]["result"]["pong"], true);
    assert_eq!(lines[2]["sequence"], -1);
    assert_eq!(lines[2]["method"], "sync.status");
    assert_eq!(lines[3]["sequence"], 2);
}

#[test]
fn http_serve_health_rpc_and_shutdown() {
    let tmp = TempDir::new().unwrap();
    let vault_path = tmp.path().to_path_buf();
    // Pick an ephemeral free port
    let probe = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = probe.local_addr().unwrap();
    drop(probe);

    let handle = thread::spawn(move || {
        run_http_serve(HttpServeConfig {
            vault_path,
            bind: addr.to_string(),
            idle_timeout_secs: 5,
            bearer_token: None,
        })
        .unwrap();
    });

    // Wait briefly for server bind
    let mut stream = None;
    for _ in 0..40 {
        if let Ok(s) = TcpStream::connect(addr) {
            stream = Some(s);
            break;
        }
        thread::sleep(Duration::from_millis(25));
    }
    let mut s = stream.expect("connect to http_serve");
    s.write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
        .unwrap();
    let mut resp = String::new();
    s.read_to_string(&mut resp).unwrap();
    assert!(resp.contains("200 OK"));
    assert!(resp.contains("\"ok\":true"));

    // Send RPC shutdown
    let mut s2 = TcpStream::connect(addr).unwrap();
    let body = r#"{"jsonrpc":"2.0","id":1,"method":"shutdown"}"#;
    let req = format!(
        "POST /rpc HTTP/1.1\r\nHost: localhost\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    s2.write_all(req.as_bytes()).unwrap();
    let mut resp2 = String::new();
    s2.read_to_string(&mut resp2).unwrap();
    assert!(resp2.contains("\"shutdown\":true"));

    handle.join().unwrap();
}
