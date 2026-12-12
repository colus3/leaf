//! `leaf new` / `leaf mkdir` (core vault::create_document / create_folder 를 부른다)
use std::path::Path;
use std::process::Command;

fn leaf(cfg: &Path, cwd: &Path, args: &[&str]) -> (i32, String, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_leaf"))
        .args(args)
        .current_dir(cwd)
        .env("LEAF_CONFIG_DIR", cfg)
        .env("LEAF_NO_UPDATE_CHECK", "1")
        .env("EDITOR", "false")
        .env_remove("VISUAL")
        .env_remove("LEAF_VAULT")
        .output()
        .unwrap();
    (out.status.code().unwrap_or(-1), String::from_utf8_lossy(&out.stdout).to_string(), String::from_utf8_lossy(&out.stderr).to_string())
}

#[test]
fn new_와_mkdir() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    let v = tmp.path().join("v");
    std::fs::create_dir_all(v.join("notes")).unwrap();
    std::fs::write(v.join("index.md"), "# 홈\n").unwrap();
    let vs = v.to_str().unwrap();
    let outside = tmp.path();

    // 이름만: 볼트 밖에서 실행하면 볼트 루트
    let (code, out, err) = leaf(&cfg, outside, &["-C", vs, "new", " 메모 "]);
    assert_eq!((code, out.as_str()), (0, "메모.md\n"), "{err}");
    assert_eq!(std::fs::read_to_string(v.join("메모.md")).unwrap(), "# 메모\n\n");

    // 경로, --dir, 다른 확장자는 .md 를 붙인다
    let (code, out, err) = leaf(&cfg, outside, &["-C", vs, "new", "notes/회의"]);
    assert_eq!((code, out.as_str()), (0, "notes/회의.md\n"), "{err}");
    let (code, out, err) = leaf(&cfg, outside, &["-C", vs, "new", "--dir", "notes", "a.txt"]);
    assert_eq!((code, out.as_str()), (0, "notes/a.txt.md\n"), "{err}");
    let (code, out, _) = leaf(&cfg, outside, &["-C", vs, "new", "/루트"]);
    assert_eq!((code, out.as_str()), (0, "루트.md\n"));

    // 볼트 안 폴더에서 실행하면 그 폴더
    let (code, out, err) = leaf(&cfg, &v.join("notes"), &["-C", vs, "new", "여기"]);
    assert_eq!((code, out.as_str()), (0, "notes/여기.md\n"), "{err}");

    // 거절: 중복(대소문자 무시), 없는 폴더, 쓸 수 없는 이름, .git
    let (code, _, err) = leaf(&cfg, outside, &["-C", vs, "new", "INDEX"]);
    assert_eq!(code, 1);
    assert!(err.contains("이미 있음"), "{err}");
    let (code, _, err) = leaf(&cfg, outside, &["-C", vs, "new", "없음/x"]);
    assert_eq!(code, 1, "{err}");
    let (code, _, _) = leaf(&cfg, outside, &["-C", vs, "new", "a:b"]);
    assert_eq!(code, 1);
    let (code, _, _) = leaf(&cfg, outside, &["-C", vs, "new", "--dir", ".git", "x"]);
    assert_eq!(code, 1);
    let (code, _, _) = leaf(&cfg, outside, &["-C", vs, "new"]);
    assert_eq!(code, 1);
    let (code, _, _) = leaf(&cfg, outside, &["-C", vs, "new", "--bogus", "x"]);
    assert_eq!(code, 1);

    // --edit: 터미널이 아니면 편집기를 열지 않고 성공
    let (code, out, err) = leaf(&cfg, outside, &["-C", vs, "new", "--edit", "편집"]);
    assert_eq!((code, out.as_str()), (0, "편집.md\n"), "{err}");
    assert!(err.contains("터미널이 아니어서"), "{err}");

    // mkdir
    let (code, out, err) = leaf(&cfg, outside, &["-C", vs, "mkdir", "notes/archive/"]);
    assert_eq!((code, out.as_str()), (0, "notes/archive/\n"), "{err}");
    assert!(v.join("notes/archive").is_dir());
    let (code, _, _) = leaf(&cfg, outside, &["-C", vs, "mkdir", "Notes"]);
    assert_eq!(code, 1);
    let (code, _, _) = leaf(&cfg, outside, &["-C", vs, "mkdir", "x/y"]);
    assert_eq!(code, 1);

    // 자동완성: 폴더만
    let (_, out, _) = leaf(&cfg, outside, &["-C", vs, "__complete", "dirs"]);
    assert_eq!(out, "notes/\nnotes/archive/\n");
    let (code, out, _) = leaf(&cfg, outside, &["help", "new"]);
    assert!(code == 0 && out.contains("leaf new"));
    let (_, out, _) = leaf(&cfg, outside, &["completions", "zsh"]);
    assert!(out.contains("mkdir") && out.contains("__complete dirs"));
}
