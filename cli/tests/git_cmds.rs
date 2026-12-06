//! status · commit · sync · config vault · 도움말 종료 코드 (네트워크 없음, 로컬 bare 원격)
use std::path::Path;
use std::process::Command;

fn leaf(cfg: &Path, cwd: &Path, envs: &[(&str, &str)], args: &[&str]) -> (i32, String) {
    let mut c = Command::new(env!("CARGO_BIN_EXE_leaf"));
    c.args(args)
        .current_dir(cwd)
        .env("LEAF_CONFIG_DIR", cfg)
        .env("LEAF_TOKEN_STORE", "file")
        .env_remove("LEAF_VAULT")
        .env_remove("LEAF_GIT_TOKEN")
        .env_remove("LEAF_AUTHOR_NAME")
        .env_remove("LEAF_AUTHOR_EMAIL");
    for (k, v) in envs {
        c.env(k, v);
    }
    let out = c.output().unwrap();
    (out.status.code().unwrap_or(-1), format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr)))
}

#[test]
fn status_commit_sync() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    let origin = tmp.path().join("origin.git");
    // 원격 HEAD 를 main 으로 (기본값 master 면 나중 clone 이 빈 저장소처럼 보인다)
    git2::Repository::init_bare(&origin).unwrap().set_head("refs/heads/main").unwrap();
    let a = tmp.path().join("a");
    leaf_core::git::clone(origin.to_str().unwrap(), &a, None).unwrap();
    std::fs::create_dir_all(a.join("notes")).unwrap();
    std::fs::write(a.join("index.md"), "# home\n").unwrap();
    std::fs::write(a.join("notes/one.md"), "1\n").unwrap();
    let a_s = a.to_str().unwrap();

    let (code, out) = leaf(&cfg, tmp.path(), &[], &["-C", a_s, "status"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("변경    2개") && out.contains("? index.md") && out.contains("? notes/one.md"), "{out}");

    // 경로만 커밋 (볼트 안에서 상대경로)
    let (code, out) = leaf(&cfg, &a.join("notes"), &[("LEAF_AUTHOR_NAME", "테스터"), ("LEAF_AUTHOR_EMAIL", "t@example.com")], &["-C", a_s, "commit", "-m", "첫 노트", "one.md"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("\"첫 노트\"") && out.contains("남은 변경 1개"), "{out}");
    let repo = git2::Repository::open(&a).unwrap();
    let head = repo.head().unwrap().peel_to_commit().unwrap();
    assert_eq!(head.author().name(), Some("테스터"));

    let (code, out) = leaf(&cfg, tmp.path(), &[], &["-C", a_s, "commit", "-m", "x", "notes"]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("커밋할 변경이 없습니다"), "{out}");
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["-C", a_s, "commit"]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("사용법: leaf commit"), "{out}");

    // 기본 볼트: config vault → -C 없이
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["config", "vault", a_s]);
    assert_eq!(code, 0, "{out}");
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["sync", "-m", "나머지"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("커밋") && out.contains("보냄   커밋 2개"), "{out}");
    let (_, out) = leaf(&cfg, tmp.path(), &[], &["status"]);
    assert!(out.contains("변경    없음") && out.contains("원격과 같음") && out.contains("브랜치  main"), "{out}");
    let (_, out) = leaf(&cfg, tmp.path(), &[], &["sync"]);
    assert!(out.contains("이미 최신입니다"), "{out}");

    // LEAF_VAULT 가 설정보다 먼저, -C 가 그보다 먼저
    let empty = tmp.path().join("empty");
    std::fs::create_dir(&empty).unwrap();
    let (code, out) = leaf(&cfg, tmp.path(), &[("LEAF_VAULT", empty.to_str().unwrap())], &["status"]);
    assert_eq!(code, 1);
    assert!(out.contains("git 저장소가 아닙니다"), "{out}");
    let (code, _) = leaf(&cfg, tmp.path(), &[("LEAF_VAULT", empty.to_str().unwrap())], &["-C", a_s, "status"]);
    assert_eq!(code, 0);

    // 다른 클론에서 받기
    let b = tmp.path().join("b");
    leaf_core::git::clone(origin.to_str().unwrap(), &b, None).unwrap();
    std::fs::write(b.join("index.md"), "# home v2\n").unwrap();
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["-C", b.to_str().unwrap(), "sync"]);
    assert_eq!(code, 0, "{out}");
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["pull"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("받았습니다"), "{out}");
    assert_eq!(std::fs::read_to_string(a.join("index.md")).unwrap(), "# home v2\n");
}

#[test]
fn 도움말과_자동완성() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    for args in [&["--help"][..], &["-h"], &["help"], &["help", "sync"], &["read", "--help"], &["update", "-h"], &["commit", "-h"]] {
        let (code, out) = leaf(&cfg, tmp.path(), &[], args);
        assert_eq!(code, 0, "{args:?}: {out}");
        assert!(out.contains("사용법"), "{args:?}: {out}");
    }
    let (code, _) = leaf(&cfg, tmp.path(), &[], &[]);
    assert_eq!(code, 2);
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["없는명령"]);
    assert_eq!(code, 1);
    assert!(out.contains("알 수 없는 명령"), "{out}");

    let (code, out) = leaf(&cfg, tmp.path(), &[], &["completions", "bash"]);
    assert!(code == 0 && out.contains("complete -F _leaf leaf"), "{out}");
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["completions", "zsh"]);
    assert!(code == 0 && out.contains("compdef _leaf leaf"), "{out}");
    let sample = concat!(env!("CARGO_MANIFEST_DIR"), "/../shared/samples/llm-wiki");
    let (code, out) = leaf(&cfg, tmp.path(), &[], &["-C", sample, "__complete", "docs"]);
    assert!(code == 0 && out.lines().any(|l| l == "wiki/index.md"), "{out}");
}

#[test]
fn read_파이프면_원문() {
    let tmp = tempfile::tempdir().unwrap();
    let sample = concat!(env!("CARGO_MANIFEST_DIR"), "/../shared/samples/llm-wiki");
    let (code, out) = leaf(&tmp.path().join("cfg"), tmp.path(), &[], &["-C", sample, "read", "index"]);
    assert_eq!(code, 0);
    assert!(out.starts_with("---\n") && !out.contains('\x1b'), "{out}");
}
