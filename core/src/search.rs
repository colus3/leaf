//! 단순 전문 검색: 파일명 매칭 + 본문 대소문자 무시 부분 문자열 검색.

use crate::vault::{FileKind, Vault};
use serde::Serialize;

/// 이보다 큰 파일은 본문 검색에서 건너뛴다.
const MAX_FILE_BYTES: u64 = 2 * 1024 * 1024;
const SNIPPET_CHARS: usize = 160;

#[derive(Debug, Clone, Serialize)]
pub struct SearchHit {
    pub path: String,
    /// 본문 매칭이면 1부터 시작하는 줄 번호, 파일명 매칭이면 0
    pub line: u32,
    pub snippet: String,
    pub name_match: bool,
    /// 문서 제목 (markdown 이고 제목이 있을 때)
    pub title: Option<String>,
}

impl Vault {
    /// 파일명 매칭이 먼저, 이어서 본문 매칭(파일 경로, 줄 순). `limit` 개까지.
    pub fn search(&self, query: &str, limit: usize) -> Vec<SearchHit> {
        let q = query.trim().to_lowercase();
        let mut hits = Vec::new();
        if q.is_empty() || limit == 0 {
            return hits;
        }
        for f in self.files() {
            if f.name.to_lowercase().contains(&q) {
                hits.push(SearchHit { path: f.path.clone(), line: 0, snippet: f.name.clone(), name_match: true, title: self.title(&f.path) });
            }
        }
        let mut titles: std::collections::HashMap<String, Option<String>> = Default::default();
        for f in self.files() {
            if hits.len() >= limit {
                break;
            }
            if matches!(f.kind, FileKind::Pdf | FileKind::Image) {
                continue;
            }
            let Ok(abs) = self.abs_path(&f.path) else { continue };
            if std::fs::metadata(&abs).map(|m| m.len() > MAX_FILE_BYTES).unwrap_or(true) {
                continue;
            }
            // UTF-8 이 아닌 파일(바이너리)은 건너뛴다
            let Ok(text) = std::fs::read_to_string(&abs) else { continue };
            for (i, line) in text.lines().enumerate() {
                if line.to_lowercase().contains(&q) {
                    hits.push(SearchHit { path: f.path.clone(), line: i as u32 + 1, snippet: snippet(line, &q), name_match: false, title: titles.entry(f.path.clone()).or_insert_with(|| self.title(&f.path)).clone() });
                    if hits.len() >= limit {
                        break;
                    }
                }
            }
        }
        hits.truncate(limit);
        hits
    }
}

/// 긴 줄은 매칭 위치 주변만 잘라낸다.
fn snippet(line: &str, q: &str) -> String {
    let line = line.trim();
    let chars: Vec<char> = line.chars().collect();
    if chars.len() <= SNIPPET_CHARS {
        return line.to_string();
    }
    let lower = line.to_lowercase();
    let byte_pos = lower.find(q).unwrap_or(0);
    let char_pos = lower[..byte_pos].chars().count().min(chars.len());
    let start = char_pos.saturating_sub(SNIPPET_CHARS / 4);
    let end = (start + SNIPPET_CHARS).min(chars.len());
    let mut s: String = chars[start..end].iter().collect();
    if start > 0 {
        s.insert(0, '…');
    }
    if end < chars.len() {
        s.push('…');
    }
    s
}
