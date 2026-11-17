use serde::Serialize;
use std::fmt;

/// core 공통 에러. UniFFI/Tauri 로 넘기기 쉽게 종류 + 메시지만 가진다.
#[derive(Debug, Clone, Serialize)]
pub struct LeafError {
    pub kind: ErrorKind,
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorKind {
    /// 파일 입출력 실패
    Io,
    /// 볼트 밖 경로, 없는 파일 등 잘못된 입력
    InvalidPath,
    /// git 일반 오류
    Git,
    /// 인증 실패 (토큰 만료/권한 없음)
    Auth,
    /// fast-forward 불가: 로컬과 원격이 갈라졌거나 충돌
    Conflict,
    /// 커밋할 변경 없음
    NothingToCommit,
}

pub type Result<T> = std::result::Result<T, LeafError>;

impl LeafError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self { kind, message: message.into() }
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
        let kind = if e.class() == git2::ErrorClass::Http || e.code() == git2::ErrorCode::Auth {
            ErrorKind::Auth
        } else {
            ErrorKind::Git
        };
        Self::new(kind, e.message().to_string())
    }
}
