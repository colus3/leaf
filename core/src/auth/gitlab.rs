//! GitLab (gitlab.com 과 self-managed).
//!
//! - Device Flow: `POST https://<host>/oauth/authorize_device`(client_id, scope), `POST https://<host>/oauth/token`.
//!   GitLab 17.2 에서 기능 플래그로 도입, 17.3 기본 켜짐, 17.9 GA. 그 전 버전 서버는 Device Flow 불가 → 토큰으로 연결.
//! - 애플리케이션은 **confidential 해제**(공개 클라이언트)로 등록해야 secret 없이 토큰·refresh 를 받을 수 있다.
//! - access token 은 2시간 만료 + refresh token (갱신하면 이전 refresh token 은 무효 → 새 TokenSet 을 반드시 저장).
//! - git HTTPS: OAuth 토큰은 사용자명 `oauth2`.
//! - 저장소 목록: `GET /api/v4/projects?membership=true`.

use super::http::{next_link, HttpClient, HttpRequest};
use super::{get_ok, json, AuthMethod, Connection, RemoteRepo, UserInfo, MAX_PAGES};
use crate::error::{ErrorKind, LeafError, Result};
use serde_json::Value;

const DEVICE_GRANT: &str = "urn:ietf:params:oauth:grant-type:device_code";
/// 요청 scope: 계정·프로젝트 목록 읽기 + git clone/push
pub const SCOPES: &str = "read_api read_repository write_repository";

pub fn api_base(host: &str) -> String {
    format!("https://{host}/api/v4")
}

pub fn device_code_request(host: &str, client_id: &str) -> HttpRequest {
    HttpRequest::post_form(format!("https://{host}/oauth/authorize_device"), &[("client_id", client_id), ("scope", SCOPES)]).header("Accept", "application/json")
}

pub fn device_token_request(host: &str, client_id: &str, device_code: &str) -> HttpRequest {
    HttpRequest::post_form(format!("https://{host}/oauth/token"), &[("grant_type", DEVICE_GRANT), ("device_code", device_code), ("client_id", client_id)])
        .header("Accept", "application/json")
}

pub fn refresh_request(host: &str, client_id: &str, refresh_token: &str) -> HttpRequest {
    HttpRequest::post_form(format!("https://{host}/oauth/token"), &[("grant_type", "refresh_token"), ("refresh_token", refresh_token), ("client_id", client_id)])
        .header("Accept", "application/json")
}

pub(crate) fn fetch_user(http: &dyn HttpClient, host: &str, method: AuthMethod, token: &str) -> Result<UserInfo> {
    let resp = get_ok(http, HttpRequest::get(format!("{}/user", api_base(host))).bearer(token), method)?;
    let v = json(&resp)?;
    let login = v.get("username").and_then(Value::as_str).ok_or_else(|| LeafError::new(ErrorKind::Auth, "GitLab /user 응답에 username 이 없음"))?;
    Ok(UserInfo {
        login: login.to_string(),
        name: v.get("name").and_then(Value::as_str).filter(|s| !s.is_empty()).map(String::from),
        avatar_url: v.get("avatar_url").and_then(Value::as_str).map(String::from),
    })
}

pub(crate) fn list_repos(http: &dyn HttpClient, conn: &Connection, token: &str) -> Result<Vec<RemoteRepo>> {
    let mut out = Vec::new();
    let mut url = Some(format!("{}/projects?membership=true&archived=false&per_page=100&order_by=path&sort=asc", api_base(&conn.host)));
    for _ in 0..MAX_PAGES {
        let Some(u) = url.take() else { break };
        let resp = get_ok(http, HttpRequest::get(u).bearer(token), conn.method)?;
        let v = json(&resp)?;
        out.extend(v.as_array().map(|a| a.iter().filter_map(parse_repo).collect::<Vec<_>>()).unwrap_or_default());
        url = next_link(&resp);
    }
    Ok(out)
}

pub(crate) fn parse_repo(v: &Value) -> Option<RemoteRepo> {
    let s = |k: &str| v.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()).map(String::from);
    let full_name = s("path_with_namespace")?;
    let (owner, name) = full_name.rsplit_once('/').map(|(o, n)| (o.to_string(), n.to_string()))?;
    Some(RemoteRepo {
        clone_url: s("http_url_to_repo")?,
        full_name,
        owner,
        name,
        description: s("description"),
        private: s("visibility").map(|vis| vis != "public").unwrap_or(true),
        default_branch: s("default_branch"),
        updated_at: s("last_activity_at"),
    })
}
