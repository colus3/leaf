//! git 서비스 연결(Connection): GitHub/GitLab 계정을 OAuth Device Flow 또는 토큰으로 연결하고,
//! 그 계정의 저장소 목록을 가져오고, git 작업에 쓸 자격 증명을 만든다.
//!
//! 원칙
//! - **연결은 선택 사항**이다. 연결이 하나도 없어도 로컬 볼트·공개 저장소 clone·`Credentials` 직접 전달은 그대로 동작한다.
//! - 서버 없음: client secret 없이 되는 흐름(Device Authorization Grant, RFC 8628)만 쓴다.
//! - **저장은 core 가 하지 않는다.** `Connection`(비밀 아님: 설정 파일 등)과 `TokenSet`(비밀: Keychain 등)을
//!   값으로 주고받고, 앱/CLI 가 각자 OS 보안 저장소에 둔다. 토큰이 갱신되면 함수가 새 `TokenSet` 을 돌려주므로 다시 저장한다.
//! - 동기(블로킹) API. 앱은 백그라운드 스레드에서 부른다. HTTP 는 `HttpClient` 트레이트로 주입한다.
//!
//! 규칙 상세와 앱 사용법은 `core/README.md` 의 "git 서비스 연결" 절.

pub mod github;
pub mod gitlab;
pub mod http;

use crate::error::{ErrorKind, LeafError, Result};
use crate::git::Credentials;
use crate::remote::provider_for_url;
use http::{HttpClient, HttpRequest, HttpResponse};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// GitHub App client_id (등록 후 리더가 채운다). 빈 값이면 미설정. 환경변수 `LEAF_GITHUB_CLIENT_ID` 가 우선한다.
pub const GITHUB_CLIENT_ID: &str = "Iv23lixdBWwkT4eQKOYM";
/// GitHub App 의 slug (`https://github.com/apps/<slug>`). 설치 안내 링크에 쓴다. 환경변수 `LEAF_GITHUB_APP_SLUG` 가 우선한다.
pub const GITHUB_APP_SLUG: &str = "leaf-wiki";
/// gitlab.com 에 등록한 OAuth 애플리케이션(비공개 아님, confidential=false)의 Application ID. 환경변수 `LEAF_GITLAB_CLIENT_ID` 가 우선한다.
pub const GITLAB_CLIENT_ID: &str = "";

/// 연결할 수 있는 git 서비스 종류
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ServiceKind {
    Github,
    Gitlab,
    /// 지금은 토큰 연결만 (OAuth 는 client secret 이 필요해서 보류, README 참고)
    Bitbucket,
    /// 사내 git 등 API 를 모르는 호스트. 토큰 연결만, 저장소 목록 없음.
    Other,
}

impl ServiceKind {
    pub fn as_str(self) -> &'static str {
        match self {
            ServiceKind::Github => "github",
            ServiceKind::Gitlab => "gitlab",
            ServiceKind::Bitbucket => "bitbucket",
            ServiceKind::Other => "other",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.to_ascii_lowercase().as_str() {
            "github" => Some(Self::Github),
            "gitlab" => Some(Self::Gitlab),
            "bitbucket" => Some(Self::Bitbucket),
            "other" | "git" => Some(Self::Other),
            _ => None,
        }
    }

    /// 서비스의 기본 호스트 (Other 는 없음)
    pub fn default_host(self) -> Option<&'static str> {
        match self {
            ServiceKind::Github => Some("github.com"),
            ServiceKind::Gitlab => Some("gitlab.com"),
            ServiceKind::Bitbucket => Some("bitbucket.org"),
            ServiceKind::Other => None,
        }
    }

    /// 잘 알려진 호스트면 서비스 종류 (self-managed GitLab 은 알 수 없어 None)
    pub fn for_host(host: &str) -> Option<Self> {
        match host.to_ascii_lowercase().as_str() {
            "github.com" | "www.github.com" => Some(Self::Github),
            "gitlab.com" => Some(Self::Gitlab),
            "bitbucket.org" => Some(Self::Bitbucket),
            _ => None,
        }
    }
}

/// 연결 방식
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthMethod {
    /// 브라우저에서 승인 (OAuth Device Flow)
    Oauth,
    /// 사용자가 붙여 넣은 토큰 (PAT 등) — "토큰으로 연결"
    Token,
}

/// 연결 정보 (비밀 아님). 앱 설정에 저장한다.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Connection {
    /// `<host>/<login 소문자>` (`connection_id`). 같은 호스트·계정은 같은 id 이므로 다시 연결하면 덮어쓴다.
    pub id: String,
    pub service: ServiceKind,
    /// 소문자 호스트 (`github.com`, `gitlab.example.com`)
    pub host: String,
    /// 계정 이름 (GitHub login, GitLab username). Other/Bitbucket 토큰 연결은 사용자가 준 이름.
    pub login: String,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
    pub method: AuthMethod,
    /// git HTTPS 인증에 쓸 사용자명 (비밀번호 자리에는 토큰)
    pub git_username: String,
    /// OAuth 연결에 쓴 client_id (토큰 갱신에 필요). 토큰 연결은 None.
    pub client_id: Option<String>,
}

/// 비밀 값. Keychain 등 OS 보안 저장소에 JSON 으로 통째로 저장하면 된다.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TokenSet {
    pub access_token: String,
    #[serde(default)]
    pub refresh_token: Option<String>,
    /// access token 만료 시각 (unix 초). None 이면 만료 없음.
    #[serde(default)]
    pub expires_at: Option<i64>,
    #[serde(default)]
    pub refresh_token_expires_at: Option<i64>,
}

/// Device Flow 시작 결과. 앱은 `user_code` 를 보여 주고 `verification_uri`(있으면 `_complete`)를 브라우저로 연다.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceCode {
    pub service: ServiceKind,
    pub host: String,
    pub client_id: String,
    /// 폴링용 비밀 코드 (사용자에게 보이지 않는다)
    pub device_code: String,
    /// 사용자가 입력할 코드 (예: `WDJB-MJHT`)
    pub user_code: String,
    pub verification_uri: String,
    /// 코드가 미리 채워진 주소 (GitLab). 없으면 `verification_uri`.
    pub verification_uri_complete: Option<String>,
    /// 코드 만료 시각 (unix 초)
    pub expires_at: i64,
    /// 폴링 간격 (초). `SlowDown` 을 받으면 호출자가 늘린다.
    pub interval: u64,
}

/// `poll_device_flow` 한 번의 결과. 실패(만료·거부·설정 오류)는 `Err`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum DevicePoll {
    /// 아직 승인 전. `interval` 초 뒤 다시.
    Pending,
    /// 너무 자주 물었다. 이후 간격은 `interval` 초.
    SlowDown { interval: u64 },
    /// 승인됨. `fetch_connection` 으로 계정 정보를 붙여 `Connection` 을 만든다.
    Authorized { tokens: TokenSet },
}

/// 연결한 계정이 접근할 수 있는 원격 저장소
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteRepo {
    /// `owner/name` (GitLab 은 `group/subgroup/name`)
    pub full_name: String,
    pub owner: String,
    pub name: String,
    pub description: Option<String>,
    pub private: bool,
    /// https clone 주소 (토큰 없음)
    pub clone_url: String,
    pub default_branch: Option<String>,
    /// ISO 8601
    pub updated_at: Option<String>,
}

/// 연결 + 토큰 (`connect_with_token`, `complete_device_flow` 결과)
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ConnectResult {
    pub connection: Connection,
    pub tokens: TokenSet,
}

/// 연결 id 규칙: `<소문자 host>/<소문자 login>`
pub fn connection_id(host: &str, login: &str) -> String {
    format!("{}/{}", host.trim().to_ascii_lowercase(), login.trim().to_lowercase())
}

pub fn now_unix() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn env_or_const(var: &str, value: &str) -> Option<String> {
    std::env::var(var).ok().filter(|v| !v.trim().is_empty()).or_else(|| Some(value.to_string()).filter(|v| !v.is_empty()))
}

/// 서비스·호스트에 쓸 기본 client_id. 환경변수가 우선, 없으면 상수.
/// self-managed GitLab 은 그 서버에 앱을 따로 등록해야 하므로 상수를 쓰지 않는다(환경변수나 인자로만).
pub fn default_client_id(service: ServiceKind, host: &str) -> Option<String> {
    match service {
        ServiceKind::Github => env_or_const("LEAF_GITHUB_CLIENT_ID", if host == "github.com" { GITHUB_CLIENT_ID } else { "" }),
        ServiceKind::Gitlab => env_or_const("LEAF_GITLAB_CLIENT_ID", if host == "gitlab.com" { GITLAB_CLIENT_ID } else { "" }),
        _ => None,
    }
}

/// OAuth 로 연결할 수 있는 서비스인가 (client_id 유무와 무관)
pub fn supports_oauth(service: ServiceKind) -> bool {
    matches!(service, ServiceKind::Github | ServiceKind::Gitlab)
}

/// 저장소 목록을 가져올 수 있는 서비스인가
pub fn supports_repo_list(service: ServiceKind) -> bool {
    matches!(service, ServiceKind::Github | ServiceKind::Gitlab)
}

/// GitHub App 설치 화면 (저장소 목록이 비었을 때 "저장소 추가/앱 설치" 안내). 다른 서비스는 None.
pub fn app_install_url(service: ServiceKind) -> Option<String> {
    match service {
        ServiceKind::Github => env_or_const("LEAF_GITHUB_APP_SLUG", GITHUB_APP_SLUG).map(|s| format!("https://github.com/apps/{s}/installations/new")),
        _ => None,
    }
}

/// 연결을 지운 뒤 사용자가 호스트 쪽 승인/토큰을 취소할 수 있는 화면.
/// (client secret 이 없어 토큰 폐기 API 를 부를 수 없으므로 앱은 로컬에서 지우고 이 링크를 안내한다.)
pub fn revoke_url(conn: &Connection) -> Option<String> {
    match (conn.service, conn.method) {
        (ServiceKind::Github, AuthMethod::Oauth) => Some(format!("https://{}/settings/apps/authorizations", conn.host)),
        (ServiceKind::Github, AuthMethod::Token) => Some(format!("https://{}/settings/tokens", conn.host)),
        (ServiceKind::Gitlab, AuthMethod::Oauth) => Some(format!("https://{}/-/user_settings/applications", conn.host)),
        (ServiceKind::Gitlab, AuthMethod::Token) => Some(format!("https://{}/-/user_settings/personal_access_tokens", conn.host)),
        (ServiceKind::Bitbucket, _) => Some("https://id.atlassian.com/manage-profile/security/api-tokens".into()),
        (ServiceKind::Other, _) => None,
    }
}

/// 토큰 발급 화면 ("토큰으로 연결" 안내용)
pub fn token_create_url(service: ServiceKind, host: &str) -> Option<String> {
    match service {
        ServiceKind::Github => Some(format!("https://{host}/settings/personal-access-tokens/new")),
        ServiceKind::Gitlab => Some(format!("https://{host}/-/user_settings/personal_access_tokens?scopes=read_api,read_repository,write_repository")),
        ServiceKind::Bitbucket => Some("https://id.atlassian.com/manage-profile/security/api-tokens".into()),
        ServiceKind::Other => None,
    }
}

fn normalize_host(service: ServiceKind, host: Option<&str>) -> Result<String> {
    let h = host
        .map(|h| {
            let h = h.trim().trim_end_matches('/');
            let h = h.split("://").nth(1).unwrap_or(h);
            h.split('/').next().unwrap_or("").to_ascii_lowercase()
        })
        .filter(|h| !h.is_empty())
        .or_else(|| service.default_host().map(String::from));
    h.ok_or_else(|| LeafError::new(ErrorKind::InvalidPath, "호스트를 지정해야 함"))
}

// ---------------------------------------------------------------- Device Flow

/// Device Flow 시작. `host` 가 None 이면 서비스 기본 호스트, `client_id` 가 None 이면 `default_client_id`.
/// client_id 가 없으면 `NotConfigured`, OAuth 미지원 서비스면 `Unsupported`.
pub fn start_device_flow(http: &dyn HttpClient, service: ServiceKind, host: Option<&str>, client_id: Option<&str>) -> Result<DeviceCode> {
    let host = normalize_host(service, host)?;
    if !supports_oauth(service) {
        return Err(LeafError::new(ErrorKind::Unsupported, format!("{} 는 브라우저 승인 연결을 지원하지 않음. 토큰으로 연결하세요", service.as_str())));
    }
    let client_id = client_id.map(String::from).filter(|c| !c.trim().is_empty()).or_else(|| default_client_id(service, &host)).ok_or_else(|| {
        LeafError::new(ErrorKind::NotConfigured, format!("{} 의 client_id 가 설정되지 않음 (환경변수 LEAF_{}_CLIENT_ID)", host, service.as_str().to_uppercase()))
    })?;
    let req = match service {
        ServiceKind::Github => github::device_code_request(&host, &client_id),
        _ => gitlab::device_code_request(&host, &client_id),
    };
    let resp = http.send(&req)?;
    let v = json(&resp)?;
    if let Some(err) = v.get("error").and_then(Value::as_str) {
        return Err(oauth_error(err, &v));
    }
    if !(200..300).contains(&resp.status) {
        return Err(status_error(&resp, AuthMethod::Oauth));
    }
    let s = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
    let n = |k: &str| v.get(k).and_then(Value::as_u64);
    let (Some(device_code), Some(user_code), Some(verification_uri)) = (s("device_code"), s("user_code"), s("verification_uri")) else {
        return Err(LeafError::new(ErrorKind::Auth, format!("device code 응답을 해석하지 못함: {}", truncate(&resp.body))));
    };
    Ok(DeviceCode {
        service,
        host,
        client_id,
        device_code,
        user_code,
        verification_uri,
        verification_uri_complete: s("verification_uri_complete"),
        expires_at: now_unix() + n("expires_in").unwrap_or(900) as i64,
        interval: n("interval").unwrap_or(5).max(1),
    })
}

/// 토큰 요청 한 번. 승인 전이면 `Pending`/`SlowDown`, 승인되면 토큰.
/// 오류: `Expired`(코드 만료), `Denied`(사용자 거부), `NotConfigured`(Device Flow 꺼짐·client_id 틀림), 그 밖 `Auth`.
pub fn poll_device_flow(http: &dyn HttpClient, code: &DeviceCode) -> Result<DevicePoll> {
    let req = match code.service {
        ServiceKind::Github => github::device_token_request(&code.host, &code.client_id, &code.device_code),
        _ => gitlab::device_token_request(&code.host, &code.client_id, &code.device_code),
    };
    let resp = http.send(&req)?;
    let v = json(&resp)?;
    if let Some(err) = v.get("error").and_then(Value::as_str) {
        return match err {
            "authorization_pending" => Ok(DevicePoll::Pending),
            "slow_down" => {
                // GitHub 는 새 interval 을 주고, RFC 8628 은 5초 늘리라고 한다
                let interval = v.get("interval").and_then(Value::as_u64).unwrap_or(code.interval + 5).max(code.interval + 1);
                Ok(DevicePoll::SlowDown { interval })
            }
            _ => Err(oauth_error(err, &v)),
        };
    }
    if !(200..300).contains(&resp.status) {
        return Err(status_error(&resp, AuthMethod::Oauth));
    }
    Ok(DevicePoll::Authorized { tokens: parse_token_response(&v, now_unix())? })
}

/// 승인될 때까지 폴링한다 (CLI 용 블로킹 루프).
/// `sleep(초)` 는 기다린 뒤 계속하려면 true, 취소하려면 false (취소 시 `Denied`).
pub fn wait_device_flow(http: &dyn HttpClient, code: &DeviceCode, sleep: &mut dyn FnMut(u64) -> bool) -> Result<TokenSet> {
    let mut interval = code.interval.max(1);
    loop {
        if now_unix() >= code.expires_at {
            return Err(LeafError::new(ErrorKind::Expired, "승인 코드가 만료됨. 다시 연결하세요"));
        }
        if !sleep(interval) {
            return Err(LeafError::new(ErrorKind::Denied, "연결을 취소함"));
        }
        match poll_device_flow(http, code)? {
            DevicePoll::Pending => {}
            DevicePoll::SlowDown { interval: i } => interval = i,
            DevicePoll::Authorized { tokens } => return Ok(tokens),
        }
    }
}

/// 승인된 토큰으로 계정 정보를 읽어 연결을 만든다 (Device Flow 마지막 단계).
pub fn complete_device_flow(http: &dyn HttpClient, code: &DeviceCode, tokens: TokenSet) -> Result<ConnectResult> {
    let connection = fetch_connection(http, code.service, &code.host, AuthMethod::Oauth, &tokens.access_token, Some(&code.client_id))?;
    Ok(ConnectResult { connection, tokens })
}

/// 토큰으로 계정 정보(`/user`)를 읽어 `Connection` 을 만든다. GitHub/GitLab 만.
pub fn fetch_connection(http: &dyn HttpClient, service: ServiceKind, host: &str, method: AuthMethod, access_token: &str, client_id: Option<&str>) -> Result<Connection> {
    let user = match service {
        ServiceKind::Github => github::fetch_user(http, host, method, access_token)?,
        ServiceKind::Gitlab => gitlab::fetch_user(http, host, method, access_token)?,
        _ => return Err(LeafError::new(ErrorKind::Unsupported, format!("{} 계정 정보를 읽을 수 없음", service.as_str()))),
    };
    let git_username = match (service, method) {
        // GitLab OAuth 토큰은 사용자명 `oauth2` 로 쓴다 (GitLab 문서)
        (ServiceKind::Gitlab, AuthMethod::Oauth) => "oauth2".to_string(),
        // GitHub 는 토큰이 비밀번호 자리에 있으면 사용자명은 무엇이든 된다. 계정 이름을 쓴다.
        _ => user.login.clone(),
    };
    Ok(Connection {
        id: connection_id(host, &user.login),
        service,
        host: host.to_ascii_lowercase(),
        login: user.login,
        display_name: user.name,
        avatar_url: user.avatar_url,
        method,
        git_username,
        client_id: if method == AuthMethod::Oauth { client_id.map(String::from) } else { None },
    })
}

/// "토큰으로 연결". GitHub/GitLab 은 API 로 토큰을 확인하고 계정 이름을 읽는다(`username` 무시).
/// Bitbucket/Other 는 네트워크 없이 만든다: `username` 이 git 사용자명이자 계정 이름(없으면 `git`).
/// Other 는 `host` 필수.
pub fn connect_with_token(http: &dyn HttpClient, service: ServiceKind, host: Option<&str>, token: &str, username: Option<&str>) -> Result<ConnectResult> {
    let host = normalize_host(service, host)?;
    let token = token.trim();
    if token.is_empty() {
        return Err(LeafError::new(ErrorKind::Auth, "토큰이 비어 있음"));
    }
    let tokens = TokenSet { access_token: token.to_string(), refresh_token: None, expires_at: None, refresh_token_expires_at: None };
    let connection = match service {
        ServiceKind::Github | ServiceKind::Gitlab => fetch_connection(http, service, &host, AuthMethod::Token, token, None)?,
        ServiceKind::Bitbucket | ServiceKind::Other => {
            let user = username.map(str::trim).filter(|u| !u.is_empty());
            // Bitbucket API token 의 git 사용자명 (Atlassian 문서). 계정 이름은 사용자가 준 값.
            let git_username = match (service, user) {
                (_, Some(u)) => u.to_string(),
                (ServiceKind::Bitbucket, None) => "x-bitbucket-api-token-auth".to_string(),
                _ => "git".to_string(),
            };
            let login = user.unwrap_or("git").to_string();
            Connection {
                id: connection_id(&host, &login),
                service,
                host: host.clone(),
                login,
                display_name: None,
                avatar_url: None,
                method: AuthMethod::Token,
                git_username,
                client_id: None,
            }
        }
    };
    Ok(ConnectResult { connection, tokens })
}

/// 만료가 가까우면(60초 이내) refresh 한다. 새 토큰을 받으면 `Some` — 호출자가 저장소에 다시 저장해야 한다.
/// 만료 없음/아직 유효면 `None`. 갱신할 수 없거나 거절되면 `ReconnectRequired`.
/// (GitHub App 은 "토큰 만료 끄기"를 전제로 하지만, 켜져 있어도 Device Flow 토큰은 secret 없이 갱신된다.)
pub fn refresh_if_needed(http: &dyn HttpClient, conn: &Connection, tokens: &TokenSet, now: i64) -> Result<Option<TokenSet>> {
    let Some(exp) = tokens.expires_at else { return Ok(None) };
    if now + 60 < exp {
        return Ok(None);
    }
    let reconnect = || LeafError::new(ErrorKind::ReconnectRequired, format!("{} 연결이 만료됨. 다시 연결하세요", conn.id));
    let (Some(refresh), Some(client_id)) = (tokens.refresh_token.as_deref(), conn.client_id.as_deref()) else { return Err(reconnect()) };
    if tokens.refresh_token_expires_at.map(|e| e <= now).unwrap_or(false) {
        return Err(reconnect());
    }
    let req = match conn.service {
        ServiceKind::Github => github::refresh_request(&conn.host, client_id, refresh),
        ServiceKind::Gitlab => gitlab::refresh_request(&conn.host, client_id, refresh),
        _ => return Err(reconnect()),
    };
    let resp = http.send(&req)?;
    if resp.status >= 500 {
        return Err(status_error(&resp, AuthMethod::Oauth));
    }
    let v = json(&resp).map_err(|_| reconnect())?;
    if v.get("error").is_some() || !(200..300).contains(&resp.status) {
        return Err(reconnect());
    }
    let mut new = parse_token_response(&v, now).map_err(|_| reconnect())?;
    // 응답에 새 refresh token 이 없으면 기존 것을 유지
    if new.refresh_token.is_none() {
        new.refresh_token = tokens.refresh_token.clone();
        new.refresh_token_expires_at = tokens.refresh_token_expires_at;
    }
    Ok(Some(new))
}

/// 연결한 계정이 접근할 수 있는 저장소 목록 (full_name 순).
/// GitHub App 사용자 토큰(`ghu_`)은 앱이 설치된 저장소만 보인다 — 비었으면 `app_install_url` 로 설치를 안내한다.
pub fn list_repositories(http: &dyn HttpClient, conn: &Connection, tokens: &TokenSet) -> Result<Vec<RemoteRepo>> {
    let mut repos = match conn.service {
        ServiceKind::Github => github::list_repos(http, conn, &tokens.access_token)?,
        ServiceKind::Gitlab => gitlab::list_repos(http, conn, &tokens.access_token)?,
        _ => return Err(LeafError::new(ErrorKind::Unsupported, format!("{} 는 저장소 목록을 지원하지 않음. 주소로 추가하세요", conn.service.as_str()))),
    };
    repos.sort_by_key(|r| r.full_name.to_lowercase());
    repos.dedup_by(|a, b| a.full_name.eq_ignore_ascii_case(&b.full_name));
    Ok(repos)
}

/// git 작업(`git::clone/pull/push/sync`)에 넘길 자격 증명
pub fn credentials(conn: &Connection, tokens: &TokenSet) -> Credentials {
    Credentials { username: conn.git_username.clone(), token: tokens.access_token.clone() }
}

/// `owner/name` 또는 URL 을 이 연결의 https clone 주소로. URL 이면 `normalize_remote_url` 결과.
pub fn clone_url(conn: &Connection, repo: &str) -> String {
    let repo = repo.trim();
    if repo.contains("://") || repo.contains('@') || repo.starts_with(&conn.host) {
        return crate::remote::normalize_remote_url(repo);
    }
    let path = repo.trim_matches('/').trim_end_matches(".git");
    format!("https://{}/{}.git", conn.host, path)
}

/// 원격 URL 에 쓸 연결을 고른다. 고를 게 없으면 None (자격 증명 없이 진행 — 공개 저장소는 그대로 된다).
/// 1. URL 의 host 와 같은 연결만 후보.
/// 2. `preferred`(저장소에 기억해 둔 연결 id, `git::repo_connection`)가 후보에 있으면 그것.
/// 3. URL 의 owner(첫 세그먼트)가 계정 이름과 같은 연결.
/// 4. URL 에 사용자명이 있으면(`https://alice@host/...`) 그 계정.
/// 5. 후보 중 첫 번째 (목록 순서 = 앱이 정한 순서). 같은 호스트에 계정이 여럿이면 등록 때 `set_repo_connection` 으로 기억할 것.
pub fn connection_for_url<'a>(url: &str, connections: &'a [Connection], preferred: Option<&str>) -> Option<&'a Connection> {
    let info = provider_for_url(url);
    if info.host.is_empty() {
        return None;
    }
    let host = if info.host == "www.github.com" { "github.com".to_string() } else { info.host.clone() };
    let candidates: Vec<&Connection> = connections.iter().filter(|c| c.host == host).collect();
    if let Some(p) = preferred {
        if let Some(c) = candidates.iter().find(|c| c.id == p) {
            return Some(c);
        }
    }
    let first_segment = info.owner.as_deref().and_then(|o| o.split('/').next()).unwrap_or("");
    if let Some(c) = candidates.iter().find(|c| c.login.eq_ignore_ascii_case(first_segment)) {
        return Some(c);
    }
    if let Some(user) = url_user(url) {
        if let Some(c) = candidates.iter().find(|c| c.login.eq_ignore_ascii_case(&user)) {
            return Some(c);
        }
    }
    candidates.first().copied()
}

fn url_user(url: &str) -> Option<String> {
    let rest = url.split_once("://").map(|(_, r)| r).unwrap_or(url);
    let authority = rest.split('/').next()?;
    let (user, _) = authority.rsplit_once('@')?;
    let user = user.split(':').next()?;
    (!user.is_empty() && user != "git").then(|| user.to_string())
}

// ---------------------------------------------------------------- 공용 도우미

pub(crate) fn json(resp: &HttpResponse) -> Result<Value> {
    serde_json::from_str(&resp.body).map_err(|_| {
        let kind = if resp.status >= 500 { ErrorKind::Network } else { ErrorKind::Auth };
        LeafError::new(kind, format!("HTTP {} 응답을 해석하지 못함: {}", resp.status, truncate(&resp.body)))
    })
}

pub(crate) fn truncate(s: &str) -> String {
    let s = s.trim();
    if s.chars().count() > 200 {
        format!("{}…", s.chars().take(200).collect::<String>())
    } else {
        s.to_string()
    }
}

/// RFC 8628 / RFC 6749 오류 코드 → ErrorKind
fn oauth_error(code: &str, v: &Value) -> LeafError {
    let desc = v.get("error_description").and_then(Value::as_str).unwrap_or("");
    let (kind, msg) = match code {
        "expired_token" | "token_expired" => (ErrorKind::Expired, "승인 코드가 만료됨. 다시 연결하세요"),
        "access_denied" => (ErrorKind::Denied, "승인이 거부됨"),
        "device_flow_disabled" => (ErrorKind::NotConfigured, "앱 설정에서 Device Flow 가 꺼져 있음"),
        "incorrect_client_credentials" | "invalid_client" | "unauthorized_client" => (ErrorKind::NotConfigured, "client_id 가 올바르지 않음"),
        _ => (ErrorKind::Auth, "인증 오류"),
    };
    let detail = if desc.is_empty() { code.to_string() } else { format!("{code}: {desc}") };
    LeafError::new(kind, format!("{msg} ({detail})"))
}

/// API 응답 상태 → 에러. 401 은 OAuth 연결이면 `ReconnectRequired`, 토큰 연결이면 `Auth`(토큰 재입력).
pub(crate) fn status_error(resp: &HttpResponse, method: AuthMethod) -> LeafError {
    let body = truncate(&resp.body);
    match resp.status {
        401 if method == AuthMethod::Oauth => LeafError::new(ErrorKind::ReconnectRequired, format!("연결이 만료되었거나 취소됨. 다시 연결하세요 (HTTP 401 {body})")),
        401 => LeafError::new(ErrorKind::Auth, format!("토큰이 올바르지 않거나 만료됨 (HTTP 401 {body})")),
        403 => LeafError::new(ErrorKind::Auth, format!("권한 없음 또는 요청 한도 초과 (HTTP 403 {body})")),
        s if s >= 500 => LeafError::new(ErrorKind::Network, format!("서버 오류 (HTTP {s})")),
        s => LeafError::new(ErrorKind::Git, format!("호스트 API 오류 (HTTP {s} {body})")),
    }
}

pub(crate) fn parse_token_response(v: &Value, now: i64) -> Result<TokenSet> {
    let access_token = v
        .get("access_token")
        .and_then(Value::as_str)
        .filter(|t| !t.is_empty())
        .ok_or_else(|| LeafError::new(ErrorKind::Auth, "토큰 응답에 access_token 이 없음"))?;
    let secs = |k: &str| v.get(k).and_then(Value::as_i64).filter(|n| *n > 0).map(|n| now + n);
    Ok(TokenSet {
        access_token: access_token.to_string(),
        refresh_token: v.get("refresh_token").and_then(Value::as_str).filter(|t| !t.is_empty()).map(String::from),
        expires_at: secs("expires_in"),
        refresh_token_expires_at: secs("refresh_token_expires_in"),
    })
}

/// 사용자 정보 (provider 내부용)
pub(crate) struct UserInfo {
    pub login: String,
    pub name: Option<String>,
    pub avatar_url: Option<String>,
}

/// GET 을 보내고 2xx 가 아니면 에러
pub(crate) fn get_ok(http: &dyn HttpClient, req: HttpRequest, method: AuthMethod) -> Result<HttpResponse> {
    let resp = http.send(&req)?;
    if !(200..300).contains(&resp.status) {
        return Err(status_error(&resp, method));
    }
    Ok(resp)
}

/// 페이지 넘김 상한 (100개씩 → 최대 5000개)
pub(crate) const MAX_PAGES: usize = 50;
