//! git 서비스 연결 (설정 → 연결된 서비스).
//! 규칙(Device Flow, 토큰 확인, 갱신, 저장소 목록, 저장소별 연결 고르기)은 모두 `leaf_core::auth` 를 호출하고,
//! 여기서는 보관만 한다.
//! - 연결 목록(`Connection`, 비밀 아님): 앱 설정 폴더의 `connections.json` (목록 순서 = `connection_for_url` 의 후보 순서)
//! - 토큰(`TokenSet` JSON): OS 키체인, 서비스명 `com.donghwan.leaf.desktop`, 계정 `conn:<연결 id>`
//! - 예전 호스트 단위 PAT(계정 = 호스트)는 읽기 호환: 처음 쓸 때 "토큰 연결"로 옮긴다.
//!
//! 연결이 하나도 없어도 폴더 열기·공개 저장소 clone·토큰 입력은 전처럼 된다.

use leaf_core::auth::{self, http::DefaultHttp};
use leaf_core::{git, AuthMethod, Connection, Credentials, DeviceCode, DevicePoll, ErrorKind, LeafError, RemoteRepo, ServiceKind, TokenSet};
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

type Res<T> = Result<T, LeafError>;

// tauri.conf.json 의 identifier 와 같게 유지한다 (키체인 항목 이름).
pub const KEYRING_SERVICE: &str = "com.donghwan.leaf.desktop";

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn io_err(msg: impl Into<String>) -> LeafError {
    LeafError::new(ErrorKind::Io, msg)
}

/// 진행 중인 Device Flow 하나 (승인을 기다리는 동안만 메모리에)
struct Flow {
    code: DeviceCode,
    cancel: Arc<AtomicBool>,
}

#[derive(Default)]
pub struct ConnState {
    /// 연결 목록. 설정 파일과 같은 내용.
    conns: Mutex<Vec<Connection>>,
    /// `connections.json` 경로 (setup 에서 정한다)
    path: Mutex<Option<PathBuf>>,
    flows: Mutex<HashMap<String, Flow>>,
    next_flow: AtomicU64,
    /// 토큰 갱신은 한 번에 하나만 (GitLab 은 갱신하면 이전 refresh token 이 무효가 된다)
    refresh_lock: Mutex<()>,
    /// "다시 연결 필요" 상태인 연결 id (메모리. 다시 연결하거나 토큰을 쓸 수 있게 되면 지운다)
    reconnect: Mutex<HashSet<String>>,
    http: DefaultHttp,
}

/// 화면에 보낼 연결 정보 (비밀 없음)
#[derive(Serialize, Clone)]
pub struct ConnView {
    #[serde(flatten)]
    pub connection: Connection,
    /// 서비스 쪽 승인/토큰 취소 화면 (연결 해제 안내)
    pub revoke_url: Option<String>,
    /// 저장소 목록을 가져올 수 있는가
    pub can_list_repos: bool,
    /// GitHub App 설치(저장소 추가) 화면
    pub install_url: Option<String>,
    /// 토큰이 만료·취소되어 다시 연결해야 함
    pub needs_reconnect: bool,
    /// 갱신 토큰이 있어 만료되어도 자동으로 갱신된다 (설정 화면에 "자동 갱신"으로 표시)
    pub auto_refresh: bool,
}

/// [+ 연결] 화면에 보일 서비스
#[derive(Serialize)]
pub struct ServiceInfo {
    pub service: ServiceKind,
    pub label: &'static str,
    pub default_host: Option<&'static str>,
    /// 브라우저 승인(Device Flow)을 쓸 수 있는가 (지원 + client_id 설정됨, 기본 호스트 기준)
    pub oauth: bool,
    pub token_url: Option<String>,
    pub install_url: Option<String>,
}

/// Device Flow 시작 결과 (device_code 는 보내지 않는다)
#[derive(Serialize)]
pub struct DeviceStart {
    pub flow_id: String,
    pub user_code: String,
    pub verification_uri: String,
    pub verification_uri_complete: Option<String>,
    pub expires_at: i64,
}

impl ConnState {
    /// 설정 파일을 읽는다. 없거나 깨졌으면 빈 목록 (깨진 파일은 다음 저장 때 덮어쓰지 않도록 옆에 남긴다).
    pub fn load(&self, path: PathBuf) {
        let list = match std::fs::read_to_string(&path) {
            Ok(s) => serde_json::from_str::<Vec<Connection>>(&s).unwrap_or_else(|e| {
                eprintln!("{} 를 읽지 못함: {e}", path.display());
                let _ = std::fs::rename(&path, path.with_extension("json.bad"));
                Vec::new()
            }),
            Err(_) => Vec::new(),
        };
        *lock(&self.conns) = list;
        *lock(&self.path) = Some(path);
    }

    fn save(&self, list: &[Connection]) -> Res<()> {
        let Some(path) = lock(&self.path).clone() else { return Ok(()) };
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| io_err(format!("설정 폴더를 만들지 못함: {e}")))?;
        }
        let json = serde_json::to_string_pretty(list).map_err(|e| io_err(e.to_string()))?;
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, json).map_err(|e| io_err(format!("연결 목록을 저장하지 못함: {e}")))?;
        std::fs::rename(&tmp, &path).map_err(|e| io_err(format!("연결 목록을 저장하지 못함: {e}")))
    }

    pub fn list(&self) -> Vec<Connection> {
        lock(&self.conns).clone()
    }

    fn find(&self, id: &str) -> Res<Connection> {
        lock(&self.conns)
            .iter()
            .find(|c| c.id == id)
            .cloned()
            .ok_or_else(|| LeafError::new(ErrorKind::InvalidPath, format!("연결을 찾을 수 없습니다: {id}")))
    }

    /// 같은 id 면 바꾸고(순서 유지) 없으면 뒤에 붙인다. 토큰도 저장한다.
    fn upsert(&self, conn: Connection, tokens: &TokenSet) -> Res<()> {
        save_tokens(&conn.id, tokens)?;
        let mut list = lock(&self.conns);
        match list.iter_mut().find(|c| c.id == conn.id) {
            Some(c) => *c = conn.clone(),
            None => list.push(conn.clone()),
        }
        self.save(&list)?;
        drop(list);
        lock(&self.reconnect).remove(&conn.id);
        // 같은 호스트의 예전 PAT 는 이제 쓰지 않는다
        delete_legacy(&conn.host);
        Ok(())
    }

    pub fn view(&self, c: &Connection) -> ConnView {
        ConnView {
            revoke_url: auth::revoke_url(c),
            can_list_repos: auth::supports_repo_list(c.service),
            install_url: if c.method == AuthMethod::Oauth { auth::app_install_url(c.service) } else { None },
            needs_reconnect: lock(&self.reconnect).contains(&c.id),
            auto_refresh: load_tokens(&c.id).is_some_and(|t| t.refresh_token.is_some()),
            connection: c.clone(),
        }
    }

    fn mark_reconnect(&self, id: &str, on: bool) {
        let mut set = lock(&self.reconnect);
        if on {
            set.insert(id.to_string());
        } else {
            set.remove(id);
        }
    }

    // ------------------------------------------------------------ 토큰

    /// 연결의 토큰. 만료가 가까우면 갱신해서 다시 저장한다. 못 쓰면 `ReconnectRequired` (+ 다시 연결 표시).
    pub fn tokens_for(&self, conn: &Connection) -> Res<TokenSet> {
        let _guard = lock(&self.refresh_lock);
        // 잠금을 기다리는 동안 다른 스레드가 갱신했을 수 있으니 잠금 안에서 읽는다
        let Some(tokens) = load_tokens(&conn.id) else {
            self.mark_reconnect(&conn.id, true);
            return Err(LeafError::new(ErrorKind::ReconnectRequired, format!("{} 연결의 토큰이 이 기기에 없습니다. 다시 연결하세요", conn.id)));
        };
        match auth::refresh_if_needed(&self.http, conn, &tokens, auth::now_unix()) {
            Ok(Some(new)) => {
                save_tokens(&conn.id, &new)?;
                self.mark_reconnect(&conn.id, false);
                Ok(new)
            }
            Ok(None) => {
                self.mark_reconnect(&conn.id, false);
                Ok(tokens)
            }
            Err(e) => {
                if e.kind == ErrorKind::ReconnectRequired {
                    self.mark_reconnect(&conn.id, true);
                }
                Err(e)
            }
        }
    }

    /// 원격 URL 에 쓸 자격 증명과 연결 id.
    /// 1. `connection_for_url`(저장소에 기억한 연결 우선)로 고른 연결
    /// 2. 없으면 예전 호스트 단위 PAT (가능하면 토큰 연결로 옮긴다)
    /// 3. 그것도 없으면 None (공개 저장소는 그대로 된다)
    pub fn credentials_for(&self, url: &str, preferred: Option<&str>, legacy_user: &str) -> Res<(Option<Credentials>, Option<String>)> {
        let list = self.list();
        if let Some(c) = auth::connection_for_url(url, &list, preferred) {
            let tokens = self.tokens_for(c)?;
            return Ok((Some(auth::credentials(c, &tokens)), Some(c.id.clone())));
        }
        let host = git::provider_for_url(url).host;
        let Some(token) = load_legacy(&host) else { return Ok((None, None)) };
        // 옮기기에 실패하면(오프라인, 토큰 만료 등) 예전처럼 토큰을 그대로 쓴다
        match self.migrate_legacy(&host, &token, legacy_user) {
            Some(c) => {
                let tokens = TokenSet { access_token: token, refresh_token: None, expires_at: None, refresh_token_expires_at: None };
                Ok((Some(auth::credentials(&c, &tokens)), Some(c.id)))
            }
            None => {
                let username = if legacy_user.trim().is_empty() { "git".to_string() } else { legacy_user.trim().to_string() };
                Ok((Some(Credentials { username, token }), None))
            }
        }
    }

    /// 예전 호스트 단위 PAT 를 "토큰 연결"로 옮긴다. 성공하면 예전 항목은 지운다.
    fn migrate_legacy(&self, host: &str, token: &str, username: &str) -> Option<Connection> {
        if host.is_empty() {
            return None;
        }
        let service = ServiceKind::for_host(host).unwrap_or(ServiceKind::Other);
        let user = Some(username.trim()).filter(|u| !u.is_empty());
        let r = auth::connect_with_token(&self.http, service, Some(host), token, user).ok()?;
        self.upsert(r.connection.clone(), &r.tokens).ok()?;
        Some(r.connection)
    }

    // ------------------------------------------------------------ 연결 만들기·지우기

    pub fn connect_token(&self, service: ServiceKind, host: Option<&str>, token: &str, username: Option<&str>) -> Res<Connection> {
        let host = host.map(str::trim).filter(|h| !h.is_empty());
        if service == ServiceKind::Other && host.is_none() {
            return Err(LeafError::new(ErrorKind::InvalidPath, "호스트(예: git.example.com)를 입력하세요"));
        }
        let r = auth::connect_with_token(&self.http, service, host, token, username)?;
        self.upsert(r.connection.clone(), &r.tokens)?;
        Ok(r.connection)
    }

    /// `client_id` 가 비었으면 core 의 기본 client_id (없으면 `NotConfigured`).
    /// 사내 GitLab·GitHub Enterprise 는 사용자가 등록한 앱의 ID 를 넘긴다. 연결에 저장되어 토큰 갱신·재연결에도 쓰인다.
    pub fn device_start(&self, service: ServiceKind, host: Option<&str>, client_id: Option<&str>) -> Res<DeviceStart> {
        let host = host.map(str::trim).filter(|h| !h.is_empty());
        let client_id = client_id.map(str::trim).filter(|c| !c.is_empty());
        let code = auth::start_device_flow(&self.http, service, host, client_id)?;
        let flow_id = format!("flow-{}", self.next_flow.fetch_add(1, Ordering::Relaxed));
        let start = DeviceStart {
            flow_id: flow_id.clone(),
            user_code: code.user_code.clone(),
            verification_uri: code.verification_uri.clone(),
            verification_uri_complete: code.verification_uri_complete.clone(),
            expires_at: code.expires_at,
        };
        lock(&self.flows).insert(flow_id, Flow { code, cancel: Arc::new(AtomicBool::new(false)) });
        Ok(start)
    }

    /// 승인될 때까지 폴링한다 (백그라운드 스레드에서). 취소하면 `Denied`.
    pub fn device_wait(&self, flow_id: &str) -> Res<Connection> {
        let (code, cancel) = {
            let flows = lock(&self.flows);
            let f = flows.get(flow_id).ok_or_else(|| LeafError::new(ErrorKind::Denied, "연결을 취소했습니다"))?;
            (f.code.clone(), f.cancel.clone())
        };
        let result = self.poll_loop(&code, &cancel);
        lock(&self.flows).remove(flow_id);
        let tokens = result?;
        let r = auth::complete_device_flow(&self.http, &code, tokens)?;
        self.upsert(r.connection.clone(), &r.tokens)?;
        Ok(r.connection)
    }

    fn poll_loop(&self, code: &DeviceCode, cancel: &AtomicBool) -> Res<TokenSet> {
        let mut interval = code.interval.max(1);
        loop {
            // interval 초를 기다리되 취소는 바로 알아챈다
            let until = std::time::Instant::now() + std::time::Duration::from_secs(interval);
            while std::time::Instant::now() < until {
                if cancel.load(Ordering::Relaxed) {
                    return Err(LeafError::new(ErrorKind::Denied, "연결을 취소했습니다"));
                }
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            if auth::now_unix() >= code.expires_at {
                return Err(LeafError::new(ErrorKind::Expired, "승인 코드가 만료되었습니다. 다시 시작하세요"));
            }
            match auth::poll_device_flow(&self.http, code)? {
                DevicePoll::Pending => {}
                DevicePoll::SlowDown { interval: i } => interval = i,
                DevicePoll::Authorized { tokens } => return Ok(tokens),
            }
        }
    }

    pub fn device_cancel(&self, flow_id: &str) {
        if let Some(f) = lock(&self.flows).get(flow_id) {
            f.cancel.store(true, Ordering::Relaxed);
        }
    }

    /// 연결을 지운다 (목록 + 키체인). 서비스 쪽 승인 취소 화면 주소를 돌려준다.
    pub fn remove(&self, id: &str) -> Res<Option<String>> {
        let mut list = lock(&self.conns);
        let Some(pos) = list.iter().position(|c| c.id == id) else { return Ok(None) };
        let conn = list.remove(pos);
        self.save(&list)?;
        drop(list);
        delete_tokens(id);
        lock(&self.reconnect).remove(id);
        Ok(auth::revoke_url(&conn))
    }

    pub fn repositories(&self, id: &str) -> Res<Vec<RemoteRepo>> {
        let conn = self.find(id)?;
        let tokens = self.tokens_for(&conn)?;
        auth::list_repositories(&self.http, &conn, &tokens).inspect_err(|e| {
            if e.kind == ErrorKind::ReconnectRequired {
                self.mark_reconnect(id, true);
            }
        })
    }

    /// clone 할 때 쓸 자격 증명. `connection` 이 있으면 그 연결, `anonymous` 면 없음, 아니면 URL 로 고른다.
    pub fn clone_credentials(&self, url: &str, connection: Option<&str>, anonymous: bool, legacy_user: &str) -> Res<(Option<Credentials>, Option<String>)> {
        if anonymous {
            return Ok((None, None));
        }
        if let Some(id) = connection {
            let conn = self.find(id)?;
            let tokens = self.tokens_for(&conn)?;
            return Ok((Some(auth::credentials(&conn, &tokens)), Some(conn.id)));
        }
        self.credentials_for(url, None, legacy_user)
    }

    /// 열린 저장소에 쓸 연결 (네트워크 없음). 화면 표시용.
    pub fn for_repo(&self, root: &Path) -> Option<Connection> {
        let url = git::remote_url(root)?;
        let list = self.list();
        auth::connection_for_url(&url, &list, git::repo_connection(root).as_deref()).cloned()
    }

    /// URL 에 맞는 연결 (clone 대화상자 표시용)
    pub fn for_url(&self, url: &str) -> Option<Connection> {
        let list = self.list();
        auth::connection_for_url(url, &list, None).cloned()
    }

    /// 예전 PAT 가 있는 호스트들을 토큰 연결로 옮긴다 (앱 시작 때). 옮긴 수.
    pub fn migrate_hosts(&self, hosts: &[(String, String)]) -> usize {
        hosts
            .iter()
            .filter(|(h, _)| !lock(&self.conns).iter().any(|c| &c.host == h))
            .filter_map(|(h, user)| load_legacy(h).and_then(|t| self.migrate_legacy(h, &t, user)))
            .count()
    }
}

pub fn services() -> Vec<ServiceInfo> {
    [
        (ServiceKind::Github, "GitHub"),
        (ServiceKind::Gitlab, "GitLab"),
        (ServiceKind::Bitbucket, "Bitbucket"),
        (ServiceKind::Other, "기타 git 서버"),
    ]
    .into_iter()
    .map(|(service, label)| {
        let host = service.default_host();
        ServiceInfo {
            service,
            label,
            default_host: host,
            oauth: auth::supports_oauth(service) && host.and_then(|h| auth::default_client_id(service, h)).is_some(),
            token_url: host.and_then(|h| auth::token_create_url(service, h)),
            install_url: auth::app_install_url(service),
        }
    })
    .collect()
}

// ---------------------------------------------------------------- 키체인

fn entry(account: &str) -> Option<keyring::Entry> {
    keyring::Entry::new(KEYRING_SERVICE, account).ok()
}

fn token_account(id: &str) -> String {
    format!("conn:{id}")
}

fn save_tokens(id: &str, tokens: &TokenSet) -> Res<()> {
    let json = serde_json::to_string(tokens).map_err(|e| io_err(e.to_string()))?;
    entry(&token_account(id))
        .ok_or_else(|| LeafError::new(ErrorKind::Auth, "키체인을 열 수 없습니다"))?
        .set_password(&json)
        .map_err(|e| LeafError::new(ErrorKind::Auth, format!("키체인 저장 실패: {e}")))
}

fn load_tokens(id: &str) -> Option<TokenSet> {
    serde_json::from_str(&entry(&token_account(id))?.get_password().ok()?).ok()
}

fn delete_tokens(id: &str) {
    if let Some(e) = entry(&token_account(id)) {
        let _ = e.delete_credential();
    }
}

/// 예전 형식: 계정 이름 = 호스트, 값 = PAT 문자열
fn legacy_account(host: &str) -> &str {
    if host.is_empty() {
        "git-pat"
    } else {
        host
    }
}

fn load_legacy(host: &str) -> Option<String> {
    entry(legacy_account(host))?.get_password().ok().filter(|t| !t.trim().is_empty())
}

fn delete_legacy(host: &str) {
    if host.is_empty() {
        return;
    }
    if let Some(e) = entry(legacy_account(host)) {
        let _ = e.delete_credential();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn conn(id: &str, host: &str, login: &str) -> Connection {
        Connection {
            id: id.into(),
            service: ServiceKind::Github,
            host: host.into(),
            login: login.into(),
            display_name: None,
            avatar_url: None,
            method: AuthMethod::Token,
            git_username: login.into(),
            client_id: None,
        }
    }

    #[test]
    fn 설정_파일을_읽고_쓴다() {
        let dir = std::env::temp_dir().join(format!("leaf-desktop-conn-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("connections.json");
        let s = ConnState::default();
        s.load(path.clone());
        assert!(s.list().is_empty());
        let list = vec![conn("github.com/alice", "github.com", "alice"), conn("github.com/bob", "github.com", "bob")];
        s.save(&list).unwrap();
        let s2 = ConnState::default();
        s2.load(path.clone());
        assert_eq!(s2.list(), list);
        // 깨진 파일은 빈 목록 + 옆에 보관
        std::fs::write(&path, "{").unwrap();
        let s3 = ConnState::default();
        s3.load(path.clone());
        assert!(s3.list().is_empty());
        assert!(dir.join("connections.json.bad").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 화면용_정보와_서비스_목록() {
        let s = ConnState::default();
        let v = s.view(&conn("github.com/alice", "github.com", "alice"));
        assert!(v.can_list_repos);
        assert!(v.install_url.is_none(), "토큰 연결은 앱 설치 안내가 없다");
        assert_eq!(v.revoke_url.as_deref(), Some("https://github.com/settings/tokens"));
        let json = serde_json::to_value(&v).unwrap();
        assert_eq!(json["id"], "github.com/alice"); // flatten
        let svcs = services();
        assert_eq!(svcs.len(), 4);
        assert!(!svcs.iter().find(|s| s.service == ServiceKind::Bitbucket).unwrap().oauth);
        assert!(!svcs.iter().find(|s| s.service == ServiceKind::Other).unwrap().oauth);
    }

    /// 실제 GitHub 에 승인 코드를 하나 요청한다 (승인은 하지 않고 바로 취소). `cargo test -p leaf-desktop -- --ignored https_`
    #[test]
    #[ignore]
    fn https_github_승인_코드_받고_취소() {
        let s = ConnState::default();
        let start = s.device_start(ServiceKind::Github, None, None).unwrap();
        assert!(start.user_code.contains('-'), "{}", start.user_code);
        assert!(start.verification_uri.starts_with("https://github.com/"));
        s.device_cancel(&start.flow_id);
        assert_eq!(s.device_wait(&start.flow_id).unwrap_err().kind, ErrorKind::Denied);
    }

    #[test]
    fn 없는_흐름_취소와_기다리기() {
        let s = ConnState::default();
        s.device_cancel("flow-x"); // 없어도 문제없음
        assert_eq!(s.device_wait("flow-x").unwrap_err().kind, ErrorKind::Denied);
    }
}
