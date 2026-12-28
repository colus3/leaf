//! `leaf export` (core vault::write_markdown_export 를 부른다)
use std::path::Path;
use std::process::Command;

fn leaf(cfg: &Path, cwd: &Path, args: &[&str]) -> (i32, String, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_leaf"))
        .args(args)
        .current_dir(cwd)
        .env("LEAF_CONFIG_DIR", cfg)
        .env("LEAF_NO_UPDATE_CHECK", "1")
        .env_remove("LEAF_VAULT")
        .output()
        .unwrap();
    (out.status.code().unwrap_or(-1), String::from_utf8_lossy(&out.stdout).into_owned(), String::from_utf8_lossy(&out.stderr).into_owned())
}

#[test]
fn export_파일_폴더_표준출력() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    let v = tmp.path().join("v");
    let work = tmp.path().join("work");
    std::fs::create_dir_all(v.join("img")).unwrap();
    std::fs::create_dir_all(work.join("out")).unwrap();
    let src = "# 메모\n[[b|비]] ![[p.png]]\n";
    std::fs::write(v.join("메모.md"), src).unwrap();
    std::fs::write(v.join("b.md"), "").unwrap();
    std::fs::write(v.join("img/p.png"), "PNG").unwrap();
    let vs = v.to_str().unwrap();

    // 기본: 현재 폴더에 <이름>.md
    let (code, out, err) = leaf(&cfg, &work, &["-C", vs, "export", "메모"]);
    assert_eq!(code, 0, "{out}{err}");
    assert!(out.contains("첨부  1개"), "{out}");
    assert_eq!(std::fs::read_to_string(work.join("메모.md")).unwrap(), "# 메모\n[비](<b.md>) ![p.png](<메모_files/p.png>)\n");
    assert_eq!(std::fs::read_to_string(work.join("메모_files/p.png")).unwrap(), "PNG");

    // 폴더
    let (code, _, err) = leaf(&cfg, &work, &["-C", vs, "export", "메모", "-o", "out"]);
    assert_eq!(code, 0, "{err}");
    assert!(work.join("out/메모.md").exists() && work.join("out/메모_files/p.png").exists());

    // 다른 이름
    let (code, _, err) = leaf(&cfg, &work, &["-C", vs, "export", "메모", "-o", "out/a.md"]);
    assert_eq!(code, 0, "{err}");
    assert!(std::fs::read_to_string(work.join("out/a.md")).unwrap().contains("<a_files/p.png>"));
    assert!(work.join("out/a_files/p.png").exists());

    // 표준 출력: 본문만, 첨부 경고
    let (code, out, err) = leaf(&cfg, &work, &["-C", vs, "export", "메모", "-o", "-"]);
    assert_eq!(code, 0, "{err}");
    assert!(out.starts_with("# 메모\n[비](<b.md>)"), "{out}");
    assert!(err.contains("경고"), "{err}");

    // 원본 자신에는 쓰지 않는다
    let (code, _, err) = leaf(&cfg, &v, &["-C", vs, "export", "메모"]);
    assert_ne!(code, 0);
    assert!(err.contains("원본"), "{err}");
    assert_eq!(std::fs::read_to_string(v.join("메모.md")).unwrap(), src);

    // 없는 문서, 도움말
    let (code, _, _) = leaf(&cfg, &work, &["-C", vs, "export", "없음"]);
    assert_ne!(code, 0);
    let (code, out, _) = leaf(&cfg, &work, &["help", "export"]);
    assert_eq!(code, 0);
    assert!(out.contains("leaf export"), "{out}");
    let (_, out, _) = leaf(&cfg, &work, &["completions", "zsh"]);
    assert!(out.contains("export)"), "{out}");
}
