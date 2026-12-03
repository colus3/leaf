//! GitHub (github.com, 그리고 같은 API 를 쓰는 GitHub Enterprise Server).
//!
//! - Device Flow: `POST https://<host>/login/device/code`, `POST https://<host>/login/oauth/access_token`.
//!   GitHub App 의 client_id 만 쓴다 (secret 없음). Device Flow 토큰은 refresh 에도 secret 이 필요 없다.
//! - API: github.com 은 `https://api.github.com`, 그 밖은 `https://<host>/api/v3`.
//! - 저장소 목록: GitHub App 사용자 토큰(`ghu_`)은 `/user/installations` → `/user/installations/{id}/repositories`
//!   (문서상 사용자 토큰용 엔드포인트, 사용자 권한 ∩ 앱 설치 범위). PAT 등 그 밖의 토큰은 `/user/repos`.

use super::http::{next_link, HttpClient, HttpRequest};
use super::{get_ok, json, AuthMethod, Connection, RemoteRepo, UserInfo, MAX_PAGES};
use crate::error::{ErrorKind, LeafError, Result};
use serde_json::Value;

const DEVICE_GRANT: &str = "urn:ietf:params:oauth:grant-type:device_code";

pub fn api_base(host: &str) -> String {
    if host == "github.com" {
        "https://api.github.com".into()
    } else {
        format!("https://{host}/api/v3")
    }
}

fn api_get(url: String, token: &str) -> HttpRequest {
    HttpRequest::get(url).bearer(token).header("Accept", "application/vnd.github+json").header("X-GitHub-Api-Version", "2022-11-28")
}

pub fn device_code_request(host: &str, client_id: &str) -> HttpRequest {
    HttpRequest::post_form(format!("https://{host}/login/device/code"), &[("client_id", client_id)]).header("Accept", "application/json")
}

pub fn device_token_request(host: &str, client_id: &str, device_code: &str) -> HttpRequest {
    HttpRequest::post_form(
        format!("https://{host}/login/oauth/access_token"),
        &[("client_id", client_id), ("device_code", device_code), ("grant_type", DEVICE_GRANT)],
    )
    .header("Accept", "application/json")
}

pub fn refresh_request(host: &str, client_id: &str, refresh_token: &str) -> HttpRequest {
    HttpRequest::post_form(
        format!("https://{host}/login/oauth/access_token"),
        &[("client_id", client_id), ("grant_type", "refresh_token"), ("refresh_token", refresh_token)],
    )
    .header("Accept", "application/json")
}

pub(crate) fn fetch_user(http: &dyn HttpClient, host: &str, method: AuthMethod, token: &str) -> Result<UserInfo> {
    let resp = get_ok(http, api_get(format!("{}/user", api_base(host)), token), method)?;
    let v = json(&resp)?;
    let login = v.get("login").and_then(Value::as_str).ok_or_else(|| LeafError::new(ErrorKind::Auth, "GitHub /user 응답에 login 이 없음"))?;
    Ok(UserInfo {
        login: login.to_string(),
        name: v.get("name").and_then(Value::as_str).filter(|s| !s.is_empty()).map(String::from),
        avatar_url: v.get("avatar_url").and_then(Value::as_str).map(String::from),
    })
}

/// GitHub App 사용자 토큰인가 (`ghu_` 접두어)
pub fn is_app_user_token(token: &str) -> bool {
    token.starts_with("ghu_")
}

pub(crate) fn list_repos(http: &dyn HttpClient, conn: &Connection, token: &str) -> Result<Vec<RemoteRepo>> {
    let api = api_base(&conn.host);
    let mut out = Vec::new();
    if is_app_user_token(token) {
        let installs = paginate(http, conn, token, format!("{api}/user/installations?per_page=100"), "installations")?;
        for inst in installs {
            let Some(id) = inst.get("id").and_then(Value::as_u64) else { continue };
            let repos = paginate(http, conn, token, format!("{api}/user/installations/{id}/repositories?per_page=100"), "repositories")?;
            out.extend(repos.iter().filter_map(parse_repo));
        }
    } else {
        let repos = paginate(http, conn, token, format!("{api}/user/repos?per_page=100&sort=full_name"), "")?;
        out.extend(repos.iter().filter_map(parse_repo));
    }
    Ok(out)
}

/// Link 헤더를 따라 모든 페이지를 모은다. `key` 가 비면 응답이 배열, 아니면 그 키의 배열.
fn paginate(http: &dyn HttpClient, conn: &Connection, token: &str, first: String, key: &str) -> Result<Vec<Value>> {
    let mut items = Vec::new();
    let mut url = Some(first);
    for _ in 0..MAX_PAGES {
        let Some(u) = url.take() else { break };
        let resp = get_ok(http, api_get(u, token), conn.method)?;
        let v = json(&resp)?;
        let arr = if key.is_empty() { v.as_array() } else { v.get(key).and_then(Value::as_array) };
        items.extend(arr.cloned().unwrap_or_default());
        url = next_link(&resp);
    }
    Ok(items)
}

pub(crate) fn parse_repo(v: &Value) -> Option<RemoteRepo> {
    let s = |k: &str| v.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()).map(String::from);
    let full_name = s("full_name")?;
    let (owner, name) = full_name.split_once('/').map(|(o, n)| (o.to_string(), n.to_string()))?;
    Some(RemoteRepo {
        clone_url: s("clone_url").unwrap_or_else(|| format!("https://github.com/{full_name}.git")),
        full_name,
        owner,
        name,
        description: s("description"),
        private: v.get("private").and_then(Value::as_bool).unwrap_or(false),
        default_branch: s("default_branch"),
        updated_at: s("pushed_at").or_else(|| s("updated_at")),
    })
}
