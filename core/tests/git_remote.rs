//! clone 진행 콜백, fetch, check_remote (로컬 bare 저장소로 네트워크 없이)
use leaf_core::{git, CloneProgress, ErrorKind};

/// 로컬 경로 → `file://` URL. Windows 는 `file:///C:/...` (구분자 `/`)여야 libgit2 가 받는다.
fn file_url(p: &std::path::Path) -> String {
    let s = p.display().to_string().replace('\\', "/");
    if s.starts_with('/') { format!("file://{s}") } else { format!("file:///{s}") }
}

fn origin_with_commit() -> (tempfile::TempDir, String) {
    let tmp = tempfile::tempdir().unwrap();
    let origin = tmp.path().join("origin.git");
    git2::Repository::init_bare(&origin).unwrap().set_head("refs/heads/main").unwrap();
    let url = file_url(&origin);
    let a = tmp.path().join("a");
    git::clone(&url, &a, None).unwrap();
    for i in 0..20 {
        std::fs::write(a.join(format!("doc{i}.md")), format!("# 문서 {i}\n")).unwrap();
    }
    git::commit_all(&a, "init", Some(("t", "t@t"))).unwrap();
    git::push(&a, None).unwrap();
    (tmp, url)
}

#[test]
fn clone_진행_단계() {
    let (tmp, url) = origin_with_commit();
    let mut seen = Vec::new();
    git::clone_with_progress(&url, tmp.path().join("b"), None, &mut |p| {
        seen.push(p);
        true
    })
    .unwrap();
    assert!(tmp.path().join("b/doc0.md").exists());
    assert!(seen.iter().any(|p| matches!(p, CloneProgress::Receiving { total_objects, .. } if *total_objects > 0)), "{seen:?}");
    assert!(seen.iter().any(|p| matches!(p, CloneProgress::Checkout { total, .. } if *total > 0)), "{seen:?}");
    // 직렬화 형태: {"stage":"receiving", ...}
    let j = serde_json::to_string(&CloneProgress::Checkout { done: 1, total: 2 }).unwrap();
    assert_eq!(j, r#"{"stage":"checkout","done":1,"total":2}"#);
}

#[test]
fn clone_취소() {
    let (tmp, url) = origin_with_commit();
    let dest = tmp.path().join("c");
    let e = git::clone_with_progress(&url, &dest, None, &mut |_| false).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Denied, "{e:?}");
    assert!(!dest.join(".git").exists());
}

#[test]
fn fetch_와_check_remote() {
    let (tmp, url) = origin_with_commit();
    let a = tmp.path().join("a");
    git::fetch(&a, None).unwrap();
    let r = git::check_remote(&url, None).unwrap();
    assert!(!r.empty);
    assert_eq!(r.default_branch.as_deref(), Some("main"));
    // 빈 저장소
    let empty = tmp.path().join("empty.git");
    git2::Repository::init_bare(&empty).unwrap();
    let r = git::check_remote(&file_url(&empty), None).unwrap();
    assert!(r.empty && r.default_branch.is_none(), "{r:?}");
    // 없는 저장소
    let missing = file_url(&tmp.path().join("nope.git"));
    assert!(git::check_remote(&missing, None).is_err());
    // 원격 주소를 없는 곳으로 바꾸면 fetch 실패
    git::set_remote_url(&a, &missing).unwrap();
    assert!(git::fetch(&a, None).is_err());
}
