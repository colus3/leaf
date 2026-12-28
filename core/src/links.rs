//! `[[이름]]`, `[[이름|별칭]]`, `[[이름#헤딩]]`, `![[임베드]]` 파싱과 백링크.

use crate::vault::{FileKind, Vault};
use serde::Serialize;

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct WikiLink {
    /// 원문 `[[...]]` 안의 이름 부분 (`#헤딩`, `|별칭` 제외). `[[#헤딩]]`이면 빈 문자열(같은 문서).
    pub target: String,
    pub heading: Option<String>,
    /// `|` 뒤. 임베드의 `|120` 같은 크기 지정도 여기에 들어온다.
    pub alias: Option<String>,
    /// `![[...]]`
    pub embed: bool,
    /// 1부터 시작하는 줄 번호
    pub line: u32,
    /// 해석된 파일의 상대경로. 못 찾으면 None. (`Vault::outgoing_links` 가 채운다)
    pub resolved: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Backlink {
    /// 링크를 가진 문서
    pub source: String,
    pub line: u32,
    /// 링크가 있는 줄 (앞뒤 공백 제거)
    pub snippet: String,
}

/// 코드 블록(``` / ~~~)과 인라인 코드 안의 링크는 무시한다.
pub fn parse_wikilinks(text: &str) -> Vec<WikiLink> {
    wikilink_spans(text).into_iter().map(|s| s.link).collect()
}

/// 원문 안의 링크 위치. `line` 은 0부터 시작하는 줄 번호(`text.split('\n')` 기준),
/// `start..end` 는 그 줄 안의 바이트 구간 (위키링크는 대상 이름, markdown 링크는 href).
#[derive(Debug, Clone)]
pub(crate) struct Span {
    pub line: usize,
    pub start: usize,
    pub end: usize,
}

/// 위키링크와 그 대상 이름의 위치 (링크 갱신용)
pub(crate) struct WikiSpan {
    pub span: Span,
    /// `[[...]]` 전체 구간 (임베드면 앞의 `!` 포함). 내보내기에서 링크를 통째로 바꿀 때 쓴다.
    pub full: Span,
    pub link: WikiLink,
}

pub(crate) fn wikilink_spans(text: &str) -> Vec<WikiSpan> {
    let mut out = Vec::new();
    for (no, line) in text_lines(text) {
        parse_line(&line, no, &mut out);
    }
    out
}

/// 인라인 코드(`...`) 구간을 같은 길이의 공백으로 가린다.
fn mask_inline_code(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut in_code = false;
    for c in line.chars() {
        if c == '`' {
            in_code = !in_code;
            out.push(' ');
        } else if in_code {
            out.extend(std::iter::repeat(' ').take(c.len_utf8()));
        } else {
            out.push(c);
        }
    }
    out
}

/// 코드 블록 밖의 줄만 (줄 번호, 인라인 코드를 가린 줄)로 돌려준다.
pub(crate) fn text_lines(text: &str) -> Vec<(u32, String)> {
    let mut out = Vec::new();
    let mut fence: Option<char> = None;
    for (i, line) in text.lines().enumerate() {
        let t = line.trim_start();
        if let Some(c) = fence {
            if t.starts_with(&c.to_string().repeat(3)) {
                fence = None;
            }
            continue;
        }
        if t.starts_with("```") || t.starts_with("~~~") {
            fence = t.chars().next();
            continue;
        }
        out.push((i as u32 + 1, mask_inline_code(line)));
    }
    out
}

/// `[텍스트](href)` 의 href 목록 (줄 번호, href). 제목(`"title"`)은 버린다.
pub fn parse_markdown_links(text: &str) -> Vec<(u32, String)> {
    markdown_link_spans(text).into_iter().map(|(s, href)| (s.line as u32 + 1, href)).collect()
}

/// markdown 링크 href 와 원문 위치 (링크 갱신용)
pub(crate) fn markdown_link_spans(text: &str) -> Vec<(Span, String)> {
    let mut out = Vec::new();
    for (no, line) in text_lines(text) {
        let mut rest = line.as_str();
        let mut offset = 0;
        while let Some(i) = rest.find("](") {
            let head = &line[..offset + i];
            let after = &rest[i + 2..];
            if let (true, Some(end)) = (head.contains('['), after.find(')')) {
                let inner = &after[..end];
                let lead = inner.len() - inner.trim_start().len();
                let href = inner.split_whitespace().next().unwrap_or("");
                if !href.is_empty() {
                    let start = offset + i + 2 + lead;
                    out.push((Span { line: no as usize - 1, start, end: start + href.len() }, href.to_string()));
                }
                offset += i + 2 + end + 1;
                rest = &line[offset..];
            } else {
                offset += i + 2;
                rest = &line[offset..];
            }
        }
    }
    out
}

pub(crate) fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() && s.is_char_boundary(i + 1) && s.is_char_boundary(i + 3) {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_line(line: &str, no: u32, out: &mut Vec<WikiSpan>) {
    let b = line.as_bytes();
    let mut i = 0;
    let mut in_code = false;
    while i < b.len() {
        match b[i] {
            b'`' => {
                in_code = !in_code;
                i += 1;
            }
            b'[' if !in_code && b.get(i + 1) == Some(&b'[') => {
                let embed = i > 0 && b[i - 1] == b'!';
                let start = i + 2;
                match line[start..].find("]]") {
                    Some(len) => {
                        let inner = &line[start..start + len];
                        if !inner.is_empty() && !inner.contains('[') {
                            let link = make_link(inner, embed, no);
                            // 대상 이름 구간: `|`, `#` 앞부분에서 앞뒤 공백을 뺀 곳
                            let name_end = inner.find(['|', '#']).unwrap_or(inner.len());
                            let name = &inner[..name_end];
                            let lead = name.len() - name.trim_start().len();
                            let s = start + lead;
                            let span = Span { line: no as usize - 1, start: s, end: s + name.trim().len() };
                            let full = Span { line: no as usize - 1, start: if embed { i - 1 } else { i }, end: start + len + 2 };
                            out.push(WikiSpan { span, full, link });
                        }
                        i = start + len + 2;
                    }
                    None => i += 2,
                }
            }
            _ => i += 1,
        }
    }
}

fn make_link(inner: &str, embed: bool, line: u32) -> WikiLink {
    let (name_part, alias) = match inner.split_once('|') {
        Some((n, a)) => (n, Some(a.trim().to_string())),
        None => (inner, None),
    };
    let (target, heading) = match name_part.split_once('#') {
        Some((n, h)) => (n.trim().to_string(), Some(h.trim().to_string())),
        None => (name_part.trim().to_string(), None),
    };
    WikiLink { target, heading, alias, embed, line, resolved: None }
}

/// 위키링크와 상대 markdown 링크 모두 인식. 같은 문서에서 같은 대상을 여러 번 링크해도 첫 줄 하나만.
pub(crate) fn backlinks(vault: &Vault, rel: &str) -> Vec<Backlink> {
    let mut out = Vec::new();
    for f in vault.files().iter().filter(|f| f.kind == FileKind::Markdown && f.path != rel) {
        let Ok(text) = vault.read_text(&f.path) else { continue };
        let lines: Vec<&str> = text.lines().collect();
        let mut first: Option<u32> = None;
        let mut hit = |line: u32| first = Some(first.map_or(line, |l| l.min(line)));
        for l in parse_wikilinks(&text) {
            if !l.target.is_empty() && vault.resolve_wikilink(&l.target).as_deref() == Some(rel) {
                hit(l.line);
            }
        }
        for (line, href) in parse_markdown_links(&text) {
            if vault.resolve_relative_link(&f.path, &href).as_deref() == Some(rel) {
                hit(line);
            }
        }
        if let Some(line) = first {
            let snippet = lines.get(line as usize - 1).map(|s| s.trim().chars().take(160).collect()).unwrap_or_default();
            out.push(Backlink { source: f.path.clone(), line, snippet });
        }
    }
    out
}
