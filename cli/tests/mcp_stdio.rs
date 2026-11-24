//! 실제 `leaf -C <샘플 볼트> mcp` 바이너리를 띄워 stdin/stdout 으로 왕복한다.

use std::io::Write;
use std::process::{Command, Stdio};

#[test]
fn 바이너리_stdio_왕복() {
    let vault = concat!(env!("CARGO_MANIFEST_DIR"), "/../shared/samples/llm-wiki");
    let mut child = Command::new(env!("CARGO_BIN_EXE_leaf"))
        .args(["-C", vault, "mcp"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let input = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"resolve_wikilink","arguments":{"names":["Transformer","없는 문서"]}}}"#,
        "\n",
    );
    child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success());
    let stdout = String::from_utf8(out.stdout).unwrap();
    let lines: Vec<&str> = stdout.lines().collect();
    // stdout 에는 프로토콜 메시지만 (응답 3줄), 로그는 stderr
    assert_eq!(lines.len(), 3, "{stdout}");
    assert!(lines.iter().all(|l| l.starts_with('{')));
    assert!(lines[0].contains(r#""protocolVersion":"2025-06-18""#));
    assert!(lines[1].contains(r#""name":"read_document""#));
    assert!(lines[2].contains(r#""missing":["없는 문서"]"#));
    assert!(String::from_utf8(out.stderr).unwrap().contains("leaf mcp"));
}
