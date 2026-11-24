//! MCP 서버 프로토콜 왕복 테스트 (샘플 볼트 `shared/samples/llm-wiki`).

use leaf_core::mcp::{Server, VaultTools, LATEST_PROTOCOL_VERSION};
use leaf_core::Vault;
use serde_json::{json, Value};
use std::path::PathBuf;

fn sample_server() -> Server<VaultTools> {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../shared/samples/llm-wiki");
    Server::new(VaultTools::new(Vault::open(p).unwrap()))
}

/// 메시지들을 줄 단위로 넣고 응답 줄들을 JSON 으로 돌려받는다 (실제 stdio 루프 사용).
fn roundtrip(server: &mut Server<VaultTools>, msgs: &[Value]) -> Vec<Value> {
    let input: String = msgs.iter().map(|m| format!("{m}\n")).collect();
    let mut out = Vec::new();
    server.serve(input.as_bytes(), &mut out).unwrap();
    String::from_utf8(out).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
}

fn init(version: &str) -> Value {
    json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{
        "protocolVersion": version, "capabilities": {}, "clientInfo": {"name":"test","version":"0"}}})
}

fn call(id: u64, name: &str, args: Value) -> Value {
    json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":name,"arguments":args}})
}

/// 응답에서 tools/call 결과의 structuredContent
fn structured(r: &Value) -> &Value {
    assert_eq!(r["result"]["isError"], json!(false), "{r}");
    &r["result"]["structuredContent"]
}

#[test]
fn 초기화_목록_호출_왕복() {
    let mut s = sample_server();
    let out = roundtrip(
        &mut s,
        &[
            init("2025-06-18"),
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
            json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}),
            call(3, "read_document", json!({"name": "[[Attention#Scaled Dot-Product]]"})),
            json!({"jsonrpc":"2.0","id":"p","method":"ping"}),
        ],
    );
    // 알림에는 응답이 없으므로 4개
    assert_eq!(out.len(), 4);

    let init = &out[0];
    assert_eq!(init["id"], json!(1));
    assert_eq!(init["result"]["protocolVersion"], json!("2025-06-18"));
    assert_eq!(init["result"]["serverInfo"]["name"], json!("leaf"));
    assert!(init["result"]["capabilities"]["tools"].is_object());
    assert!(init["result"]["instructions"].as_str().unwrap().contains("wiki/index.md"));

    let tools = out[1]["result"]["tools"].as_array().unwrap();
    let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
    for n in ["vault_info", "list_files", "read_document", "search", "links", "resolve_wikilink"] {
        assert!(names.contains(&n), "{n} 없음");
    }
    for t in tools {
        assert_eq!(t["inputSchema"]["type"], json!("object"));
        assert!(t["description"].as_str().unwrap().is_ascii(), "description 은 영어");
        assert_eq!(t["annotations"]["readOnlyHint"], json!(true));
    }

    let read = &out[2];
    assert_eq!(structured(read)["path"], json!("wiki/concepts/Attention.md"));
    let content = read["result"]["content"].as_array().unwrap();
    assert!(content[1]["text"].as_str().unwrap().starts_with("# Attention"));

    assert_eq!(out[3], json!({"jsonrpc":"2.0","id":"p","result":{}}));
}

#[test]
fn 버전_협상() {
    for (asked, expect) in [("2024-11-05", "2024-11-05"), ("2025-03-26", "2025-03-26"), ("1999-01-01", LATEST_PROTOCOL_VERSION)] {
        let mut s = sample_server();
        let out = roundtrip(&mut s, &[init(asked)]);
        assert_eq!(out[0]["result"]["protocolVersion"], json!(expect));
    }
    assert!(LATEST_PROTOCOL_VERSION >= "2025-06-18");
}

#[test]
fn 도구들() {
    let mut s = sample_server();
    let out = roundtrip(
        &mut s,
        &[
            init(LATEST_PROTOCOL_VERSION),
            call(2, "resolve_wikilink", json!({"names": ["Transformer", "[[concepts/attention|별칭]]", "없는 문서", "leaf.svg", "report", "#헤딩"]})),
            call(3, "links", json!({"name": "wiki/index.md"})),
            call(4, "search", json!({"query": "transformer", "limit": 3})),
            call(5, "list_files", json!({"path": "wiki/concepts"})),
            call(6, "vault_info", json!({})),
        ],
    );
    let r = structured(&out[1]);
    let paths: Vec<&Value> = r["results"].as_array().unwrap().iter().map(|x| &x["path"]).collect();
    assert_eq!(paths[0], &json!("wiki/concepts/Transformer.md"));
    assert_eq!(paths[1], &json!("wiki/concepts/Attention.md"));
    assert_eq!(paths[3], &json!("assets/leaf.svg"));
    // markdown 이 아닌 파일은 확장자를 써야 한다
    assert_eq!(r["missing"], json!(["없는 문서", "report"]));
    assert_eq!(r["results"][5]["exists"], json!(true));

    let l = structured(&out[2]);
    let outgoing = l["outgoing"].as_array().unwrap();
    assert!(outgoing.iter().any(|x| x["target"] == json!("없는 문서") && x["exists"] == json!(false)));
    assert!(outgoing.iter().any(|x| x["resolved"] == json!("wiki/concepts/Transformer.md")));
    assert!(l["broken_count"].as_u64().unwrap() >= 1);
    assert!(l["backlinks"].as_array().unwrap().iter().any(|b| b["source"] == json!("wiki/concepts/Attention.md")));

    let hits = structured(&out[3])["hits"].as_array().unwrap();
    assert!(hits.len() <= 3 && hits[0]["name_match"] == json!(true));

    let files = structured(&out[4])["files"].as_array().unwrap();
    assert_eq!(files.len(), 3);
    assert!(files.iter().all(|f| f["path"].as_str().unwrap().starts_with("wiki/concepts/")));

    let info = structured(&out[5]);
    assert_eq!(info["home"], json!("wiki/index.md"));
    assert_eq!(info["log"], json!("log.md"));
}

#[test]
fn 도구_오류와_프로토콜_오류_구분() {
    let mut s = sample_server();
    let out = roundtrip(
        &mut s,
        &[
            call(1, "search", json!({"query": "x"})), // initialize 전
            init(LATEST_PROTOCOL_VERSION),
            call(2, "no_such_tool", json!({})),
            json!({"jsonrpc":"2.0","id":3,"method":"resources/list"}),
            call(4, "read_document", json!({"name": "없는 문서"})),
            call(5, "read_document", json!({"name": "../../CLAUDE.md"})),
            call(6, "read_document", json!({})),
            call(7, "read_document", json!({"name": "paper.pdf"})),
            call(8, "list_files", json!({"path": "../"})),
        ],
    );
    assert_eq!(out[0]["error"]["code"], json!(-32600));
    assert_eq!(out[2]["error"]["code"], json!(-32602));
    assert_eq!(out[3]["error"]["code"], json!(-32601));
    for r in &out[4..] {
        assert!(r.get("error").is_none(), "{r}");
        assert_eq!(r["result"]["isError"], json!(true), "{r}");
    }
    assert!(out[5]["result"]["content"][0]["text"].as_str().unwrap().contains("outside the vault"));

    // 파싱 오류는 id null 로 응답
    let resp: Value = serde_json::from_str(&s.handle_line("{nope").unwrap()).unwrap();
    assert_eq!(resp["error"]["code"], json!(-32700));
    assert_eq!(resp["id"], Value::Null);
}

#[cfg(unix)]
#[test]
fn 볼트_밖_심볼릭_링크_차단() {
    let tmp = tempfile::tempdir().unwrap();
    let outside = tmp.path().join("secret.md");
    std::fs::write(&outside, "# secret\n").unwrap();
    let vault = tmp.path().join("vault");
    std::fs::create_dir(&vault).unwrap();
    std::fs::write(vault.join("ok.md"), "# ok\n").unwrap();
    std::os::unix::fs::symlink(&outside, vault.join("leak.md")).unwrap();
    std::fs::create_dir(vault.join(".git")).unwrap();
    std::fs::write(vault.join(".git/config"), "[core]\n").unwrap();

    let mut s = Server::new(VaultTools::new(Vault::open(&vault).unwrap()));
    let out = roundtrip(
        &mut s,
        &[
            init(LATEST_PROTOCOL_VERSION),
            call(2, "read_document", json!({"name": "leak"})),
            call(3, "read_document", json!({"name": ".git/config"})),
            call(4, "read_document", json!({"name": "ok"})),
        ],
    );
    assert_eq!(out[1]["result"]["isError"], json!(true));
    assert!(!out[1].to_string().contains("secret\\n"));
    assert_eq!(out[2]["result"]["isError"], json!(true));
    assert_eq!(out[3]["result"]["isError"], json!(false));
}

#[test]
fn 호출마다_다시_스캔() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::write(tmp.path().join("a.md"), "# a\n").unwrap();
    let mut s = Server::new(VaultTools::new(Vault::open(tmp.path()).unwrap()));
    roundtrip(&mut s, &[init(LATEST_PROTOCOL_VERSION)]);
    std::fs::write(tmp.path().join("새 문서.md"), "# new\n").unwrap();
    let resp: Value = serde_json::from_str(
        &s.handle_line(&call(2, "resolve_wikilink", json!({"names": ["새 문서"]})).to_string()).unwrap(),
    )
    .unwrap();
    assert_eq!(structured(&resp)["missing"], json!([]));
}
