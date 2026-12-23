//! 연결 명령 (네트워크 없이 되는 것만): 사내 git 토큰 연결 → 목록 → 해제, 연결 없이 로컬 저장소 등록.
use std::io::Write;
use std::process::{Command, Stdio};

/// 로컬 경로 → `file://` URL. Windows 는 `file:///C:/...` (구분자 `/`)여야 libgit2 가 받는다.
fn file_url(p: &std::path::Path) -> String {
    let s = p.display().to_string().replace('\\', "/");
    if s.starts_with('/') { format!("file://{s}") } else { format!("file:///{s}") }
}

fn leaf(cfg: &std::path::Path, cwd: &std::path::Path, args: &[&str], stdin: &str) -> (bool, String) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_leaf"))
        .args(args)
        .current_dir(cwd)
        .env("LEAF_CONFIG_DIR", cfg)
        .env("LEAF_TOKEN_STORE", "file")
        .env_remove("LEAF_GIT_TOKEN")
        .env_remove("LEAF_GITHUB_CLIENT_ID")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(stdin.as_bytes()).unwrap();
    let out = child.wait_with_output().unwrap();
    (out.status.success(), format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr)))
}

#[test]
fn 토큰_연결_목록_해제() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    let (ok, out) = leaf(&cfg, tmp.path(), &["connections"], "");
    assert!(ok && out.contains("연결 없음"), "{out}");

    let (ok, out) = leaf(&cfg, tmp.path(), &["connect", "git", "--host", "Git.Corp.Example", "--user", "me"], "s3cret\n");
    assert!(ok, "{out}");
    assert!(out.contains("연결됨: git.corp.example/me"), "{out}");
    let tokens = std::fs::read_to_string(cfg.join("tokens.json")).unwrap();
    assert!(tokens.contains("s3cret"));
    assert!(!std::fs::read_to_string(cfg.join("connections.json")).unwrap().contains("s3cret"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(cfg.join("tokens.json")).unwrap().permissions().mode() & 0o777, 0o600);
    }

    let (ok, out) = leaf(&cfg, tmp.path(), &["accounts"], "");
    assert!(ok && out.contains("git.corp.example/me  other · 토큰"), "{out}");

    let (ok, out) = leaf(&cfg, tmp.path(), &["logout", "me"], "");
    assert!(ok && out.contains("연결 해제"), "{out}");
    assert!(!cfg.join("tokens.json").exists());
}

#[test]
fn client_id_없으면_안내() {
    let tmp = tempfile::tempdir().unwrap();
    // github.com 은 내장 client_id 가 있어 실제 Device Flow 로 가므로, 내장 값이 없는 Enterprise 호스트로 확인한다
    let (ok, out) = leaf(&tmp.path().join("cfg"), tmp.path(), &["connect", "github", "--host", "ghe.example.com", "--no-browser"], "");
    assert!(!ok);
    assert!(out.contains("client_id") && out.contains("--token"), "{out}");
}

#[test]
fn 연결_없이_로컬_저장소_등록과_pull() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    // 원격 역할의 bare 저장소 (커밋 없음)
    git(tmp.path(), &["init", "-q", "--bare", "src.git"]);
    let url = file_url(&tmp.path().join("src.git"));
    let (ok, out) = leaf(&cfg, tmp.path(), &["repo", "add", &url, "mine"], "");
    assert!(ok, "{out}");
    assert!(tmp.path().join("mine/.git").exists());
    let (ok, out) = leaf(&cfg, tmp.path(), &["-C", "mine", "pull"], "");
    assert!(ok, "{out}");
    let (_, out) = leaf(&cfg, tmp.path(), &["connections"], "");
    assert!(out.contains("등록한 저장소") && out.contains("[연결 없음]"), "{out}");
    // owner/name 은 연결이 있어야 한다
    let (ok, out) = leaf(&cfg, tmp.path(), &["repo", "add", "me/wiki"], "");
    assert!(!ok && out.contains("URL"), "{out}");
}

#[test]
fn 빈_원격에_첫_push_와_거절_안내() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("cfg");
    git(tmp.path(), &["init", "-q", "--bare", "src.git"]);
    let url = file_url(&tmp.path().join("src.git"));
    let (ok, out) = leaf(&cfg, tmp.path(), &["repo", "add", &url, "a"], "");
    assert!(ok, "{out}");
    let a = tmp.path().join("a");
    std::fs::write(a.join("index.md"), "# 홈\n").unwrap();
    git(&a, &["add", "index.md"]);
    git(&a, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "첫 커밋"]);
    // 원격에 브랜치가 없는 첫 push
    let (ok, out) = leaf(&cfg, tmp.path(), &["-C", "a", "push"], "");
    assert!(ok && out.contains("push 완료"), "{out}");
    let (ok, _) = leaf(&cfg, tmp.path(), &["repo", "add", &url, "b"], "");
    assert!(ok);
    // a 가 먼저 push 하면 b 의 push 는 거절되고 pull 을 안내한다
    std::fs::write(a.join("log.md"), "a\n").unwrap();
    git(&a, &["add", "log.md"]);
    git(&a, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "a"]);
    assert!(leaf(&cfg, tmp.path(), &["-C", "a", "push"], "").0);
    let b = tmp.path().join("b");
    std::fs::write(b.join("note.md"), "b\n").unwrap();
    git(&b, &["add", "note.md"]);
    git(&b, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "b"]);
    let (ok, out) = leaf(&cfg, tmp.path(), &["-C", "b", "push"], "");
    assert!(!ok && out.contains("leaf pull"), "{out}");
}

fn git(dir: &std::path::Path, args: &[&str]) {
    assert!(Command::new("git").args(args).current_dir(dir).status().unwrap().success());
}
