//! `leaf read` 의 터미널 표시: markdown 을 ANSI 색으로 보기 좋게 바꾼다 (외부 크레이트 없음).
//! 완전한 CommonMark 파서가 아니라 읽기 편하게 하는 정도다: 헤딩, 목록, 인용·callout, 코드 블록,
//! 인라인 코드, 굵게·기울임, 링크, `[[위키링크]]`, frontmatter, 가로줄.
//! 출력이 터미널이 아니면 쓰지 않는다 (원문 그대로).

use std::io::Write;

const RESET: &str = "\x1b[0m";
const BOLD: &str = "\x1b[1m";
const DIM: &str = "\x1b[2m";
const ITALIC: &str = "\x1b[3m";
const UNDERLINE: &str = "\x1b[4m";
const GREEN: &str = "\x1b[32m";
const YELLOW: &str = "\x1b[33m";
const BLUE: &str = "\x1b[34m";
const MAGENTA: &str = "\x1b[35m";
const CYAN: &str = "\x1b[36m";

/// markdown → ANSI 텍스트
pub fn render(src: &str) -> String {
    let mut out = String::with_capacity(src.len() * 2);
    let mut lines = src.lines().peekable();

    // frontmatter: 첫 줄이 --- 이면 다음 --- 까지 흐리게
    if lines.peek().map(|l| l.trim_end() == "---").unwrap_or(false) {
        let mut block = Vec::new();
        lines.next();
        let mut closed = false;
        for l in lines.by_ref() {
            if l.trim_end() == "---" || l.trim_end() == "..." {
                closed = true;
                break;
            }
            block.push(l);
        }
        if closed {
            for l in block {
                out.push_str(&format!("{DIM}{l}{RESET}\n"));
            }
            out.push_str(&format!("{DIM}{}{RESET}\n", "─".repeat(40)));
        } else {
            // 닫히지 않으면 frontmatter 가 아니다
            out.push_str("---\n");
            for l in block {
                out.push_str(&inline(l));
                out.push('\n');
            }
        }
    }

    let mut fence: Option<String> = None; // 열린 코드 블록의 울타리 (``` 또는 ~~~)
    for line in lines {
        let trimmed = line.trim_start();
        if let Some(f) = &fence {
            if trimmed.starts_with(f.as_str()) && trimmed.trim_end().chars().all(|c| c == f.chars().next().unwrap()) {
                fence = None;
                out.push_str(&format!("{DIM}  └{RESET}\n"));
            } else {
                out.push_str(&format!("{DIM}  │{RESET} {YELLOW}{line}{RESET}\n"));
            }
            continue;
        }
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            let ch = &trimmed[..1];
            let n = trimmed.chars().take_while(|c| c.to_string() == ch).count();
            fence = Some(ch.repeat(n));
            let lang = trimmed[n..].trim();
            out.push_str(&format!("{DIM}  ┌ {lang}{RESET}\n"));
            continue;
        }
        out.push_str(&block_line(line));
        out.push('\n');
    }
    out
}

fn block_line(line: &str) -> String {
    let indent_len = line.len() - line.trim_start().len();
    let indent = &line[..indent_len];
    let t = line.trim_start();

    // 헤딩
    let hashes = t.chars().take_while(|&c| c == '#').count();
    if (1..=6).contains(&hashes) && (t.len() == hashes || t[hashes..].starts_with(' ')) && indent_len < 4 {
        let text = t[hashes..].trim().trim_end_matches('#').trim_end();
        let color = match hashes {
            1 => MAGENTA,
            2 => GREEN,
            3 => CYAN,
            _ => BLUE,
        };
        let body = inline_in(text, &format!("{BOLD}{color}"));
        return match hashes {
            1 => format!("\n{BOLD}{color}{UNDERLINE}{body}{RESET}"),
            2 => format!("\n{BOLD}{color}{body}{RESET}"),
            _ => format!("{BOLD}{color}{} {body}{RESET}", "#".repeat(hashes)),
        };
    }
    // 가로줄
    let compact: String = t.chars().filter(|c| !c.is_whitespace()).collect();
    if compact.len() >= 3 && (compact.chars().all(|c| c == '-') || compact.chars().all(|c| c == '*') || compact.chars().all(|c| c == '_')) {
        return format!("{DIM}{}{RESET}", "─".repeat(40));
    }
    // 인용·callout
    if t.starts_with('>') {
        let mut depth = 0;
        let mut rest = t;
        while let Some(r) = rest.strip_prefix('>') {
            depth += 1;
            rest = r.strip_prefix(' ').unwrap_or(r);
        }
        let bar = format!("{CYAN}{}{RESET}", "▎".repeat(depth));
        // > [!note] 제목
        if let Some(c) = rest.strip_prefix("[!") {
            if let Some(end) = c.find(']') {
                let kind = c[..end].to_string();
                let title = c[end + 1..].trim_start_matches(['+', '-']).trim();
                let label = if title.is_empty() { kind.to_uppercase() } else { format!("{} · {}", kind.to_uppercase(), title) };
                return format!("{indent}{bar} {BOLD}{CYAN}{}{RESET}", inline_in(&label, &format!("{BOLD}{CYAN}")));
            }
        }
        return format!("{indent}{bar} {ITALIC}{}{RESET}", inline_in(&block_line(rest), ITALIC));
    }
    // 목록: -, *, +, 1. 1)
    if let Some((marker, rest)) = list_item(t) {
        let (check, rest) = if let Some(r) = rest.strip_prefix("[ ] ") {
            (format!("{DIM}☐{RESET} "), r)
        } else if let Some(r) = rest.strip_prefix("[x] ").or_else(|| rest.strip_prefix("[X] ")) {
            (format!("{GREEN}☑{RESET} "), r)
        } else {
            (String::new(), rest)
        };
        return format!("{indent}{YELLOW}{marker}{RESET} {check}{}", inline(rest));
    }
    // 표의 구분 줄은 흐리게
    if t.starts_with('|') {
        if t.chars().all(|c| matches!(c, '|' | '-' | ':' | ' ')) {
            return format!("{indent}{DIM}{t}{RESET}");
        }
        return format!("{indent}{}", inline(t).replace('|', &format!("{DIM}│{RESET}")));
    }
    format!("{indent}{}", inline(t))
}

fn list_item(t: &str) -> Option<(String, &str)> {
    for m in ["- ", "* ", "+ "] {
        if let Some(r) = t.strip_prefix(m) {
            return Some(("•".into(), r));
        }
    }
    let digits = t.chars().take_while(|c| c.is_ascii_digit()).count();
    if digits > 0 && digits < 10 {
        let rest = &t[digits..];
        if let Some(r) = rest.strip_prefix(". ").or_else(|| rest.strip_prefix(") ")) {
            return Some((format!("{}.", &t[..digits]), r));
        }
    }
    None
}

fn inline(s: &str) -> String {
    inline_in(s, "")
}

/// 인라인 문법. `outer` 는 감싸는 스타일: 강조가 끝나면 RESET 뒤에 다시 켠다.
fn inline_in(s: &str, outer: &str) -> String {
    let restore = |out: &mut String| {
        out.push_str(RESET);
        out.push_str(outer);
    };
    let chars: Vec<char> = s.chars().collect();
    let mut out = String::with_capacity(s.len() + 16);
    let mut i = 0;
    let find = |from: usize, pat: &str| -> Option<usize> {
        let p: Vec<char> = pat.chars().collect();
        (from..chars.len()).find(|&j| chars[j..].starts_with(&p))
    };
    while i < chars.len() {
        let c = chars[i];
        // 이스케이프
        if c == '\\' && i + 1 < chars.len() && chars[i + 1].is_ascii_punctuation() {
            out.push(chars[i + 1]);
            i += 2;
            continue;
        }
        // 인라인 코드
        if c == '`' {
            let n = chars[i..].iter().take_while(|&&c| c == '`').count();
            let tick: String = "`".repeat(n);
            if let Some(end) = find(i + n, &tick) {
                let code: String = chars[i + n..end].iter().collect();
                out.push_str(&format!("{YELLOW}{}{RESET}", code.trim()));
                out.push_str(outer);
                i = end + n;
                continue;
            }
        }
        // ![[임베드]] / [[위키링크|별칭]]
        let embed = c == '!' && chars[i..].starts_with(&['!', '[', '[']);
        if embed || chars[i..].starts_with(&['[', '[']) {
            let start = i + if embed { 3 } else { 2 };
            if let Some(end) = find(start, "]]") {
                let inner: String = chars[start..end].iter().collect();
                // 링크는 별칭을, 임베드는 대상 이름을 보여 준다 (`![[그림.png|120]]` 의 120 은 크기)
                let shown = match inner.split_once('|') {
                    Some((target, alias)) => if embed { target.to_string() } else { alias.to_string() },
                    None => inner.clone(),
                };
                let mark = if embed { "🖼 " } else { "" };
                out.push_str(&format!("{CYAN}{mark}[[{shown}]]{RESET}"));
                out.push_str(outer);
                i = end + 2;
                continue;
            }
        }
        // [텍스트](주소) / ![대체](주소)
        let img = c == '!' && chars.get(i + 1) == Some(&'[');
        if c == '[' || img {
            let start = i + if img { 2 } else { 1 };
            if let Some(close) = find(start, "](") {
                if let Some(end) = find(close + 2, ")") {
                    let text: String = chars[start..close].iter().collect();
                    let url: String = chars[close + 2..end].iter().collect();
                    if !url.contains(' ') || url.contains(" \"") {
                        let url = url.split(" \"").next().unwrap_or("").to_string();
                        if img {
                            out.push_str(&format!("{CYAN}🖼 {text}{RESET}{DIM} ({url}){RESET}"));
                        } else {
                            out.push_str(&format!("{BLUE}{UNDERLINE}{}{RESET}{DIM} ({url}){RESET}", inline(&text)));
                        }
                        out.push_str(outer);
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        // **굵게** / __굵게__
        if (c == '*' || c == '_') && chars.get(i + 1) == Some(&c) {
            let pat: String = [c, c].iter().collect();
            if let Some(end) = find(i + 2, &pat).filter(|&e| e > i + 2) {
                let inner: String = chars[i + 2..end].iter().collect();
                out.push_str(BOLD);
                out.push_str(&inline_in(&inner, &format!("{outer}{BOLD}")));
                restore(&mut out);
                i = end + 2;
                continue;
            }
        }
        // *기울임* / _기울임_ (단어 안의 _ 는 제외)
        if (c == '*' || (c == '_' && (i == 0 || !chars[i - 1].is_alphanumeric())))
            && chars.get(i + 1).map(|n| !n.is_whitespace()).unwrap_or(false)
        {
            if let Some(end) = find(i + 1, &c.to_string()).filter(|&e| e > i + 1 && !chars[e - 1].is_whitespace()) {
                let inner: String = chars[i + 1..end].iter().collect();
                out.push_str(ITALIC);
                out.push_str(&inline_in(&inner, &format!("{outer}{ITALIC}")));
                restore(&mut out);
                i = end + 1;
                continue;
            }
        }
        // ~~취소선~~
        if c == '~' && chars.get(i + 1) == Some(&'~') {
            if let Some(end) = find(i + 2, "~~") {
                let inner: String = chars[i + 2..end].iter().collect();
                out.push_str(&format!("{DIM}\x1b[9m{inner}{RESET}"));
                out.push_str(outer);
                i = end + 2;
                continue;
            }
        }
        out.push(c);
        i += 1;
    }
    out
}

/// 터미널이면 색을 쓸지 (NO_COLOR 존중)
pub fn color_enabled() -> bool {
    std::env::var_os("NO_COLOR").map(|v| v.is_empty()).unwrap_or(true) && std::env::var("TERM").map(|t| t != "dumb").unwrap_or(true)
}

/// 페이저로 보여 준다. `$PAGER`(기본 `less`) + `LESS` 가 없으면 `FRX`
/// (한 화면에 들어가면 바로 끝내기, 색 그대로, 화면 지우지 않기 — git 과 같은 방식).
/// 페이저를 못 띄우면 그냥 출력한다.
pub fn page(text: &str) {
    let pager = std::env::var("LEAF_PAGER").or_else(|_| std::env::var("PAGER")).unwrap_or_else(|_| "less".into());
    let mut parts = pager.split_whitespace();
    let Some(prog) = parts.next().filter(|p| *p != "cat") else {
        print!("{text}");
        return;
    };
    let mut cmd = std::process::Command::new(prog);
    cmd.args(parts).stdin(std::process::Stdio::piped());
    if std::env::var_os("LESS").is_none() {
        cmd.env("LESS", "FRX");
    }
    match cmd.spawn() {
        Ok(mut child) => {
            if let Some(mut stdin) = child.stdin.take() {
                // 사용자가 q 로 일찍 끝내면 BrokenPipe — 무시한다
                let _ = stdin.write_all(text.as_bytes());
            }
            let _ = child.wait();
        }
        Err(_) => print!("{text}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strip(s: &str) -> String {
        let mut out = String::new();
        let mut esc = false;
        for c in s.chars() {
            if esc {
                if c.is_ascii_alphabetic() {
                    esc = false;
                }
                continue;
            }
            if c == '\x1b' {
                esc = true;
                continue;
            }
            out.push(c);
        }
        out
    }

    #[test]
    fn 기본_문법() {
        let md = "---\ntitle: 제목\n---\n# 헤딩 *기울임*\n- 항목 `코드` [[문서|별칭]]\n1. 첫째\n- [x] 끝\n> [!note] 메모\n> 본문\n```rust\nlet a = 1; # 주석 아님\n```\n[링크](https://example.com) **굵게**\n";
        let out = strip(&render(md));
        assert!(out.contains("title: 제목"), "{out}");
        assert!(out.contains("헤딩 기울임"), "{out}");
        assert!(out.contains("• 항목 코드 [[별칭]]"), "{out}");
        assert!(out.contains("1. 첫째"), "{out}");
        assert!(out.contains("• ☑ 끝"), "{out}");
        assert!(out.contains("▎ NOTE · 메모"), "{out}");
        assert!(out.contains("▎ 본문"), "{out}");
        assert!(out.contains("│ let a = 1; # 주석 아님"), "{out}");
        assert!(out.contains("링크 (https://example.com) 굵게"), "{out}");
        assert!(!out.contains("**"), "{out}");
    }

    #[test]
    fn 짝이_없는_기호는_그대로() {
        let out = strip(&render("a * b, snake_case_name, [미완성 `틱\n"));
        assert_eq!(out, "a * b, snake_case_name, [미완성 `틱\n");
    }
}
