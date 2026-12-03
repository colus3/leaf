//! 호스트 API 호출용 최소 HTTP 추상화.
//!
//! - `HttpClient` 트레이트로 감싸서 테스트는 모의 응답으로 돌고(네트워크 없음),
//!   앱이 원하면 자기 HTTP 스택(예: UniFFI 콜백으로 URLSession)을 끼울 수 있다.
//! - 기본 구현 `DefaultHttp` 는 `ureq`(블로킹) + native-tls. 기능 `http`(기본 켜짐)로 끈다.
//!   TLS 는 git2 와 같은 스택을 쓴다: macOS Security.framework, Windows SChannel, Linux 정적 OpenSSL.
//!   CA 는 OS 신뢰 저장소(사내 CA 를 쓰는 self-managed GitLab 도 그대로 동작).

use crate::error::{ErrorKind, LeafError, Result};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpHeader {
    pub name: String,
    pub value: String,
}

#[derive(Debug, Clone)]
pub struct HttpRequest {
    /// "GET", "POST" 등
    pub method: String,
    pub url: String,
    pub headers: Vec<HttpHeader>,
    /// 본문 (form 은 `application/x-www-form-urlencoded` 로 이미 인코딩된 값)
    pub body: Option<String>,
}

#[derive(Debug, Clone)]
pub struct HttpResponse {
    pub status: u16,
    pub headers: Vec<HttpHeader>,
    pub body: String,
}

impl HttpResponse {
    /// 이름(대소문자 무시)으로 헤더 값을 찾는다.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|h| h.name.eq_ignore_ascii_case(name)).map(|h| h.value.as_str())
    }
}

/// HTTP 요청을 보내는 쪽. 4xx/5xx 도 에러가 아니라 응답으로 돌려줘야 한다
/// (OAuth 폴링 오류는 400 본문의 `error` 로 온다). 연결 실패만 `Err(Network)`.
pub trait HttpClient {
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse>;
}

impl HttpRequest {
    pub fn get(url: impl Into<String>) -> Self {
        Self { method: "GET".into(), url: url.into(), headers: Vec::new(), body: None }
    }

    /// `application/x-www-form-urlencoded` POST
    pub fn post_form(url: impl Into<String>, fields: &[(&str, &str)]) -> Self {
        let body = fields.iter().map(|(k, v)| format!("{}={}", form_encode(k), form_encode(v))).collect::<Vec<_>>().join("&");
        Self { method: "POST".into(), url: url.into(), headers: Vec::new(), body: Some(body) }
            .header("Content-Type", "application/x-www-form-urlencoded")
    }

    pub fn header(mut self, name: &str, value: &str) -> Self {
        self.headers.push(HttpHeader { name: name.into(), value: value.into() });
        self
    }

    /// `Authorization: Bearer <token>`
    pub fn bearer(self, token: &str) -> Self {
        self.header("Authorization", &format!("Bearer {token}"))
    }
}

/// form 값 퍼센트 인코딩 (RFC 3986 unreserved 만 그대로)
pub fn form_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// `Link: <url>; rel="next", ...` 에서 next 주소 (GitHub, GitLab 공통 페이지 넘김)
pub fn next_link(resp: &HttpResponse) -> Option<String> {
    let link = resp.header("link")?;
    link.split(',').find_map(|part| {
        let mut pieces = part.split(';');
        let url = pieces.next()?.trim().strip_prefix('<')?.strip_suffix('>')?;
        pieces.any(|p| p.trim().replace(' ', "") == "rel=\"next\"").then(|| url.to_string())
    })
}

/// 기본 HTTP 클라이언트 (ureq + native-tls, 블로킹, 전체 타임아웃 30초)
#[cfg(feature = "http")]
pub struct DefaultHttp {
    agent: ureq::Agent,
}

#[cfg(feature = "http")]
impl Default for DefaultHttp {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(feature = "http")]
impl DefaultHttp {
    pub fn new() -> Self {
        use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
        let tls = TlsConfig::builder().provider(TlsProvider::NativeTls).root_certs(RootCerts::PlatformVerifier).build();
        let config = ureq::Agent::config_builder()
            .http_status_as_error(false)
            .tls_config(tls)
            .timeout_global(Some(std::time::Duration::from_secs(30)))
            .user_agent(concat!("Leaf/", env!("CARGO_PKG_VERSION")))
            .build();
        Self { agent: ureq::Agent::new_with_config(config) }
    }
}

#[cfg(feature = "http")]
impl HttpClient for DefaultHttp {
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse> {
        let mut b = ureq::http::Request::builder().method(req.method.as_str()).uri(req.url.as_str());
        for h in &req.headers {
            b = b.header(h.name.as_str(), h.value.as_str());
        }
        let request = b.body(req.body.clone().unwrap_or_default()).map_err(|e| LeafError::new(ErrorKind::Network, format!("잘못된 요청: {e}")))?;
        let mut resp = self.agent.run(request).map_err(|e| LeafError::new(ErrorKind::Network, format!("{}: {e}", host_of(&req.url))))?;
        let status = resp.status().as_u16();
        let headers = resp
            .headers()
            .iter()
            .map(|(k, v)| HttpHeader { name: k.as_str().to_string(), value: v.to_str().unwrap_or("").to_string() })
            .collect();
        let body = resp
            .body_mut()
            .with_config()
            .limit(32 * 1024 * 1024)
            .read_to_string()
            .map_err(|e| LeafError::new(ErrorKind::Network, format!("응답 읽기 실패: {e}")))?;
        Ok(HttpResponse { status, headers, body })
    }
}

#[cfg(feature = "http")]
fn host_of(url: &str) -> &str {
    url.split("://").nth(1).and_then(|r| r.split('/').next()).unwrap_or(url)
}
