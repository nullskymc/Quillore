use serde_json::Value;
use std::fs;
use std::process::Command;
use tempfile::TempDir;

#[test]
fn cli_attach_and_sync_end_to_end() {
    let bin = env!("CARGO_BIN_EXE_quillore");
    let vault_a = TempDir::new().unwrap();
    let vault_b = TempDir::new().unwrap();
    let blob_dir = TempDir::new().unwrap();

    // Init vault A & add item
    assert!(Command::new(bin)
        .args(["--vault", vault_a.path().to_str().unwrap(), "init"])
        .status()
        .unwrap()
        .success());

    let add_out = Command::new(bin)
        .args([
            "--vault",
            vault_a.path().to_str().unwrap(),
            "--json",
            "add",
            "--title",
            "CLI Attach Sync Paper",
            "--year",
            "2026",
        ])
        .output()
        .unwrap();
    assert!(add_out.status.success());
    let added: Value = serde_json::from_slice(&add_out.stdout).unwrap();
    let key = added["key"].as_str().unwrap().to_string();

    // Attach PDF to existing item
    let pdf = vault_a.path().join("attached.pdf");
    fs::write(&pdf, b"%PDF-1.4
%%EOF
").unwrap();
    let att_out = Command::new(bin)
        .args([
            "--vault",
            vault_a.path().to_str().unwrap(),
            "--json",
            "attach",
            &key,
            pdf.to_str().unwrap(),
            "--page-count",
            "4",
        ])
        .output()
        .unwrap();
    assert!(att_out.status.success());
    let att: Value = serde_json::from_slice(&att_out.stdout).unwrap();
    assert_eq!(att["parentItemKey"], key);
    assert_eq!(att["pageCount"], 4);

    // Non-existent item returns non-zero exit code
    let bad = Command::new(bin)
        .args([
            "--vault",
            vault_a.path().to_str().unwrap(),
            "attach",
            "NO_SUCH_KEY",
            pdf.to_str().unwrap(),
        ])
        .status()
        .unwrap();
    assert!(!bad.success());

    // Sync A -> BlobStore -> B
    let sa = Command::new(bin)
        .args([
            "--vault",
            vault_a.path().to_str().unwrap(),
            "--json",
            "sync",
            "--local-root",
            blob_dir.path().to_str().unwrap(),
            "--device-id",
            "cliA",
        ])
        .output()
        .unwrap();
    assert!(sa.status.success());

    let sb = Command::new(bin)
        .args([
            "--vault",
            vault_b.path().to_str().unwrap(),
            "--json",
            "sync",
            "--local-root",
            blob_dir.path().to_str().unwrap(),
            "--device-id",
            "cliB",
        ])
        .output()
        .unwrap();
    assert!(sb.status.success());
    let rep: Value = serde_json::from_slice(&sb.stdout).unwrap();
    assert_eq!(rep["pulledItems"], 1);
}
