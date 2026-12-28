//! 문서 하나를 다른 앱(GitHub, VS Code, Typora 등)에서도 깨지지 않는 표준 markdown 으로 내보낸다.
//! 규칙은 `core/README.md` 의 "md 로 내보내기" (iOS 도 같은 규칙을 Swift 로 따른다). 원본 문서는 바꾸지 않는다.

use super::{norm_key, FileKind, Vault};
use crate::error::{ErrorKind, LeafError, Result};
use crate::links;
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use unicode_general_category::{get_general_category, GeneralCategory as Gc};

/// 내보낸 markdown
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ExportedMarkdown {
    /// 바뀐 markdown
    pub text: String,
    /// 함께 복사할 파일 (처음 나온 순서)
    pub assets: Vec<ExportAsset>,
}

/// 내보낸 문서 옆에 복사할 파일 하나
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ExportAsset {
    /// 볼트 상대경로 (원본 파일)
    pub source: String,
    /// 내보낸 md 기준 상대경로 (`/` 구분), 예: `문서이름_files/img.png`
    pub target: String,
}

/// 문서 `rel_path` 를 표준 markdown 으로 바꾼다 (파일은 쓰지 않는다).
/// asset 폴더 이름은 원본 문서 이름 기준(`<원본 stem>_files`). 다른 이름으로 저장하면 `write_markdown_export` 를 쓴다.
pub fn export_markdown(vault: &Vault, rel_path: &str) -> Result<ExportedMarkdown> {
    let stem = file_stem(rel_path.rsplit('/').next().unwrap_or(rel_path));
    export_with_stem(vault, rel_path, &stem)
}

/// 문서 `rel_path` 를 내보내 `dest_md` 에 쓰고, asset 을 `dest_md` 옆 `<dest stem>_files/` 로 복사한다.
/// 이미 있는 파일은 덮어쓴다(확인은 호출자 몫). 없는 상위 폴더는 만든다. 원본 문서 자신에 쓰려 하면 거절(`invalid_path`).
pub fn write_markdown_export(vault: &Vault, rel_path: &str, dest_md: &Path) -> Result<ExportedMarkdown> {
    let stem = dest_md.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    if stem.is_empty() {
        return Err(invalid(format!("저장할 파일 이름이 없음: {}", dest_md.display())));
    }
    let src = vault.abs_path(rel_path)?;
    if same_file(&src, dest_md) {
        return Err(invalid(format!("원본 문서에 덮어쓸 수 없음: {}", dest_md.display())));
    }
    let out = export_with_stem(vault, rel_path, &stem)?;
    let base = dest_md.parent().map(Path::to_path_buf).unwrap_or_default();
    if !base.as_os_str().is_empty() {
        fs::create_dir_all(&base)?;
    }
    fs::write(dest_md, &out.text)?;
    for a in &out.assets {
        let to: PathBuf = a.target.split('/').fold(base.clone(), |p, s| p.join(s));
        let from = vault.abs_path(&a.source)?;
        if same_file(&from, &to) {
            continue;
        }
        if let Some(dir) = to.parent() {
            fs::create_dir_all(dir)?;
        }
        fs::copy(&from, &to)?;
    }
    Ok(out)
}

fn invalid(msg: String) -> LeafError {
    LeafError::new(ErrorKind::InvalidPath, msg)
}

/// 두 경로가 같은 파일인지 (둘 다 있을 때만 참)
fn same_file(a: &Path, b: &Path) -> bool {
    let (Ok(ma), Ok(mb)) = (fs::metadata(a), fs::metadata(b)) else { return false };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if ma.dev() == mb.dev() && ma.ino() == mb.ino() {
            return true;
        }
    }
    let _ = (ma, mb);
    // Windows: canonicalize 는 디스크의 실제 대소문자로 돌려준다
    matches!((a.canonicalize(), b.canonicalize()), (Ok(x), Ok(y)) if x == y)
}

/// 파일 이름에서 마지막 확장자를 뗀다 (`.` 으로 시작하는 이름은 그대로)
fn file_stem(name: &str) -> String {
    match name.rsplit_once('.') {
        Some((s, _)) if !s.is_empty() => s.to_string(),
        _ => name.to_string(),
    }
}

/// 렌더러 `leaf.js` 의 `slugify` 와 같다:
/// `trim()` → `toLowerCase()` → 공백 연속(`\s+`)을 `-` 하나로 → 문자(`\p{L}`)·숫자(`\p{N}`)·`-`·`_` 외 제거.
pub fn slugify(text: &str) -> String {
    let lower = text.trim_matches(js_space).to_lowercase();
    let mut out = String::with_capacity(lower.len());
    let mut in_space = false;
    for c in lower.chars() {
        if js_space(c) {
            if !in_space {
                out.push('-');
            }
            in_space = true;
            continue;
        }
        in_space = false;
        if c == '-' || c == '_' || is_letter_or_number(c) {
            out.push(c);
        }
    }
    out
}

/// JavaScript 정규식 `\s` (= `String.prototype.trim` 이 지우는 문자)
fn js_space(c: char) -> bool {
    matches!(c, '\t' | '\n' | '\u{0B}' | '\u{0C}' | '\r' | ' ' | '\u{A0}' | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{2028}' | '\u{2029}' | '\u{202F}' | '\u{205F}' | '\u{3000}' | '\u{FEFF}')
}

fn is_letter_or_number(c: char) -> bool {
    matches!(
        get_general_category(c),
        Gc::UppercaseLetter
            | Gc::LowercaseLetter
            | Gc::TitlecaseLetter
            | Gc::ModifierLetter
            | Gc::OtherLetter
            | Gc::DecimalNumber
            | Gc::LetterNumber
            | Gc::OtherNumber
    )
}

/// 이미지로 보는 확장자 (렌더러 IMAGE_RE + FileKind::Image)
fn is_image(path: &str) -> bool {
    let ext = path.rsplit_once('.').map(|(_, e)| e.to_lowercase()).unwrap_or_default();
    matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "gif" | "svg" | "webp" | "avif" | "heic" | "bmp" | "ico")
}

/// markdown 링크 `<...>` 안에 넣을 경로: `%` `#` `?` `<` `>` 만 퍼센트 인코딩 (공백·한글은 그대로)
fn md_path(s: &str) -> String {
    encode(s, "%#?<>")
}

/// HTML 속성(`src="..."`)에 넣을 경로: 위에 더해 공백 `"` `'` `&` 도 인코딩
fn html_path(s: &str) -> String {
    encode(s, "%#?<> \"'&")
}

fn encode(s: &str, chars: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if chars.contains(c) {
            out.push_str(&format!("%{:02X}", c as u32));
        } else {
            out.push(c);
        }
    }
    out
}

/// 링크 텍스트·alt 에 넣을 때 `\` `[` `]` 를 이스케이프
fn md_label(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if matches!(c, '\\' | '[' | ']') {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

/// 볼트 경로 `to` 를 문서 `from` 의 폴더 기준 상대경로로
fn relative_to(from: &str, to: &str) -> String {
    let dirs: Vec<&str> = from.rsplit_once('/').map(|(d, _)| d.split('/').collect()).unwrap_or_default();
    let segs: Vec<&str> = to.split('/').collect();
    let mut common = 0;
    while common < dirs.len() && common < segs.len() - 1 && dirs[common] == segs[common] {
        common += 1;
    }
    format!("{}{}", "../".repeat(dirs.len() - common), segs[common..].join("/"))
}

/// 표시 이름: 경로 마지막 이름, markdown 이면 확장자 없이
fn display_name(path: &str) -> String {
    let name = path.rsplit('/').next().unwrap_or(path);
    if FileKind::from_path(name) == FileKind::Markdown {
        file_stem(name)
    } else {
        name.to_string()
    }
}

/// `|80` → (80, None), `|80x60` → (80, Some(60)). 크기가 아니면 None.
fn parse_size(alias: &str) -> Option<(String, Option<String>)> {
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    if digits(alias) {
        return Some((alias.to_string(), None));
    }
    let (w, h) = alias.split_once('x')?;
    (digits(w) && digits(h)).then(|| (w.to_string(), Some(h.to_string())))
}

/// asset 폴더 안의 이름 배정 (같은 원본은 같은 이름, 다른 원본끼리 이름이 겹치면 `-2`, `-3` …)
struct Assets {
    dir: String,
    list: Vec<ExportAsset>,
    by_source: HashMap<String, String>,
    /// 이미 쓴 이름 (NFC+소문자: 대소문자 무시 파일시스템에서도 겹치지 않게)
    used: HashSet<String>,
}

impl Assets {
    fn add(&mut self, source: &str) -> String {
        if let Some(t) = self.by_source.get(source) {
            return t.clone();
        }
        let name = source.rsplit('/').next().unwrap_or(source);
        let (base, ext) = match name.rsplit_once('.') {
            Some((b, e)) if !b.is_empty() => (b.to_string(), format!(".{e}")),
            _ => (name.to_string(), String::new()),
        };
        let mut cand = name.to_string();
        let mut n = 2;
        while self.used.contains(&norm_key(&cand)) {
            cand = format!("{base}-{n}{ext}");
            n += 1;
        }
        self.used.insert(norm_key(&cand));
        let target = format!("{}/{cand}", self.dir);
        self.by_source.insert(source.to_string(), target.clone());
        self.list.push(ExportAsset { source: source.to_string(), target: target.clone() });
        target
    }
}

/// frontmatter 의 마지막 줄 번호(`text.split('\n')` 기준, 닫는 `---` 줄). 없으면 None.
fn frontmatter_end(text: &str) -> Option<usize> {
    let mut lines = text.split('\n');
    if lines.next()?.trim_start_matches('\u{feff}').trim_end_matches('\r') != "---" {
        return None;
    }
    lines.position(|l| l.trim_end() == "---").map(|i| i + 1)
}

struct Edit {
    line: usize,
    start: usize,
    end: usize,
    text: String,
}

fn export_with_stem(vault: &Vault, rel: &str, stem: &str) -> Result<ExportedMarkdown> {
    if FileKind::from_path(rel) != FileKind::Markdown {
        return Err(invalid(format!("markdown 문서가 아님: {rel}")));
    }
    let path = vault.abs_path(rel)?;
    if !path.is_file() {
        return Err(invalid(format!("없는 문서: {rel}")));
    }
    let text = fs::read_to_string(&path)?;
    let mut assets = Assets { dir: format!("{stem}_files"), list: Vec::new(), by_source: HashMap::new(), used: HashSet::new() };
    let mut edits: Vec<Edit> = Vec::new();
    let fm_end = frontmatter_end(&text);
    let skip = |line: usize| fm_end.is_some_and(|end| line <= end);

    // 1. 위키링크·임베드
    for ws in links::wikilink_spans(&text) {
        if skip(ws.full.line) {
            continue;
        }
        if let Some(new) = convert_wikilink(vault, rel, &ws.link, &mut assets) {
            edits.push(Edit { line: ws.full.line, start: ws.full.start, end: ws.full.end, text: new });
        }
    }

    // 2. 일반 markdown 이미지 `![](경로)`, HTML `<img src="경로">`
    for (no, line) in links::text_lines(&text) {
        let line_no = no as usize - 1;
        if skip(line_no) {
            continue;
        }
        let local = |dest: &str| vault.resolve_relative_link(rel, dest).filter(|p| FileKind::from_path(p) != FileKind::Markdown);
        for (start, end, dest) in markdown_image_dests(&line) {
            if let Some(src) = local(&dest) {
                let target = assets.add(&src);
                edits.push(Edit { line: line_no, start, end, text: format!("<{}>", md_path(&target)) });
            }
        }
        for (start, end, dest) in html_img_srcs(&line) {
            if let Some(src) = local(&dest) {
                let target = assets.add(&src);
                edits.push(Edit { line: line_no, start, end, text: html_path(&target) });
            }
        }
    }

    // 뒤에서부터 바꿔야 앞쪽 위치가 유지된다. 겹치는 구간은 버린다(정상 문서에서는 생기지 않음).
    edits.sort_by_key(|e| (e.line, e.start));
    let mut kept: Vec<Edit> = Vec::new();
    for e in edits {
        if kept.last().is_some_and(|l| l.line == e.line && e.start < l.end) {
            continue;
        }
        kept.push(e);
    }
    let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
    for e in kept.into_iter().rev() {
        if let Some(line) = lines.get_mut(e.line) {
            line.replace_range(e.start..e.end, &e.text);
        }
    }
    Ok(ExportedMarkdown { text: lines.join("\n"), assets: assets.list })
}

/// 위키링크 하나를 표준 markdown 으로. None 이면 그대로 둔다.
fn convert_wikilink(vault: &Vault, rel: &str, l: &links::WikiLink, assets: &mut Assets) -> Option<String> {
    let alias = l.alias.as_deref().map(str::trim).filter(|a| !a.is_empty());
    let heading = l.heading.as_deref().map(str::trim).filter(|h| !h.is_empty());
    let page = l.target.as_str();

    // `[[#헤딩]]`: 같은 문서 안
    if page.is_empty() {
        let h = heading?;
        return Some(format!("[{}](#{})", md_label(alias.unwrap_or(h)), slugify(h)));
    }
    let resolved = vault.resolve_wikilink(page);
    let size = if l.embed { alias.and_then(parse_size) } else { None };

    // 못 찾음: 텍스트만 (라벨, 없으면 렌더러가 보여 주는 이름)
    let Some(found) = resolved else {
        let label = match (alias, size.is_some()) {
            (Some(a), false) => a.to_string(),
            _ => match heading {
                Some(h) if !l.embed => format!("{page} › {h}"),
                _ => page.to_string(),
            },
        };
        return Some(label);
    };
    let kind = FileKind::from_path(&found);

    // 임베드: 이미지·기타 파일은 asset 으로
    if l.embed && kind != FileKind::Markdown {
        let target = assets.add(&found);
        if is_image(&found) {
            return Some(match size {
                Some((w, h)) => {
                    let height = h.map(|h| format!(" height=\"{h}\"")).unwrap_or_default();
                    format!("<img src=\"{}\" width=\"{w}\"{height}>", html_path(&target))
                }
                None => format!("![{}](<{}>)", md_label(alias.unwrap_or(page)), md_path(&target)),
            });
        }
        let name = found.rsplit('/').next().unwrap_or(&found);
        let label = if size.is_some() { name } else { alias.unwrap_or(name) };
        return Some(format!("[{}](<{}>)", md_label(label), md_path(&target)));
    }

    // 문서 링크 (md 임베드 포함)
    let name = display_name(&found);
    let label = match (alias, heading) {
        (Some(a), _) if size.is_none() => a.to_string(),
        (_, Some(h)) => format!("{name} › {h}"),
        _ => name,
    };
    let anchor = heading.map(|h| format!("#{}", slugify(h))).unwrap_or_default();
    let href = if found == rel && !anchor.is_empty() { anchor } else { format!("<{}{anchor}>", md_path(&relative_to(rel, &found))) };
    Some(format!("[{}]({href})", md_label(&label)))
}

/// `![alt](dest "title")` 의 dest 구간 (줄 안 바이트 start..end, `<...>` 포함)과 dest 값 (`<>` 제외)
fn markdown_image_dests(line: &str) -> Vec<(usize, usize, String)> {
    let b = line.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i + 1 < b.len() {
        if !(b[i] == b'!' && b[i + 1] == b'[' && b.get(i + 2) != Some(&b'[') && (i == 0 || b[i - 1] != b'\\')) {
            i += 1;
            continue;
        }
        // 짝이 맞는 `]` 찾기
        let mut j = i + 2;
        let mut depth = 1;
        while j < b.len() {
            match b[j] {
                b'\\' => j += 1,
                b'[' => depth += 1,
                b']' => {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
                _ => {}
            }
            j += 1;
        }
        if j >= b.len() || b.get(j + 1) != Some(&b'(') {
            i += 2;
            continue;
        }
        let mut k = j + 2;
        while k < b.len() && (b[k] == b' ' || b[k] == b'\t') {
            k += 1;
        }
        let start = k;
        let (end, dest) = if b.get(k) == Some(&b'<') {
            match line[k + 1..].find('>') {
                Some(gt) => (k + 1 + gt + 1, line[k + 1..k + 1 + gt].to_string()),
                None => {
                    i = k;
                    continue;
                }
            }
        } else {
            let mut paren = 0;
            let mut e = k;
            while e < b.len() {
                match b[e] {
                    b' ' | b'\t' => break,
                    b'(' => paren += 1,
                    b')' if paren == 0 => break,
                    b')' => paren -= 1,
                    _ => {}
                }
                e += 1;
            }
            (e, line[k..e].to_string())
        };
        if !dest.is_empty() && line[end..].contains(')') {
            out.push((start, end, dest));
        }
        i = end.max(i + 2);
    }
    out
}

/// `<img ... src="dest">` 의 src 값 구간 (따옴표 안쪽)과 값
fn html_img_srcs(line: &str) -> Vec<(usize, usize, String)> {
    let lower = line.to_ascii_lowercase();
    let mut out = Vec::new();
    let mut from = 0;
    while let Some(p) = lower[from..].find("<img") {
        let tag_start = from + p + 4;
        let Some(len) = lower[tag_start..].find('>') else { break };
        let tag_end = tag_start + len;
        if !lower[tag_start..].starts_with(|c: char| c.is_ascii_whitespace() || c == '/') {
            from = tag_start;
            continue;
        }
        let tag = &lower[tag_start..tag_end];
        let mut search = 0;
        while let Some(q) = tag[search..].find("src") {
            let at = search + q;
            search = at + 3;
            if at == 0 || !tag.as_bytes()[at - 1].is_ascii_whitespace() {
                continue;
            }
            let rest = &tag[at + 3..];
            let after_eq = rest.trim_start();
            let Some(v) = after_eq.strip_prefix('=') else { continue };
            let v_trim = v.trim_start();
            let v_off = tag_start + at + 3 + (rest.len() - v_trim.len());
            let (s, e) = match v_trim.chars().next() {
                Some(qc @ ('"' | '\'')) => match v_trim[1..].find(qc) {
                    Some(n) => (v_off + 1, v_off + 1 + n),
                    None => break,
                },
                Some(_) => (v_off, v_off + v_trim.find(|c: char| c.is_ascii_whitespace()).unwrap_or(v_trim.len())),
                None => break,
            };
            if e > s {
                out.push((s, e, line[s..e].to_string()));
            }
            break;
        }
        from = tag_end;
    }
    out
}
