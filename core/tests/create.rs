//! `vault::create_document` / `create_folder` / `suggest_document_name` 테스트 (규칙: core/README.md "새 문서")

use leaf_core::vault::{create_document, create_folder, document_file_name, folder_name, suggest_document_name, suggest_folder_name};
use leaf_core::ErrorKind;
use std::fs;
use std::path::Path;

fn vault() -> tempfile::TempDir {
    let t = tempfile::tempdir().unwrap();
    fs::create_dir_all(t.path().join("notes/sub")).unwrap();
    fs::write(t.path().join("index.md"), "# 홈\n").unwrap();
    t
}

fn kind(r: leaf_core::Result<String>) -> ErrorKind {
    r.expect_err("거절해야 함").kind
}

fn names(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().to_string()).collect();
    v.sort();
    v
}

#[test]
fn 확장자_규칙() {
    assert_eq!(document_file_name("메모").unwrap(), "메모.md");
    assert_eq!(document_file_name("  메모  ").unwrap(), "메모.md");
    assert_eq!(document_file_name("a.md").unwrap(), "a.md");
    assert_eq!(document_file_name("A.MD").unwrap(), "A.MD");
    assert_eq!(document_file_name("b.markdown").unwrap(), "b.markdown");
    assert_eq!(document_file_name("b.Markdown").unwrap(), "b.Markdown");
    // 다른 확장자는 허용하지 않고 항상 .md 를 붙인다
    assert_eq!(document_file_name("a.txt").unwrap(), "a.txt.md");
    assert_eq!(document_file_name("page.html").unwrap(), "page.html.md");
    assert_eq!(document_file_name("v1.2").unwrap(), "v1.2.md");
    assert_eq!(document_file_name("a.mdx").unwrap(), "a.mdx.md");
    assert_eq!(folder_name(" 폴더 ").unwrap(), "폴더");
    assert_eq!(folder_name("v1.2").unwrap(), "v1.2");
}

#[test]
fn 거절하는_이름() {
    let bad = [
        "", "   ", "a/b", "a\\b", "a\0b", "a\tb", "a\nb", "\u{7f}", ".", "..", ".hidden", ".md", "a:b", "a*b", "a?b", "a\"b", "a<b", "a>b", "a|b",
        "끝점.", "a.md.", "CON", "con", "Con.md", "nul.txt", "PRN", "AUX", "COM1", "com9", "LPT1", "lpt0", "COM¹", "CON .md", "con.tar.gz",
    ];
    for n in bad {
        assert_eq!(document_file_name(n).map_err(|e| e.kind), Err(ErrorKind::InvalidPath), "문서 {n:?}");
        if n != ".md" {
            assert_eq!(folder_name(n).map_err(|e| e.kind), Err(ErrorKind::InvalidPath), "폴더 {n:?}");
        }
    }
    // 예약 이름과 비슷하지만 괜찮은 것
    for ok in ["console", "COM10", "LPT", "auxiliary", "nullable", "com"] {
        document_file_name(ok).unwrap_or_else(|e| panic!("{ok}: {e}"));
    }
}

#[test]
fn 길이_255바이트() {
    let ok = "a".repeat(252); // + ".md" = 255
    assert_eq!(document_file_name(&ok).unwrap().len(), 255);
    assert_eq!(document_file_name(&"a".repeat(253)).unwrap_err().kind, ErrorKind::InvalidPath);
    // 한글 3바이트 × 85 = 255 → .md 를 붙이면 초과
    assert_eq!(document_file_name(&"가".repeat(85)).unwrap_err().kind, ErrorKind::InvalidPath);
    assert_eq!(folder_name(&"가".repeat(85)).unwrap().len(), 255);
    assert_eq!(folder_name(&"가".repeat(86)).unwrap_err().kind, ErrorKind::InvalidPath);
}

#[test]
fn 문서_만들기() {
    let t = vault();
    let r = t.path();
    assert_eq!(create_document(r, "", "메모").unwrap(), "메모.md");
    assert_eq!(fs::read_to_string(r.join("메모.md")).unwrap(), "# 메모\n\n");
    assert_eq!(create_document(r, "notes/sub", " 회의 2026.12.12 ").unwrap(), "notes/sub/회의 2026.12.12.md");
    assert_eq!(fs::read_to_string(r.join("notes/sub/회의 2026.12.12.md")).unwrap(), "# 회의 2026.12.12\n\n");
    assert_eq!(create_document(r, "notes", "x.markdown").unwrap(), "notes/x.markdown");
    assert_eq!(fs::read_to_string(r.join("notes/x.markdown")).unwrap(), "# x\n\n");
    assert_eq!(create_document(r, "notes", "a.txt").unwrap(), "notes/a.txt.md");
    assert_eq!(fs::read_to_string(r.join("notes/a.txt.md")).unwrap(), "# a.txt\n\n");
    // 폴더 경로: 구분자·앞뒤 / 허용, 대소문자는 디스크의 실제 이름으로
    assert_eq!(create_document(r, "/NOTES/", "b").unwrap(), "notes/b.md");
    assert_eq!(create_document(r, "notes\\sub", "c").unwrap(), "notes/sub/c.md");
    assert_eq!(create_document(r, "./notes/./sub", "d").unwrap(), "notes/sub/d.md");
}

#[test]
fn 중복은_already_exists() {
    let t = vault();
    let r = t.path();
    fs::write(r.join("notes/Plan.md"), "").unwrap();
    let e = create_document(r, "notes", "plan").unwrap_err();
    assert_eq!(e.kind, ErrorKind::AlreadyExists);
    assert_eq!(e.files, vec!["notes/plan.md".to_string()]);
    assert_eq!(kind(create_document(r, "", "INDEX")), ErrorKind::AlreadyExists);
    assert_eq!(kind(create_document(r, "", "index.md")), ErrorKind::AlreadyExists);
    // 같은 이름의 폴더도 충돌
    assert_eq!(kind(create_folder(r, "", "Notes")), ErrorKind::AlreadyExists);
    fs::create_dir(r.join("x.md")).unwrap();
    assert_eq!(kind(create_document(r, "", "x")), ErrorKind::AlreadyExists);
    // 내용은 그대로
    assert_eq!(fs::read_to_string(r.join("index.md")).unwrap(), "# 홈\n");
    // index.markdown 은 index.md 와 다른 이름
    assert_eq!(create_document(r, "", "index.markdown").unwrap(), "index.markdown");
}

#[test]
fn nfc_로_저장하고_비교() {
    let t = vault();
    let r = t.path();
    let nfd = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}"; // "한글" NFD
    let rel = create_document(r, "", nfd).unwrap();
    assert_eq!(rel, "한글.md");
    assert!(names(r).contains(&"한글.md".to_string()));
    // NFC 로 다시 만들면 중복
    assert_eq!(kind(create_document(r, "", "한글")), ErrorKind::AlreadyExists);
    // 디스크에 NFD 이름이 있으면 NFC 이름도 중복 (macOS 가 아닌 파일시스템에서도 같은 판단)
    let nfd_e = "e\u{301}"; // é
    fs::write(r.join(format!("caf{nfd_e}.md")), "").unwrap();
    assert_eq!(kind(create_document(r, "", "Café")), ErrorKind::AlreadyExists);
    assert_eq!(create_folder(r, "", nfd).unwrap(), "한글");
}

#[test]
fn 거절하는_대상_폴더() {
    let t = vault();
    let r = t.path();
    fs::create_dir(r.join(".git")).unwrap();
    assert_eq!(kind(create_document(r, "없는폴더", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r, "index.md", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r, "..", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r, "notes/../..", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r, ".git", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r, ".GIT/", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r, "C:", "a")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_folder(r, ".git", "objects2")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_document(r.join("없음"), "", "a")), ErrorKind::InvalidPath);
    // 아무것도 만들지 않음
    assert_eq!(names(r), vec![".git", "index.md", "notes"]);
}

#[cfg(unix)]
#[test]
fn 볼트_밖을_가리키는_심볼릭_링크() {
    let t = vault();
    let out = tempfile::tempdir().unwrap();
    std::os::unix::fs::symlink(out.path(), t.path().join("밖")).unwrap();
    assert_eq!(kind(create_document(t.path(), "밖", "a")), ErrorKind::InvalidPath);
    assert!(names(out.path()).is_empty());
}

#[test]
fn 폴더_만들기() {
    let t = vault();
    let r = t.path();
    assert_eq!(create_folder(r, "", "새 폴더").unwrap(), "새 폴더");
    assert!(r.join("새 폴더").is_dir());
    assert_eq!(create_folder(r, "notes", "archive").unwrap(), "notes/archive");
    assert_eq!(create_document(r, "notes/archive", "a").unwrap(), "notes/archive/a.md");
    assert_eq!(kind(create_folder(r, "notes", "ARCHIVE")), ErrorKind::AlreadyExists);
    assert_eq!(kind(create_folder(r, "notes", "a/b")), ErrorKind::InvalidPath);
    assert_eq!(kind(create_folder(r, "notes", ".obsidian")), ErrorKind::InvalidPath);
}

#[test]
fn 제안_이름() {
    let t = vault();
    let r = t.path();
    assert_eq!(suggest_document_name(r, ""), "새 문서");
    create_document(r, "", &suggest_document_name(r, "")).unwrap();
    assert_eq!(suggest_document_name(r, ""), "새 문서 2");
    create_document(r, "", "새 문서 2").unwrap();
    fs::write(r.join("새 문서 4.md"), "").unwrap();
    assert_eq!(suggest_document_name(r, ""), "새 문서 3");
    // 다른 폴더는 따로, 대소문자·경로 표기 무시
    assert_eq!(suggest_document_name(r, "NOTES"), "새 문서");
    // 같은 이름의 폴더는 .md 와 겹치지 않으므로 문서 이름에는 영향 없음
    fs::create_dir(r.join("notes/새 문서")).unwrap();
    assert_eq!(suggest_document_name(r, "notes"), "새 문서");
    // 폴더가 없거나 잘못된 경로면 기본값
    assert_eq!(suggest_document_name(r, "없음"), "새 문서");
    assert_eq!(suggest_document_name(r, ".."), "새 문서");
    // NFD 로 저장된 파일도 같은 이름으로 본다
    let nfd: String = "새 문서".chars().flat_map(|c| unicode_decompose(c)).collect();
    fs::write(r.join(format!("notes/sub/{nfd}.md")), "").unwrap();
    assert_eq!(suggest_document_name(r, "notes/sub"), "새 문서 2");

    assert_eq!(suggest_folder_name(r, ""), "새 폴더");
    create_folder(r, "", "새 폴더").unwrap();
    assert_eq!(suggest_folder_name(r, ""), "새 폴더 2");
    assert_eq!(suggest_folder_name(r, "notes"), "새 폴더");
}

/// 한글 음절 → 자모 (테스트용 NFD)
fn unicode_decompose(c: char) -> Vec<char> {
    let s = c as u32;
    if !(0xAC00..=0xD7A3).contains(&s) {
        return vec![c];
    }
    let i = s - 0xAC00;
    let (l, v, t) = (i / 588, (i % 588) / 28, i % 28);
    let mut out = vec![char::from_u32(0x1100 + l).unwrap(), char::from_u32(0x1161 + v).unwrap()];
    if t > 0 {
        out.push(char::from_u32(0x11A7 + t).unwrap());
    }
    out
}
