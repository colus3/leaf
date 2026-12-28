//! Leaf core: Tauri 데스크톱 앱과 Linux CLI 가 공유하는 순수 Rust 라이브러리.
//! 공개 타입은 UniFFI 로 노출하기 쉽게 String/Vec/Option/enum/struct 만 쓰고 serde Serialize 를 붙인다.
//! 경로는 항상 볼트 루트 기준 상대경로이며 구분자는 `/` 이다.

pub mod auth;
pub mod error;
pub mod git;
pub mod links;
pub mod mcp;
pub mod remote;
pub mod search;
pub mod title;
pub mod vault;

pub use auth::{AuthMethod, Connection, ConnectResult, DeviceCode, DevicePoll, RemoteRepo, ServiceKind, TokenSet};
pub use error::{ErrorKind, LeafError, Result};
pub use remote::{ProviderInfo, ProviderKind};
pub use git::{CloneProgress, Credentials, GitStatus, PullOutcome, RemoteCheck, StatusEntry};
pub use links::{Backlink, WikiLink};
pub use search::SearchHit;
pub use title::extract_title;
pub use vault::{is_temp_file, ChangedFile, ExportAsset, ExportedMarkdown, FileKind, FileNode, MoveResult, MovedPath, Vault};
