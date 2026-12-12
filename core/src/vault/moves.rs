//! 파일·폴더를 다른 폴더로 옮기고, 그 때문에 깨지는 링크를 고친다.
//! 규칙은 `core/README.md` 의 "문서 이동" (iOS 도 같은 규칙을 따른다).

use super::{norm_key, strip_ext, FileKind, Vault};
use crate::error::{ErrorKind, LeafError, Result};
use crate::links::{self, Span};
use serde::Serialize;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

/// 옮겨진 파일 하나 (볼트 상대경로)
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct MovedPath {
    pub from: String,
    pub to: String,
}

/// 링크를 고친 문서
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ChangedFile {
    /// 이동 **후** 경로 (옮긴 문서 자신이면 새 경로)
    pub path: String,
    /// 이 문서에서 고친 링크 수
    pub links: u32,
}

/// `move_entry` / `preview_move` 결과
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct MoveResult {
    /// 옮긴 항목의 실제 경로 (디스크의 대소문자 그대로)
    pub from: String,
    /// 새 경로
    pub to: String,
    pub is_dir: bool,
    /// 옮겨진 파일들 (폴더면 그 안의 스캔된 파일 전부, 경로순). 앱이 열린 탭·선택을 새 경로로 바꿀 때 쓴다.
    pub moved: Vec<MovedPath>,
    /// 링크를 고친 문서 (경로순). `update_links` 가 false 면 비어 있다.
    pub changed_files: Vec<ChangedFile>,
    /// 고친 링크 수 합계
    pub total_links: u32,
}

/// `from_rel`(파일 또는 폴더)을 볼트 안의 폴더 `to_dir_rel`(빈 문자열이면 볼트 루트)로 옮긴다. 이름은 그대로.
/// `update_links` 면 이동 때문에 더는 같은 문서로 해석되지 않는 링크를 고친다.
/// 파일시스템 rename 만 하고 git 커밋은 하지 않는다. 호출자가 `Vault::refresh()` 할 것.
pub fn move_entry(vault_root: impl AsRef<Path>, from_rel: &str, to_dir_rel: &str, update_links: bool) -> Result<MoveResult> {
    let plan = plan(vault_root.as_ref(), from_rel, to_dir_rel, update_links)?;
    fs::rename(&plan.src, &plan.dst)?;
    for (path, content) in &plan.contents {
        fs::write(plan.root.join(path), content)?;
    }
    Ok(plan.result)
}

/// `move_entry` 를 실제로 하지 않고 결과(바뀔 문서와 링크 수)만 계산한다. 거절 조건도 똑같이 검사한다.
pub fn preview_move(vault_root: impl AsRef<Path>, from_rel: &str, to_dir_rel: &str) -> Result<MoveResult> {
    Ok(plan(vault_root.as_ref(), from_rel, to_dir_rel, true)?.result)
}

struct Plan {
    root: PathBuf,
    src: PathBuf,
    dst: PathBuf,
    /// (이동 후 경로, 새 내용)
    contents: Vec<(String, String)>,
    result: MoveResult,
}

fn invalid(msg: String) -> LeafError {
    LeafError::new(ErrorKind::InvalidPath, msg)
}

fn plan(root: &Path, from_rel: &str, to_dir_rel: &str, update_links: bool) -> Result<Plan> {
    let vault = Vault::open(root)?;
    let root = vault.root().to_path_buf();
    let from_segs = clean_segments(from_rel)?;
    let to_segs = clean_segments(to_dir_rel)?;
    if from_segs.is_empty() {
        return Err(invalid("볼트 루트는 옮길 수 없음".into()));
    }
    let from = actual_rel(&root, &from_segs).ok_or_else(|| invalid(format!("없는 경로: {from_rel}")))?;
    let to_dir = actual_rel(&root, &to_segs).ok_or_else(|| invalid(format!("대상 폴더가 없음: {to_dir_rel}")))?;
    let src = root.join(&from);
    let target = root.join(&to_dir);
    if !target.is_dir() {
        return Err(invalid(format!("대상이 폴더가 아님: {to_dir_rel}")));
    }

    // 심볼릭 링크로 볼트 밖을 가리키는 경로 차단
    let canon_root = root.canonicalize()?;
    let canon_target = target.canonicalize()?;
    let canon_src_parent = src.parent().unwrap_or(&root).canonicalize()?;
    if !canon_target.starts_with(&canon_root) || !canon_src_parent.starts_with(&canon_root) {
        return Err(invalid(format!("볼트 밖 경로: {from_rel} → {to_dir_rel}")));
    }

    let is_dir = src.is_dir();
    if is_dir {
        let (fk, tk) = (norm_key(&from), norm_key(&to_dir));
        let inside = tk == fk || tk.starts_with(&format!("{fk}/")) || src.canonicalize().map(|c| canon_target.starts_with(c)).unwrap_or(false);
        if inside {
            return Err(invalid(format!("폴더를 자기 자신이나 하위 폴더로 옮길 수 없음: {from} → {}", show_dir(&to_dir))));
        }
    }

    let name = from.rsplit('/').next().unwrap_or(&from).to_string();
    let new_rel = if to_dir.is_empty() { name.clone() } else { format!("{to_dir}/{name}") };
    let key = norm_key(&name);
    for entry in fs::read_dir(&target)? {
        if norm_key(&entry?.file_name().to_string_lossy()) == key {
            let msg = if parent_of(&from) == to_dir {
                format!("이미 그 폴더에 있음: {from}")
            } else {
                format!("대상 폴더에 같은 이름이 이미 있음: {new_rel}")
            };
            return Err(LeafError::new(ErrorKind::AlreadyExists, msg).with_files(vec![new_rel]));
        }
    }

    // 옮겨질 파일들: 옛 경로 → 새 경로
    let prefix = format!("{from}/");
    let moved_map: HashMap<String, String> = vault
        .files()
        .iter()
        .filter(|f| f.path == from || f.path.starts_with(&prefix))
        .map(|f| (f.path.clone(), format!("{new_rel}{}", &f.path[from.len()..])))
        .collect();
    let map = |p: &str| moved_map.get(p).cloned().unwrap_or_else(|| p.to_string());
    let mut moved: Vec<MovedPath> = moved_map.iter().map(|(a, b)| MovedPath { from: a.clone(), to: b.clone() }).collect();
    moved.sort_by(|a, b| a.from.cmp(&b.from));

    let mut contents = Vec::new();
    let mut changed_files = Vec::new();
    if update_links {
        let after = vault.with_moved(&map);
        for f in vault.files().iter().filter(|f| f.kind == FileKind::Markdown) {
            let Ok(text) = vault.read_text(&f.path) else { continue };
            let new_path = map(&f.path);
            let (new_text, n) = rewrite(&vault, &after, &f.path, &new_path, &text, &map);
            if n > 0 {
                changed_files.push(ChangedFile { path: new_path.clone(), links: n });
                contents.push((new_path, new_text));
            }
        }
        changed_files.sort_by(|a, b| a.path.cmp(&b.path));
    }
    let total_links = changed_files.iter().map(|c| c.links).sum();
    let dst = root.join(&new_rel);
    Ok(Plan {
        root,
        src,
        dst,
        contents,
        result: MoveResult { from, to: new_rel, is_dir, moved, changed_files, total_links },
    })
}

fn show_dir(d: &str) -> &str {
    if d.is_empty() {
        "(볼트 루트)"
    } else {
        d
    }
}

fn parent_of(p: &str) -> &str {
    p.rsplit_once('/').map(|(d, _)| d).unwrap_or("")
}

/// 사용자가 준 상대경로를 세그먼트로. `..`, 절대 드라이브, `.git` 은 거절. `\` 도 구분자로 본다.
pub(super) fn clean_segments(rel: &str) -> Result<Vec<String>> {
    let mut out = Vec::new();
    for seg in rel.split(['/', '\\']) {
        match seg {
            "" | "." => {}
            ".." => return Err(invalid(format!("볼트 밖 경로: {rel}"))),
            s if s.len() == 2 && s.ends_with(':') && out.is_empty() => return Err(invalid(format!("볼트 밖 경로: {rel}"))),
            s if norm_key(s) == ".git" => return Err(invalid(format!(".git 경로는 쓸 수 없음: {rel}"))),
            s => out.push(s.to_string()),
        }
    }
    Ok(out)
}

/// 세그먼트마다 디스크의 실제 이름을 찾는다 (정확히 같은 이름 우선, 없으면 NFC+소문자 비교). 없으면 None.
pub(super) fn actual_rel(root: &Path, segs: &[String]) -> Option<String> {
    let mut cur = root.to_path_buf();
    let mut names: Vec<String> = Vec::new();
    for seg in segs {
        let entries: Vec<String> = fs::read_dir(&cur).ok()?.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().to_string()).collect();
        let key = norm_key(seg);
        let name = entries.iter().find(|n| *n == seg).or_else(|| entries.iter().find(|n| norm_key(n) == key))?.clone();
        cur.push(&name);
        names.push(name);
    }
    Some(names.join("/"))
}

/// 문서 하나의 링크를 고친다. (새 내용, 고친 링크 수)
fn rewrite(before: &Vault, after: &Vault, old_src: &str, new_src: &str, text: &str, map: &dyn Fn(&str) -> String) -> (String, u32) {
    let mut edits: Vec<(Span, String)> = Vec::new();
    for ws in links::wikilink_spans(text) {
        let t = &ws.link.target;
        if t.is_empty() {
            continue;
        }
        let Some(old) = before.resolve_wikilink(t) else { continue };
        let want = map(&old);
        if after.resolve_wikilink(t).as_deref() == Some(want.as_str()) {
            continue;
        }
        edits.push((ws.span, wiki_target(after, t, &want)));
    }
    for (span, href) in links::markdown_link_spans(text) {
        let Some(old) = before.resolve_relative_link(old_src, &href) else { continue };
        let want = map(&old);
        if after.resolve_relative_link(new_src, &href).as_deref() == Some(want.as_str()) {
            continue;
        }
        edits.push((span, relative_href(&href, new_src, &want)));
    }
    if edits.is_empty() {
        return (text.to_string(), 0);
    }
    // 뒤에서부터 바꿔야 앞쪽 위치가 유지된다. 겹치는 구간은 버린다(정상 문서에서는 생기지 않음).
    edits.sort_by(|a, b| (a.0.line, a.0.start).cmp(&(b.0.line, b.0.start)));
    let mut kept: Vec<(Span, String)> = Vec::new();
    for e in edits {
        if let Some(last) = kept.last() {
            if last.0.line == e.0.line && e.0.start < last.0.end {
                continue;
            }
        }
        kept.push(e);
    }
    let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
    let mut count = 0;
    for (span, new) in kept.into_iter().rev() {
        if let Some(line) = lines.get_mut(span.line) {
            if line[span.start..span.end] != new {
                line.replace_range(span.start..span.end, &new);
                count += 1;
            }
        }
    }
    (lines.join("\n"), count)
}

/// 확장자 (소문자, 점 없이). 없으면 빈 문자열.
fn ext_of(path: &str) -> String {
    let name = path.rsplit('/').next().unwrap_or(path);
    name.rsplit_once('.').map(|(_, e)| e.to_lowercase()).unwrap_or_default()
}

/// 원문이 실제 파일의 확장자까지 썼는지 (`[[a.md]]`, `[x](a.md)`)
fn wrote_ext(orig: &str, want: &str) -> bool {
    let ext = ext_of(want);
    !ext.is_empty() && norm_key(orig).ends_with(&format!(".{ext}"))
}

/// 위키링크 새 대상: 원래 `/` 가 있으면 볼트 상대 전체 경로, 없으면 이동 후 그 문서로 해석되는 최소 경로 접미사.
/// markdown 은 원래 확장자를 썼을 때만 확장자를 붙인다(생략형이 다른 파일로 해석되면 붙인다).
fn wiki_target(after: &Vault, orig: &str, want: &str) -> String {
    let is_md = FileKind::from_path(want) == FileKind::Markdown;
    let keep_ext = !is_md || wrote_ext(orig, want);
    let segs: Vec<&str> = want.split('/').collect();
    let starts: Vec<usize> = if orig.contains('/') { vec![0] } else { (0..segs.len()).rev().collect() };
    for start in starts {
        let cand = segs[start..].join("/");
        let mut forms = Vec::new();
        if !keep_ext {
            forms.push(strip_ext(&cand));
        }
        forms.push(cand);
        for f in forms {
            if after.resolve_wikilink(&f).as_deref() == Some(want) {
                return f;
            }
        }
    }
    want.to_string()
}

/// markdown 링크 새 href. `<...>`, `#헤딩`/`?쿼리` 꼬리, `/` 시작(볼트 루트 기준), `./` 접두, 확장자 생략, 퍼센트 인코딩 방식을 원문대로 따른다.
fn relative_href(orig: &str, new_src: &str, want: &str) -> String {
    let (open, inner, close) = match orig.strip_prefix('<').and_then(|s| s.strip_suffix('>')) {
        Some(i) => ("<", i, ">"),
        None => ("", orig, ""),
    };
    let cut = inner.find(['#', '?']).unwrap_or(inner.len());
    let (path_part, tail) = inner.split_at(cut);
    let decoded = links::percent_decode(path_part);
    let full_encoding = decoded != path_part;
    let target = if wrote_ext(&decoded, want) { want.to_string() } else { strip_ext(want) };

    let path = if path_part.starts_with('/') {
        format!("/{target}")
    } else {
        let dirs: Vec<&str> = parent_of(new_src).split('/').filter(|s| !s.is_empty()).collect();
        let to: Vec<&str> = target.split('/').collect();
        let mut common = 0;
        while common < dirs.len() && common < to.len() - 1 && dirs[common] == to[common] {
            common += 1;
        }
        let rel = format!("{}{}", "../".repeat(dirs.len() - common), to[common..].join("/"));
        if path_part.starts_with("./") && !rel.starts_with("../") {
            format!("./{rel}")
        } else {
            rel
        }
    };
    format!("{open}{}{tail}{close}", encode(&path, full_encoding))
}

/// `full`: 영숫자와 `-._~/` 외 모든 바이트를 `%XX`. 아니면 공백·`%`·`(`·`)` 만.
fn encode(s: &str, full: bool) -> String {
    let mut out = String::with_capacity(s.len());
    if full {
        for b in s.bytes() {
            if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
                out.push(b as char);
            } else {
                out.push_str(&format!("%{b:02X}"));
            }
        }
    } else {
        for c in s.chars() {
            match c {
                ' ' | '%' | '(' | ')' => out.push_str(&format!("%{:02X}", c as u32)),
                c => out.push(c),
            }
        }
    }
    out
}
