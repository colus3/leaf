//! JSON-RPC 2.0 / MCP 공통 타입. 서버와 클라이언트 양쪽에서 쓸 수 있게 방향에 의존하지 않는다.

use serde_json::{json, Map, Value};

/// 이 구현이 응답할 수 있는 MCP 사양 버전 (최신이 앞).
/// 쓰는 기능(tools, structuredContent, annotations)은 모든 버전에서 같은 모양이고,
/// 옛 버전 클라이언트는 모르는 필드를 무시한다.
pub const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
pub const LATEST_PROTOCOL_VERSION: &str = SUPPORTED_PROTOCOL_VERSIONS[0];

/// 사양의 버전 협상: 클라이언트가 요청한 버전을 지원하면 그 버전, 아니면 지원하는 최신 버전으로 답한다
/// (클라이언트가 그 버전을 못 쓰면 연결을 끊는다).
pub fn negotiate_version(requested: Option<&str>) -> &'static str {
    match requested {
        Some(r) => SUPPORTED_PROTOCOL_VERSIONS.iter().copied().find(|v| *v == r).unwrap_or(LATEST_PROTOCOL_VERSION),
        None => LATEST_PROTOCOL_VERSION,
    }
}

// JSON-RPC 표준 오류 코드
pub const PARSE_ERROR: i64 = -32700;
pub const INVALID_REQUEST: i64 = -32600;
pub const METHOD_NOT_FOUND: i64 = -32601;
pub const INVALID_PARAMS: i64 = -32602;
pub const INTERNAL_ERROR: i64 = -32603;

/// 프로토콜 수준 오류 (JSON-RPC `error`). 도구 실행 실패는 이것이 아니라 `ToolResult::error` 로 낸다.
#[derive(Debug, Clone, PartialEq)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    pub data: Option<Value>,
}

impl RpcError {
    pub fn new(code: i64, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), data: None }
    }
    pub fn invalid_params(message: impl Into<String>) -> Self {
        Self::new(INVALID_PARAMS, message)
    }
    pub fn to_json(&self) -> Value {
        let mut e = json!({ "code": self.code, "message": self.message });
        if let Some(d) = &self.data {
            e["data"] = d.clone();
        }
        e
    }
    /// 응답 JSON 의 `error` 에서 만든다 (클라이언트용).
    pub fn from_json(v: &Value) -> Option<Self> {
        Some(Self {
            code: v.get("code")?.as_i64()?,
            message: v.get("message").and_then(Value::as_str).unwrap_or_default().to_string(),
            data: v.get("data").cloned(),
        })
    }
}

/// 요청 메시지
pub fn request(id: Value, method: &str, params: Option<Value>) -> Value {
    let mut m = json!({ "jsonrpc": "2.0", "id": id, "method": method });
    if let Some(p) = params {
        m["params"] = p;
    }
    m
}

/// 알림 메시지 (id 없음, 응답 없음)
pub fn notification(method: &str, params: Option<Value>) -> Value {
    let mut m = json!({ "jsonrpc": "2.0", "method": method });
    if let Some(p) = params {
        m["params"] = p;
    }
    m
}

/// 성공 응답
pub fn response(id: Value, result: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

/// 오류 응답. 요청 id 를 알 수 없으면(파싱 실패 등) `Value::Null`.
pub fn error_response(id: Value, err: &RpcError) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": err.to_json() })
}

/// 도구 정의 (`tools/list` 의 한 항목)
#[derive(Debug, Clone)]
pub struct Tool {
    pub name: String,
    /// 사람이 보는 이름
    pub title: Option<String>,
    /// LLM 이 읽는 설명 (영어)
    pub description: String,
    /// 입력 JSON Schema (`type: object`)
    pub input_schema: Value,
    /// 읽기 전용 등 힌트 (`readOnlyHint`, `openWorldHint` ...)
    pub annotations: Option<Value>,
}

impl Tool {
    pub fn to_json(&self) -> Value {
        let mut t = json!({ "name": self.name, "description": self.description, "inputSchema": self.input_schema });
        if let Some(title) = &self.title {
            t["title"] = json!(title);
        }
        if let Some(a) = &self.annotations {
            t["annotations"] = a.clone();
        }
        t
    }
    /// `tools/list` 결과 항목에서 만든다 (클라이언트용).
    pub fn from_json(v: &Value) -> Option<Self> {
        Some(Self {
            name: v.get("name")?.as_str()?.to_string(),
            title: v.get("title").and_then(Value::as_str).map(str::to_string),
            description: v.get("description").and_then(Value::as_str).unwrap_or_default().to_string(),
            input_schema: v.get("inputSchema").cloned().unwrap_or_else(|| json!({ "type": "object" })),
            annotations: v.get("annotations").cloned(),
        })
    }
}

/// `tools/call` 결과. 지금은 text 콘텐츠만 쓴다.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolResult {
    pub texts: Vec<String>,
    /// 구조화된 결과 (`structuredContent`)
    pub structured: Option<Value>,
    /// 도구 실행 실패 (LLM 이 보고 고칠 수 있는 오류)
    pub is_error: bool,
}

impl ToolResult {
    pub fn text(s: impl Into<String>) -> Self {
        Self { texts: vec![s.into()], structured: None, is_error: false }
    }
    /// 구조화된 값을 structuredContent 와, 호환용 JSON 텍스트 콘텐츠로 함께 낸다.
    pub fn json(v: Value) -> Self {
        Self { texts: vec![v.to_string()], structured: Some(v), is_error: false }
    }
    pub fn error(message: impl Into<String>) -> Self {
        Self { texts: vec![message.into()], structured: None, is_error: true }
    }
    pub fn to_json(&self) -> Value {
        let content: Vec<Value> = self.texts.iter().map(|t| json!({ "type": "text", "text": t })).collect();
        let mut r = json!({ "content": content, "isError": self.is_error });
        if let Some(s) = &self.structured {
            r["structuredContent"] = s.clone();
        }
        r
    }
    /// `tools/call` 응답의 result 에서 만든다 (클라이언트용). text 가 아닌 콘텐츠는 건너뛴다.
    pub fn from_json(v: &Value) -> Self {
        let texts = v
            .get("content")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(|c| c.get("text").and_then(Value::as_str)).map(str::to_string).collect())
            .unwrap_or_default();
        Self {
            texts,
            structured: v.get("structuredContent").cloned(),
            is_error: v.get("isError").and_then(Value::as_bool).unwrap_or(false),
        }
    }
}

/// 인자 객체 (`tools/call` 의 `arguments`)
pub type Args = Map<String, Value>;
