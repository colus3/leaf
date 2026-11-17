use leaf_core::{git, ErrorKind, FileKind, Vault};
use std::path::PathBuf;

fn sample() -> Vault {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../shared/samples/llm-wiki");
    Vault::open(p).unwrap()
}

#[test]
fn 트리와_홈() {
    let v = sample();
    assert_eq!(v.home().as_deref(), Some("wiki/index.md"));
    assert!(v.files().iter().any(|f| f.path == "raw/paper.pdf" && f.kind == FileKind::Pdf));
    assert!(v.files().iter().any(|f| f.kind == FileKind::Html));
}

#[test]
fn 위키링크_해석() {
    let v = sample();
    assert_eq!(v.resolve_wikilink("transformer").as_deref(), Some("wiki/concepts/Transformer.md"));
    assert_eq!(v.resolve_wikilink("Attention#Scaled Dot-Product").as_deref(), Some("wiki/concepts/Attention.md"));
    assert_eq!(v.resolve_wikilink("paper.pdf").as_deref(), Some("raw/paper.pdf"));
    assert!(v.resolve_wikilink("없는 문서").is_none());
    let links = v.outgoing_links("wiki/index.md").unwrap();
    let a = links.iter().find(|l| l.target == "Attention").unwrap();
    assert_eq!(a.heading.as_deref(), Some("Scaled Dot-Product"));
    assert!(a.alias.is_some());
    assert!(links.iter().any(|l| l.embed && l.resolved.as_deref() == Some("assets/leaf.svg")));
    assert!(links.iter().any(|l| l.target == "없는 문서" && l.resolved.is_none()));
}

#[test]
fn 백링크와_검색() {
    let v = sample();
    let bl = v.backlinks("wiki/concepts/Transformer.md");
    assert!(bl.iter().any(|b| b.source == "wiki/index.md"));
    let hits = v.search("transformer", 20);
    assert!(hits.iter().any(|h| h.name_match));
    assert!(hits.iter().any(|h| !h.name_match && h.line > 0));
    assert!(v.abs_path("../etc/passwd").is_err());
}

#[test]
fn git_commit_status_pull_충돌() {
    let tmp = tempfile::tempdir().unwrap();
    let origin = tmp.path().join("origin.git");
    git2::Repository::init_bare(&origin).unwrap();
    let url = origin.to_str().unwrap();

    let a = tmp.path().join("a");
    git2::Repository::clone(url, &a).unwrap();
    std::fs::write(a.join("x.md"), "# hi\n").unwrap();
    assert_eq!(git::status(&a).unwrap().entries.len(), 1);
    git::commit_all(&a, "첫 커밋", Some(("t", "t@t"))).unwrap();
    assert_eq!(git::commit_all(&a, "또", Some(("t", "t@t"))).unwrap_err().kind, ErrorKind::NothingToCommit);
    git::push(&a, None).unwrap();

    let b = tmp.path().join("b");
    git::clone(url, &b, None).unwrap();
    assert!(b.join("x.md").exists());
    assert_eq!(git::pull(&b, None).unwrap(), git::PullOutcome::UpToDate);

    std::fs::write(a.join("x.md"), "# v2\n").unwrap();
    git::commit_all(&a, "v2", Some(("t", "t@t"))).unwrap();
    git::push(&a, None).unwrap();
    assert_eq!(git::pull(&b, None).unwrap(), git::PullOutcome::FastForwarded);
    assert_eq!(std::fs::read_to_string(b.join("x.md")).unwrap(), "# v2\n");

    // 갈라짐: b 가 로컬 커밋, a 가 또 push
    std::fs::write(b.join("y.md"), "b\n").unwrap();
    git::commit_all(&b, "b", Some(("t", "t@t"))).unwrap();
    std::fs::write(a.join("z.md"), "a\n").unwrap();
    git::commit_all(&a, "a", Some(("t", "t@t"))).unwrap();
    git::push(&a, None).unwrap();
    assert_eq!(git::pull(&b, None).unwrap(), git::PullOutcome::Merged);
    assert!(b.join("y.md").exists() && b.join("z.md").exists());
    assert!(git::status(&b).unwrap().entries.is_empty());
    git::push(&b, None).unwrap();
}

/// origin 과 두 작업 폴더(a, b)를 만들고 x.md/y.md 를 커밋·push 해 둔 상태
fn two_clones() -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
    let tmp = tempfile::tempdir().unwrap();
    let origin = tmp.path().join("origin.git");
    git2::Repository::init_bare(&origin).unwrap();
    let url = origin.to_str().unwrap().to_string();
    let a = tmp.path().join("a");
    git2::Repository::clone(&url, &a).unwrap();
    std::fs::write(a.join("x.md"), "1\n2\n3\n").unwrap();
    std::fs::write(a.join("y.md"), "y\n").unwrap();
    git::commit_all(&a, "init", Some(("t", "t@t"))).unwrap();
    git::push(&a, None).unwrap();
    let b = tmp.path().join("b");
    git::clone(&url, &b, None).unwrap();
    (tmp, a, b)
}

fn commit_push(dir: &std::path::Path, file: &str, content: &str) {
    std::fs::write(dir.join(file), content).unwrap();
    git::commit_all(dir, "c", Some(("t", "t@t"))).unwrap();
    git::push(dir, None).unwrap();
}

#[test]
fn pull_같은_파일_다른_곳_수정은_자동_병합() {
    let (_t, a, b) = two_clones();
    commit_push(&a, "x.md", "1\n2\n3\nA\n");
    std::fs::write(b.join("x.md"), "B\n1\n2\n3\n").unwrap();
    git::commit_all(&b, "b", Some(("t", "t@t"))).unwrap();
    assert_eq!(git::pull(&b, None).unwrap(), git::PullOutcome::Merged);
    assert_eq!(std::fs::read_to_string(b.join("x.md")).unwrap(), "B\n1\n2\n3\nA\n");
    let repo = git2::Repository::open(&b).unwrap();
    let head = repo.head().unwrap().peel_to_commit().unwrap();
    assert_eq!(head.parent_count(), 2);
    assert!(head.message().unwrap().starts_with("Merge remote-tracking branch 'origin/"));
}

#[test]
fn pull_충돌은_목록을_주고_작업트리를_그대로_둔다() {
    let (_t, a, b) = two_clones();
    commit_push(&a, "x.md", "A\n2\n3\n");
    std::fs::write(b.join("x.md"), "B\n2\n3\n").unwrap();
    git::commit_all(&b, "b", Some(("t", "t@t"))).unwrap();
    let before = git2::Repository::open(&b).unwrap().head().unwrap().target().unwrap();
    let e = git::pull(&b, None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Conflict);
    assert_eq!(e.files, vec!["x.md".to_string()]);
    assert_eq!(std::fs::read_to_string(b.join("x.md")).unwrap(), "B\n2\n3\n");
    assert_eq!(git2::Repository::open(&b).unwrap().head().unwrap().target().unwrap(), before);
    assert!(git::status(&b).unwrap().entries.is_empty());
}

#[test]
fn pull_로컬_변경이_겹치면_에러_안_겹치면_통과() {
    let (_t, a, b) = two_clones();
    commit_push(&a, "x.md", "1\n2\n3\nA\n");
    // 겹침 (fast-forward)
    std::fs::write(b.join("x.md"), "dirty\n").unwrap();
    let e = git::pull(&b, None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::LocalChanges);
    assert_eq!(e.files, vec!["x.md".to_string()]);
    assert_eq!(std::fs::read_to_string(b.join("x.md")).unwrap(), "dirty\n");
    // 안 겹침: y.md 만 로컬 수정 -> fast-forward 가능
    std::fs::write(b.join("x.md"), "1\n2\n3\n").unwrap();
    std::fs::write(b.join("y.md"), "local\n").unwrap();
    assert_eq!(git::pull(&b, None).unwrap(), git::PullOutcome::FastForwarded);
    assert_eq!(std::fs::read_to_string(b.join("y.md")).unwrap(), "local\n");
}

#[test]
fn pull_갈라진_상태에서도_로컬_변경_겹침은_에러() {
    let (_t, a, b) = two_clones();
    commit_push(&a, "x.md", "1\n2\n3\nA\n");
    std::fs::write(b.join("z.md"), "z\n").unwrap();
    git::commit_all(&b, "b", Some(("t", "t@t"))).unwrap();
    std::fs::write(b.join("x.md"), "dirty\n").unwrap();
    let e = git::pull(&b, None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::LocalChanges);
    assert_eq!(e.files, vec!["x.md".to_string()]);
}

fn mk(files: &[(&str, &str)]) -> (tempfile::TempDir, Vault) {
    let d = tempfile::tempdir().unwrap();
    for (p, c) in files {
        let f = d.path().join(p);
        std::fs::create_dir_all(f.parent().unwrap()).unwrap();
        std::fs::write(f, c).unwrap();
    }
    let v = Vault::open(d.path()).unwrap();
    (d, v)
}

#[test]
fn 해석_규칙_중복과_경로와_대소문자() {
    let (_d, v) = mk(&[
        ("a/Note.md", ""), ("Note.md", ""), ("z/deep/Note.md", ""),
        ("wiki/concepts/어텐션.md", ""), ("r/report.html", ""), ("img/Pic.PNG", ""),
    ]);
    // 같은 이름: 루트에 가까운 쪽
    assert_eq!(v.resolve_wikilink("note").as_deref(), Some("Note.md"));
    assert_eq!(v.resolve_wikilink("a/note").as_deref(), Some("a/Note.md"));
    // 경로 접미사, 앞의 ./ 와 /
    assert_eq!(v.resolve_wikilink("deep/Note").as_deref(), Some("z/deep/Note.md"));
    assert_eq!(v.resolve_wikilink("/a/Note.md").as_deref(), Some("a/Note.md"));
    assert_eq!(v.resolve_wikilink("  CONCEPTS/어텐션 ").as_deref(), Some("wiki/concepts/어텐션.md"));
    // NFD 로 입력해도 매칭
    assert_eq!(v.resolve_wikilink("어텐션".chars().flat_map(|c| unicode_nfd(c)).collect::<String>().as_str()).as_deref(), Some("wiki/concepts/어텐션.md"));
    // md 가 아니면 확장자 필요
    assert!(v.resolve_wikilink("report").is_none());
    assert_eq!(v.resolve_wikilink("Report.HTML").as_deref(), Some("r/report.html"));
    assert_eq!(v.resolve_wikilink("pic.png").as_deref(), Some("img/Pic.PNG"));
}

fn unicode_nfd(c: char) -> Vec<char> {
    // 한글 음절 → 조합형 자모 (테스트용 최소 구현)
    let n = c as u32;
    if !(0xAC00..=0xD7A3).contains(&n) {
        return vec![c];
    }
    let s = n - 0xAC00;
    let mut v = vec![char::from_u32(0x1100 + s / 588).unwrap(), char::from_u32(0x1161 + (s % 588) / 28).unwrap()];
    if s % 28 != 0 {
        v.push(char::from_u32(0x11A7 + s % 28).unwrap());
    }
    v
}

#[test]
fn 상대_markdown_링크_백링크() {
    let (_d, v) = mk(&[
        ("docs/a.md", "see [x](../b.md#h) and [[b]] and `[c](../c.md)`\n```\n[d](../d.md)\n```\n[e](/%EC%A0%9C%EB%AA%A9.md) [ext](https://x.y/b.md)"),
        ("b.md", ""), ("c.md", ""), ("d.md", ""), ("제목.md", ""),
    ]);
    let b = v.backlinks("b.md");
    assert_eq!(b.len(), 1, "같은 문서의 중복 링크는 하나로");
    assert_eq!(b[0].source, "docs/a.md");
    assert!(v.backlinks("c.md").is_empty(), "인라인 코드는 무시");
    assert!(v.backlinks("d.md").is_empty(), "코드 블록은 무시");
    assert_eq!(v.backlinks("제목.md").len(), 1);
    assert_eq!(v.resolve_relative_link("docs/a.md", "../b").as_deref(), Some("b.md"));
    assert!(v.resolve_relative_link("docs/a.md", "../../x.md").is_none());
}

#[test]
fn 제목_추출() {
    use leaf_core::extract_title as t;
    assert_eq!(t("---\ntitle: \"제목\"\n---\n# 다른\n").as_deref(), Some("제목"));
    assert_eq!(t("---\ntags: [a]\n---\n\n# 본문 제목 #\n").as_deref(), Some("본문 제목"));
    assert_eq!(t("```\n# 코드\n```\n# 진짜\n").as_deref(), Some("진짜"));
    assert_eq!(t("    # 들여쓴 코드\n## h2\n"), None);
    assert_eq!(t("본문만\n"), None);
    assert_eq!(t("# 제목\n---\ntitle: x\n---\n").as_deref(), Some("제목"));
    let v = sample();
    assert!(v.titles().len() >= 2);
    assert!(v.search("transformer", 20).iter().any(|h| h.title.is_some()));
}

#[test]
fn 파일_삭제와_이름바꾸기() {
    let (d, mut v) = mk(&[("a.md", "x"), ("dir/b.md", "y")]);
    assert!(v.delete_file("../a.md").is_err());
    assert!(v.delete_file("").is_err());
    assert!(v.delete_file("dir").is_err(), "폴더는 거부");
    assert!(v.delete_file("없음.md").is_err());
    v.delete_file("a.md").unwrap();
    assert!(!d.path().join("a.md").exists());
    assert!(v.rename("dir/b.md", "../c.md").is_err());
    assert!(v.rename("dir/b.md", "dir/b.md").is_err(), "대상이 있으면 거부");
    v.rename("dir/b.md", "new/dir/c.md").unwrap();
    v.refresh().unwrap();
    assert_eq!(v.resolve_wikilink("c").as_deref(), Some("new/dir/c.md"));
    assert!(v.resolve_wikilink("a").is_none());
}

#[test]
fn git_오류_구분() {
    use git2::{Error, ErrorClass as C, ErrorCode as K};
    let kind = |e: Error| leaf_core::LeafError::from(e).kind;
    assert_eq!(kind(Error::new(K::Auth, C::Http, "authentication required")), ErrorKind::Auth);
    assert_eq!(kind(Error::new(K::GenericError, C::Http, "unexpected http status code: 403")), ErrorKind::Auth);
    assert_eq!(kind(Error::new(K::GenericError, C::Http, "unexpected http status code: 401")), ErrorKind::Auth);
    assert_eq!(kind(Error::new(K::GenericError, C::Net, "failed to resolve address for github.com")), ErrorKind::Network);
    assert_eq!(kind(Error::new(K::GenericError, C::Os, "failed to connect to host: Connection refused")), ErrorKind::Network);
    assert_eq!(kind(Error::new(K::GenericError, C::Http, "unexpected http status code: 404")), ErrorKind::Git);
    assert_eq!(kind(Error::new(K::NotFound, C::Reference, "reference not found")), ErrorKind::Git);

    // 실제 연결 거부 (닫힌 포트)
    let tmp = tempfile::tempdir().unwrap();
    let e = git::clone("http://127.0.0.1:1/x.git", tmp.path().join("c"), None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Network, "{e}");
}
