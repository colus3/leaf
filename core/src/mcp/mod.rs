//! MCP(Model Context Protocol) 지원.
//!
//! - `protocol`: JSON-RPC 2.0 메시지와 MCP 공통 타입(버전 협상, 도구 정의, 도구 결과).
//!   서버와 나중에 만들 클라이언트(Leaf 앱이 외부 MCP 서버를 호출)가 함께 쓴다.
//! - `server`: 전송과 무관한 MCP 서버 디스패처(`Server<P: ToolProvider>`)와 stdio 루프.
//! - `vault_tools`: Leaf 볼트를 읽기 전용 도구로 노출하는 `ToolProvider`.
//!
//! 공식 SDK(`rmcp`) 대신 serde_json 으로 직접 구현한다. 이유는 `core/README.md` 의 MCP 절 참고.

pub mod protocol;
pub mod server;
pub mod vault_tools;

pub use protocol::{negotiate_version, RpcError, Tool, ToolResult, LATEST_PROTOCOL_VERSION, SUPPORTED_PROTOCOL_VERSIONS};
pub use server::{Server, ToolProvider};
pub use vault_tools::VaultTools;

use crate::vault::Vault;
use std::io;

/// 볼트를 MCP 서버로 stdin/stdout 에서 제공한다. stdin 이 닫히면 Ok 로 끝난다.
/// stdout 은 프로토콜 전용이므로 호출자는 로그를 stderr 로만 써야 한다.
pub fn serve_stdio(vault: Vault) -> io::Result<()> {
    let mut server = Server::new(VaultTools::new(vault));
    let stdin = io::stdin();
    let stdout = io::stdout();
    server.serve(stdin.lock(), stdout.lock())
}
