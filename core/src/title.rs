//! 문서 제목 추출: frontmatter `title` > 첫 h1 (코드 블록 안의 `#` 무시) > None.

use crate::vault::{FileKind, Vault};
use std::collections::HashMap;

/// markdown 본문에서 제목을 뽑는다. 없으면 None (호출 쪽이 파일명을 쓴다).
pub fn extract_title(text: &str) -> Option<String> {
    let text = text.trim_start_matches('\u{feff}');
    let mut body = text;
    // frontmatter 는 문서 맨 앞 `---` 줄로 시작해 다음 `---` 줄로 끝난다
    if let Some(rest) = text.strip_prefix("---\n").or_else(|| text.strip_prefix("---\r\n")) {
        let mut pos = 0;
        let mut closed = None;
        for line in rest.split_inclusive('\n') {
            if line.trim_end() == "---" {
                closed = Some(pos + line.len());
                break;
            }
            pos += line.len();
        }
        if let Some(end) = closed {
            for line in rest[..pos].lines() {
                if let Some(v) = line.strip_prefix("title:") {
                    let v = v.trim().trim_matches(|c| c == '"' || c == '\'').trim();
                    if !v.is_empty() {
                        return Some(v.to_string());
                    }
                }
            }
            body = &rest[end..];
        }
    }
    let mut fence: Option<char> = None;
    for line in body.lines() {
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
        // 들여쓰기 4칸 이상은 코드 블록이므로 h1 이 아니다
        if line.len() - t.len() < 4 {
            if let Some(h) = t.strip_prefix("# ").or_else(|| t.strip_prefix("#\t")) {
                let h = h.trim().trim_end_matches('#').trim();
                if !h.is_empty() {
                    return Some(h.to_string());
                }
            }
        }
    }
    None
}

impl Vault {
    /// 문서 제목. markdown 이 아니거나 읽을 수 없거나 제목이 없으면 None.
    pub fn title(&self, rel: &str) -> Option<String> {
        if FileKind::from_path(rel) != FileKind::Markdown {
            return None;
        }
        extract_title(&self.read_text(rel).ok()?)
    }

    /// 제목이 있는 모든 markdown 문서의 경로 → 제목. 트리에 제목을 붙일 때 한 번에 쓴다
    /// (파일을 모두 읽으므로 스캔/refresh 뒤 한 번만 호출하고 캐시할 것).
    pub fn titles(&self) -> HashMap<String, String> {
        self.files()
            .iter()
            .filter(|f| f.kind == FileKind::Markdown)
            .filter_map(|f| self.title(&f.path).map(|t| (f.path.clone(), t)))
            .collect()
    }
}

/// frontmatter 블록(`---` 사이)의 내용. 문서 맨 앞이 `---` 줄이 아니거나 닫히지 않으면 None.
fn frontmatter(text: &str) -> Option<&str> {
    let text = text.trim_start_matches('\u{feff}');
    let rest = text.strip_prefix("---\n").or_else(|| text.strip_prefix("---\r\n"))?;
    let mut pos = 0;
    for line in rest.split_inclusive('\n') {
        if line.trim_end() == "---" {
            return Some(&rest[..pos]);
        }
        pos += line.len();
    }
    None
}

fn unquote(s: &str) -> String {
    s.trim().trim_matches(|c| c == '"' || c == '\'').trim().to_string()
}

/// frontmatter 의 `aliases`(또는 `alias`): `[a, b]`, `a`, `a, b` 한 줄 형태와 `- a` 줄 목록을 모두 읽는다.
pub fn extract_aliases(text: &str) -> Vec<String> {
    let Some(fm) = frontmatter(text) else { return Vec::new() };
    let mut out = Vec::new();
    let mut lines = fm.lines().peekable();
    while let Some(line) = lines.next() {
        let Some((key, value)) = line.split_once(':') else { continue };
        if line.starts_with(char::is_whitespace) || !matches!(key.trim().to_lowercase().as_str(), "aliases" | "alias") {
            continue;
        }
        let value = value.trim();
        if value.is_empty() {
            // 블록 목록
            while let Some(next) = lines.peek() {
                let t = next.trim_start();
                if let Some(item) = t.strip_prefix("- ").or_else(|| t.strip_prefix("-").filter(|r| r.is_empty())) {
                    out.push(unquote(item));
                    lines.next();
                } else if t.is_empty() {
                    lines.next();
                } else {
                    break;
                }
            }
        } else {
            let inner = value.strip_prefix('[').and_then(|v| v.strip_suffix(']')).unwrap_or(value);
            out.extend(inner.split(',').map(unquote));
        }
    }
    out.retain(|a| !a.is_empty());
    out
}
