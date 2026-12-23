//! git 서비스 연결 명령: connect / disconnect / connections / repo list / repo add.
//! 연결은 선택 사항이다. 연결이 없어도 `-C 경로` 명령과 공개 저장소 `repo add <URL>` 은 그대로 된다.

use crate::store::{self, RepoEntry, Store};
use leaf_core::auth::{self, http::DefaultHttp, AuthMethod, Connection, ServiceKind, TokenSet};
use leaf_core::{Credentials, ErrorKind, LeafError};
use std::path::{Path, PathBuf};

type R<T> = Result<T, String>;

/// `--이름 값` / `--이름` 형태 옵션과 나머지 인자를 나눈다
struct Opts {
    positional: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

const VALUE_FLAGS: &[&str] = &["--host", "--client-id", "--user", "--connection"];

impl Opts {
    fn parse(args: &[String]) -> R<Self> {
        let mut positional = Vec::new();
        let mut flags = Vec::new();
        let mut it = args.iter();
        while let Some(a) = it.next() {
            if let Some((k, v)) = a.split_once('=').filter(|_| a.starts_with("--")) {
                flags.push((k.to_string(), Some(v.to_string())));
            } else if VALUE_FLAGS.contains(&a.as_str()) {
                let v = it.next().ok_or_else(|| format!("{a} 에 값이 필요함"))?;
                flags.push((a.clone(), Some(v.clone())));
            } else if a.starts_with("--") {
                flags.push((a.clone(), None));
            } else {
                positional.push(a.clone());
            }
        }
        Ok(Self { positional, flags })
    }
    fn value(&self, name: &str) -> Option<&str> {
        self.flags.iter().rev().find(|(k, _)| k == name).and_then(|(_, v)| v.as_deref())
    }
    fn has(&self, name: &str) -> bool {
        self.flags.iter().any(|(k, _)| k == name)
    }
}

fn err(e: LeafError) -> String {
    match e.kind {
        ErrorKind::NotConfigured => format!("{e}\n  앱 등록 전이면 토큰으로 연결하세요: leaf connect <서비스> --token"),
        ErrorKind::ReconnectRequired => format!("{e}\n  다시 연결: leaf connect <서비스> (또는 --token)"),
        _ => e.to_string(),
    }
}

// ---------------------------------------------------------------- connect

pub fn connect(args: &[String]) -> R<()> {
    let o = Opts::parse(args)?;
    let svc_name = o.positional.first().ok_or("사용법: leaf connect <github|gitlab|bitbucket|git> [--host 호스트] [--token] [--user 이름] [--client-id ID]")?;
    let service = ServiceKind::parse(svc_name).ok_or_else(|| format!("모르는 서비스: {svc_name} (github, gitlab, bitbucket, git)"))?;
    let host = o.value("--host");
    let http = DefaultHttp::new();
    // Bitbucket·사내 git 은 브라우저 승인을 지원하지 않으므로 토큰 연결
    let by_token = o.has("--token") || !auth::supports_oauth(service);
    let result = if by_token {
        if let Some(url) = auth::token_create_url(service, host.or(service.default_host()).unwrap_or("")) {
            eprintln!("토큰 만들기: {url}");
        }
        let token = read_secret("토큰: ")?;
        let user = o.value("--user");
        if matches!(service, ServiceKind::Other) && host.is_none() {
            return Err("사내 git 은 --host 가 필요함".into());
        }
        auth::connect_with_token(&http, service, host, &token, user).map_err(err)?
    } else {
        let code = auth::start_device_flow(&http, service, host, o.value("--client-id")).map_err(err)?;
        let open = code.verification_uri_complete.clone().unwrap_or_else(|| code.verification_uri.clone());
        println!("브라우저에서 아래 주소를 열고 코드를 입력하세요.");
        println!("  주소: {}", code.verification_uri);
        println!("  코드: {}", code.user_code);
        if !o.has("--no-browser") {
            open_browser(&open);
        }
        println!("승인을 기다리는 중... (Ctrl-C 로 취소)");
        let tokens = auth::wait_device_flow(&http, &code, &mut |s| {
            std::thread::sleep(std::time::Duration::from_secs(s));
            true
        })
        .map_err(err)?;
        auth::complete_device_flow(&http, &code, tokens).map_err(err)?
    };
    let mut st = Store::load()?;
    store::save_token(&result.connection.id, &result.tokens)?;
    let id = result.connection.id.clone();
    let svc = result.connection.service;
    let method = result.connection.method;
    st.upsert(result.connection);
    st.save()?;
    println!("연결됨: {id}");
    if svc == ServiceKind::Github && method == AuthMethod::Oauth {
        if let Some(u) = auth::app_install_url(svc) {
            println!("저장소가 목록에 없으면 Leaf 앱을 설치/저장소를 추가하세요: {u}");
        }
    }
    Ok(())
}

/// 토큰을 읽는다: `LEAF_GIT_TOKEN` 환경변수, 아니면 표준 입력 한 줄 (터미널이면 화면에 표시하지 않음)
fn read_secret(prompt: &str) -> R<String> {
    if let Ok(t) = std::env::var("LEAF_GIT_TOKEN") {
        if !t.trim().is_empty() {
            return Ok(t);
        }
    }
    use std::io::IsTerminal;
    let tty = std::io::stdin().is_terminal();
    eprint!("{prompt}");
    let echo_off = tty && set_echo(false);
    let mut line = String::new();
    let res = std::io::stdin().read_line(&mut line);
    if echo_off {
        set_echo(true);
    }
    if echo_off || !tty {
        eprintln!();
    }
    res.map_err(|e| e.to_string())?;
    Ok(line.trim().to_string())
}

#[cfg(unix)]
fn set_echo(on: bool) -> bool {
    std::process::Command::new("stty").arg(if on { "echo" } else { "-echo" }).stdin(std::process::Stdio::inherit()).status().map(|s| s.success()).unwrap_or(false)
}
#[cfg(not(unix))]
fn set_echo(_on: bool) -> bool {
    false
}

fn open_browser(url: &str) {
    let cmd = if cfg!(target_os = "macos") {
        ("open", vec![url])
    } else if cfg!(windows) {
        ("rundll32", vec!["url.dll,FileProtocolHandler", url])
    } else {
        ("xdg-open", vec![url])
    };
    let _ = std::process::Command::new(cmd.0).args(cmd.1).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).spawn();
}

// ---------------------------------------------------------------- 목록·해제

pub fn connections() -> R<()> {
    let st = Store::load()?;
    if st.connections.is_empty() {
        println!("연결 없음. (연결 없이도 로컬 볼트와 공개 저장소는 그대로 쓸 수 있다)");
        println!("  leaf connect github | gitlab [--host H] | bitbucket | git --host H  (--token: 토큰으로 연결)");
    }
    let now = auth::now_unix();
    for c in &st.connections {
        let how = match c.method {
            AuthMethod::Oauth => "브라우저 승인",
            AuthMethod::Token => "토큰",
        };
        let state = match store::load_token(&c.id) {
            None => " [토큰 없음: 다시 연결]".to_string(),
            Some(t) => match (t.expires_at, t.refresh_token.is_some()) {
                (Some(e), false) if e <= now => " [만료: 다시 연결]".into(),
                _ => String::new(),
            },
        };
        let name = c.display_name.as_deref().map(|n| format!(" ({n})")).unwrap_or_default();
        println!("{}  {}{} · {}{}", c.id, c.service.as_str(), name, how, state);
    }
    if !st.repos.is_empty() {
        println!("\n등록한 저장소:");
        for r in &st.repos {
            println!("  {}  {}  [{}]", r.path, r.url, r.connection.as_deref().unwrap_or("연결 없음"));
        }
    }
    Ok(())
}

pub fn disconnect(args: &[String]) -> R<()> {
    let key = args.first().ok_or("사용법: leaf disconnect <연결 id>")?;
    let mut st = Store::load()?;
    let conn = st.lookup(key)?.clone();
    store::delete_token(&conn.id);
    st.connections.retain(|c| c.id != conn.id);
    for r in st.repos.iter_mut().filter(|r| r.connection.as_deref() == Some(&conn.id)) {
        r.connection = None;
        let _ = leaf_core::git::set_repo_connection(&r.path, None);
    }
    st.save()?;
    println!("연결 해제: {} (이 컴퓨터에서 토큰을 지움)", conn.id);
    if let Some(u) = auth::revoke_url(&conn) {
        println!("서비스 쪽 승인/토큰도 취소하려면: {u}");
    }
    Ok(())
}

// ---------------------------------------------------------------- 토큰 준비

/// 저장된 토큰을 꺼내고 필요하면 갱신해서 다시 저장한다
fn fresh_tokens(conn: &Connection) -> R<TokenSet> {
    let t = store::load_token(&conn.id).ok_or_else(|| format!("{} 의 토큰이 없음. 다시 연결: leaf connect {}", conn.id, conn.service.as_str()))?;
    match auth::refresh_if_needed(&DefaultHttp::new(), conn, &t, auth::now_unix()).map_err(err)? {
        Some(new) => {
            store::save_token(&conn.id, &new)?;
            Ok(new)
        }
        None => Ok(t),
    }
}

/// `-C` 저장소의 git 자격 증명: `LEAF_GIT_TOKEN` 환경변수 > 저장소에 기억한 연결 > URL 호스트·owner 로 고른 연결 > 없음.
pub fn credentials_for_repo(dir: &Path) -> R<Option<Credentials>> {
    if let Ok(token) = std::env::var("LEAF_GIT_TOKEN") {
        return Ok(Some(Credentials { username: std::env::var("LEAF_GIT_USER").unwrap_or_else(|_| "git".into()), token }));
    }
    let Some(url) = leaf_core::git::remote_url(dir) else { return Ok(None) };
    let st = match Store::load() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("참고: {e} (자격 증명 없이 진행)");
            return Ok(None);
        }
    };
    let preferred = leaf_core::git::repo_connection(dir);
    let Some(conn) = auth::connection_for_url(&url, &st.connections, preferred.as_deref()) else { return Ok(None) };
    let tokens = fresh_tokens(conn)?;
    Ok(Some(auth::credentials(conn, &tokens)))
}

// ---------------------------------------------------------------- repo

pub fn repo(args: &[String]) -> R<()> {
    match args.first().map(String::as_str) {
        Some("list") | Some("ls") => repo_list(&args[1..]),
        Some("add") => repo_add(&args[1..]),
        _ => Err("사용법: leaf repo list [--connection id] | leaf repo add <owner/name|URL> [경로] [--connection id]".into()),
    }
}

fn repo_list(args: &[String]) -> R<()> {
    let o = Opts::parse(args)?;
    let st = Store::load()?;
    let targets: Vec<&Connection> = match o.value("--connection") {
        Some(k) => vec![st.lookup(k)?],
        None => st.connections.iter().filter(|c| auth::supports_repo_list(c.service)).collect(),
    };
    if targets.is_empty() {
        println!("저장소 목록을 볼 연결이 없음. leaf connect github 로 연결하거나, 주소로 바로 추가: leaf repo add <URL>");
        return Ok(());
    }
    let http = DefaultHttp::new();
    for conn in targets {
        println!("{}:", conn.id);
        let tokens = match fresh_tokens(conn) {
            Ok(t) => t,
            Err(e) => {
                println!("  {e}");
                continue;
            }
        };
        match auth::list_repositories(&http, conn, &tokens) {
            Ok(repos) if repos.is_empty() => {
                println!("  (저장소 없음)");
                if let Some(u) = auth::app_install_url(conn.service).filter(|_| conn.method == AuthMethod::Oauth) {
                    println!("  Leaf 앱을 설치하고 저장소를 고르세요: {u}");
                }
            }
            Ok(repos) => {
                for r in repos {
                    let lock = if r.private { " (비공개)" } else { "" };
                    let local = st.repos.iter().find(|e| same_repo(&e.url, &r.clone_url)).map(|e| format!("  [등록됨: {}]", e.path)).unwrap_or_default();
                    println!("  {}{}{}", r.full_name, lock, local);
                }
            }
            Err(e) => println!("  {}", err(e)),
        }
    }
    Ok(())
}

/// `C:` 로 시작하는 Windows 드라이브 경로
fn is_drive_path(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':' && (b.len() == 2 || b[2] == b'/' || b[2] == b'\\')
}

fn same_repo(a: &str, b: &str) -> bool {
    let n = |u: &str| leaf_core::git::normalize_remote_url(u).trim_end_matches(".git").to_lowercase();
    n(a) == n(b)
}

fn repo_add(args: &[String]) -> R<()> {
    let o = Opts::parse(args)?;
    let target = o.positional.first().ok_or("사용법: leaf repo add <owner/name|URL> [경로] [--connection id]")?;
    let mut st = Store::load()?;
    // 로컬 경로(Windows `C:\\repo`, `C:/repo`, `\\\\server\\share` 포함)도 주소로 본다
    let is_url = target.starts_with('/') || target.starts_with('.') || target.contains('\\') || is_drive_path(target) || target.contains("://") || target.contains('@') || target.split('/').next().map(|s| s.contains('.')).unwrap_or(false);

    let conn: Option<Connection> = if let Some(k) = o.value("--connection") {
        Some(st.lookup(k)?.clone())
    } else if is_url {
        // 연결이 없으면 자격 증명 없이 (공개 저장소)
        auth::connection_for_url(target, &st.connections, None).cloned()
    } else {
        let owner = target.split('/').next().unwrap_or("");
        let listable: Vec<&Connection> = st.connections.iter().filter(|c| auth::supports_repo_list(c.service)).collect();
        match listable.as_slice() {
            [] => return Err("연결이 없어 owner/name 을 해석할 수 없음. 주소(URL)로 추가하거나 먼저 leaf connect".into()),
            [c] => Some((*c).clone()),
            many => Some(
                many.iter()
                    .find(|c| c.login.eq_ignore_ascii_case(owner))
                    .map(|c| (*c).clone())
                    .ok_or_else(|| format!("연결이 여럿이라 고를 수 없음. --connection 으로 지정: {}", many.iter().map(|c| c.id.as_str()).collect::<Vec<_>>().join(", ")))?,
            ),
        }
    };

    let url = match &conn {
        Some(c) => auth::clone_url(c, target),
        None => leaf_core::git::normalize_remote_url(target),
    };
    let name = url.trim_end_matches(['/', '\\']).rsplit(['/', '\\']).next().unwrap_or("repo").trim_end_matches(".git").to_string();
    let dest = PathBuf::from(o.positional.get(1).cloned().unwrap_or(name));
    let cred = match &conn {
        Some(c) => Some(auth::credentials(c, &fresh_tokens(c)?)),
        None => None,
    };
    println!("clone {url} -> {}", dest.display());
    leaf_core::git::clone(&url, &dest, cred.as_ref()).map_err(|e| match e.kind {
        ErrorKind::Auth if conn.is_none() => format!("{e}\n  비공개 저장소면 먼저 연결하세요: leaf connect <서비스>"),
        _ => e.to_string(),
    })?;
    if let Some(c) = &conn {
        leaf_core::git::set_repo_connection(&dest, Some(&c.id)).map_err(|e| e.to_string())?;
    }
    let path = crate::store::canonicalize(&dest).unwrap_or(dest).to_string_lossy().to_string();
    st.repos.retain(|r| r.path != path);
    st.repos.push(RepoEntry { path: path.clone(), url, connection: conn.as_ref().map(|c| c.id.clone()) });
    st.save()?;
    println!("등록됨: {path}{}", conn.map(|c| format!(" (연결 {})", c.id)).unwrap_or_default());
    Ok(())
}
