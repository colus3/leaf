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

#[test]
fn 원격_url_정규화() {
    use git::normalize_remote_url as n;
    let want = "https://github.com/owner/repo.git";
    for u in [
        "git@github.com:owner/repo.git", "git@github.com:owner/repo", "ssh://git@github.com/owner/repo",
        "ssh://git@github.com:22/owner/repo.git", "github.com/owner/repo", "https://github.com/owner/repo",
        "https://github.com/owner/repo/", "https://github.com/owner/repo/tree/main", "https://github.com/owner/repo/blob/main/a.md?plain=1#L3",
        "http://github.com/owner/repo.git", "  https://www.github.com/owner/repo.git  ", "https://user:tok@github.com/owner/repo.git",
        "HTTPS://GitHub.com/owner/repo",
    ] {
        assert_eq!(n(u), want, "{u}");
    }
    // 다른 호스트: SSH 만 https 로
    assert_eq!(n("git@gitlab.com:group/sub/repo.git"), "https://gitlab.com/group/sub/repo.git");
    assert_eq!(n("ssh://git@bitbucket.org:2222/team/repo.git"), "https://bitbucket.org/team/repo.git");
    assert_eq!(n("https://gitlab.com/group/repo"), "https://gitlab.com/group/repo");
    assert_eq!(n("gitlab.com/group/repo"), "gitlab.com/group/repo");
    // 그대로 두는 값
    for u in ["/tmp/origin.git", "./origin.git", "file:///tmp/o.git", "file:///C:/o.git", "C:\\repo", "C:/repo/o.git", "\\\\server\\share\\o.git", "repos\\wiki.git", "", "https://github.com/owner", "not a url"] {
        assert_eq!(n(u), u.trim(), "{u}");
    }
}

#[test]
fn 호스팅_판별() {
    use leaf_core::ProviderKind;
    let p = git::provider_for_url("git@github.com:colus3/leaf-test-vault.git");
    assert_eq!(p.kind, ProviderKind::Github);
    assert_eq!((p.host.as_str(), p.owner.as_deref(), p.repo.as_deref()), ("github.com", Some("colus3"), Some("leaf-test-vault")));
    assert_eq!(p.token_url.as_deref(), Some("https://github.com/settings/personal-access-tokens/new"));
    assert_eq!(p.username_hint.as_deref(), Some("git"));
    assert_eq!(p.https_url, "https://github.com/colus3/leaf-test-vault.git");
    assert_eq!(git::provider_for_url("https://me@github.com/o/r").username_hint.as_deref(), Some("me"));
    let g = git::provider_for_url("https://gitlab.example.com:8443/a/b/c.git");
    assert_eq!(g.kind, ProviderKind::Generic);
    assert_eq!((g.host.as_str(), g.owner.as_deref(), g.repo.as_deref()), ("gitlab.example.com", Some("a/b"), Some("c")));
    assert!(g.token_url.is_none());
    for local in ["/tmp/x.git", "C:\\repos\\x.git", "C:/repos/x.git", "\\\\nas.local\\share\\x.git", "file:///C:/x.git"] {
        let none = git::provider_for_url(local);
        assert!(none.host.is_empty() && none.owner.is_none(), "{local}: {none:?}");
    }
}

#[test]
fn origin_읽기와_바꾸기() {
    let tmp = tempfile::tempdir().unwrap();
    assert!(git::remote_url(tmp.path()).is_none());
    let repo = git2::Repository::init(tmp.path()).unwrap();
    assert!(git::remote_url(tmp.path()).is_none());
    assert_eq!(git::set_remote_url(tmp.path(), "x").unwrap_err().kind, ErrorKind::Git);
    repo.remote("origin", "git@github.com:o/r.git").unwrap();
    assert_eq!(git::remote_url(tmp.path()).as_deref(), Some("git@github.com:o/r.git"));
    git::set_remote_url(tmp.path(), &git::normalize_remote_url("git@github.com:o/r.git")).unwrap();
    assert_eq!(git::remote_url(tmp.path()).as_deref(), Some("https://github.com/o/r.git"));
}

#[test]
fn frontmatter_aliases() {
    use leaf_core::title::extract_aliases as al;
    assert_eq!(al("---\naliases: [트랜스포머, \"T 모델\"]\n---\n"), vec!["트랜스포머", "T 모델"]);
    assert_eq!(al("---\nalias: 하나\n---\n"), vec!["하나"]);
    assert_eq!(al("---\ntitle: x\naliases:\n  - a\n  - 'b c'\ntags: [t]\n---\n"), vec!["a", "b c"]);
    assert!(al("aliases: [x]\n").is_empty(), "frontmatter 밖은 무시");

    let v = sample();
    assert_eq!(v.resolve_wikilink("트랜스포머").as_deref(), Some("wiki/concepts/Transformer.md"));
    assert!(v.aliases().iter().any(|(a, p)| a == "트랜스포머" && p == "wiki/concepts/Transformer.md"));
    assert!(v.outgoing_links("wiki/Syntax.md").unwrap().iter().all(|l| l.target != "트랜스포머" || l.resolved.is_some()));

    let (_d, v) = mk(&[
        ("Foo.md", "---\naliases: [Bar]\n---\n"),            // Foo.md 가 별칭 Bar 를 가짐
        ("Bar.md", ""),                                      // 파일 이름 Bar 가 별칭보다 우선
        ("z/Deep.md", "---\naliases: [Dup, Alias]\n---\n"),
        ("a/Shallow.md", "---\naliases: [Dup]\n---\n"),      // 같은 별칭: 얕은 경로, 같은 깊이면 경로 순
        ("src.md", "[[Alias]] [[Dup#h|표시]] [[Bar]]"),
    ]);
    assert_eq!(v.resolve_wikilink("bar").as_deref(), Some("Bar.md"));
    assert_eq!(v.resolve_wikilink(" alias ").as_deref(), Some("z/Deep.md"));
    assert_eq!(v.resolve_wikilink("Dup").as_deref(), Some("a/Shallow.md"));
    assert_eq!(v.backlinks("z/Deep.md").len(), 1);
    assert_eq!(v.backlinks("Foo.md").len(), 0);
    assert!(v.outgoing_links("src.md").unwrap().iter().all(|l| l.resolved.is_some()));
}

fn sync_author() -> Option<(&'static str, &'static str)> {
    Some(("t", "t@t"))
}

#[test]
fn sync_변경없음과_기본_흐름() {
    let (_t, a, b) = two_clones();
    // 변경 없음
    let o = git::sync(&b, None, sync_author(), None).unwrap();
    assert!(!o.committed && !o.merged && o.received_files == 0 && o.pushed_commits == 0);
    // 로컬 변경 2개 -> 기본 메시지로 커밋 + push
    std::fs::write(b.join("p.md"), "p\n").unwrap();
    std::fs::write(b.join("q.md"), "q\n").unwrap();
    let o = git::sync(&b, None, sync_author(), None).unwrap();
    assert!(o.committed && o.pushed_commits == 1 && o.received_files == 0);
    let repo = git2::Repository::open(&b).unwrap();
    assert_eq!(repo.head().unwrap().peel_to_commit().unwrap().message().unwrap(), "Update 2 files");
    // a 가 받기
    let o = git::sync(&a, None, sync_author(), Some("메시지")).unwrap();
    assert!(!o.committed && o.received_files == 2 && o.pushed_commits == 0 && !o.merged);
}

#[test]
fn sync_갈라지면_병합하고_보낸다() {
    let (_t, a, b) = two_clones();
    commit_push(&a, "x.md", "1\n2\n3\nA\n");
    std::fs::write(b.join("new.md"), "n\n").unwrap();
    let o = git::sync(&b, None, sync_author(), Some("내 변경")).unwrap();
    assert!(o.committed && o.merged && o.received_files == 1 && o.pushed_commits == 2, "{o:?}");
    // 원격에 반영됐는지: a 가 받으면 new.md 가 있다
    git::sync(&a, None, sync_author(), None).unwrap();
    assert!(a.join("new.md").exists());
}

#[test]
fn sync_push_거절_후_재시도() {
    let (t, a, b) = two_clones();
    // pull 은 최신으로 보이는데 push 직전에 원격이 앞서도록, 원격 ref 를 가로채는 대신
    // 로컬 b 의 FETCH 이후 a 가 push 하는 경쟁을 pre-push 가 아닌 직접 시나리오로 만든다:
    // push() 를 직접 불러 거절이 Rejected 로 오는지 확인하고, sync 는 같은 상황을 pull 후 해결한다.
    commit_push(&a, "x.md", "1\n2\n3\nA\n");
    std::fs::write(b.join("m.md"), "m\n").unwrap();
    git::commit_all(&b, "m", sync_author()).unwrap();
    let e = git::push(&b, None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Rejected, "{e}");
    let o = git::sync(&b, None, sync_author(), None).unwrap();
    assert!(o.merged && o.pushed_commits >= 1);
    let _ = t;
}

#[test]
fn sync_충돌이면_멈추고_로컬_커밋은_남는다() {
    let (_t, a, b) = two_clones();
    commit_push(&a, "x.md", "A\n2\n3\n");
    std::fs::write(b.join("x.md"), "B\n2\n3\n").unwrap();
    let e = git::sync(&b, None, sync_author(), None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Conflict);
    assert_eq!(e.files, vec!["x.md".to_string()]);
    assert_eq!(std::fs::read_to_string(b.join("x.md")).unwrap(), "B\n2\n3\n");
    let repo = git2::Repository::open(&b).unwrap();
    assert_eq!(repo.head().unwrap().peel_to_commit().unwrap().message().unwrap(), "Update 1 files");
    assert!(git::status(&b).unwrap().entries.is_empty());
}

#[test]
fn 빈_원격_clone과_첫_sync() {
    let tmp = tempfile::tempdir().unwrap();
    let origin = tmp.path().join("origin.git");
    // GitHub 의 새 저장소처럼 기본 브랜치는 main
    git2::Repository::init_bare(&origin).unwrap().set_head("refs/heads/main").unwrap();
    let url = origin.to_str().unwrap();

    // 빈 저장소 clone 성공, 로컬 브랜치는 main
    let a = tmp.path().join("a");
    git::clone(url, &a, None).unwrap();
    let st = git::status(&a).unwrap();
    assert!(st.entries.is_empty());
    // 커밋이 없는 채로 sync: 아무 일도 없다
    let o = git::sync(&a, None, sync_author(), None).unwrap();
    assert!(!o.committed && o.pushed_commits == 0);

    // 첫 push: pull 을 건너뛰고 push, upstream 설정
    std::fs::write(a.join("index.md"), "# hi\n").unwrap();
    let o = git::sync(&a, None, sync_author(), None).unwrap();
    assert!(o.committed && o.pushed_commits == 1 && !o.merged, "{o:?}");
    let st = git::status(&a).unwrap();
    assert_eq!(st.branch.as_deref(), Some("main"));
    assert_eq!((st.ahead, st.behind), (0, 0));
    assert!(git2::Repository::open(&origin).unwrap().find_reference("refs/heads/main").is_ok());

    // 다른 곳에서 clone 해서 확인, 이후 평소 sync
    let b = tmp.path().join("b");
    git::clone(url, &b, None).unwrap();
    assert!(b.join("index.md").exists());
    std::fs::write(b.join("n.md"), "n\n").unwrap();
    git::sync(&b, None, sync_author(), None).unwrap();
    let o = git::sync(&a, None, sync_author(), None).unwrap();
    assert_eq!(o.received_files, 1);
}

#[test]
fn 빈_clone_뒤_원격에_생긴_브랜치를_받는다() {
    let tmp = tempfile::tempdir().unwrap();
    let origin = tmp.path().join("origin.git");
    git2::Repository::init_bare(&origin).unwrap().set_head("refs/heads/main").unwrap();
    let url = origin.to_str().unwrap();
    let a = tmp.path().join("a");
    git::clone(url, &a, None).unwrap();
    // 다른 사용자가 먼저 push (브랜치 main)
    let b = tmp.path().join("b");
    git::clone(url, &b, None).unwrap();
    std::fs::write(b.join("x.md"), "x\n").unwrap();
    git::sync(&b, None, sync_author(), None).unwrap();
    // a 는 아직 커밋이 없다 -> sync 가 원격을 받아 온다
    let o = git::sync(&a, None, sync_author(), None).unwrap();
    assert_eq!(o.received_files, 1, "{o:?}");
    assert!(a.join("x.md").exists());
    assert_eq!(git::status(&a).unwrap().branch.as_deref(), Some("main"));
}

#[test]
fn git_commit_paths_일부만() {
    let tmp = tempfile::tempdir().unwrap();
    let a = tmp.path().join("a");
    git2::Repository::init(&a).unwrap();
    std::fs::create_dir_all(a.join("notes")).unwrap();
    std::fs::write(a.join("index.md"), "# home\n").unwrap();
    std::fs::write(a.join("notes/one.md"), "1\n").unwrap();
    std::fs::write(a.join("notes/two.md"), "2\n").unwrap();
    std::fs::write(a.join("log.md"), "log\n").unwrap();

    // 첫 커밋(HEAD 없음)도 경로만
    git::commit_paths(&a, "home", &["index.md".into()], Some(("t", "t@t"))).unwrap();
    let st = git::status(&a).unwrap();
    assert_eq!(st.entries.len(), 3, "{:?}", st.entries);

    // 폴더 경로는 그 아래 전부
    git::commit_paths(&a, "notes", &["notes".into()], Some(("t", "t@t"))).unwrap();
    let left: Vec<_> = git::status(&a).unwrap().entries.into_iter().map(|e| e.path).collect();
    assert_eq!(left, vec!["log.md".to_string()]);

    // 맞는 변경이 없으면 NothingToCommit, 다른 변경은 그대로
    assert_eq!(git::commit_paths(&a, "x", &["notes".into()], None).unwrap_err().kind, ErrorKind::NothingToCommit);

    // 삭제도 반영
    std::fs::remove_file(a.join("notes/one.md")).unwrap();
    git::commit_paths(&a, "rm", &["notes/one.md".into()], None).unwrap();
    let left: Vec<_> = git::status(&a).unwrap().entries.into_iter().map(|e| e.path).collect();
    assert_eq!(left, vec!["log.md".to_string()]);

    // 빈 목록은 commit_all
    git::commit_paths(&a, "all", &[], None).unwrap();
    assert!(git::status(&a).unwrap().entries.is_empty());
}

#[test]
fn 임시_잠금_파일_규칙() {
    use leaf_core::is_temp_file;
    for p in ["~$표.xlsx", "docs/~$보고서.docx", ".~lock.표.xlsx#", "a/.DS_Store", "Thumbs.db", "THUMBS.DB", "sub/desktop.ini", "Desktop.ini"] {
        assert!(is_temp_file(p), "{p}");
    }
    for p in ["표.xlsx", "a~$b.md", ".~lock.표.xlsx", "thumbs.db.md", "DS_Store", "notes/index.md"] {
        assert!(!is_temp_file(p), "{p}");
    }
}

#[test]
fn 스캔은_임시_잠금_파일을_뺀다() {
    let (_d, v) = mk(&[
        ("index.md", "# 홈\n"),
        ("표.xlsx", "x"),
        ("~$표.xlsx", "lock"),
        (".~lock.표.xlsx#", "lock"),
        ("docs/Thumbs.db", "x"),
        ("docs/desktop.ini", "x"),
        ("docs/.DS_Store", "x"),
        ("docs/a.md", "# a\n"),
    ]);
    let mut paths: Vec<&str> = v.files().iter().map(|f| f.path.as_str()).collect();
    paths.sort();
    assert_eq!(paths, ["docs/a.md", "index.md", "표.xlsx"]);
    let docs = v.tree().iter().find(|n| n.path == "docs").unwrap();
    assert_eq!(docs.children.as_ref().unwrap().len(), 1);
}

#[test]
fn git_임시_잠금_파일은_새로_커밋하지_않는다() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let repo = git2::Repository::init(dir).unwrap();
    let a = Some(("t", "t@t"));
    // 이미 추적 중인 Thumbs.db 는 그대로 갱신된다
    std::fs::write(dir.join("index.md"), "# 홈\n").unwrap();
    std::fs::write(dir.join("Thumbs.db"), "v1").unwrap();
    {
        let mut idx = repo.index().unwrap();
        idx.add_path(std::path::Path::new("Thumbs.db")).unwrap();
        idx.write().unwrap();
    }
    git::commit_all(dir, "첫 커밋", a).unwrap();
    let head_has = |p: &str| repo.head().unwrap().peel_to_tree().unwrap().get_path(std::path::Path::new(p)).is_ok();
    assert!(head_has("index.md") && head_has("Thumbs.db"));

    // 임시 파일만 있으면 status 는 비고 커밋할 것도 없다
    for f in ["~$표.xlsx", ".~lock.표.xlsx#", ".DS_Store", "sub/desktop.ini"] {
        let p = dir.join(f);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, "lock").unwrap();
    }
    assert_eq!(git::status(dir).unwrap().entries.len(), 0);
    assert_eq!(git::commit_all(dir, "또", a).unwrap_err().kind, ErrorKind::NothingToCommit);

    // 진짜 변경과 함께 있어도 임시 파일은 빠진다
    std::fs::write(dir.join("표.xlsx"), "x").unwrap();
    std::fs::write(dir.join("Thumbs.db"), "v2").unwrap();
    let st = git::status(dir).unwrap();
    let mut paths: Vec<&str> = st.entries.iter().map(|e| e.path.as_str()).collect();
    paths.sort();
    assert_eq!(paths, ["Thumbs.db", "표.xlsx"]);
    git::commit_all(dir, "표", a).unwrap();
    assert!(head_has("표.xlsx"));
    for f in ["~$표.xlsx", ".~lock.표.xlsx#", ".DS_Store", "sub/desktop.ini"] {
        assert!(!head_has(f), "{f}");
    }
    let tree = repo.head().unwrap().peel_to_tree().unwrap();
    let blob = tree.get_path(std::path::Path::new("Thumbs.db")).unwrap().to_object(&repo).unwrap().peel_to_blob().unwrap();
    assert_eq!(blob.content(), b"v2");

    // commit_paths 도 같은 규칙
    std::fs::write(dir.join("sub/b.md"), "# b\n").unwrap();
    git::commit_paths(dir, "sub", &["sub".to_string()], a).unwrap();
    assert!(head_has("sub/b.md") && !head_has("sub/desktop.ini"));
}
