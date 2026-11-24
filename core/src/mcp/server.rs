//! 전송과 무관한 MCP 서버. 메시지(JSON) 하나를 받아 응답(있으면)을 돌려준다.
//! stdio 전송은 `serve` 가 줄 단위로 감싼다 (메시지 하나 = 한 줄, 줄 안에 개행 없음).

use super::protocol::{self, Args, RpcError, Tool, ToolResult, INVALID_REQUEST, METHOD_NOT_FOUND, PARSE_ERROR};
use serde_json::{json, Value};
use std::io::{self, BufRead, Write};

/// 서버가 제공하는 도구 묶음. Leaf 볼트 외의 도구 묶음도 같은 서버 위에 올릴 수 있다.
pub trait ToolProvider {
    /// `serverInfo` 에 들어갈 이름/제목/버전
    fn server_info(&self) -> Value {
        json!({ "name": "leaf", "title": "Leaf", "version": env!("CARGO_PKG_VERSION") })
    }
    /// initialize 응답의 `instructions` (LLM 에게 주는 서버 사용 안내)
    fn instructions(&self) -> Option<String> {
        None
    }
    fn tools(&self) -> Vec<Tool>;
    /// 도구 실행. 없는 도구 이름은 `Err(RpcError)`(프로토콜 오류),
    /// 잘못된 인자·없는 문서 등 실행 실패는 `Ok(ToolResult::error(..))` 로 낸다.
    fn call(&mut self, name: &str, args: &Args) -> Result<ToolResult, RpcError>;
}

pub struct Server<P: ToolProvider> {
    provider: P,
    /// initialize 에서 협상한 버전. None 이면 아직 initialize 전.
    protocol_version: Option<&'static str>,
}

impl<P: ToolProvider> Server<P> {
    pub fn new(provider: P) -> Self {
        Self { provider, protocol_version: None }
    }

    pub fn provider(&self) -> &P {
        &self.provider
    }

    /// 협상된 프로토콜 버전 (initialize 전이면 None)
    pub fn protocol_version(&self) -> Option<&'static str> {
        self.protocol_version
    }

    /// 한 줄(JSON 텍스트)을 처리한다. 응답이 없으면(알림) None.
    /// 배열(옛 사양의 batch)은 각각 처리해서 응답들을 배열로 돌려준다.
    pub fn handle_line(&mut self, line: &str) -> Option<String> {
        let msg: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(e) => {
                let err = RpcError::new(PARSE_ERROR, format!("Parse error: {e}"));
                return Some(protocol::error_response(Value::Null, &err).to_string());
            }
        };
        match msg {
            Value::Array(items) if items.is_empty() => {
                Some(protocol::error_response(Value::Null, &RpcError::new(INVALID_REQUEST, "Empty batch")).to_string())
            }
            Value::Array(items) => {
                let out: Vec<Value> = items.iter().filter_map(|m| self.handle_message(m)).collect();
                (!out.is_empty()).then(|| Value::Array(out).to_string())
            }
            m => self.handle_message(&m).map(|v| v.to_string()),
        }
    }

    /// 메시지 하나를 처리한다. 요청이면 응답, 알림·응답이면 None.
    pub fn handle_message(&mut self, msg: &Value) -> Option<Value> {
        let Some(obj) = msg.as_object() else {
            return Some(protocol::error_response(Value::Null, &RpcError::new(INVALID_REQUEST, "Message must be an object")));
        };
        let id = obj.get("id").cloned();
        let method = obj.get("method").and_then(Value::as_str);
        let Some(method) = method else {
            // 클라이언트가 보낸 응답(result/error): 서버는 요청을 보내지 않으므로 무시
            if id.is_some() && (obj.contains_key("result") || obj.contains_key("error")) {
                return None;
            }
            return Some(protocol::error_response(id.unwrap_or(Value::Null), &RpcError::new(INVALID_REQUEST, "Missing method")));
        };
        if obj.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
            return id.map(|id| protocol::error_response(id, &RpcError::new(INVALID_REQUEST, "jsonrpc must be \"2.0\"")));
        }
        let params = obj.get("params").cloned().unwrap_or(Value::Null);
        let Some(id) = id else {
            // 알림: notifications/initialized, notifications/cancelled 등. 응답하지 않는다.
            self.handle_notification(method, &params);
            return None;
        };
        if !(id.is_string() || id.is_i64() || id.is_u64()) {
            return Some(protocol::error_response(Value::Null, &RpcError::new(INVALID_REQUEST, "id must be a string or integer")));
        }
        Some(match self.handle_request(method, &params) {
            Ok(result) => protocol::response(id, result),
            Err(e) => protocol::error_response(id, &e),
        })
    }

    fn handle_notification(&mut self, method: &str, _params: &Value) {
        if method != "notifications/initialized" && method != "notifications/cancelled" {
            eprintln!("leaf mcp: 알 수 없는 알림 무시: {method}");
        }
    }

    fn handle_request(&mut self, method: &str, params: &Value) -> Result<Value, RpcError> {
        if params != &Value::Null && !params.is_object() {
            return Err(RpcError::invalid_params("params must be an object"));
        }
        match method {
            "initialize" => self.initialize(params),
            "ping" => Ok(json!({})),
            _ if self.protocol_version.is_none() => {
                Err(RpcError::new(INVALID_REQUEST, format!("Server not initialized: send initialize before {method}")))
            }
            "tools/list" => {
                // 도구가 적어 페이지 나누기를 하지 않는다 (nextCursor 없음)
                let tools: Vec<Value> = self.provider.tools().iter().map(Tool::to_json).collect();
                Ok(json!({ "tools": tools }))
            }
            "tools/call" => {
                let name = params
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or_else(|| RpcError::invalid_params("tools/call requires params.name (string)"))?;
                let empty = Args::new();
                let args = match params.get("arguments") {
                    None | Some(Value::Null) => &empty,
                    Some(Value::Object(m)) => m,
                    Some(_) => return Err(RpcError::invalid_params("arguments must be an object")),
                };
                if !self.provider.tools().iter().any(|t| t.name == name) {
                    return Err(RpcError::invalid_params(format!("Unknown tool: {name}")));
                }
                Ok(self.provider.call(name, args)?.to_json())
            }
            _ => Err(RpcError::new(METHOD_NOT_FOUND, format!("Method not found: {method}"))),
        }
    }

    fn initialize(&mut self, params: &Value) -> Result<Value, RpcError> {
        if self.protocol_version.is_some() {
            return Err(RpcError::new(INVALID_REQUEST, "Already initialized"));
        }
        let requested = params.get("protocolVersion").and_then(Value::as_str);
        let version = protocol::negotiate_version(requested);
        self.protocol_version = Some(version);
        let client = params.pointer("/clientInfo/name").and_then(Value::as_str).unwrap_or("?");
        eprintln!("leaf mcp: initialize (client={client}, requested={}, using={version})", requested.unwrap_or("-"));
        let mut result = json!({
            "protocolVersion": version,
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": self.provider.server_info(),
        });
        if let Some(i) = self.provider.instructions() {
            result["instructions"] = json!(i);
        }
        Ok(result)
    }

    /// 줄 단위 stdio 루프. 입력이 끝나면(EOF) Ok. 응답마다 flush 한다.
    pub fn serve(&mut self, input: impl BufRead, mut output: impl Write) -> io::Result<()> {
        for line in input.lines() {
            let line = line?;
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            if let Some(resp) = self.handle_line(line) {
                output.write_all(resp.as_bytes())?;
                output.write_all(b"\n")?;
                output.flush()?;
            }
        }
        Ok(())
    }
}
