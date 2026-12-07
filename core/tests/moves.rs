//! `vault::move_entry` / `preview_move` 테스트 (규칙: core/README.md "문서 이동")

use leaf_core::vault::{move_entry, preview_move};
use leaf_core::{ChangedFile, ErrorKind};
use std::fs;
use std::path::Path;

fn make(files: &[(&str, &str)]) -> tempfile::TempDir {
    let tmp = tempfile::tempdir().unwrap();
    for (p, c) in files {
        let path = tmp.path().join(p);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, c).unwrap();
    }
    tmp
}

fn read(root: &Path, p: &str) -> String {
    fs::read_to_string(root.join(p)).unwrap()
}

fn mkdir(root: &Path, p: &str) {
    fs::create_dir_all(root.join(p)).unwrap();
}

#[test]
fn 파일_이동_상대_링크() {
    let t = make(&[
        ("index.md", "[b](notes/b.md) [헤딩](notes/b.md#제목) [생략](notes/b) [밖](https://x.com/notes/b.md)\n"),
        ("notes/b.md", "# 제목\n![그림](../img/p.png) [형제](c.md) [루트](/index.md \"title\") [자기](#제목)\n"),
        ("notes/c.md", "[b](./b.md)\n"),
        ("img/p.png", "png"),
    ]);
    let r = t.path();
    mkdir(r, "archive/old");
    let res = move_entry(r, "notes/b.md", "archive/old", true).unwrap();
    assert_eq!(res.from, "notes/b.md");
    assert_eq!(res.to, "archive/old/b.md");
    assert!(!res.is_dir);
    assert_eq!(res.moved.len(), 1);
    assert!(r.join("archive/old/b.md").exists() && !r.join("notes/b.md").exists());

    assert_eq!(
        read(r, "index.md"),
        "[b](archive/old/b.md) [헤딩](archive/old/b.md#제목) [생략](archive/old/b) [밖](https://x.com/notes/b.md)\n"
    );
    // 옮긴 문서 자신의 상대 링크: 새 위치 기준. `/` 시작과 앵커는 그대로
    assert_eq!(
        read(r, "archive/old/b.md"),
        "# 제목\n![그림](../../img/p.png) [형제](../../notes/c.md) [루트](/index.md \"title\") [자기](#제목)\n"
    );
    // `./` 는 결과가 `../` 로 시작하면 붙지 않는다
    assert_eq!(read(r, "notes/c.md"), "[b](../archive/old/b.md)\n");
    assert_eq!(res.total_links, 3 + 2 + 1);
    assert!(res.changed_files.contains(&ChangedFile { path: "archive/old/b.md".into(), links: 2 }));
}

#[test]
fn 퍼센트_인코딩과_꺾쇠() {
    let t = make(&[
        ("a.md", "[x](my%20docs/b%20c.md) [y](<my%20docs/b%20c.md>) [z](./sub/d.md)\n"),
        ("my docs/b c.md", "b"),
        ("sub/d.md", "d"),
    ]);
    let r = t.path();
    mkdir(r, "새 폴더");
    move_entry(r, "my docs/b c.md", "새 폴더", true).unwrap();
    // 원래 인코딩돼 있었으면 전부 인코딩, 꺾쇠는 보존
    assert_eq!(read(r, "a.md"), "[x](%EC%83%88%20%ED%8F%B4%EB%8D%94/b%20c.md) [y](<%EC%83%88%20%ED%8F%B4%EB%8D%94/b%20c.md>) [z](./sub/d.md)\n");
}

#[test]
fn 경로_위키링크() {
    let t = make(&[
        ("index.md", "[[wiki/a]] [[wiki/a|별칭]] [[wiki/a#헤딩]] ![[wiki/pic.png]] [[wiki/a.md]] [[a]]\n"),
        ("wiki/a.md", "a"),
        ("wiki/pic.png", "p"),
    ]);
    let r = t.path();
    mkdir(r, "notes");
    move_entry(r, "wiki/a.md", "notes", true).unwrap();
    // 경로 위키링크는 새 전체 경로로, 별칭·헤딩·확장자 표기 보존. 이름만 쓴 [[a]] 는 그대로 해석되므로 둔다
    assert_eq!(read(r, "index.md"), "[[notes/a]] [[notes/a|별칭]] [[notes/a#헤딩]] ![[wiki/pic.png]] [[notes/a.md]] [[a]]\n");

    move_entry(r, "wiki/pic.png", "", true).unwrap();
    assert_eq!(read(r, "index.md"), "[[notes/a]] [[notes/a|별칭]] [[notes/a#헤딩]] ![[pic.png]] [[notes/a.md]] [[a]]\n");
}

#[test]
fn 폴더_이동에서_접미사가_맞으면_그대로() {
    let t = make(&[("index.md", "[[concepts/x]] [[wiki/concepts/x]]\n"), ("wiki/concepts/x.md", "x")]);
    let r = t.path();
    mkdir(r, "other");
    let res = move_entry(r, "wiki/concepts", "other", true).unwrap();
    assert!(res.is_dir);
    assert_eq!(res.to, "other/concepts");
    assert_eq!(read(r, "index.md"), "[[concepts/x]] [[other/concepts/x]]\n");
    assert_eq!(res.total_links, 1);
}

#[test]
fn 이름_위키링크_동률() {
    // 이전: [[note]] → z/note.md (a/b/note.md 보다 얕다)
    // a/b/note.md 를 a/ 로 옮기면 깊이가 같아져 사전순으로 a/note.md 가 이긴다 → z 를 가리키던 링크를 고친다
    let t = make(&[
        ("index.md", "[[note]] [[b/note]]\n"),
        ("z/note.md", "z"),
        ("a/b/note.md", "ab"),
    ]);
    let r = t.path();
    let pv = preview_move(r, "a/b/note.md", "a").unwrap();
    assert_eq!(pv.total_links, 2);
    assert!(r.join("a/b/note.md").exists(), "preview 는 옮기지 않는다");
    assert_eq!(read(r, "index.md"), "[[note]] [[b/note]]\n");

    let res = move_entry(r, "a/b/note.md", "a", true).unwrap();
    assert_eq!(res, pv);
    assert_eq!(read(r, "index.md"), "[[z/note]] [[a/note]]\n");
}

#[test]
fn 이름_위키링크_옮긴_문서가_동률에서_밀림() {
    // [[note]] → a/note.md. a/note.md 를 깊은 곳으로 옮기면 z/note.md 가 이긴다 → 최소 접미사로
    let t = make(&[("index.md", "[[Note]] [[note|n]]\n"), ("a/note.md", "a"), ("z/note.md", "z")]);
    let r = t.path();
    mkdir(r, "deep/er");
    move_entry(r, "a/note.md", "deep/er", true).unwrap();
    assert_eq!(read(r, "index.md"), "[[er/note]] [[er/note|n]]\n");
}

#[test]
fn 코드_블록과_인라인_코드는_그대로() {
    let src = "```\n[x](b.md) [[sub/b]]\n```\n`[x](b.md)` `[[sub/b]]` [진짜](b.md)\n~~~\n[x](b.md)\n~~~\n";
    let t = make(&[("a.md", src), ("b.md", "b"), ("sub/c.md", "")]);
    let r = t.path();
    let res = move_entry(r, "b.md", "sub", true).unwrap();
    assert_eq!(res.total_links, 1);
    assert_eq!(read(r, "a.md"), src.replace("[진짜](b.md)", "[진짜](sub/b.md)"));
}

#[test]
fn 폴더_안_문서끼리와_밖으로_나가는_링크() {
    let t = make(&[
        ("proj/a.md", "[b](b.md) [[b]] [up](../index.md) [[proj/b]]\n"),
        ("proj/b.md", "[a](./a.md)\n"),
        ("index.md", "[a](proj/a.md)\n"),
        ("dest/.keep", ""),
    ]);
    let r = t.path();
    let res = move_entry(r, "proj", "dest", true).unwrap();
    assert_eq!(res.moved.len(), 2);
    assert_eq!(read(r, "dest/proj/a.md"), "[b](b.md) [[b]] [up](../../index.md) [[proj/b]]\n");
    assert_eq!(read(r, "dest/proj/b.md"), "[a](./a.md)\n");
    assert_eq!(read(r, "index.md"), "[a](dest/proj/a.md)\n");
    // [[proj/b]] 는 접미사가 그대로 맞으므로 둔다
    assert_eq!(res.total_links, 2);
}

#[test]
fn 링크_갱신_끄기() {
    let t = make(&[("index.md", "[b](b.md)\n"), ("b.md", "b"), ("sub/x.md", "")]);
    let r = t.path();
    let res = move_entry(r, "b.md", "sub", false).unwrap();
    assert!(res.changed_files.is_empty());
    assert_eq!(read(r, "index.md"), "[b](b.md)\n");
    assert!(r.join("sub/b.md").exists());
}

#[test]
fn 깨진_링크는_건드리지_않는다() {
    let t = make(&[("index.md", "[[없음]] [x](nope.md) [[b]]\n"), ("b.md", "b"), ("sub/x.md", "")]);
    let r = t.path();
    let res = move_entry(r, "b.md", "sub", true).unwrap();
    assert_eq!(res.total_links, 0);
    assert_eq!(read(r, "index.md"), "[[없음]] [x](nope.md) [[b]]\n");
}

#[test]
fn 거절() {
    let t = make(&[("a.md", ""), ("d/sub/x.md", ""), ("e/a.md", ""), ("f/A.md", "")]);
    let r = t.path();
    fs::create_dir_all(r.join(".git")).unwrap();
    let kind = |from: &str, to: &str| preview_move(r, from, to).unwrap_err().kind;

    assert_eq!(kind("a.md", "e"), ErrorKind::AlreadyExists);
    assert_eq!(kind("a.md", "f"), ErrorKind::AlreadyExists, "대소문자만 다른 이름");
    assert_eq!(kind("a.md", ""), ErrorKind::AlreadyExists, "같은 폴더");
    assert_eq!(kind("d", "d"), ErrorKind::InvalidPath);
    assert_eq!(kind("d", "d/sub"), ErrorKind::InvalidPath);
    assert_eq!(kind("../a.md", "e"), ErrorKind::InvalidPath);
    assert_eq!(kind("a.md", "../"), ErrorKind::InvalidPath);
    assert_eq!(kind("a.md", ".git"), ErrorKind::InvalidPath);
    assert_eq!(kind(".git", "d"), ErrorKind::InvalidPath);
    assert_eq!(kind("없음.md", "d"), ErrorKind::InvalidPath);
    assert_eq!(kind("a.md", "없는폴더"), ErrorKind::InvalidPath);
    assert_eq!(kind("a.md", "e/a.md"), ErrorKind::InvalidPath, "대상이 파일");
    assert_eq!(kind("", "d"), ErrorKind::InvalidPath, "루트");
    let e = preview_move(r, "a.md", "e").unwrap_err();
    assert_eq!(e.files, vec!["e/a.md".to_string()]);
    // 거절되면 아무것도 바뀌지 않는다
    assert!(move_entry(r, "d", "d/sub", true).is_err());
    assert!(r.join("d/sub/x.md").exists());
}

#[cfg(unix)]
#[test]
fn 심볼릭_링크로_볼트_밖_거절() {
    let outside = tempfile::tempdir().unwrap();
    let t = make(&[("a.md", "")]);
    std::os::unix::fs::symlink(outside.path(), t.path().join("out")).unwrap();
    assert_eq!(preview_move(t.path(), "a.md", "out").unwrap_err().kind, ErrorKind::InvalidPath);
}

#[test]
fn 대소문자_다른_입력도_실제_이름으로() {
    let t = make(&[("Notes/B.md", ""), ("index.md", "[b](Notes/B.md)\n"), ("Dest/k.md", "")]);
    let r = t.path();
    let res = move_entry(r, "notes/b.md", "dest", true).unwrap();
    assert_eq!(res.from, "Notes/B.md");
    assert_eq!(res.to, "Dest/B.md");
    assert_eq!(read(r, "index.md"), "[b](Dest/B.md)\n");
}
