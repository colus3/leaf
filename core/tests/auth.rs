//! git 서비스 연결 테스트. 네트워크 없이 모의 HTTP 응답으로 돈다.
use leaf_core::auth::http::{HttpClient, HttpHeader, HttpRequest, HttpResponse};
use leaf_core::auth::{self, AuthMethod, Connection, DeviceCode, DevicePoll, ServiceKind, TokenSet};
use leaf_core::{ErrorKind, Result};
use std::cell::RefCell;
use std::collections::VecDeque;

/// 순서대로 응답을 돌려주고 받은 요청을 기록하는 모의 클라이언트
#[derive(Default)]
struct Mock {
    responses: RefCell<VecDeque<HttpResponse>>,
    requests: RefCell<Vec<HttpRequest>>,
}

impl Mock {
    fn new() -> Self {
        Self::default()
    }
    fn push(self, status: u16, body: &str) -> Self {
        self.push_with(status, body, &[])
    }
    fn push_with(self, status: u16, body: &str, headers: &[(&str, &str)]) -> Self {
        self.responses.borrow_mut().push_back(HttpResponse {
            status,
            headers: headers.iter().map(|(n, v)| HttpHeader { name: n.to_string(), value: v.to_string() }).collect(),
            body: body.to_string(),
        });
        self
    }
    fn urls(&self) -> Vec<String> {
        self.requests.borrow().iter().map(|r| r.url.clone()).collect()
    }
}

impl HttpClient for Mock {
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse> {
        self.requests.borrow_mut().push(req.clone());
        Ok(self.responses.borrow_mut().pop_front().expect("모의 응답이 모자람"))
    }
}

fn device(service: ServiceKind, host: &str) -> DeviceCode {
    DeviceCode {
        service,
        host: host.into(),
        client_id: "Iv1.test".into(),
        device_code: "dev123".into(),
        user_code: "WDJB-MJHT".into(),
        verification_uri: format!("https://{host}/login/device"),
        verification_uri_complete: None,
        expires_at: auth::now_unix() + 900,
        interval: 5,
    }
}

fn conn(service: ServiceKind, host: &str, login: &str, method: AuthMethod) -> Connection {
    Connection {
        id: auth::connection_id(host, login),
        service,
        host: host.into(),
        login: login.into(),
        display_name: None,
        avatar_url: None,
        method,
        git_username: login.into(),
        client_id: Some("Iv1.test".into()),
    }
}

fn tokens(t: &str) -> TokenSet {
    TokenSet { access_token: t.into(), refresh_token: None, expires_at: None, refresh_token_expires_at: None }
}

// ------------------------------------------------------------ Device Flow

#[test]
fn github_device_시작() {
    let http = Mock::new().push(
        200,
        r#"{"device_code":"3584d83530557fdd1f46af8289938c8ef79f9dc5","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#,
    );
    let code = auth::start_device_flow(&http, ServiceKind::Github, None, Some("Iv1.abc")).unwrap();
    assert_eq!(code.user_code, "WDJB-MJHT");
    assert_eq!(code.host, "github.com");
    assert_eq!(code.interval, 5);
    assert!(code.expires_at > auth::now_unix() + 800);
    let req = &http.requests.borrow()[0];
    assert_eq!(req.url, "https://github.com/login/device/code");
    assert_eq!(req.body.as_deref(), Some("client_id=Iv1.abc"));
    assert!(req.headers.iter().any(|h| h.name == "Accept" && h.value == "application/json"));
}

#[test]
fn client_id_없으면_not_configured() {
    std::env::remove_var("LEAF_GITLAB_CLIENT_ID");
    let http = Mock::new();
    // self-managed GitLab 은 상수 client_id 를 쓰지 않는다
    let e = auth::start_device_flow(&http, ServiceKind::Gitlab, Some("https://gitlab.example.com/"), None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::NotConfigured);
    assert!(http.requests.borrow().is_empty());
}

#[test]
fn bitbucket_oauth_는_unsupported() {
    let e = auth::start_device_flow(&Mock::new(), ServiceKind::Bitbucket, None, Some("x")).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Unsupported);
}

#[test]
fn 폴링_pending_slow_down_승인() {
    let http = Mock::new()
        .push(200, r#"{"error":"authorization_pending","error_description":"The authorization request is still pending."}"#)
        .push(200, r#"{"error":"slow_down","interval":10}"#)
        .push(200, r#"{"error":"authorization_pending"}"#)
        .push(
            200,
            r#"{"access_token":"ghu_abc","expires_in":28800,"refresh_token":"ghr_def","refresh_token_expires_in":15897600,"token_type":"bearer","scope":""}"#,
        );
    let code = device(ServiceKind::Github, "github.com");
    let mut slept = Vec::new();
    let t = auth::wait_device_flow(&http, &code, &mut |s| {
        slept.push(s);
        true
    })
    .unwrap();
    assert_eq!(slept, vec![5, 5, 10, 10]);
    assert_eq!(t.access_token, "ghu_abc");
    assert_eq!(t.refresh_token.as_deref(), Some("ghr_def"));
    let now = auth::now_unix();
    assert!(t.expires_at.unwrap() > now + 28000);
    assert!(t.refresh_token_expires_at.unwrap() > now + 15_000_000);
    let req = &http.requests.borrow()[0];
    assert_eq!(req.url, "https://github.com/login/oauth/access_token");
    assert_eq!(req.body.as_deref(), Some("client_id=Iv1.test&device_code=dev123&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code"));
}

#[test]
fn slow_down_에_interval_없으면_5초_늘림() {
    // GitLab 은 400 + error 본문으로 온다
    let http = Mock::new().push(400, r#"{"error":"slow_down"}"#);
    let p = auth::poll_device_flow(&http, &device(ServiceKind::Gitlab, "gitlab.com")).unwrap();
    assert_eq!(p, DevicePoll::SlowDown { interval: 10 });
    assert_eq!(http.urls(), vec!["https://gitlab.com/oauth/token"]);
}

#[test]
fn 폴링_expired_와_denied() {
    let code = device(ServiceKind::Gitlab, "gitlab.com");
    let e = auth::poll_device_flow(&Mock::new().push(400, r#"{"error":"expired_token","error_description":"The device code has expired."}"#), &code).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Expired);
    // GitHub 문서 본문에는 token_expired 로도 적혀 있어 둘 다 받는다
    let e = auth::poll_device_flow(&Mock::new().push(200, r#"{"error":"token_expired"}"#), &code).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Expired);
    let e = auth::poll_device_flow(&Mock::new().push(400, r#"{"error":"access_denied"}"#), &code).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Denied);
    let e = auth::poll_device_flow(&Mock::new().push(200, r#"{"error":"device_flow_disabled"}"#), &code).unwrap_err();
    assert_eq!(e.kind, ErrorKind::NotConfigured);
    let e = auth::poll_device_flow(&Mock::new().push(200, r#"{"error":"incorrect_client_credentials"}"#), &code).unwrap_err();
    assert_eq!(e.kind, ErrorKind::NotConfigured);
}

#[test]
fn 대기_중_거부되면_멈춤() {
    let http = Mock::new().push(200, r#"{"error":"authorization_pending"}"#).push(200, r#"{"error":"access_denied"}"#);
    let e = auth::wait_device_flow(&http, &device(ServiceKind::Github, "github.com"), &mut |_| true).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Denied);
}

#[test]
fn 대기_취소와_로컬_만료() {
    let mut code = device(ServiceKind::Github, "github.com");
    let e = auth::wait_device_flow(&Mock::new(), &code, &mut |_| false).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Denied);
    code.expires_at = auth::now_unix() - 1;
    let e = auth::wait_device_flow(&Mock::new(), &code, &mut |_| true).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Expired);
}

#[test]
fn 승인_후_연결_만들기_github() {
    let http = Mock::new().push(200, r#"{"login":"Octocat","name":"The Octocat","avatar_url":"https://a/1.png","id":1}"#);
    let r = auth::complete_device_flow(&http, &device(ServiceKind::Github, "github.com"), tokens("ghu_x")).unwrap();
    let c = r.connection;
    assert_eq!(c.id, "github.com/octocat");
    assert_eq!(c.login, "Octocat");
    assert_eq!(c.display_name.as_deref(), Some("The Octocat"));
    assert_eq!(c.method, AuthMethod::Oauth);
    assert_eq!(c.client_id.as_deref(), Some("Iv1.test"));
    let req = &http.requests.borrow()[0];
    assert_eq!(req.url, "https://api.github.com/user");
    assert!(req.headers.iter().any(|h| h.name == "Authorization" && h.value == "Bearer ghu_x"));
    let cred = auth::credentials(&c, &r.tokens);
    assert_eq!((cred.username.as_str(), cred.token.as_str()), ("Octocat", "ghu_x"));
}

#[test]
fn 승인_후_연결_만들기_gitlab_self_managed() {
    let http = Mock::new().push(200, r#"{"id":1,"username":"alice","name":"Alice","avatar_url":null}"#);
    let r = auth::complete_device_flow(&http, &device(ServiceKind::Gitlab, "gitlab.example.com"), tokens("glo")).unwrap();
    assert_eq!(r.connection.id, "gitlab.example.com/alice");
    assert_eq!(r.connection.git_username, "oauth2");
    assert_eq!(http.urls(), vec!["https://gitlab.example.com/api/v4/user"]);
}

// ------------------------------------------------------------ 토큰 연결

#[test]
fn 토큰으로_연결() {
    let http = Mock::new().push(200, r#"{"login":"bob"}"#);
    let r = auth::connect_with_token(&http, ServiceKind::Github, None, " github_pat_1 \n", None).unwrap();
    assert_eq!(r.connection.method, AuthMethod::Token);
    assert_eq!(r.connection.client_id, None);
    assert_eq!(r.tokens.access_token, "github_pat_1");

    let e = auth::connect_with_token(&Mock::new().push(401, r#"{"message":"Bad credentials"}"#), ServiceKind::Github, None, "bad", None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Auth);

    // 사내 git: 네트워크 없이, 호스트 필수
    let r = auth::connect_with_token(&Mock::new(), ServiceKind::Other, Some("git.corp.example"), "t", Some("me")).unwrap();
    assert_eq!(r.connection.id, "git.corp.example/me");
    assert_eq!(r.connection.git_username, "me");
    assert!(auth::connect_with_token(&Mock::new(), ServiceKind::Other, None, "t", None).is_err());
}

// ------------------------------------------------------------ refresh

#[test]
fn refresh_필요없음_갱신_실패() {
    let c = conn(ServiceKind::Github, "github.com", "octocat", AuthMethod::Oauth);
    let now = 1_000_000;
    // 만료 없음 / 아직 유효
    assert_eq!(auth::refresh_if_needed(&Mock::new(), &c, &tokens("a"), now).unwrap(), None);
    let mut t = TokenSet { access_token: "a".into(), refresh_token: Some("ghr_1".into()), expires_at: Some(now + 3600), refresh_token_expires_at: None };
    assert_eq!(auth::refresh_if_needed(&Mock::new(), &c, &t, now).unwrap(), None);

    // 만료 임박 -> 갱신 (secret 없음)
    t.expires_at = Some(now + 10);
    let http = Mock::new().push(200, r#"{"access_token":"ghu_new","expires_in":28800,"refresh_token":"ghr_2","refresh_token_expires_in":15897600}"#);
    let new = auth::refresh_if_needed(&http, &c, &t, now).unwrap().unwrap();
    assert_eq!(new.access_token, "ghu_new");
    assert_eq!(new.expires_at, Some(now + 28800));
    let body = http.requests.borrow()[0].body.clone().unwrap();
    assert_eq!(body, "client_id=Iv1.test&grant_type=refresh_token&refresh_token=ghr_1");

    // 거절 -> 다시 연결 필요
    let e = auth::refresh_if_needed(&Mock::new().push(200, r#"{"error":"bad_refresh_token"}"#), &c, &t, now).unwrap_err();
    assert_eq!(e.kind, ErrorKind::ReconnectRequired);
    // refresh token 이 없으면 바로 다시 연결
    t.refresh_token = None;
    assert_eq!(auth::refresh_if_needed(&Mock::new(), &c, &t, now).unwrap_err().kind, ErrorKind::ReconnectRequired);
}

#[test]
fn gitlab_refresh_는_새_refresh_token_으로_교체() {
    let c = conn(ServiceKind::Gitlab, "gitlab.com", "alice", AuthMethod::Oauth);
    let t = TokenSet { access_token: "old".into(), refresh_token: Some("r1".into()), expires_at: Some(100), refresh_token_expires_at: None };
    let http = Mock::new().push(200, r#"{"access_token":"new","token_type":"Bearer","expires_in":7200,"refresh_token":"r2","created_at":1}"#);
    let new = auth::refresh_if_needed(&http, &c, &t, 200).unwrap().unwrap();
    assert_eq!((new.access_token.as_str(), new.refresh_token.as_deref()), ("new", Some("r2")));
    assert_eq!(http.urls(), vec!["https://gitlab.com/oauth/token"]);
    let e = auth::refresh_if_needed(&Mock::new().push(400, r#"{"error":"invalid_grant"}"#), &c, &t, 200).unwrap_err();
    assert_eq!(e.kind, ErrorKind::ReconnectRequired);
}

// ------------------------------------------------------------ 저장소 목록

const GH_REPO_A: &str = r#"{"id":1,"name":"wiki","full_name":"octocat/wiki","private":true,"description":"내 위키","clone_url":"https://github.com/octocat/wiki.git","default_branch":"main","pushed_at":"2026-11-01T00:00:00Z","owner":{"login":"octocat"}}"#;
const GH_REPO_B: &str = r#"{"id":2,"name":"Notes","full_name":"acme/Notes","private":false,"description":null,"clone_url":"https://github.com/acme/Notes.git","default_branch":"main","owner":{"login":"acme"}}"#;

#[test]
fn github_app_토큰은_installation_목록으로() {
    let http = Mock::new()
        .push_with(
            200,
            r#"{"total_count":2,"installations":[{"id":11,"account":{"login":"octocat"}},{"id":22,"account":{"login":"acme"}}]}"#,
            &[],
        )
        .push_with(
            200,
            &format!(r#"{{"total_count":1,"repository_selection":"selected","repositories":[{GH_REPO_A}]}}"#),
            &[],
        )
        .push_with(
            200,
            &format!(r#"{{"total_count":2,"repositories":[{GH_REPO_B}]}}"#),
            &[("Link", r#"<https://api.github.com/user/installations/22/repositories?per_page=100&page=2>; rel="next", <https://api.github.com/user/installations/22/repositories?per_page=100&page=2>; rel="last""#)],
        )
        // 두 번째 페이지에 같은 저장소가 또 와도 한 번만
        .push(200, &format!(r#"{{"total_count":2,"repositories":[{GH_REPO_A}]}}"#));
    let c = conn(ServiceKind::Github, "github.com", "octocat", AuthMethod::Oauth);
    let repos = auth::list_repositories(&http, &c, &tokens("ghu_x")).unwrap();
    assert_eq!(
        http.urls(),
        vec![
            "https://api.github.com/user/installations?per_page=100",
            "https://api.github.com/user/installations/11/repositories?per_page=100",
            "https://api.github.com/user/installations/22/repositories?per_page=100",
            "https://api.github.com/user/installations/22/repositories?per_page=100&page=2",
        ]
    );
    let names: Vec<_> = repos.iter().map(|r| r.full_name.as_str()).collect();
    assert_eq!(names, vec!["acme/Notes", "octocat/wiki"]);
    let w = &repos[1];
    assert!(w.private);
    assert_eq!((w.owner.as_str(), w.name.as_str()), ("octocat", "wiki"));
    assert_eq!(w.description.as_deref(), Some("내 위키"));
    assert_eq!(w.updated_at.as_deref(), Some("2026-11-01T00:00:00Z"));
    assert_eq!(repos[0].description, None);
}

#[test]
fn github_pat_는_user_repos() {
    let http = Mock::new().push(200, &format!("[{GH_REPO_A},{GH_REPO_B}]"));
    let c = conn(ServiceKind::Github, "github.com", "octocat", AuthMethod::Token);
    let repos = auth::list_repositories(&http, &c, &tokens("github_pat_x")).unwrap();
    assert_eq!(repos.len(), 2);
    assert_eq!(http.urls(), vec!["https://api.github.com/user/repos?per_page=100&sort=full_name"]);
}

#[test]
fn 저장소_목록_401_구분() {
    let oauth = conn(ServiceKind::Github, "github.com", "o", AuthMethod::Oauth);
    let e = auth::list_repositories(&Mock::new().push(401, r#"{"message":"Bad credentials"}"#), &oauth, &tokens("ghu_x")).unwrap_err();
    assert_eq!(e.kind, ErrorKind::ReconnectRequired);
    let pat = conn(ServiceKind::Github, "github.com", "o", AuthMethod::Token);
    let e = auth::list_repositories(&Mock::new().push(401, "{}"), &pat, &tokens("ghp_x")).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Auth);
    let e = auth::list_repositories(&Mock::new().push(502, "bad gateway"), &pat, &tokens("ghp_x")).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Network);
    let other = conn(ServiceKind::Other, "git.corp", "o", AuthMethod::Token);
    assert_eq!(auth::list_repositories(&Mock::new(), &other, &tokens("t")).unwrap_err().kind, ErrorKind::Unsupported);
}

#[test]
fn gitlab_프로젝트_목록() {
    let body = r#"[
      {"id":1,"path":"wiki","path_with_namespace":"team/docs/wiki","http_url_to_repo":"https://gitlab.example.com/team/docs/wiki.git","visibility":"internal","default_branch":"main","description":"","last_activity_at":"2026-11-30T10:00:00.000Z"},
      {"id":2,"path":"pub","path_with_namespace":"alice/pub","http_url_to_repo":"https://gitlab.example.com/alice/pub.git","visibility":"public"}
    ]"#;
    let http = Mock::new().push(200, body);
    let c = conn(ServiceKind::Gitlab, "gitlab.example.com", "alice", AuthMethod::Oauth);
    let repos = auth::list_repositories(&http, &c, &tokens("glo")).unwrap();
    assert_eq!(http.urls()[0], "https://gitlab.example.com/api/v4/projects?membership=true&archived=false&per_page=100&order_by=path&sort=asc");
    assert_eq!(repos[0].full_name, "alice/pub");
    assert!(!repos[0].private);
    let w = &repos[1];
    assert_eq!((w.owner.as_str(), w.name.as_str()), ("team/docs", "wiki"));
    assert!(w.private);
    assert_eq!(w.description, None);
    assert_eq!(w.clone_url, "https://gitlab.example.com/team/docs/wiki.git");
}

// ------------------------------------------------------------ 연결 고르기

#[test]
fn url_에_맞는_연결_고르기() {
    let conns = vec![
        conn(ServiceKind::Github, "github.com", "work", AuthMethod::Oauth),
        conn(ServiceKind::Github, "github.com", "me", AuthMethod::Oauth),
        conn(ServiceKind::Gitlab, "gitlab.example.com", "me", AuthMethod::Oauth),
    ];
    let pick = |url: &str, pref: Option<&str>| auth::connection_for_url(url, &conns, pref).map(|c| c.id.clone());
    // owner 가 계정 이름
    assert_eq!(pick("https://github.com/me/wiki.git", None).as_deref(), Some("github.com/me"));
    assert_eq!(pick("git@github.com:Me/wiki.git", None).as_deref(), Some("github.com/me"));
    // 기억해 둔 연결이 우선
    assert_eq!(pick("https://github.com/me/wiki.git", Some("github.com/work")).as_deref(), Some("github.com/work"));
    // 다른 호스트의 id 는 무시
    assert_eq!(pick("https://github.com/acme/x", Some("gitlab.example.com/me")).as_deref(), Some("github.com/work"));
    // URL 사용자명
    assert_eq!(pick("https://me@github.com/acme/x.git", None).as_deref(), Some("github.com/me"));
    // 조직 저장소: 첫 번째 후보
    assert_eq!(pick("https://github.com/acme/x", None).as_deref(), Some("github.com/work"));
    assert_eq!(pick("https://gitlab.example.com/group/sub/x.git", None).as_deref(), Some("gitlab.example.com/me"));
    // 연결 없는 호스트·로컬 경로: None (자격 증명 없이 진행)
    assert_eq!(pick("https://bitbucket.org/a/b.git", None), None);
    assert_eq!(pick("/tmp/repo", None), None);
}

#[test]
fn clone_주소() {
    let c = conn(ServiceKind::Gitlab, "gitlab.example.com", "me", AuthMethod::Oauth);
    assert_eq!(auth::clone_url(&c, "group/sub/wiki"), "https://gitlab.example.com/group/sub/wiki.git");
    assert_eq!(auth::clone_url(&c, "/me/wiki.git"), "https://gitlab.example.com/me/wiki.git");
    let g = conn(ServiceKind::Github, "github.com", "me", AuthMethod::Oauth);
    assert_eq!(auth::clone_url(&g, "git@github.com:me/wiki.git"), "https://github.com/me/wiki.git");
}

#[test]
fn 연결_값은_json_으로_왕복() {
    let c = conn(ServiceKind::Gitlab, "gitlab.com", "me", AuthMethod::Oauth);
    let s = serde_json::to_string(&c).unwrap();
    assert!(s.contains(r#""service":"gitlab""#) && s.contains(r#""method":"oauth""#));
    assert_eq!(serde_json::from_str::<Connection>(&s).unwrap(), c);
    // 옛 저장값에 refresh 필드가 없어도 읽힌다
    let t: TokenSet = serde_json::from_str(r#"{"access_token":"a"}"#).unwrap();
    assert_eq!(t, tokens("a"));
}

#[test]
fn 저장소에_연결_기억() {
    let dir = tempfile::tempdir().unwrap();
    git2::Repository::init(dir.path()).unwrap();
    assert_eq!(leaf_core::git::repo_connection(dir.path()), None);
    leaf_core::git::set_repo_connection(dir.path(), Some("github.com/me")).unwrap();
    assert_eq!(leaf_core::git::repo_connection(dir.path()).as_deref(), Some("github.com/me"));
    leaf_core::git::set_repo_connection(dir.path(), None).unwrap();
    assert_eq!(leaf_core::git::repo_connection(dir.path()), None);
    // 저장소가 아니면 None
    assert_eq!(leaf_core::git::repo_connection(tempfile::tempdir().unwrap().path()), None);
}

/// 실제 네트워크로 기본 HTTP 클라이언트(ureq + native-tls, OS CA)를 확인한다. 로그인은 하지 않는다.
/// `cargo test -p leaf-core --test auth -- --ignored https_`
#[test]
#[ignore]
fn https_기본_클라이언트() {
    use leaf_core::auth::http::DefaultHttp;
    let resp = DefaultHttp::new().send(&HttpRequest::get("https://api.github.com/zen")).unwrap();
    assert_eq!(resp.status, 200, "{}", resp.body);
    // 4xx 도 에러가 아니라 응답으로 온다
    let resp = DefaultHttp::new().send(&HttpRequest::get("https://api.github.com/user")).unwrap();
    assert_eq!(resp.status, 401);
}
