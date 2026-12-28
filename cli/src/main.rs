//! `leaf` CLI: 볼트를 터미널에서 읽고, git 으로 동기화하고, MCP 서버로 제공한다.
mod config;
mod connect;
mod help;
mod render;
mod store;
mod update;

use leaf_core::{ErrorKind, FileKind, FileNode, LeafError, Vault};
use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    update::cleanup_old();
    match run(args) {
        Ok(Some(cmd)) => {
            update::notice(&cmd);
            ExitCode::SUCCESS
        }
        Ok(None) => ExitCode::SUCCESS,
        Err(Fail::Usage) => {
            eprintln!("{}", help::USAGE);
            ExitCode::from(2)
        }
        Err(Fail::Msg(e)) => {
            eprintln!("오류: {e}");
            ExitCode::FAILURE
        }
    }
}

enum Fail {
    /// 명령 없음: 도움말을 stderr 로, 종료 코드 2
    Usage,
    Msg(String),
}

impl From<String> for Fail {
    fn from(s: String) -> Self {
        Fail::Msg(s)
    }
}

impl From<&str> for Fail {
    fn from(s: &str) -> Self {
        Fail::Msg(s.to_string())
    }
}

/// 성공하면 알림 확인에 쓸 명령 이름 (도움말 출력 등은 None)
fn run(mut args: Vec<String>) -> Result<Option<String>, Fail> {
    let mut flag_vault: Option<String> = None;
    if matches!(args.first().map(String::as_str), Some("-C")) {
        if args.len() < 2 {
            return Err("-C 뒤에 볼트 경로가 필요합니다".into());
        }
        flag_vault = Some(args[1].clone());
        args.drain(..2);
    }
    let Some(cmd) = args.first().cloned() else { return Err(Fail::Usage) };
    let rest = &args[1..];

    match cmd.as_str() {
        "help" | "-h" | "--help" => {
            match rest.first() {
                Some(c) => println!("{}", help::for_command(c).ok_or_else(|| format!("알 수 없는 명령: {c}"))?),
                None => println!("{}", help::USAGE),
            }
            return Ok(None);
        }
        "version" | "-V" | "--version" => {
            println!("leaf {}", env!("CARGO_PKG_VERSION"));
            return Ok(None);
        }
        _ => {}
    }
    // `leaf <명령> --help` / `-h`. update 는 --version 을 자기 인자로 쓰므로 직접 처리한다.
    if rest.iter().any(|a| a == "--help" || a == "-h") {
        let h = help::for_command(&cmd).ok_or_else(|| format!("알 수 없는 명령: {cmd}. 전체 명령은 leaf help"))?;
        println!("{h}");
        return Ok(None);
    }

    // 볼트가 필요 없는 명령
    match cmd.as_str() {
        "connect" | "login" => connect::connect(rest)?,
        "connections" | "accounts" => connect::connections()?,
        "disconnect" | "logout" => connect::disconnect(rest)?,
        "repo" => connect::repo(rest)?,
        "config" => config::command(rest)?,
        "update" => update::command(rest)?,
        "completions" => print!("{}", help::completions(rest.first().map(String::as_str).unwrap_or(""))?),
        _ => {
            vault_command(&cmd, rest, &config::resolve_vault(flag_vault.as_deref()))?;
        }
    }
    Ok(Some(cmd))
}

fn vault_command(cmd: &str, rest: &[String], root: &str) -> Result<(), Fail> {
    let known = ["ls", "read", "search", "links", "new", "mkdir", "mv", "export", "mcp", "status", "st", "commit", "sync", "pull", "push", "__complete"];
    if !known.contains(&cmd) {
        return Err(format!("알 수 없는 명령: {cmd}. 전체 명령은 leaf help").into());
    }
    if !Path::new(root).is_dir() {
        return Err(format!("볼트 폴더가 없습니다: {root}").into());
    }
    let vault = Vault::open(root).map_err(|e| e.to_string())?;
    let need = |usage: &str| -> Result<&String, Fail> { rest.iter().find(|a| !a.starts_with("--")).ok_or_else(|| Fail::Msg(usage.to_string())) };
    let doc = |name: &str| -> Result<String, String> {
        vault.resolve_wikilink(name).ok_or_else(|| format!("문서를 찾을 수 없음: {name}"))
    };
    let dir = vault.root().to_path_buf();
    match cmd {
        "ls" => print_tree(vault.tree(), 0, rest.first().map(String::as_str)),
        "read" => read(&vault, &doc(need(help::READ)?)?, rest)?,
        "search" => {
            let q = rest.join(" ");
            if q.trim().is_empty() {
                return Err(help::SEARCH.into());
            }
            for h in vault.search(&q, 50) {
                if h.name_match {
                    println!("{}  (파일명)", h.path);
                } else {
                    println!("{}:{}: {}", h.path, h.line, h.snippet);
                }
            }
        }
        "links" => {
            let p = doc(need(help::LINKS)?)?;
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
        "new" => new_document(&dir, rest)?,
        "mkdir" => mkdir(&dir, rest)?,
        "mv" => mv(&dir, rest)?,
        "export" => export(&vault, rest, &doc)?,
        "mcp" => {
            // stdout 은 MCP 프로토콜 전용. 로그는 stderr 로만 쓴다.
            eprintln!("leaf mcp: 볼트 {} 제공 (stdio, 읽기 전용)", vault.root().display());
            leaf_core::mcp::serve_stdio(vault).map_err(|e| format!("MCP 입출력 오류: {e}"))?;
        }
        "status" | "st" => status(&dir)?,
        "commit" => commit(&dir, rest)?,
        "sync" => sync(&dir, rest)?,
        "pull" => {
            require_repo(&dir)?;
            let cred = connect::credentials_for_repo(&dir)?;
            let out = leaf_core::git::pull(&dir, cred.as_ref()).map_err(git_err)?;
            println!(
                "{}",
                match out {
                    leaf_core::PullOutcome::UpToDate => "이미 최신입니다",
                    leaf_core::PullOutcome::FastForwarded => "원격 변경을 받았습니다 (fast-forward)",
                    leaf_core::PullOutcome::Merged => "원격 변경과 병합했습니다 (병합 커밋)",
                }
            );
        }
        "push" => {
            require_repo(&dir)?;
            let cred = connect::credentials_for_repo(&dir)?;
            leaf_core::git::push(&dir, cred.as_ref()).map_err(git_err)?;
            println!("push 완료");
        }
        "__complete" => complete(&vault, rest.first().map(String::as_str).unwrap_or("paths")),
        _ => unreachable!(),
    }
    Ok(())
}

// ---------------------------------------------------------------- read

fn read(vault: &Vault, path: &str, flags: &[String]) -> Result<(), String> {
    let text = vault.read_text(path).map_err(|e| e.to_string())?;
    let raw = flags.iter().any(|f| f == "--raw");
    let no_pager = flags.iter().any(|f| f == "--no-pager");
    let tty = std::io::stdout().is_terminal();
    if !tty {
        print!("{text}");
        return Ok(());
    }
    let is_md = matches!(Path::new(path).extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref(), Some("md" | "markdown" | "mdx"));
    let shown = if is_md && !raw && render::color_enabled() { render::render(&text) } else { text };
    if no_pager {
        print!("{shown}");
    } else {
        render::page(&shown);
    }
    Ok(())
}

// ---------------------------------------------------------------- new, mkdir

/// 볼트 안 폴더 인자(`.`·`/` = 루트)를 볼트 상대경로로
fn dir_relative(dir: &Path, p: &str) -> Result<String, String> {
    if p == "/" {
        return Ok(String::new());
    }
    let r = vault_relative(dir, p)?;
    Ok(if r == "." { String::new() } else { r })
}

/// `경로/이름` → (폴더 상대경로, 이름). 이름은 core 가 검사하므로 그대로 넘긴다.
fn split_target(dir: &Path, target: &str) -> Result<(String, String), String> {
    match target.rfind(['/', '\\']) {
        Some(i) => Ok((dir_relative(dir, &target[..i.max(1)])?, target[i + 1..].to_string())),
        None => {
            // 이름만: 현재 폴더가 볼트 안이면 그 폴더, 아니면 볼트 루트
            let rel = vault_relative(dir, target)?;
            let parent = rel.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default();
            Ok((parent, target.to_string()))
        }
    }
}

/// `leaf new [--dir 폴더] [--edit] <경로 또는 이름>`
fn new_document(dir: &Path, args: &[String]) -> Result<(), String> {
    let mut folder: Option<String> = None;
    let mut edit = false;
    let mut pos = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--dir" | "-d" => folder = Some(it.next().ok_or_else(|| format!("--dir 뒤에 폴더가 필요합니다\n{}", help::NEW))?.clone()),
            "--edit" | "-e" => edit = true,
            s if s.starts_with("--dir=") => folder = Some(s["--dir=".len()..].to_string()),
            s if s.starts_with('-') && s.len() > 1 => return Err(format!("알 수 없는 옵션: {s}\n{}", help::NEW)),
            s => pos.push(s),
        }
    }
    let [target] = pos[..] else { return Err(help::NEW.into()) };
    let (to_dir, name) = match &folder {
        Some(f) => (dir_relative(dir, f)?, target.to_string()),
        None => split_target(dir, target)?,
    };
    let rel = leaf_core::vault::create_document(dir, &to_dir, &name).map_err(|e| e.message)?;
    println!("{rel}");
    if edit {
        open_editor(&dir.join(&rel))?;
    }
    Ok(())
}

/// `$EDITOR` 로 연다 (터미널일 때만). `EDITOR="code -w"` 처럼 인자가 있어도 되게 sh 로 실행한다.
fn open_editor(path: &Path) -> Result<(), String> {
    let editor = std::env::var("VISUAL").ok().or_else(|| std::env::var("EDITOR").ok()).filter(|e| !e.trim().is_empty());
    let Some(editor) = editor else {
        eprintln!("EDITOR 가 없어 열지 않았습니다");
        return Ok(());
    };
    if !(std::io::stdin().is_terminal() && std::io::stdout().is_terminal()) {
        eprintln!("터미널이 아니어서 편집기를 열지 않았습니다");
        return Ok(());
    }
    let status = std::process::Command::new("sh")
        .arg("-c")
        .arg(format!("{editor} \"$1\""))
        .arg("sh")
        .arg(path)
        .status()
        .map_err(|e| format!("편집기를 실행하지 못했습니다 ({editor}): {e}"))?;
    if !status.success() {
        return Err(format!("편집기가 오류로 끝났습니다 ({editor})"));
    }
    Ok(())
}

/// `leaf mkdir <경로>`
fn mkdir(dir: &Path, args: &[String]) -> Result<(), String> {
    if let Some(s) = args.iter().find(|a| a.starts_with('-') && a.len() > 1) {
        return Err(format!("알 수 없는 옵션: {s}\n{}", help::MKDIR));
    }
    let [target] = &args[..] else { return Err(help::MKDIR.into()) };
    let (parent, name) = split_target(dir, target.trim_end_matches(['/', '\\']))?;
    let rel = leaf_core::vault::create_folder(dir, &parent, &name).map_err(|e| e.message)?;
    println!("{rel}/");
    Ok(())
}

// ---------------------------------------------------------------- mv

/// `leaf mv <경로> <대상폴더> [--no-link-update] [--dry-run]`
fn mv(dir: &Path, args: &[String]) -> Result<(), String> {
    let mut update_links = true;
    let mut dry = false;
    let mut pos = Vec::new();
    for a in args {
        match a.as_str() {
            "--no-link-update" => update_links = false,
            "--dry-run" | "-n" => dry = true,
            s if s.starts_with('-') && s.len() > 1 => return Err(format!("알 수 없는 옵션: {s}\n{}", help::MV)),
            s => pos.push(s),
        }
    }
    let [from, to] = pos[..] else { return Err(help::MV.into()) };
    let (from, to) = (dir_relative(dir, from)?, dir_relative(dir, to)?);
    let res = if dry {
        leaf_core::vault::preview_move(dir, &from, &to)
    } else {
        leaf_core::vault::move_entry(dir, &from, &to, update_links)
    }
    .map_err(|e| e.message)?;
    let verb = if dry { "옮길 예정" } else { "옮김" };
    println!("{verb}  {}{} → {}", res.from, if res.is_dir { "/" } else { "" }, res.to);
    if !update_links && !dry {
        println!("링크  고치지 않음 (--no-link-update)");
    } else if res.changed_files.is_empty() {
        println!("링크  고칠 링크 없음");
    } else {
        println!("링크  문서 {}개의 링크 {}개{}", res.changed_files.len(), res.total_links, if dry { " 고칠 예정" } else { " 고침" });
        for c in &res.changed_files {
            println!("  {} ({})", c.path, c.links);
        }
    }
    Ok(())
}

// ---------------------------------------------------------------- export

/// `leaf export <문서> [-o <경로.md|폴더|->]`
fn export(vault: &Vault, args: &[String], doc: &dyn Fn(&str) -> Result<String, String>) -> Result<(), String> {
    let mut out: Option<String> = None;
    let mut pos = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "-o" | "--output" => out = Some(it.next().ok_or_else(|| format!("-o 뒤에 경로가 필요합니다\n{}", help::EXPORT))?.clone()),
            s if s.starts_with("--output=") => out = Some(s["--output=".len()..].to_string()),
            s if s.starts_with('-') && s.len() > 1 => return Err(format!("알 수 없는 옵션: {s}\n{}", help::EXPORT)),
            s => pos.push(s),
        }
    }
    let [name] = pos[..] else { return Err(help::EXPORT.into()) };
    let rel = doc(name)?;
    let stem = Path::new(&rel).file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    if out.as_deref() == Some("-") {
        let res = leaf_core::vault::export_markdown(vault, &rel).map_err(|e| e.message)?;
        print!("{}", res.text);
        if !res.assets.is_empty() {
            eprintln!("경고: 표준 출력에는 첨부 파일 {}개를 복사하지 않았습니다 (-o <경로.md> 로 저장하면 함께 복사)", res.assets.len());
        }
        return Ok(());
    }
    let dest = match out {
        None => PathBuf::from(format!("{stem}.md")),
        Some(o) if o.ends_with(['/', '\\']) || Path::new(&o).is_dir() => Path::new(&o).join(format!("{stem}.md")),
        Some(o) => PathBuf::from(o),
    };
    let res = leaf_core::vault::write_markdown_export(vault, &rel, &dest).map_err(|e| e.message)?;
    println!("내보냄  {rel} → {}", dest.display());
    if res.assets.is_empty() {
        println!("첨부  없음");
    } else {
        let dir = res.assets[0].target.split('/').next().unwrap_or("");
        let shown = dest.parent().filter(|p| !p.as_os_str().is_empty()).map(|p| p.join(dir)).unwrap_or_else(|| PathBuf::from(dir));
        println!("첨부  {}개 → {}", res.assets.len(), shown.display());
    }
    Ok(())
}

// ---------------------------------------------------------------- git

fn git_err(e: LeafError) -> String {
    let mut msg = e.message.clone();
    match e.kind {
        ErrorKind::Conflict => msg.push_str("\n충돌한 파일을 직접 고친 뒤 다시 sync 하거나, 다른 기기에서 먼저 정리하세요."),
        ErrorKind::LocalChanges => msg.push_str("\n먼저 leaf commit 하거나 leaf sync 를 쓰세요."),
        ErrorKind::Rejected => msg.push_str("\n원격에 새 커밋이 있습니다. leaf pull 한 뒤 다시 push 하거나 leaf sync 를 쓰세요."),
        ErrorKind::Auth => msg.push_str("\n토큰을 확인하세요: leaf connect <서비스> 또는 LEAF_GIT_TOKEN."),
        _ => {}
    }
    for f in &e.files {
        msg.push_str(&format!("\n  {f}"));
    }
    msg
}

fn require_repo(dir: &Path) -> Result<(), String> {
    if dir.join(".git").exists() {
        Ok(())
    } else {
        Err(format!("git 저장소가 아닙니다: {}\nclone 하려면 leaf repo add <owner/name|URL> <경로>", dir.display()))
    }
}

/// 원격 주소에서 사용자 정보(토큰이 들어 있을 수 있음)를 지운다
fn redact_url(url: &str) -> String {
    match url.split_once("://") {
        Some((scheme, rest)) => {
            let (host_part, path) = rest.split_once('/').map(|(h, p)| (h, format!("/{p}"))).unwrap_or((rest, String::new()));
            let host = host_part.rsplit_once('@').map(|(_, h)| h).unwrap_or(host_part);
            format!("{scheme}://{host}{path}")
        }
        None => url.to_string(),
    }
}

fn status(dir: &Path) -> Result<(), String> {
    require_repo(dir)?;
    let st = leaf_core::git::status(dir).map_err(git_err)?;
    println!("볼트    {}", dir.display());
    println!("브랜치  {}", st.branch.as_deref().unwrap_or("(detached HEAD)"));
    match leaf_core::git::remote_url(dir) {
        Some(u) => println!("원격    {}", redact_url(&u)),
        None => println!("원격    (없음)"),
    }
    if st.has_remote {
        let sync = match (st.ahead, st.behind) {
            (0, 0) => "원격과 같음".to_string(),
            (a, 0) => format!("보낼 커밋 {a}개 (leaf push)"),
            (0, b) => format!("받을 커밋 {b}개 (leaf pull)"),
            (a, b) => format!("갈라짐: 보낼 커밋 {a}개, 받을 커밋 {b}개 (leaf sync)"),
        };
        println!("동기화  {sync}  — 마지막 pull/sync 기준");
    }
    if st.entries.is_empty() {
        println!("변경    없음");
    } else {
        println!("변경    {}개", st.entries.len());
        let color = std::io::stdout().is_terminal() && render::color_enabled();
        for e in &st.entries {
            let (mark, c) = match e.status.as_str() {
                "modified" => ("M", "\x1b[33m"),
                "added" => ("A", "\x1b[32m"),
                "deleted" => ("D", "\x1b[31m"),
                "renamed" => ("R", "\x1b[36m"),
                "untracked" => ("?", "\x1b[32m"),
                "conflicted" => ("U", "\x1b[1;31m"),
                _ => (" ", ""),
            };
            if color {
                println!("  {c}{mark}\x1b[0m {}", e.path);
            } else {
                println!("  {mark} {}", e.path);
            }
        }
    }
    Ok(())
}

/// `-m 메시지` / `--message 메시지` / `-m메시지` 를 꺼내고 나머지를 돌려준다
fn take_message(args: &[String]) -> Result<(Option<String>, Vec<String>), String> {
    let mut msg = None;
    let mut rest = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "-m" || a == "--message" {
            msg = Some(it.next().ok_or("-m 뒤에 메시지가 필요합니다")?.clone());
        } else if let Some(m) = a.strip_prefix("--message=") {
            msg = Some(m.to_string());
        } else if let Some(m) = a.strip_prefix("-m").filter(|m| !m.is_empty()) {
            msg = Some(m.to_string());
        } else {
            rest.push(a.clone());
        }
    }
    Ok((msg, rest))
}

fn author() -> Option<(String, String)> {
    config::Config::load().author()
}

fn commit(dir: &Path, args: &[String]) -> Result<(), String> {
    require_repo(dir)?;
    let (msg, paths) = take_message(args)?;
    let msg = msg.filter(|m| !m.trim().is_empty()).ok_or(help::COMMIT)?;
    let rel: Vec<String> = paths.iter().map(|p| vault_relative(dir, p)).collect::<Result<_, _>>()?;
    let before = leaf_core::git::status(dir).map_err(git_err)?.entries.len();
    let a = author();
    let id = match leaf_core::git::commit_paths(dir, &msg, &rel, a.as_ref().map(|(n, e)| (n.as_str(), e.as_str()))) {
        Ok(id) => id,
        Err(e) if e.kind == ErrorKind::NothingToCommit => {
            return Err(if rel.is_empty() { "커밋할 변경이 없습니다".into() } else { format!("주어진 경로에 커밋할 변경이 없습니다: {}", rel.join(", ")) });
        }
        Err(e) => return Err(git_err(e)),
    };
    let after = leaf_core::git::status(dir).map_err(git_err)?.entries.len();
    let left = if after > 0 { format!(", 남은 변경 {after}개") } else { String::new() };
    println!("커밋 {} \"{}\" — 파일 {}개{left}", &id[..7.min(id.len())], msg.lines().next().unwrap_or(""), before.saturating_sub(after));
    Ok(())
}

/// 사용자가 준 경로를 볼트 상대경로로. 현재 폴더 기준으로 있는(또는 지운 파일의 폴더가 있는) 경로면 그걸 쓰고,
/// 아니면 볼트 기준 경로로 본다.
fn vault_relative(root: &Path, p: &str) -> Result<String, String> {
    // 비교 전용이라 std canonicalize 그대로 쓴다 (Windows 에서 양쪽 다 `\\?\` 형태라 strip_prefix 가 맞는다)
    let root = root.canonicalize().map_err(|e| format!("{}: {e}", root.display()))?;
    let given = PathBuf::from(p);
    let cand = std::env::current_dir().map(|c| c.join(&given)).unwrap_or_else(|_| given.clone());
    let resolved = cand.canonicalize().ok().or_else(|| {
        let parent = cand.parent()?.canonicalize().ok()?;
        Some(parent.join(cand.file_name()?))
    });
    if let Some(abs) = resolved {
        if let Ok(rel) = abs.strip_prefix(&root) {
            let s = rel.to_string_lossy().replace('\\', "/");
            return Ok(if s.is_empty() { ".".into() } else { s });
        }
    }
    if given.is_absolute() {
        return Err(format!("볼트 밖의 경로입니다: {p}"));
    }
    if given.components().any(|c| matches!(c, std::path::Component::ParentDir)) {
        return Err(format!("볼트 밖의 경로입니다: {p}"));
    }
    Ok(p.trim_start_matches("./").replace('\\', "/"))
}

fn sync(dir: &Path, args: &[String]) -> Result<(), String> {
    require_repo(dir)?;
    let (msg, extra) = take_message(args)?;
    if let Some(x) = extra.first() {
        return Err(format!("알 수 없는 인자: {x}\n{}", help::SYNC));
    }
    let cred = connect::credentials_for_repo(dir)?;
    let a = author();
    let out = leaf_core::git::sync(dir, cred.as_ref(), a.as_ref().map(|(n, e)| (n.as_str(), e.as_str())), msg.as_deref()).map_err(git_err)?;
    let mut said = false;
    if let Some(id) = &out.commit_id {
        println!("커밋   {}", &id[..7.min(id.len())]);
        said = true;
    }
    if out.received_files > 0 || out.merged {
        println!("받음   파일 {}개{}", out.received_files, if out.merged { " (병합 커밋)" } else { "" });
        said = true;
    }
    if out.pushed_commits > 0 {
        println!("보냄   커밋 {}개", out.pushed_commits);
        said = true;
    }
    if !said {
        println!("이미 최신입니다");
    }
    Ok(())
}

// ---------------------------------------------------------------- 그 밖

/// 셸 자동완성용 (help 에 없음): `docs` = 문서 경로, `dirs` = 폴더 경로, `paths` = 모든 파일·폴더 경로
fn complete(vault: &Vault, what: &str) {
    fn walk(nodes: &[FileNode], what: &str, out: &mut Vec<String>) {
        for n in nodes {
            match &n.children {
                Some(c) => {
                    if what != "docs" {
                        out.push(format!("{}/", n.path));
                    }
                    walk(c, what, out);
                }
                None => {
                    if what == "paths" || (what == "docs" && n.kind == FileKind::Markdown) {
                        out.push(n.path.clone());
                    }
                }
            }
        }
    }
    let mut out = Vec::new();
    walk(vault.tree(), what, &mut out);
    for p in out {
        println!("{p}");
    }
}

fn print_tree(nodes: &[FileNode], depth: usize, only: Option<&str>) {
    for n in nodes {
        let is_dir = n.kind == FileKind::Directory;
        if depth == 0 && only.map(|o| o.trim_end_matches('/') != n.name).unwrap_or(false) {
            continue;
        }
        println!("{}{}{}", "  ".repeat(depth), n.name, if is_dir { "/" } else { "" });
        if let Some(c) = &n.children {
            print_tree(c, depth + 1, None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 원격_주소에서_토큰_지우기() {
        assert_eq!(redact_url("https://x:ghp_secret@github.com/o/r.git"), "https://github.com/o/r.git");
        assert_eq!(redact_url("https://github.com/o/r"), "https://github.com/o/r");
        assert_eq!(redact_url("git@github.com:o/r.git"), "git@github.com:o/r.git");
    }

    #[test]
    fn 메시지_인자() {
        let a: Vec<String> = ["-m", "hi", "a.md", "--message=x"].iter().map(|s| s.to_string()).collect();
        let (m, rest) = take_message(&a).unwrap();
        assert_eq!(m.as_deref(), Some("x"));
        assert_eq!(rest, vec!["a.md".to_string()]);
    }
}
