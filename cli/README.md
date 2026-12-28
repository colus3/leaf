# cli

`leaf` CLI: 볼트(markdown 폴더)를 터미널에서 읽고, git 으로 동기화하고, MCP 서버로 제공한다. Linux·macOS. 담당: core 에이전트.

## 설치·업데이트

```sh
curl -fsSL https://raw.githubusercontent.com/colus3/leaf/main/install.sh | sh   # ~/.local/bin/leaf
leaf update            # 최신 Release 로 바꾸기 (--check: 확인만, --version <태그>: 그 버전으로)
```

- `install.sh`(저장소 루트, POSIX sh): OS·아키텍처 감지(Linux x86_64·aarch64, macOS arm64) → `LEAF_VERSION` 또는 최신 Release →
  `SHA256SUMS.txt` 로 검증 → `LEAF_INSTALL_DIR`(기본 `~/.local/bin`)에 같은 폴더 임시 파일 + `mv` 로 설치. macOS 는 quarantine 제거. PATH 에 없으면 안내.
- `leaf update`(`src/update.rs`): GitHub API 로 Release 를 찾고 → tar.gz 와 `SHA256SUMS.txt` 받기 → SHA-256 검증 →
  tar 안의 `leaf` 꺼내기 → 실행 파일 형식(ELF/Mach-O) 확인 → 실행 중인 바이너리와 **같은 폴더**의 임시 파일(0755)에 쓰고
  `--version` 으로 한 번 실행해 본 뒤 `rename`(원자적 교체). 폴더에 쓸 권한이 없으면 받기 전에 `sudo <경로> update` 를 안내한다.
  cargo 로 빌드한 바이너리(`target/`, `~/.cargo/bin`)는 `--force` 없이는 덮어쓰지 않는다.
  Windows(x86_64): `leaf-<ver>-windows-x86_64.zip` 안의 `leaf.exe`(PE 형식 확인)를 꺼낸다(zip 은 외부 크레이트 없이 central directory 로 읽음).
  실행 중인 exe 는 덮어쓸 수 없으므로 `leaf.exe` → `leaf.exe.old` 로 이름을 바꾸고 새 파일을 `leaf.exe` 로 둔다(실패하면 되돌림).
  `.old` 는 다음 실행 때 지운다. 권한이 없으면 관리자 권한 터미널에서 다시 실행하라고 안내한다.
- 새 버전 알림: 다른 명령이 성공한 뒤 **하루 한 번** 1.5초 제한으로 최신 태그를 확인해 `<설정 폴더>/update-check.json` 에 둔다
  (실패해도 시각을 기록해 하루 동안 다시 묻지 않는다). 새 버전이 있으면 stderr 에 한 줄. stdout·stderr 가 모두 터미널일 때만 하고,
  `mcp`·`update`·`completions`·도움말에서는 하지 않는다. 끄기: `LEAF_NO_UPDATE_CHECK=1`.
- GitHub API 요청 한도(시간당 60회)에 걸리면 `LEAF_GITHUB_TOKEN`(또는 `GITHUB_TOKEN`)을 주면 된다. 토큰은 api.github.com 에만 보낸다.

## 명령

```sh
leaf [-C 볼트경로] <명령>     # 볼트: -C > LEAF_VAULT > leaf config vault > 현재 폴더
leaf ls [경로] | read <문서> | search <질의> | links <문서> | mcp
leaf new [--dir 폴더] [--edit] <경로 또는 이름>   # 새 md 문서, 만든 경로 출력 (core vault::create_document). 이름만 주면 현재 폴더(볼트 안이면) 또는 루트
leaf mkdir <경로>                   # 새 폴더 (core vault::create_folder). 상위 폴더는 이미 있어야 한다
leaf mv [--no-link-update] [--dry-run] <경로> <대상폴더>   # 이동 + 링크 갱신 (core vault::move_entry). 루트는 . 또는 /
leaf export <문서> [-o <경로.md|폴더|->]   # 표준 markdown 으로 내보내기 (core vault::write_markdown_export). 기본: 현재 폴더에 <이름>.md
leaf status                         # 브랜치, 원격, ahead/behind(마지막 fetch 기준), 변경 파일
leaf commit -m 메시지 [경로...]     # 경로(폴더면 그 아래 전부)만, 없으면 전부. core git::commit_paths
leaf sync [-m 메시지]               # commit → pull → push (core git::sync)
leaf pull | push
leaf config [vault <경로>|--unset] [author <이름> <이메일>|--unset]   # <설정 폴더>/config.json
leaf update [--check] [--version <태그>] [--force]
leaf completions <bash|zsh>         # eval "$(leaf completions zsh)". read·links 는 문서 경로까지 완성
leaf help [명령] | <명령> --help     # 종료 코드 0. 명령 없이 실행하면 도움말을 stderr 로, 종료 코드 2
leaf connect … | connections | disconnect … | repo list|add …
```

- `leaf read`: stdout 이 터미널이면 markdown 을 ANSI 로 표시(`src/render.rs`, 외부 크레이트 없음: 헤딩, 목록·체크박스, 인용·callout,
  코드 블록, 인라인 코드·굵게·기울임, 링크, `[[위키링크]]`, frontmatter)하고 `LEAF_PAGER` > `PAGER` > `less` 로 넘긴다
  (`LESS` 가 없으면 `FRX`: 한 화면이면 바로 끝남). 파이프면 원문 그대로. `--raw`, `--no-pager`, `NO_COLOR` 지원.
- `leaf new`: 이름 규칙·거절·중복은 core/README "새 문서". `.md`·`.markdown` 이 아니면 `.md` 를 붙인다. `--edit` 는 `$VISUAL` > `$EDITOR` 로 연다
  (`sh -c` 로 실행해 `EDITOR="code -w"` 도 된다). 표준 입출력이 터미널이 아니거나 편집기가 없으면 stderr 에 알리고 열지 않는다. 커밋은 하지 않는다.
- `leaf export`: 변환 규칙은 core/README "md 로 내보내기". 첨부(이미지·PDF 등)는 `<저장 이름>_files/` 로 복사, 이미 있으면 덮어쓴다.
  `-o -` 는 본문만 표준 출력으로(첨부가 있으면 stderr 에 경고). 원본 문서 자신에 쓰려 하면 거절. HTML·PDF 내보내기는 CLI 에 없다.
- 커밋 작성자: `LEAF_AUTHOR_NAME`/`LEAF_AUTHOR_EMAIL` > `leaf config author` > 저장소 `.git/config` 의 user.name/email > `Leaf <leaf@localhost>`
  (전역 `~/.gitconfig` 는 읽지 않는다).
- 테스트: `cli/tests/new.rs`(new·mkdir·자동완성), `cli/tests/export.rs`(export), `cli/tests/git_cmds.rs`(로컬 bare 원격으로 status·commit·sync·config vault·도움말), `src/update.rs`(버전 비교, 체크섬, tar, 원자적 교체, 권한 없음).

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
