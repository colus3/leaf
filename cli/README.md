# cli

Linux CLI (문서를 텍스트로 읽기). 지금은 가능성 확인 단계. 담당: core 에이전트.

```sh
leaf [-C 볼트경로] ls [경로] | read <문서> | search <질의> | links <문서> | pull | mcp
leaf connect <github|gitlab|bitbucket|git> [--host H] [--token] [--user U] [--client-id ID] [--no-browser]
leaf connections | disconnect <연결> | repo list [--connection 연결] | repo add <owner/name|URL> [경로] [--connection 연결]
```

## git 서비스 연결 (선택 사항)

연결은 **선택 사항**이다. 연결이 없어도 `-C 경로` 명령, 공개 저장소 `repo add <URL>`, `LEAF_GIT_USER`/`LEAF_GIT_TOKEN` 환경변수 인증은 그대로 된다.
(`login`/`accounts`/`logout` 은 `connect`/`connections`/`disconnect` 의 별칭.)

```sh
leaf connect github                     # 코드 표시 → 브라우저에서 승인 (Device Flow)
leaf connect gitlab --host gitlab.example.com --client-id <그 서버의 Application ID>
leaf connect github --token             # 토큰으로 연결 (LEAF_GIT_TOKEN 또는 입력, 화면에 안 보임)
leaf connect git --host git.corp.example --user me     # 사내 git: 토큰 연결만
leaf connections                        # 연결과 등록한 저장소
leaf repo list                          # 연결한 계정의 저장소
leaf repo add me/wiki [~/wiki]          # clone + 등록 (연결이 여럿이면 --connection)
leaf repo add https://github.com/o/r    # URL: 맞는 연결이 있으면 쓰고, 없으면 인증 없이 (공개 저장소)
leaf -C ~/wiki pull                     # 저장소에 기억한 연결로 인증, 만료가 가까우면 자동 갱신
leaf disconnect github.com/me           # 토큰 삭제 + 서비스 쪽 승인 취소 링크 안내
```

- 연결 id: `<host>/<login>`. `disconnect` 는 id 대신 유일한 login·host·서비스 이름도 받는다.
- 저장 위치: 연결 정보·등록 저장소는 `<설정 폴더>/connections.json`(권한 600), 토큰은 OS 보안 저장소(macOS Keychain, Windows 자격 증명 관리자, Linux secret-service). 보안 저장소를 못 쓰면(헤드리스 Linux) `<설정 폴더>/tokens.json`(권한 600)에 저장하고 알린다.
- 설정 폴더: `LEAF_CONFIG_DIR` > Windows `%APPDATA%\leaf` > `$XDG_CONFIG_HOME/leaf` > `~/.config/leaf`. `LEAF_TOKEN_STORE=file` 이면 보안 저장소 대신 파일만.
- 저장소가 고른 연결은 그 저장소의 `.git/config` 에 `leaf.connection` 으로 기억한다 (desktop 과 공유).
- pull 인증 순서: `LEAF_GIT_TOKEN` > 저장소에 기억한 연결 > 원격 URL 의 host·owner 로 고른 연결 > 없음.
- client_id 는 아직 미등록: `LEAF_GITHUB_CLIENT_ID`, `LEAF_GITHUB_APP_SLUG`, `LEAF_GITLAB_CLIENT_ID` 로 넣을 수 있다. 없으면 `connect` 가 "토큰으로 연결"을 안내한다.
- 규칙 상세는 `core/README.md` 의 "git 서비스 연결". 테스트: `cli/tests/connect.rs`(네트워크 없음).

## `leaf mcp` — 볼트를 MCP 서버로 제공

Claude Code·Claude Desktop 같은 AI 도구가 볼트를 검색·읽기 할 수 있게 [MCP](https://modelcontextprotocol.io) 서버로 띄운다.
LLM 이 위키를 쓰기 전에 기존 문서를 찾아보고, 쓰려는 `[[링크]]` 대상이 실제로 있는지 확인하는 용도다.

- 전송: stdio (JSON-RPC 2.0, 한 줄에 메시지 하나). stdout 은 프로토콜 전용, 로그는 stderr.
- 프로토콜 버전: `2025-11-25`(최신), `2025-06-18`, `2025-03-26`, `2024-11-05`. 클라이언트가 요청한 버전을 지원하면 그대로, 아니면 최신으로 답한다.
- **읽기 전용**이다. 쓰기 도구는 없다. 볼트 밖 경로(`..`, 절대 드라이브 경로, 볼트 밖을 가리키는 심볼릭 링크)와 숨김 항목(`.git` 등)은 읽을 수 없다.
- 도구를 부를 때마다 볼트를 다시 스캔하므로, LLM 이 그사이 쓴 파일도 바로 보인다.

| 도구 | 인자 | 결과 |
|---|---|---|
| `vault_info` | – | 홈 문서(`index.md`/`wiki/index.md` ...), `log.md`, 종류별 파일 수 |
| `list_files` | `path?` | 파일 목록(재귀) + markdown 제목 |
| `read_document` | `name` | 문서 본문. 이름·경로·`[[링크]]` 모두 위키링크 규칙으로 해석. PDF·이미지는 오류 |
| `search` | `query`, `limit?`(기본 20, 최대 200) | 파일명 매칭 + 줄 단위 본문 매칭 |
| `links` | `name` | 나가는 위키링크(`resolved`, `exists`)와 백링크 |
| `resolve_wikilink` | `names[]` | 각 이름의 존재 여부와 경로, 없는 이름 목록(`missing`) |

결과는 `structuredContent`(JSON)와 같은 내용의 text 콘텐츠로 함께 준다(`read_document`는 경로 줄 + 본문).
없는 문서·잘못된 인자 같은 실행 오류는 `isError: true` 결과로, 없는 도구·없는 메서드·initialize 전 호출은 JSON-RPC error 로 낸다.

### Claude Code 에 등록

```sh
cargo build --release -p leaf-cli        # target/release/leaf
claude mcp add leaf -- /path/to/leaf -C ~/wiki mcp
# 모든 프로젝트에서 쓰려면: claude mcp add --scope user leaf -- /path/to/leaf -C ~/wiki mcp
```

### Claude Desktop 설정

`~/Library/Application Support/Claude/claude_desktop_config.json` (Windows: `%APPDATA%\Claude\claude_desktop_config.json`).
경로는 절대경로로 쓴다(`~` 는 펼쳐지지 않는다).

```json
{
  "mcpServers": {
    "leaf": {
      "command": "/path/to/leaf",
      "args": ["-C", "/Users/me/wiki", "mcp"]
    }
  }
}
```

### 손으로 확인

```sh
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"sh","version":"0"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"resolve_wikilink","arguments":{"names":["Transformer","없는 문서"]}}}' \
  | leaf -C shared/samples/llm-wiki mcp
```

구현은 `core/src/mcp/` (설계 이유는 `core/README.md` 의 MCP 절), 테스트는 `core/tests/mcp.rs`, `cli/tests/mcp_stdio.rs`.
