//! `leaf` CLI: 문서를 텍스트로 읽는 가능성 확인용 최소 구현.
use leaf_core::{FileKind, FileNode, Vault};
use std::process::ExitCode;

const USAGE: &str = "사용법: leaf [-C 볼트경로] <ls|read|search|links|pull|mcp> [인자]
  ls [경로]        파일 트리
  read <문서>      문서 읽기 (이름 또는 경로, 위키링크 규칙)
  search <질의>    전체 검색
  links <문서>     나가는 링크와 백링크
  pull             git pull (fast-forward)
  mcp              볼트를 MCP 서버로 제공 (stdio, 읽기 전용)
  PAT 는 환경변수 LEAF_GIT_USER / LEAF_GIT_TOKEN";

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("오류: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), String> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let mut root = ".".to_string();
    if args.first().map(|a| a == "-C").unwrap_or(false) {
        if args.len() < 2 {
            return Err(USAGE.into());
        }
        root = args[1].clone();
        args.drain(..2);
    }
    let Some(cmd) = args.first().cloned() else { return Err(USAGE.into()) };
    let rest = &args[1..];
    let vault = Vault::open(&root).map_err(|e| e.to_string())?;
    let doc = |name: &str| -> Result<String, String> {
        vault.resolve_wikilink(name).ok_or_else(|| format!("문서를 찾을 수 없음: {name}"))
    };
    match cmd.as_str() {
        "ls" => {
            print_tree(vault.tree(), 0, rest.first().map(String::as_str));
        }
        "read" => {
            let p = doc(rest.first().ok_or(USAGE)?)?;
            print!("{}", vault.read_text(&p).map_err(|e| e.to_string())?);
        }
        "search" => {
            let q = rest.join(" ");
            for h in vault.search(&q, 50) {
                if h.name_match {
                    println!("{}  (파일명)", h.path);
                } else {
                    println!("{}:{}: {}", h.path, h.line, h.snippet);
                }
            }
        }
        "links" => {
            let p = doc(rest.first().ok_or(USAGE)?)?;
            println!("나가는 링크:");
            for l in vault.outgoing_links(&p).map_err(|e| e.to_string())? {
                let mark = if l.embed { "!" } else { "" };
                println!("  {mark}{} -> {}", l.target, l.resolved.as_deref().unwrap_or("(없음)"));
            }
            println!("백링크:");
            for b in vault.backlinks(&p) {
                println!("  {}:{}: {}", b.source, b.line, b.snippet);
            }
        }
        "mcp" => {
            // stdout 은 MCP 프로토콜 전용. 로그는 stderr 로만 쓴다.
            eprintln!("leaf mcp: 볼트 {} 제공 (stdio, 읽기 전용)", vault.root().display());
            leaf_core::mcp::serve_stdio(vault).map_err(|e| format!("MCP 입출력 오류: {e}"))?;
        }
        "pull" => {
            let cred = std::env::var("LEAF_GIT_TOKEN").ok().map(|token| leaf_core::Credentials {
                username: std::env::var("LEAF_GIT_USER").unwrap_or_else(|_| "git".into()),
                token,
            });
            let out = leaf_core::git::pull(&root, cred.as_ref()).map_err(|e| e.to_string())?;
            println!("{out:?}");
        }
        _ => return Err(USAGE.into()),
    }
    Ok(())
}

fn print_tree(nodes: &[FileNode], depth: usize, only: Option<&str>) {
    for n in nodes {
        let is_dir = n.kind == FileKind::Directory;
        if depth == 0 && only.map(|o| o != n.name).unwrap_or(false) {
            continue;
        }
        println!("{}{}{}", "  ".repeat(depth), n.name, if is_dir { "/" } else { "" });
        if let Some(c) = &n.children {
            print_tree(c, depth + 1, None);
        }
    }
}
