//! 원격 URL 해석: 호스팅 서비스 판별, URL 정규화(SSH/브라우저 주소 -> https), origin 읽기/바꾸기.
//! `git` 모듈에서 `git::provider_for_url` 등으로 다시 내보낸다.
//! 새 호스팅(GitLab, Bitbucket)은 `ProviderKind` 와 `provider_kind_for_host`, `provider_info` 의 match 한 곳씩만 늘리면 된다.

use crate::error::{ErrorKind, LeafError, Result};
use git2::Repository;
use serde::Serialize;
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    Github,
    /// 그 밖의 호스트 (GitLab, Bitbucket, 자체 서버 등. 나중에 전용 종류 추가)
    Generic,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProviderInfo {
    pub kind: ProviderKind,
    /// 포트와 사용자 정보를 뺀 호스트 (소문자). 해석 못 하면 빈 문자열.
    pub host: String,
    /// GitHub 는 owner, 그 밖은 마지막 세그먼트를 뺀 경로 (GitLab 서브그룹 포함)
    pub owner: Option<String>,
    /// `.git` 을 뗀 저장소 이름
    pub repo: Option<String>,
    /// 토큰(PAT) 발급 화면 주소. 앱이 "토큰 만들기" 링크로 연다.
    pub token_url: Option<String>,
    /// HTTPS 인증에 쓸 사용자명 후보 (GitHub 는 PAT 와 함께 아무 비어 있지 않은 값이면 된다)
    pub username_hint: Option<String>,
    /// `normalize_remote_url` 결과
    pub https_url: String,
}

/// `[scheme://][user@]host[:port]/path` 를 나눈 것.
struct Parsed {
    /// 원래 SSH 계열(scp 형식, ssh://, git://, git+ssh://)이었는가
    ssh: bool,
    user: Option<String>,
    host: String,
    /// 쿼리/프래그먼트를 뗀 경로 세그먼트 (빈 세그먼트 제외)
    segments: Vec<String>,
}

fn parse(url: &str) -> Option<Parsed> {
    let url = url.trim();
    // 로컬 경로와 file:// 는 원격 호스트가 아니다. `\` 는 URL 에 쓰이지 않으므로 Windows 경로(`C:\repo`, `\\server\share`, `repo\x.git`)로 본다.
    if url.is_empty() || url.starts_with('/') || url.starts_with('.') || url.starts_with('~') || url.starts_with("file:") || url.contains('\\') {
        return None;
    }
    let (ssh, rest) = if let Some((scheme, rest)) = url.split_once("://") {
        match scheme.to_lowercase().as_str() {
            "http" | "https" => (false, rest.to_string()),
            "ssh" | "git" | "git+ssh" | "ssh+git" => (true, rest.to_string()),
            _ => return None,
        }
    } else if let Some((before, after)) = url.split_once(':') {
        // scp 형식 user@host:path. 윈도우 경로(C:\\...)나 host 없는 값은 제외
        if before.len() < 2 || before.contains('/') || after.starts_with("//") || !(before.contains('@') || before.contains('.')) {
            return None;
        }
        (true, format!("{before}/{}", after.trim_start_matches('/')))
    } else {
        // `github.com/owner/repo`
        let first = url.split('/').next().unwrap_or("");
        if !first.contains('.') {
            return None;
        }
        (false, url.to_string())
    };
    let (authority, path) = rest.split_once('/').unwrap_or((rest.as_str(), ""));
    let (user, hostport) = match authority.rsplit_once('@') {
        Some((u, h)) => (Some(u.split(':').next().unwrap_or("").to_string()).filter(|u| !u.is_empty()), h),
        None => (None, authority),
    };
    // ssh://host:2222/... 는 포트를 버린다 (https 변환에 쓸 수 없다). scp 형식은 위에서 이미 ':' 를 '/' 로 바꿨다.
    let host = hostport.split(':').next().unwrap_or("").to_lowercase();
    if host.is_empty() {
        return None;
    }
    let path = path.split(['?', '#']).next().unwrap_or("");
    let segments = path.split('/').filter(|s| !s.is_empty()).map(String::from).collect();
    Some(Parsed { ssh, user, host, segments })
}

fn provider_kind_for_host(host: &str) -> ProviderKind {
    match host {
        "github.com" | "www.github.com" => ProviderKind::Github,
        _ => ProviderKind::Generic,
    }
}

fn strip_git(s: &str) -> &str {
    s.strip_suffix(".git").unwrap_or(s)
}

/// 원격 URL 이 어느 호스팅인지, owner/repo, 토큰 발급 주소 등을 돌려준다. 해석 못 하면 Generic 에 빈 host.
pub fn provider_for_url(url: &str) -> ProviderInfo {
    let https_url = normalize_remote_url(url);
    let Some(p) = parse(url) else {
        return ProviderInfo { kind: ProviderKind::Generic, host: String::new(), owner: None, repo: None, token_url: None, username_hint: None, https_url };
    };
    let kind = provider_kind_for_host(&p.host);
    let (owner, repo) = match (kind, p.segments.as_slice()) {
        (ProviderKind::Github, [o, r, ..]) => (Some(o.clone()), Some(strip_git(r).to_string())),
        (ProviderKind::Generic, segs) if segs.len() >= 2 => {
            (Some(segs[..segs.len() - 1].join("/")), Some(strip_git(&segs[segs.len() - 1]).to_string()))
        }
        _ => (None, None),
    };
    let (token_url, username_hint) = match kind {
        ProviderKind::Github => (
            Some("https://github.com/settings/personal-access-tokens/new".to_string()),
            Some(p.user.filter(|u| u != "git").unwrap_or_else(|| "git".to_string())),
        ),
        ProviderKind::Generic => (None, p.user.filter(|u| u != "git")),
    };
    ProviderInfo { kind, host: p.host, owner, repo, token_url, username_hint, https_url }
}

/// 사용자가 붙여 넣은 주소를 동기화에 쓸 https 주소로 바꾼다.
/// - GitHub: SSH, scheme 없는 `github.com/o/r`, 브라우저 주소(`/tree/main` 등), 사용자 정보가 든 URL -> `https://github.com/o/r.git`
/// - 그 밖의 호스트: SSH 형식(scp, ssh://, git://)만 `https://host/path` 로, 나머지는 그대로
/// - 로컬 경로, file://, 해석 못 하는 값, owner/repo 가 없는 GitHub 주소는 그대로 둔다.
pub fn normalize_remote_url(url: &str) -> String {
    let trimmed = url.trim();
    let Some(p) = parse(trimmed) else { return trimmed.to_string() };
    match provider_kind_for_host(&p.host) {
        ProviderKind::Github => match p.segments.as_slice() {
            [o, r, ..] => format!("https://github.com/{o}/{}.git", strip_git(r)),
            _ => trimmed.to_string(),
        },
        ProviderKind::Generic if p.ssh && !p.segments.is_empty() => format!("https://{}/{}", p.host, p.segments.join("/")),
        ProviderKind::Generic => trimmed.to_string(),
    }
}

/// `origin` 의 URL. 저장소가 아니거나 origin 이 없으면 None.
pub fn remote_url(dir: impl AsRef<Path>) -> Option<String> {
    let repo = Repository::open(dir).ok()?;
    let remote = repo.find_remote("origin").ok()?;
    remote.url().map(String::from)
}

/// `origin` 의 URL 을 바꾼다 (push 전용 URL 이 따로 있으면 지운다). 바꾸기 전 값은 호출자가 `remote_url` 로 보관할 것.
pub fn set_remote_url(dir: impl AsRef<Path>, url: &str) -> Result<()> {
    let repo = Repository::open(dir)?;
    if repo.find_remote("origin").is_err() {
        return Err(LeafError::new(ErrorKind::Git, "origin 원격이 없음"));
    }
    repo.remote_set_url("origin", url)?;
    let _ = repo.remote_set_pushurl("origin", None); // 없으면 에러라서 무시
    Ok(())
}
