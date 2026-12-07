//! `leaf mv` (core vault::move_entry 를 부른다)
use std::process::Command;

fn leaf(cfg: &std::path::Path, args: &[&str]) -> (i32, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_leaf"))
        .args(args)
        .env("LEAF_CONFIG_DIR", cfg)
        .env("LEAF_NO_UPDATE_CHECK", "1")
        .env_remove("LEAF_VAULT")
        .output()
        .unwrap();
    (out.status.code().unwrap_or(-1), format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr)))
}

#[test]
fn mv_링크_갱신과_거절() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    let v = tmp.path().join("v");
    std::fs::create_dir_all(v.join("notes")).unwrap();
    std::fs::create_dir_all(v.join("archive")).unwrap();
    std::fs::write(v.join("index.md"), "[b](notes/b.md) [[notes/b]]\n").unwrap();
    std::fs::write(v.join("notes/b.md"), "[home](../index.md)\n").unwrap();
    let vs = v.to_str().unwrap();

    let (code, out) = leaf(&cfg, &["-C", vs, "mv", "--dry-run", "notes/b.md", "archive"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("문서 1개의 링크 2개 고칠 예정"), "{out}");
    assert!(v.join("notes/b.md").exists());

    let (code, out) = leaf(&cfg, &["-C", vs, "mv", "notes/b.md", "archive"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("notes/b.md → archive/b.md") && out.contains("index.md (2)"), "{out}");
    assert_eq!(std::fs::read_to_string(v.join("index.md")).unwrap(), "[b](archive/b.md) [[archive/b]]\n");

    // 루트로, 링크 갱신 없이
    let (code, out) = leaf(&cfg, &["-C", vs, "mv", "--no-link-update", "archive/b.md", "."]);
    assert_eq!(code, 0, "{out}");
    assert!(v.join("b.md").exists());
    assert_eq!(std::fs::read_to_string(v.join("index.md")).unwrap(), "[b](archive/b.md) [[archive/b]]\n");

    let (code, out) = leaf(&cfg, &["-C", vs, "mv", "archive", "archive"]);
    assert_eq!(code, 1, "{out}");
    let (code, _) = leaf(&cfg, &["-C", vs, "mv", "b.md"]);
    assert_eq!(code, 1);
}
