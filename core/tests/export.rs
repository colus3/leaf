//! `vault::export_markdown` / `write_markdown_export` 테스트 (규칙: core/README.md "md 로 내보내기")

use leaf_core::vault::{export_markdown, slugify, write_markdown_export};
use leaf_core::{ErrorKind, ExportAsset, Vault};
use std::fs;

fn make(files: &[(&str, &str)]) -> tempfile::TempDir {
    let tmp = tempfile::tempdir().unwrap();
    for (p, c) in files {
        let path = tmp.path().join(p);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, c).unwrap();
    }
    tmp
}

fn export(files: &[(&str, &str)], doc: &str) -> leaf_core::ExportedMarkdown {
    let t = make(files);
    let v = Vault::open(t.path()).unwrap();
    export_markdown(&v, doc).unwrap()
}

fn asset(source: &str, target: &str) -> ExportAsset {
    ExportAsset { source: source.into(), target: target.into() }
}

#[test]
fn slug_는_렌더러와_같다() {
    assert_eq!(slugify("Hello World"), "hello-world");
    assert_eq!(slugify("  셀프 어텐션 (Self-Attention)  "), "셀프-어텐션-self-attention");
    assert_eq!(slugify("1. 개요: 왜?"), "1-개요-왜");
    assert_eq!(slugify("a  \t b_c"), "a-b_c");
    assert_eq!(slugify("C++ & Rust!"), "c--rust");
    // 결합 문자(Mn·Mc)는 \p{L} 이 아니라 빠진다, 끝 시그마는 ς
    assert_eq!(slugify("ΣΑΣ"), "σας");
    assert_eq!(slugify("İstanbul"), "istanbul");
    assert_eq!(slugify("नमस्ते"), "नमसत");
    assert_eq!(slugify("Ünïcödé Ⅻ ²"), "ünïcödé-ⅻ-²");
    assert_eq!(slugify("이모지 🍃 끝"), "이모지--끝");
    assert_eq!(slugify("\u{feff}전각\u{3000}공백"), "전각-공백");
}

#[test]
fn 위키링크_규칙() {
    let out = export(
        &[
            ("wiki/a.md", "[[b]] [[b|비]] [[b#셀프 어텐션]] [[b#셀프 어텐션|라벨]] [[#위 헤딩]] [[#위 헤딩|여기]] [[없는 문서]] [[없음|라벨]] [[없음#헤딩]]\n"),
            ("wiki/concepts/b.md", "# b\n"),
            ("index.md", "x"),
        ],
        "wiki/a.md",
    );
    assert_eq!(
        out.text,
        "[b](<concepts/b.md>) [비](<concepts/b.md>) [b › 셀프 어텐션](<concepts/b.md#셀프-어텐션>) [라벨](<concepts/b.md#셀프-어텐션>) \
         [위 헤딩](#위-헤딩) [여기](#위-헤딩) 없는 문서 라벨 없음 › 헤딩\n"
    );
    assert!(out.assets.is_empty());
}

#[test]
fn 상위_폴더와_공백_특수문자() {
    let out = export(
        &[("wiki/deep/a.md", "[[index]] [[My Note]] [[100% 완료]] [[a#자기]] [[a]]\n"), ("index.md", ""), ("notes/My Note.md", ""), ("100% 완료.md", "")],
        "wiki/deep/a.md",
    );
    assert_eq!(
        out.text,
        "[index](<../../index.md>) [My Note](<../../notes/My Note.md>) [100% 완료](<../../100%25 완료.md>) [a › 자기](#자기) [a](<a.md>)\n"
    );
}

#[test]
fn 이미지_임베드() {
    let out = export(
        &[
            ("doc.md", "![[cat.png]] ![[cat.png|고양이]] ![[cat.png|80]] ![[cat.png|80x60]] ![[img/dog 1.jpg]] ![[없음.png]] ![[없음.png|80]]\n"),
            ("assets/cat.png", "png"),
            ("img/dog 1.jpg", "jpg"),
        ],
        "doc.md",
    );
    assert_eq!(
        out.text,
        "![cat.png](<doc_files/cat.png>) ![고양이](<doc_files/cat.png>) <img src=\"doc_files/cat.png\" width=\"80\"> \
         <img src=\"doc_files/cat.png\" width=\"80\" height=\"60\"> ![img/dog 1.jpg](<doc_files/dog 1.jpg>) 없음.png 없음.png\n"
    );
    assert_eq!(out.assets, vec![asset("assets/cat.png", "doc_files/cat.png"), asset("img/dog 1.jpg", "doc_files/dog 1.jpg")]);
}

#[test]
fn 다른_파일과_문서_임베드() {
    let out = export(
        &[("doc.md", "![[paper.pdf]] ![[paper.pdf|논문]] ![[report.html]] ![[other]] ![[other#요약]]\n"), ("files/paper.pdf", "%PDF"), ("report.html", "<p>"), ("other.md", "")],
        "doc.md",
    );
    assert_eq!(
        out.text,
        "[paper.pdf](<doc_files/paper.pdf>) [논문](<doc_files/paper.pdf>) [report.html](<doc_files/report.html>) [other](<other.md>) [other › 요약](<other.md#요약>)\n"
    );
    assert_eq!(out.assets.len(), 2);
}

#[test]
fn 일반_이미지와_img_태그() {
    let out = export(
        &[
            (
                "notes/doc.md",
                "![a](../img/p.png) ![b](<../img/my pic.png> \"제목\") ![c](https://x.com/p.png) ![d](/img/p.png)\n\
                 <img src=\"../img/p.png\" width=\"100\"> <IMG alt='x' SRC='../img/my%20pic.png'> <img src=\"https://x.com/a.png\">\n\
                 ![없음](nothing.png) [링크](../img/p.png)\n",
            ),
            ("img/p.png", "p"),
            ("img/my pic.png", "q"),
        ],
        "notes/doc.md",
    );
    assert_eq!(
        out.text,
        "![a](<doc_files/p.png>) ![b](<doc_files/my pic.png> \"제목\") ![c](https://x.com/p.png) ![d](<doc_files/p.png>)\n\
         <img src=\"doc_files/p.png\" width=\"100\"> <IMG alt='x' SRC='doc_files/my%20pic.png'> <img src=\"https://x.com/a.png\">\n\
         ![없음](nothing.png) [링크](../img/p.png)\n"
    );
    assert_eq!(out.assets, vec![asset("img/p.png", "doc_files/p.png"), asset("img/my pic.png", "doc_files/my pic.png")]);
}

#[test]
fn 이름_충돌은_번호() {
    let out = export(
        &[("doc.md", "![[a/img.png]] ![[b/img.png]] ![[c/IMG.png]] ![[a/img.png]] ![](b/img.png)\n"), ("a/img.png", "1"), ("b/img.png", "2"), ("c/IMG.png", "3")],
        "doc.md",
    );
    assert_eq!(
        out.text,
        "![a/img.png](<doc_files/img.png>) ![b/img.png](<doc_files/img-2.png>) ![c/IMG.png](<doc_files/IMG-3.png>) ![a/img.png](<doc_files/img.png>) ![](<doc_files/img-2.png>)\n"
    );
    assert_eq!(out.assets.len(), 3);
}

#[test]
fn 코드와_frontmatter_는_그대로() {
    let src = "---\ntitle: \"[[b]]\"\nimg: ![[p.png]]\n---\n# 제목\n`[[b]]` 와 `![](p.png)`\n```\n[[b]] ![[p.png]] <img src=\"p.png\">\n```\n~~~md\n[[b]]\n~~~\n> [!note] 콜아웃\n> [[b]]\n";
    let out = export(&[("doc.md", src), ("b.md", ""), ("p.png", "")], "doc.md");
    assert_eq!(out.text, src.replace("> [[b]]", "> [b](<b.md>)"));
    assert!(out.assets.is_empty());
}

#[test]
fn crlf_유지() {
    let out = export(&[("doc.md", "[[b]]\r\n![[p.png]]\r\n"), ("b.md", ""), ("p.png", "")], "doc.md");
    assert_eq!(out.text, "[b](<b.md>)\r\n![p.png](<doc_files/p.png>)\r\n");
}

#[test]
fn 파일로_쓰기_asset_복사_원본_불변() {
    let src = "# 문서\n![[cat.png]] ![](pics/dog.png) [[b]]\n";
    let t = make(&[("wiki/doc.md", src), ("wiki/b.md", "b"), ("cat.png", "CAT"), ("wiki/pics/dog.png", "DOG")]);
    let v = Vault::open(t.path()).unwrap();
    let out_dir = tempfile::tempdir().unwrap();
    let dest = out_dir.path().join("sub/내보낸 문서.md");
    let out = write_markdown_export(&v, "wiki/doc.md", &dest).unwrap();
    assert_eq!(out.text, "# 문서\n![cat.png](<내보낸 문서_files/cat.png>) ![](<내보낸 문서_files/dog.png>) [b](<b.md>)\n");
    assert_eq!(fs::read_to_string(&dest).unwrap(), out.text);
    let files = out_dir.path().join("sub/내보낸 문서_files");
    assert_eq!(fs::read_to_string(files.join("cat.png")).unwrap(), "CAT");
    assert_eq!(fs::read_to_string(files.join("dog.png")).unwrap(), "DOG");
    // 원본 불변
    assert_eq!(fs::read_to_string(t.path().join("wiki/doc.md")).unwrap(), src);
    // 덮어쓰기
    fs::write(&dest, "old").unwrap();
    write_markdown_export(&v, "wiki/doc.md", &dest).unwrap();
    assert_eq!(fs::read_to_string(&dest).unwrap(), out.text);
    // export_markdown 은 원본 이름 기준
    assert_eq!(export_markdown(&v, "wiki/doc.md").unwrap().assets[0].target, "doc_files/cat.png");
}

#[test]
fn asset_없으면_폴더를_만들지_않음() {
    let t = make(&[("doc.md", "글\n")]);
    let v = Vault::open(t.path()).unwrap();
    let out_dir = tempfile::tempdir().unwrap();
    let dest = out_dir.path().join("x.md");
    write_markdown_export(&v, "doc.md", &dest).unwrap();
    assert!(!out_dir.path().join("x_files").exists());
}

#[test]
fn 거절() {
    let t = make(&[("doc.md", "x"), ("p.png", "")]);
    let v = Vault::open(t.path()).unwrap();
    let e = write_markdown_export(&v, "doc.md", &t.path().join("doc.md")).unwrap_err();
    assert_eq!(e.kind, ErrorKind::InvalidPath);
    assert_eq!(fs::read_to_string(t.path().join("doc.md")).unwrap(), "x");
    assert_eq!(export_markdown(&v, "p.png").unwrap_err().kind, ErrorKind::InvalidPath);
    assert_eq!(export_markdown(&v, "none.md").unwrap_err().kind, ErrorKind::InvalidPath);
    assert_eq!(export_markdown(&v, "../doc.md").unwrap_err().kind, ErrorKind::InvalidPath);
}

#[test]
fn 직렬화() {
    let out = export(&[("doc.md", "![[p.png]]"), ("p.png", "")], "doc.md");
    let json = serde_json::to_value(&out).unwrap();
    assert_eq!(json["assets"][0]["source"], "p.png");
    assert_eq!(json["assets"][0]["target"], "doc_files/p.png");
    assert!(json["text"].is_string());
}
