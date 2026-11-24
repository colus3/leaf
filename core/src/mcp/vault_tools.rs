//! Leaf 볼트를 읽기 전용 MCP 도구로 노출한다.
//! 도구 설명(description)은 LLM 호환성을 위해 영어로 쓴다.
//!
//! 보안: 문서는 볼트 스캔 결과(숨김 항목 `.git` 등 제외)에서만 찾고, `..`·절대경로·드라이브 문자는 거부하며,
//! 읽기 직전에 실제 경로가 볼트 루트 안인지(심볼릭 링크 포함) 다시 확인한다.

use super::protocol::{Args, RpcError, Tool, ToolResult};
use super::server::ToolProvider;
use crate::vault::{FileKind, Vault};
use serde_json::{json, Value};
use std::collections::HashMap;

/// read_document 가 돌려주는 최대 바이트 (넘으면 잘라서 알린다)
const MAX_READ_BYTES: usize = 512 * 1024;
const DEFAULT_SEARCH_LIMIT: usize = 20;
const MAX_SEARCH_LIMIT: usize = 200;
const MAX_RESOLVE_NAMES: usize = 500;

pub struct VaultTools {
    vault: Vault,
}

impl VaultTools {
    pub fn new(vault: Vault) -> Self {
        Self { vault }
    }

    pub fn vault(&self) -> &Vault {
        &self.vault
    }
}

fn read_only() -> Value {
    json!({ "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false })
}

fn tool(name: &str, title: &str, description: &str, input_schema: Value) -> Tool {
    Tool {
        name: name.into(),
        title: Some(title.into()),
        description: description.into(),
        input_schema,
        annotations: Some(read_only()),
    }
}

impl ToolProvider for VaultTools {
    fn instructions(&self) -> Option<String> {
        let home = self.vault.home().unwrap_or_else(|| "(none)".into());
        let log = self.find_log().unwrap_or_else(|| "(none)".into());
        Some(format!(
            "Read-only access to a Leaf markdown vault (an LLM-maintained wiki managed with git). \
Home document: {home}. Change log: {log}. \
Documents link to each other with [[wikilinks]]: [[Name]], [[Name|label]], [[Name#Heading]], ![[image.png]]. \
A wikilink resolves by case-insensitive file-path suffix (extension optional for .md; required for other files) or by a frontmatter alias; \
when several files match, the shallowest path wins. \
Before writing or editing wiki pages, use search/read_document to find existing pages instead of duplicating them, \
and call resolve_wikilink with every [[link]] you plan to write to check that its target exists. \
Paths are relative to the vault root and use '/'."
        ))
    }

    fn tools(&self) -> Vec<Tool> {
        vec![
            tool(
                "vault_info",
                "Vault info",
                "Get an overview of the vault: the home document (entry point such as index.md or wiki/index.md), \
the change log (log.md) if any, and file counts by kind. Call this first to orient yourself.",
                json!({ "type": "object", "properties": {}, "additionalProperties": false }),
            ),
            tool(
                "list_files",
                "List files",
                "List files in the vault (recursively), with document titles for markdown files. \
Optionally restrict to a folder. Hidden entries such as .git are never listed.",
                json!({
                    "type": "object",
                    "properties": {
                        "path": { "type": "string", "description": "Folder (or file) path relative to the vault root, e.g. \"wiki/concepts\". Omit for the whole vault." }
                    },
                    "additionalProperties": false
                }),
            ),
            tool(
                "read_document",
                "Read document",
                "Read a document's text. `name` may be a vault-relative path (\"wiki/concepts/Attention.md\") or a wikilink \
target (\"Attention\", \"concepts/attention\", \"[[Attention#Heading]]\"), resolved with the same rules as [[wikilinks]]. \
Markdown, HTML and other text files are returned as-is; PDFs and images are not readable as text.",
                json!({
                    "type": "object",
                    "properties": {
                        "name": { "type": "string", "minLength": 1, "description": "Document path or wikilink target." }
                    },
                    "required": ["name"],
                    "additionalProperties": false
                }),
            ),
            tool(
                "search",
                "Search",
                "Full-text search across the vault (case-insensitive substring). File-name matches come first (line 0), \
then matching lines with their line number and a snippet.",
                json!({
                    "type": "object",
                    "properties": {
                        "query": { "type": "string", "minLength": 1, "description": "Text to search for." },
                        "limit": { "type": "integer", "minimum": 1, "maximum": MAX_SEARCH_LIMIT, "default": DEFAULT_SEARCH_LIMIT, "description": "Maximum number of hits." }
                    },
                    "required": ["query"],
                    "additionalProperties": false
                }),
            ),
            tool(
                "links",
                "Links",
                "Show a document's outgoing [[wikilinks]] (with the resolved target path, or exists=false for broken links) \
and its backlinks (other documents linking to it via wikilinks or relative markdown links).",
                json!({
                    "type": "object",
                    "properties": {
                        "name": { "type": "string", "minLength": 1, "description": "Document path or wikilink target." }
                    },
                    "required": ["name"],
                    "additionalProperties": false
                }),
            ),
            tool(
                "resolve_wikilink",
                "Resolve wikilinks",
                "Check in one call whether wikilink targets exist, e.g. before writing a page that links to them. \
Each name may be bare (\"Attention\"), a path (\"concepts/attention\"), or a full link (\"[[Attention#Heading|label]]\"). \
Returns the resolved file path for each name, and the list of names that do not exist.",
                json!({
                    "type": "object",
                    "properties": {
                        "names": {
                            "type": "array",
                            "items": { "type": "string" },
                            "minItems": 1,
                            "maxItems": MAX_RESOLVE_NAMES,
                            "description": "Wikilink targets to check."
                        }
                    },
                    "required": ["names"],
                    "additionalProperties": false
                }),
            ),
        ]
    }

    fn call(&mut self, name: &str, args: &Args) -> Result<ToolResult, RpcError> {
        // 서버는 오래 떠 있고 LLM 이 그사이 파일을 쓰므로 호출마다 다시 스캔한다.
        if let Err(e) = self.vault.refresh() {
            return Ok(ToolResult::error(format!("Failed to scan vault: {e}")));
        }
        Ok(match name {
            "vault_info" => self.vault_info(),
            "list_files" => self.list_files(args),
            "read_document" => self.read_document(args),
            "search" => self.search(args),
            "links" => self.links(args),
            "resolve_wikilink" => self.resolve_names(args),
            _ => return Err(RpcError::invalid_params(format!("Unknown tool: {name}"))),
        }
        .unwrap_or_else(ToolResult::error))
    }
}

type ToolOutcome = Result<ToolResult, String>;

impl VaultTools {
    fn find_log(&self) -> Option<String> {
        ["log.md", "wiki/log.md"]
            .iter()
            .find_map(|c| self.vault.files().iter().find(|f| f.path.to_lowercase() == *c).map(|f| f.path.clone()))
    }

    fn vault_info(&self) -> ToolOutcome {
        let mut counts: HashMap<&str, usize> = HashMap::new();
        for f in self.vault.files() {
            *counts.entry(kind_name(f.kind)).or_default() += 1;
        }
        let home = self.vault.home();
        Ok(ToolResult::json(json!({
            "home": home,
            "home_title": home.as_deref().and_then(|h| self.vault.title(h)),
            "log": self.find_log(),
            "file_count": self.vault.files().len(),
            "counts": counts,
        })))
    }

    fn list_files(&self, args: &Args) -> ToolOutcome {
        let prefix = match opt_str(args, "path")? {
            Some(p) => check_path(p)?.trim_matches('/').to_string(),
            None => String::new(),
        };
        let lp = prefix.to_lowercase();
        let files: Vec<_> = self
            .vault
            .files()
            .iter()
            .filter(|f| {
                let l = f.path.to_lowercase();
                lp.is_empty() || l == lp || l.starts_with(&format!("{lp}/"))
            })
            .collect();
        if files.is_empty() && !prefix.is_empty() {
            return Err(format!("No files under \"{prefix}\". Call list_files without a path to see the whole vault."));
        }
        let titles = self.vault.titles();
        let items: Vec<Value> = files
            .iter()
            .map(|f| {
                let mut o = json!({ "path": f.path, "kind": kind_name(f.kind) });
                if let Some(t) = titles.get(&f.path) {
                    o["title"] = json!(t);
                }
                o
            })
            .collect();
        Ok(ToolResult::json(json!({ "path": prefix, "count": items.len(), "files": items })))
    }

    /// 이름/경로 → 볼트 상대경로. 못 찾으면 비슷한 파일명을 제안한다.
    fn resolve_doc(&self, raw: &str) -> Result<String, String> {
        let name = clean_link(raw);
        check_path(&name)?;
        if let Some(p) = self.vault.resolve_wikilink(&name) {
            return Ok(p);
        }
        let stem = name.split('#').next().unwrap_or("").rsplit('/').next().unwrap_or("").trim();
        let stem = stem.strip_suffix(".md").unwrap_or(stem);
        let similar: Vec<String> =
            self.vault.search(stem, 50).into_iter().filter(|h| h.name_match).take(5).map(|h| h.path).collect();
        let hint = if similar.is_empty() { String::new() } else { format!(" Similar file names: {}.", similar.join(", ")) };
        Err(format!("Document not found: \"{raw}\".{hint} Use search or list_files to find documents."))
    }

    /// 읽기 직전 실제 경로가 볼트 안인지 확인 (볼트 밖을 가리키는 심볼릭 링크 차단)
    fn ensure_inside(&self, rel: &str) -> Result<std::path::PathBuf, String> {
        let p = self.vault.abs_path(rel).map_err(|e| e.to_string())?;
        let root = self.vault.root().canonicalize().map_err(|e| format!("Cannot access vault root: {e}"))?;
        let real = p.canonicalize().map_err(|e| format!("Cannot access {rel}: {e}"))?;
        if !real.starts_with(&root) {
            return Err(format!("Access denied: {rel} points outside the vault"));
        }
        Ok(real)
    }

    fn read_document(&self, args: &Args) -> ToolOutcome {
        let path = self.resolve_doc(req_str(args, "name")?)?;
        let kind = FileKind::from_path(&path);
        if matches!(kind, FileKind::Pdf | FileKind::Image) {
            return Err(format!("{path} is a {} file and cannot be read as text.", kind_name(kind)));
        }
        let real = self.ensure_inside(&path)?;
        let bytes = std::fs::read(real).map_err(|e| format!("Failed to read {path}: {e}"))?;
        let truncated = bytes.len() > MAX_READ_BYTES;
        let body = if truncated { &bytes[..MAX_READ_BYTES] } else { &bytes[..] };
        let mut text = match std::str::from_utf8(body) {
            Ok(s) => s.to_string(),
            // 잘린 끝의 깨진 UTF-8 은 버린다. 그 밖의 위치면 텍스트 파일이 아니다.
            Err(e) if truncated && e.error_len().is_none() => String::from_utf8_lossy(&body[..e.valid_up_to()]).into_owned(),
            Err(_) => return Err(format!("{path} is not a UTF-8 text file.")),
        };
        if truncated {
            text.push_str(&format!("\n\n[... truncated: file is {} bytes, showing the first {MAX_READ_BYTES} ...]", bytes.len()));
        }
        let title = self.vault.title(&path);
        let header = match &title {
            Some(t) => format!("path: {path}\ntitle: {t}"),
            None => format!("path: {path}"),
        };
        Ok(ToolResult {
            texts: vec![header, text],
            structured: Some(json!({ "path": path, "kind": kind_name(kind), "title": title, "truncated": truncated })),
            is_error: false,
        })
    }

    fn search(&self, args: &Args) -> ToolOutcome {
        let query = req_str(args, "query")?;
        if query.trim().is_empty() {
            return Err("query must not be empty".into());
        }
        let limit = match args.get("limit") {
            None | Some(Value::Null) => DEFAULT_SEARCH_LIMIT,
            Some(v) => match v.as_u64() {
                Some(n) if n >= 1 => (n as usize).min(MAX_SEARCH_LIMIT),
                _ => return Err("limit must be a positive integer".into()),
            },
        };
        let hits = self.vault.search(query, limit);
        Ok(ToolResult::json(json!({ "query": query, "count": hits.len(), "hits": hits })))
    }

    fn links(&self, args: &Args) -> ToolOutcome {
        let path = self.resolve_doc(req_str(args, "name")?)?;
        let outgoing = if FileKind::from_path(&path) == FileKind::Markdown {
            self.vault.outgoing_links(&path).map_err(|e| e.to_string())?
        } else {
            Vec::new()
        };
        let outgoing: Vec<Value> = outgoing
            .iter()
            .map(|l| {
                let mut v = json!(l);
                v["exists"] = json!(l.resolved.is_some());
                v
            })
            .collect();
        let broken = outgoing.iter().filter(|l| l["exists"] == json!(false)).count();
        Ok(ToolResult::json(json!({
            "path": path,
            "outgoing": outgoing,
            "broken_count": broken,
            "backlinks": self.vault.backlinks(&path),
        })))
    }

    fn resolve_names(&self, args: &Args) -> ToolOutcome {
        let names = args.get("names").and_then(Value::as_array).ok_or("names must be an array of strings")?;
        if names.is_empty() || names.len() > MAX_RESOLVE_NAMES {
            return Err(format!("names must contain 1 to {MAX_RESOLVE_NAMES} items"));
        }
        let mut results = Vec::new();
        let mut missing = Vec::new();
        for n in names {
            let raw = n.as_str().ok_or("names must be an array of strings")?;
            let name = clean_link(raw);
            let (target, heading) = match name.split_once('#') {
                Some((t, h)) => (t.trim().to_string(), Some(h.trim().to_string())),
                None => (name.clone(), None),
            };
            let resolved = if check_path(&target).is_err() {
                None
            } else if target.is_empty() {
                // `[[#헤딩]]` 은 같은 문서 링크: 존재 여부를 따질 대상이 없다
                Some(String::new())
            } else {
                self.vault.resolve_wikilink(&target)
            };
            if resolved.is_none() {
                missing.push(raw.to_string());
            }
            let mut r = json!({ "name": raw, "exists": resolved.is_some(), "path": resolved.filter(|p| !p.is_empty()) });
            if let Some(h) = heading {
                r["heading"] = json!(h);
            }
            results.push(r);
        }
        Ok(ToolResult::json(json!({ "results": results, "missing": missing })))
    }
}

fn kind_name(k: FileKind) -> &'static str {
    match k {
        FileKind::Markdown => "markdown",
        FileKind::Html => "html",
        FileKind::Pdf => "pdf",
        FileKind::Image => "image",
        FileKind::Other => "other",
        FileKind::Directory => "directory",
    }
}

fn req_str<'a>(args: &'a Args, key: &str) -> Result<&'a str, String> {
    match args.get(key) {
        Some(Value::String(s)) if !s.trim().is_empty() => Ok(s),
        Some(Value::String(_)) => Err(format!("{key} must not be empty")),
        Some(_) => Err(format!("{key} must be a string")),
        None => Err(format!("missing required argument: {key}")),
    }
}

fn opt_str<'a>(args: &'a Args, key: &str) -> Result<Option<&'a str>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if s.trim().is_empty() => Ok(None),
        Some(Value::String(s)) => Ok(Some(s)),
        Some(_) => Err(format!("{key} must be a string")),
    }
}

/// `[[이름|표시]]`, `![[이름]]` 처럼 링크 전체를 넣어도 대상 이름만 남긴다 (`#헤딩`은 남긴다).
fn clean_link(raw: &str) -> String {
    let mut s = raw.trim();
    s = s.strip_prefix('!').unwrap_or(s);
    if let Some(inner) = s.strip_prefix("[[").and_then(|x| x.strip_suffix("]]")) {
        s = inner;
    }
    let s = s.split('|').next().unwrap_or("");
    s.trim().to_string()
}

/// 볼트 밖으로 나가려는 경로를 거부한다: `..` 세그먼트, 드라이브 문자(`C:`), UNC(`\\`), NUL.
/// 앞쪽 `/`는 위키링크 규칙대로 볼트 루트로 본다.
fn check_path(p: &str) -> Result<&str, String> {
    let bad = p.contains('\0')
        || p.split(['/', '\\']).any(|seg| seg.trim() == "..")
        || p.as_bytes().get(1) == Some(&b':')
        || p.starts_with("\\\\");
    if bad {
        Err(format!("Access denied: \"{p}\" is outside the vault. Use a path relative to the vault root."))
    } else {
        Ok(p)
    }
}
