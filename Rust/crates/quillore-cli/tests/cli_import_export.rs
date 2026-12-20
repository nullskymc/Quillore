use std::fs;
use std::process::Command;
use tempfile::TempDir;

#[test]
fn cli_import_and_export_bibtex_end_to_end() {
    let tmp = TempDir::new().unwrap();
    let vault_dir = tmp.path().join("vault");
    let bib_in = tmp.path().join("in.bib");
    let bib_out = tmp.path().join("out.bib");

    fs::write(
        &bib_in,
        r#"@inproceedings{Wang2021Tent,
  author = {Wang, Dequan and Shelhamer, Evan},
  title = {{Tent: Fully Test-Time Adaptation by Entropy Minimization}},
  year = {2021},
  booktitle = {International Conference on Learning Representations},
  url = {https://openreview.net/forum?id=uXl3bZLkr3c}
}

@misc{Zhang2022Memo,
  author = {Zhang, Marvin},
  title = {{MEMO: Test Time Robustness via Adaptation \& Augmentation\_v2}},
  year = {2022},
  eprint = {2110.09506},
  archivePrefix = {arXiv},
  primaryClass = {cs.LG}
}
"#,
    )
    .unwrap();

    let bin = env!("CARGO_BIN_EXE_quillore");

    // Import BibTeX
    let imp = Command::new(bin)
        .args([
            "--vault",
            vault_dir.to_str().unwrap(),
            "--json",
            "import",
            "bibtex",
            bib_in.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        imp.status.success(),
        "import failed: {}",
        String::from_utf8_lossy(&imp.stderr)
    );
    let rep: serde_json::Value = serde_json::from_slice(&imp.stdout).unwrap();
    assert_eq!(rep["imported"].as_u64().unwrap(), 2);
    assert_eq!(rep["skippedDuplicates"].as_u64().unwrap(), 0);

    // Re-importing the same file skips both duplicates
    let imp2 = Command::new(bin)
        .args([
            "--vault",
            vault_dir.to_str().unwrap(),
            "--json",
            "import",
            "bibtex",
            bib_in.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(imp2.status.success());
    let rep2: serde_json::Value = serde_json::from_slice(&imp2.stdout).unwrap();
    assert_eq!(rep2["imported"].as_u64().unwrap(), 0);
    assert_eq!(rep2["skippedDuplicates"].as_u64().unwrap(), 2);

    // Export BibTeX
    let exp = Command::new(bin)
        .args([
            "--vault",
            vault_dir.to_str().unwrap(),
            "export",
            "bibtex",
            "--output",
            bib_out.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        exp.status.success(),
        "export failed: {}",
        String::from_utf8_lossy(&exp.stderr)
    );
    let exported = fs::read_to_string(&bib_out).unwrap();
    assert!(exported.contains("@inproceedings{Wang2021Tent,"));
    assert!(exported.contains("author = {Wang, Dequan and Shelhamer, Evan},"));
    assert!(exported.contains("@misc{Zhang2022Memo,"));
    assert!(exported.contains(r"title = {{MEMO: Test Time Robustness via Adaptation \& Augmentation\_v2}},"));
    assert!(exported.contains("archivePrefix = {arXiv},"));
    assert!(exported.contains("primaryClass = {cs.LG}"));
}
