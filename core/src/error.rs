use serde::Serialize;
use std::fmt;

/// core 공통 에러. UniFFI/Tauri 로 넘기기 쉽게 종류 + 메시지만 가진다.
#[derive(Debug, Clone, Serialize)]
pub struct LeafError {
    pub kind: ErrorKind,
    pub message: String,
    /// 충돌 또는 로컬 변경과 겹치는 파일 목록 (상대경로). 해당 없으면 빈 목록.
    #[serde(default)]
    pub files: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorKind {
    /// 파일 입출력 실패
    Io,
    /// 볼트 밖 경로, 없는 파일 등 잘못된 입력
    InvalidPath,
    /// 만들거나 옮길 자리에 같은 이름이 이미 있음 (`vault::move_entry`, `create_document`, `create_folder`)
    AlreadyExists,
    /// git 일반 오류
    Git,
    /// 인증 실패 (401/403, 토큰 만료/권한 없음) -> 앱은 토큰 재입력을 안내
    Auth,
    /// 원격에 연결하지 못함 (오프라인, DNS, 연결 거부, 타임아웃, TLS)
    Network,
    /// 병합 충돌 (`files` 에 충돌 파일, 작업 트리는 pull 전 상태 그대로)
    Conflict,
    /// push 가 거절됨 (원격이 앞서 있음). 보통 pull 후 다시 시도하면 해결되고, `sync` 는 한 번 재시도한 뒤에도 실패하면 이 에러를 낸다.
    Rejected,
    /// 커밋되지 않은 로컬 변경이 pull 이 건드릴 파일과 겹침 (먼저 commit 하거나 변경을 버릴 것)
    LocalChanges,
    /// 커밋할 변경 없음
    NothingToCommit,
    /// git 서비스 연결: client_id 미설정, 앱에서 Device Flow 꺼짐 등 (앱 등록·설정 문제. 사용자는 "토큰으로 연결"로 우회)
    NotConfigured,
    /// 이 서비스·호스트에서 지원하지 않는 기능 (예: Bitbucket 브라우저 승인, Other 저장소 목록)
    Unsupported,
    /// Device Flow 승인 코드가 만료됨 (새로 시작)
    Expired,
    /// 사용자가 승인을 거부하거나 취소함
    Denied,
    /// 저장된 연결(OAuth 토큰)이 만료·취소되어 갱신할 수 없음 -> 앱은 "다시 연결"을 안내 (토큰 연결의 401 은 `Auth`)
    ReconnectRequired,
}

pub type Result<T> = std::result::Result<T, LeafError>;

impl LeafError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self { kind, message: message.into(), files: Vec::new() }
    }
}

impl LeafError {
    pub fn with_files(mut self, files: Vec<String>) -> Self {
        self.files = files;
        self
    }
}

impl fmt::Display for LeafError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.message)
    }
}
impl std::error::Error for LeafError {}

impl From<std::io::Error> for LeafError {
    fn from(e: std::io::Error) -> Self {
        Self::new(ErrorKind::Io, e.to_string())
    }
}

impl From<git2::Error> for LeafError {
    fn from(e: git2::Error) -> Self {
        Self::new(classify_git(&e), e.message().to_string())
    }
}

/// libgit2 오류를 Auth / Network / Git 으로 나눈다.
fn classify_git(e: &git2::Error) -> ErrorKind {
    use git2::{ErrorClass as C, ErrorCode as K};
    let msg = e.message().to_lowercase();
    if e.code() == K::Auth
        || msg.contains("401")
        || msg.contains("403")
        || msg.contains("authentication")
        || msg.contains("authorization")
        || msg.contains("인증 실패")
    {
        return ErrorKind::Auth;
    }
    if e.code() == K::Certificate || matches!(e.class(), C::Net | C::Ssl) {
        return ErrorKind::Network;
    }
    // 저장소 없음(404)은 연결 문제가 아니다
    if msg.contains("404") {
        return ErrorKind::Git;
    }
    let looks_network = ["resolve", "connect", "timed out", "timeout", "network", "unreachable", "offline", "refused", "reset by peer", "ssl", "tls", "certificate"]
        .iter()
        .any(|k| msg.contains(k));
    if matches!(e.class(), C::Http) || (matches!(e.class(), C::Os) && looks_network) || looks_network {
        return ErrorKind::Network;
    }
    ErrorKind::Git
}
