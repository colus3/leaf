//! 실제 원격(GitHub HTTPS + PAT) 통합 테스트. 기본은 건너뛴다.
//! 실행: LEAF_TEST_REMOTE=<url> LEAF_TEST_USER=<이름> LEAF_TEST_TOKEN=<PAT> \
//!       cargo test -p leaf-core --test remote -- --ignored --nocapture
//! 원격 main 에 `leaf-test/` 아래 파일만 커밋한다. 토큰은 환경변수로만 받고 출력하지 않는다.

use leaf_core::{git, Credentials, ErrorKind};
use std::path::Path;
use std::time::Instant;

const AUTHOR: (&str, &str) = ("Leaf Test", "leaf-test@example.invalid");

fn step<T>(name: &str, f: impl FnOnce() -> T) -> T {
    let t = Instant::now();
    let r = f();
    println!("[ok] {name} ({:.1}s)", t.elapsed().as_secs_f32());
    r
}

/// 병합 커밋이 사용자의 git config 를 쓰지 않도록 저장소 로컬 설정을 둔다.
fn set_identity(dir: &Path) {
    let repo = git2::Repository::open(dir).unwrap();
    let mut cfg = repo.config().unwrap();
    cfg.set_str("user.name", AUTHOR.0).unwrap();
    cfg.set_str("user.email", AUTHOR.1).unwrap();
}

fn write(dir: &Path, rel: &str, content: &str) {
    let p = dir.join(rel);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, content).unwrap();
}

fn commit(dir: &Path, msg: &str) {
    git::commit_all(dir, &format!("leaf-test: {msg}"), Some(AUTHOR)).unwrap();
}

#[test]
#[ignore]
fn 실제_원격_시나리오() {
    let (Ok(url), Ok(user), Ok(token)) =
        (std::env::var("LEAF_TEST_REMOTE"), std::env::var("LEAF_TEST_USER"), std::env::var("LEAF_TEST_TOKEN"))
    else {
        println!("LEAF_TEST_* 환경변수가 없어 건너뜀");
        return;
    };
    let cred = Credentials { username: user.clone(), token };
    let c = Some(&cred);
    let run = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let tmp = tempfile::tempdir().unwrap();
    let (a, b) = (tmp.path().join("a"), tmp.path().join("b"));

    step("A clone", || git::clone(&url, &a, c).unwrap());
    set_identity(&a);

    step("A 수정 + commit + push", || {
        write(&a, &format!("leaf-test/{run}/base.md"), "base\n");
        write(&a, &format!("leaf-test/{run}/conflict.txt"), "base line\n");
        write(&a, &format!("leaf-test/{run}/a.txt"), "a0\n");
        write(&a, &format!("leaf-test/{run}/b.txt"), "b0\n");
        commit(&a, "A 초기 파일");
        git::push(&a, c).unwrap();
    });

    step("B clone 후 수정이 보임", || {
        git::clone(&url, &b, c).unwrap();
        set_identity(&b);
        assert!(b.join(format!("leaf-test/{run}/base.md")).exists());
    });

    step("서로 다른 파일 수정 -> A pull Merged -> A push", || {
        write(&b, &format!("leaf-test/{run}/b.txt"), "b1\n");
        commit(&b, "B 수정");
        git::push(&b, c).unwrap();
        write(&a, &format!("leaf-test/{run}/a.txt"), "a1\n");
        commit(&a, "A 수정");
        assert_eq!(git::pull(&a, c).unwrap(), git::PullOutcome::Merged);
        assert_eq!(std::fs::read_to_string(a.join(format!("leaf-test/{run}/b.txt"))).unwrap(), "b1\n");
        git::push(&a, c).unwrap();
    });

    step("같은 줄 수정 -> A pull Conflict, 작업 트리 유지, push 안 함", || {
        assert_eq!(git::pull(&b, c).unwrap(), git::PullOutcome::FastForwarded);
        let conflict = format!("leaf-test/{run}/conflict.txt");
        write(&b, &conflict, "from B\n");
        commit(&b, "B 충돌 줄");
        git::push(&b, c).unwrap();
        write(&a, &conflict, "from A\n");
        commit(&a, "A 충돌 줄 (push 안 함)");
        let e = git::pull(&a, c).unwrap_err();
        assert_eq!(e.kind, ErrorKind::Conflict, "{e}");
        assert_eq!(e.files, vec![conflict.clone()]);
        assert_eq!(std::fs::read_to_string(a.join(&conflict)).unwrap(), "from A\n");
        assert!(git::status(&a).unwrap().entries.is_empty());
    });

    step("잘못된 토큰 -> Auth", || {
        let bad = Credentials { username: user, token: "ghp_invalid_token_for_test".into() };
        let e = git::pull(&a, Some(&bad)).unwrap_err();
        assert_eq!(e.kind, ErrorKind::Auth, "{e}");
        let e = git::clone(&url, tmp.path().join("bad"), Some(&bad)).unwrap_err();
        assert_eq!(e.kind, ErrorKind::Auth, "{e}");
    });

    step("없는 호스트 -> Network", || {
        let e = git::clone("https://nonexistent.invalid/x.git", tmp.path().join("n"), None).unwrap_err();
        assert_eq!(e.kind, ErrorKind::Network, "{e}");
    });
}

/// TLS(https) 동작 확인: 공개 저장소를 인증 없이 clone 한다. 토큰 불필요.
/// 실행: cargo test -p leaf-core --test remote -- --ignored https_공개_저장소_clone
#[test]
#[ignore]
fn https_공개_저장소_clone() {
    let tmp = tempfile::tempdir().unwrap();
    let dest = tmp.path().join("pub");
    step("공개 저장소 https clone", || {
        git::clone("https://github.com/libgit2/TestGitRepository.git", &dest, None).unwrap()
    });
    assert!(dest.join(".git").exists());
    assert!(git::status(&dest).unwrap().entries.is_empty());
    assert_eq!(git::pull(&dest, None).unwrap(), git::PullOutcome::UpToDate);
}
