use std::process::Command;
use tempfile::TempDir;

#[test]
fn cli_direct_mode_roundtrip() {
    let tmp = TempDir::new().unwrap();
    let bin = env!("CARGO_BIN_EXE_quillore");

    let run = |args: &[&str]| {
        let out = Command::new(bin)
            .arg("--vault")
            .arg(tmp.path())
            .arg("--json")
            .args(args)
            .output()
            .expect("run quillore");
        assert!(
            out.status.success(),
            "command {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap()
    };

    run(&["init"]);
    let col_json: serde_json::Value =
        serde_json::from_str(&run(&["collections", "create", "TTA"])).unwrap();
    let col_key = col_json["key"].as_str().unwrap().to_string();

    let item_json: serde_json::Value = serde_json::from_str(&run(&[
        "add",
        "--title",
        "Tent: Fully Test-Time Adaptation by Entropy Minimization",
        "--item-type",
        "conferencePaper",
        "--author",
        "Wang, Dequan",
        "--year",
        "2021",
        "--venue",
        "ICLR",
        "--collection",
        &col_key,
        "--tag",
        "TTA",
        "--note",
        "BatchNorm affine adaptation.",
    ]))
    .unwrap();
    let item_key = item_json["key"].as_str().unwrap().to_string();

    let search_json: serde_json::Value =
        serde_json::from_str(&run(&["search", "BatchNorm"])).unwrap();
    assert_eq!(search_json.as_array().unwrap().len(), 1);
    assert_eq!(search_json[0]["itemKey"].as_str().unwrap(), item_key);

    let status_json: serde_json::Value = serde_json::from_str(&run(&["status"])).unwrap();
    assert_eq!(status_json["items"].as_u64().unwrap(), 1);
    assert_eq!(status_json["collections"].as_u64().unwrap(), 1);
    assert_eq!(status_json["notes"].as_u64().unwrap(), 1);
}
