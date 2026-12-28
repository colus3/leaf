# core

Rust 핵심 라이브러리 `leaf-core` (볼트 스캔, 위키링크, 검색, git). 담당: core 에이전트.
경로는 항상 볼트 루트 기준 상대경로이며 `/` 로 구분한다. 구현은 `src/`, 테스트는 `tests/vault.rs`.

## 링크 해석 규칙 (core · iOS 공통, 이 문서가 기준)

### 위키링크 `[[이름]]`, `[[이름|별칭]]`, `[[이름#헤딩]]`, `![[임베드]]`, `leaf://wikilink/<이름>`

1. 대상 문자열에서 `#헤딩`을 떼고, 앞뒤 공백과 앞쪽 `./`, `/`를 제거한다.
2. 유니코드 NFC로 정규화하고 소문자로 만든 것이 키다 (macOS 파일명이 NFD여도 매칭).
3. 각 파일은 아래 키를 가진다.
   - 경로의 모든 접미사(`/` 경계): `wiki/concepts/Attention.md` → `wiki/concepts/attention.md`, `concepts/attention.md`, `attention.md`
   - markdown 파일은 위 키마다 확장자를 뗀 형태도 키 (`attention`, `concepts/attention`, ...)
   - markdown 이외(html, pdf, 이미지 등)는 **확장자를 써야** 한다 (`[[report.html]]`, `![[leaf.svg]]`). 확장자 없는 `[[report]]`는 report.html에 매칭되지 않는다.
4. 조회: `키`를 찾고, 없으면 `키 + ".md"`.
5. 여러 파일이 같은 키를 가지면 **경로가 얕은 파일이 이긴다**. 깊이가 같으면 경로(소문자) 사전순.
   `Note.md`와 `Note.png`가 함께 있으면 `[[Note]]`는 md.
6. 못 찾으면 없는 문서(깨진 링크)다. 헤딩 존재 여부는 검사하지 않는다.
7. `[[#헤딩]]`처럼 이름이 비면 같은 문서다.
8. 코드 블록(``` / ~~~)과 인라인 코드 안의 링크는 링크가 아니다.

### frontmatter 별칭 (aliases)

- 읽는 키: `aliases` 또는 `alias`. 형태: `[a, b]`, `a, b`, `a`, 또는 다음 줄들의 `- a` 목록. 따옴표는 벗긴다. frontmatter(문서 맨 앞 `---` 블록) 밖은 무시.
- 별칭 키는 하나뿐이다: trim + NFC + 소문자. 경로 접미사나 확장자 변형은 만들지 않는다 (`[[concepts/트랜스포머]]`는 missing). 링크의 `#헤딩`, `|표시`는 떼고 비교한다. (design의 `leaf.js` `LEAF.aliases` 규칙과 같다.)
- 우선순위: 파일 경로/이름 키가 별칭보다 앞선다 (`[[Bar]]`는 Bar.md 가 있으면 그 파일). 별칭끼리 겹치면 얕은 경로, 같은 깊이면 경로 사전순.
- 반영: `resolve_wikilink`, `outgoing_links`(resolved), `backlinks`, 깨진 링크 판정 모두. `Vault::aliases() -> Vec<(별칭 원문, 문서 경로)>` 로 앱이 렌더러에 넘긴다.

### 상대 markdown 링크 `[텍스트](경로)` (백링크용, `Vault::resolve_relative_link`)

- 무시: 빈 값, `#앵커`만, `://` 포함 URL, `mailto:`.
- `#헤딩`, `?쿼리` 제거 후 퍼센트 디코딩.
- `/`로 시작하면 볼트 루트 기준, 아니면 링크가 있는 문서의 폴더 기준. `.`, `..` 처리. 볼트 밖으로 나가면 무시.
- 전체 경로를 NFC+소문자로 정확히 일치시키고, 없으면 `경로 + ".md"`. (위키링크의 접미사 매칭은 쓰지 않는다.)
- 이미지 링크 `![](x.png)`도 같은 규칙으로 해석된다.

### 백링크

- 대상: markdown 문서만 링크의 출처가 된다. 위키링크와 상대 markdown 링크를 모두 센다. 자기 자신은 제외.
- 같은 문서가 같은 대상을 여러 번 링크해도 **문서당 하나**(가장 앞 줄)만 낸다. 문맥은 그 줄(앞뒤 공백 제거, 160자).
- 정렬: 출처 경로순.

### 홈 문서

`index.md`, `readme.md`, `home.md`, `wiki/index.md`, `wiki/readme.md` 순(대소문자 무시, 경로 정확히 일치). 없으면 첫 markdown 파일.

## 문서 이동 `vault::move_entry` / `vault::preview_move` (core · iOS 공통) — 2026-12-07

사이드바 drag & drop 용. 구현 `src/vault/moves.rs`, 테스트 `tests/moves.rs`, CLI `leaf mv`.

```rust
move_entry(vault_root, from_rel, to_dir_rel, update_links: bool) -> Result<MoveResult>
preview_move(vault_root, from_rel, to_dir_rel) -> Result<MoveResult>   // 옮기지 않고 결과만 (update_links = true 로 계산)
MoveResult { from, to, is_dir, moved: Vec<MovedPath{from, to}>, changed_files: Vec<ChangedFile{path, links}>, total_links }
```

- `from`·`to` 는 디스크의 실제 이름(대소문자) 기준 볼트 상대경로. `moved` 는 옮겨진 스캔 파일 전부(폴더면 안의 파일들, 옛 경로순) — 열린 탭 경로를 바꿀 때 쓴다.
  `changed_files[].path` 는 **이동 후** 경로, 경로순. `update_links=false` 면 비어 있다. preview 와 실제 이동 결과는 같다.
- 파일 하나나 폴더 하나를 볼트 안의 **이미 있는** 폴더(`""` = 루트)로 옮긴다. 이름은 그대로. 파일시스템 rename 한 번 + 고친 문서 쓰기. git 커밋은 하지 않는다. 호출자가 `refresh()`.
- 입력 경로: `/`·`\` 구분, 빈 세그먼트·`.` 무시. 세그먼트마다 실제 이름을 찾는다(정확히 같은 이름 우선, 없으면 NFC+소문자 비교).

### 거절 (아무것도 바꾸지 않음)

| 경우 | kind |
|---|---|
| 대상 폴더에 같은 이름이 있음 (NFC+소문자 비교, 같은 폴더로 옮기기 포함). `files` = [새 경로] | `already_exists` |
| 폴더를 자기 자신이나 하위 폴더로 | `invalid_path` |
| `..`, 드라이브 문자, 심볼릭 링크로 볼트 밖을 가리키는 원본 부모·대상 폴더 | `invalid_path` |
| 어떤 세그먼트든 `.git` (대소문자 무시) | `invalid_path` |
| 원본 없음, 대상 폴더 없음 또는 파일, 원본이 볼트 루트 | `invalid_path` |

### 링크 갱신 판단

이동 전 볼트 `before` 와, 경로만 바꾼 가상의 이동 후 볼트 `after` 를 만들고(파일 목록·별칭을 옮긴 경로로 바꿔 위 해석 규칙의 인덱스를 다시 만든다), **모든 markdown 문서의 모든 링크**에 대해(옮긴 문서 자신 포함):

1. `old = before 로 해석` (위키링크는 `resolve_wikilink(대상)`, markdown 링크는 `resolve_relative_link(옛 문서 경로, href)`). 없으면(깨진 링크) 그대로.
2. `want = old 의 이동 후 경로` (옮기지 않은 파일이면 그대로).
3. `after 로 해석` (markdown 링크는 문서의 **새** 경로 기준)이 `want` 면 그대로. 아니면 고친다.

그래서 이름만 쓴 `[[name]]` 은 보통 그대로이고, 동률(얕은 경로 → 사전순) 때문에 다른 문서로 바뀌는 경우만 고친다 — 옮기지 않은 문서를 가리키던 링크를 옮긴 문서가 빼앗는 경우도 포함. 폴더를 옮겨도 `[[concepts/x]]` 처럼 접미사가 그대로 맞으면 둔다.
범위: 코드 블록(``` / ~~~)과 인라인 코드 안, 외부 URL(`://`, `mailto:`), `#앵커`만 있는 링크는 해석 규칙상 링크가 아니므로 건드리지 않는다. markdown 이 아닌 파일(html 등)의 내용, 참조식 링크 `[x]: url` 은 고치지 않는다.

### 고쳐 쓰는 형태

위키링크 — 대상 이름 부분만 바꾸고 `!`, `#헤딩`, `|별칭` 은 그대로. 대상 앞 `./`·`/` 는 버린다. 경로 문자열은 실제 파일 경로의 대소문자 그대로.
- 원래 대상에 `/` 가 있으면: 볼트 상대 **전체 경로** (`[[wiki/a]]` → `[[notes/a]]`).
- 없으면(이름만): 파일명 1세그먼트부터 늘려 가며 `after` 에서 그 문서로 해석되는 **최소 경로 접미사** (`[[note]]` → `[[z/note]]`).
- markdown 문서는 원래 확장자를 썼을 때(대상이 `.md` 로 끝남, 대소문자 무시)만 확장자를 붙인다. 생략형이 다른 파일로 해석되면 확장자를 붙인 형태. markdown 이 아니면 항상 확장자.

markdown 링크 `[x](href)`, `![](href)` — href 토큰만 바꾸고 `"title"` 은 그대로.
- `<...>` 감싸기, `#...`/`?...` 꼬리는 보존.
- 원래 `/` 로 시작하면 `/` + 볼트 상대경로. 아니면 문서의 새 폴더 기준 상대경로: 공통 앞 폴더를 빼고 남은 폴더 수만큼 `../` + 나머지.
  원래 `./` 로 시작했고 결과가 `../` 로 시작하지 않으면 `./` 를 붙인다.
- 원래 경로(퍼센트 디코딩 후)가 실제 파일의 확장자로 끝나지 않았으면(`.md` 생략형) 확장자를 생략한다.
- 퍼센트 인코딩: 원래 경로에 `%XX` 가 있었으면(디코딩 결과가 다르면) 영숫자와 `-._~/` 외의 모든 바이트를 `%XX`(대문자 16진수)로. 아니면 공백·`%`·`(`·`)` 만 인코딩하고 나머지(한글 등)는 그대로.
- 고친 결과가 원문과 같으면 세지 않는다. 한 문서의 링크 수 = 실제로 바뀐 링크 수.

## 새 문서 `vault::create_document` / `create_folder` / `suggest_document_name` (core · iOS 공통) — 2026-12-12

사이드바·메뉴의 "새 문서", "새 폴더", 없는 위키링크 누르기에서 쓴다. 구현 `src/vault/create.rs`, 테스트 `tests/create.rs`, CLI `leaf new`, `leaf mkdir`.

```rust
create_document(vault_root, dir_rel, name) -> Result<String>     // 새 문서의 볼트 상대경로
create_folder(vault_root, parent_rel, name) -> Result<String>    // 새 폴더의 볼트 상대경로 (빈 폴더)
suggest_document_name(vault_root, dir_rel) -> String             // "새 문서", "새 문서 2", … (확장자 없이)
suggest_folder_name(vault_root, parent_rel) -> String            // "새 폴더", "새 폴더 2", …
document_file_name(name) -> Result<String>                       // 이름 → 실제 파일 이름 (검사만, 입력 중 미리 검사용)
folder_name(name) -> Result<String>
```

### 이름 → 파일 이름

1. 앞뒤 공백(유니코드 공백)을 자르고 **NFC** 로 바꾼다. 디스크에도 NFC 이름으로 저장한다.
2. 아래 거절 규칙을 검사한다.
3. 문서는 **항상 markdown** 이다. 이름이 `.md`·`.markdown` 으로 끝나면(대소문자 무시) 그대로, 아니면 `.md` 를 붙인다.
   다른 확장자는 허용하지 않는다: `메모` → `메모.md`, `a.txt` → `a.txt.md`, `page.html` → `page.html.md`, `v1.2` → `v1.2.md`.
   (앱의 편집기가 markdown 용이고, HTML 은 스크립트까지 실행하므로 앱에서 빈 HTML 을 만들 이유가 없다. 2026-12-12 사용자 결정)
   폴더 이름에는 아무것도 붙이지 않는다.
4. 최종 이름(확장자 포함)이 UTF-8 **255바이트**를 넘으면 거절.

초기 내용: `# <파일 이름에서 .md/.markdown 뺀 것>\n\n` (`a.txt.md` → `# a.txt`). frontmatter 는 넣지 않는다. 만들기만 하고 git 커밋은 하지 않는다. 호출자가 `refresh()`.

### 거절 (아무것도 만들지 않음)

| 경우 | kind |
|---|---|
| 빈 이름 (공백만 포함) | `invalid_path` |
| `/`, `\` 포함 (이름은 한 세그먼트. 하위 폴더는 `dir_rel` 로) | `invalid_path` |
| NUL 등 제어 문자: 유니코드 Cc 범주 (Rust `char::is_control`, Swift `scalar.properties.generalCategory == .control`) | `invalid_path` |
| `.`, `..`, `.` 으로 시작하는 이름 (숨김 파일, `.md` 같은 이름 포함) | `invalid_path` |
| `: * ? " < > \|` 포함 | `invalid_path` |
| 점이나 공백으로 끝남 (확장자 붙이기 **전** 이름 기준, `a.` · `a.md.`) | `invalid_path` |
| Windows 예약 이름: 첫 `.` 앞부분의 끝 공백을 뺀 것이 대소문자 무시로 `CON PRN AUX NUL CONIN$ CONOUT$ COM0~9 LPT0~9 COM¹²³ LPT¹²³` (`con.md`, `NUL.tar.gz`, `CON .md` 도 거절. `console`, `COM10` 은 됨) | `invalid_path` |
| 최종 이름 255바이트 초과 | `invalid_path` |
| 대상 폴더에 같은 이름이 있음 (파일·폴더 모두, **NFC+소문자** 비교). `files` = [새 경로]. 이동과 같은 kind | `already_exists` |
| 대상 폴더: `..`, 드라이브 문자, 어느 세그먼트든 `.git`(대소문자 무시), 없음, 파일, 심볼릭 링크로 볼트 밖 | `invalid_path` |

- 대상 폴더 경로는 이동과 같은 규칙으로 읽는다: `/`·`\` 구분, 빈 세그먼트·`.` 무시, `""` = 볼트 루트, 세그먼트마다 디스크의 실제 이름을 찾는다
  (정확히 같은 이름 우선, 없으면 NFC+소문자 비교). 돌려주는 경로는 실제 폴더 이름 + NFC 파일 이름. 없는 상위 폴더는 만들지 않는다.
- 중복은 `index.md` 와 `index.markdown` 처럼 확장자가 다르면 다른 이름이다. 경쟁 상태에 대비해 파일은 `create_new`(Swift: `withoutOverwriting`), 폴더는 `create_dir` 로 만들고 이미 있으면 `already_exists`.

### 제안 이름

`base`, `base 2`, `base 3`, … 순으로(1 은 숫자 없이, 그다음 2 부터) 대상 폴더에 **NFC+소문자**로 같은 이름이 없는 첫 후보.
문서는 `<후보>.md` 를, 폴더는 `<후보>` 를 비교한다(같은 이름의 폴더와 문서는 서로 막지 않는다). 사이에 빈 번호가 있으면 그 번호를 쓴다(`새 문서`, `새 문서 2`, `새 문서 4` → `새 문서 3`).
`base` 는 "새 문서" / "새 폴더". 대상 폴더가 없거나 잘못된 경로면 `base` 를 그대로 돌려준다(오류 없음).

### 앱에서 쓰는 법

- 사이드바 "새 문서": `suggest_document_name(폴더)` 를 입력 칸 기본값으로 → `create_document(폴더, 입력)` → `refresh()` → 새 경로를 열고 편집 모드.
- 없는 위키링크 `[[a/b]]`: 마지막 `/` 앞은 링크한 문서 폴더 기준 `dir_rel`, 뒤는 `name`. 폴더가 없으면 `invalid_path` 이므로 필요하면 앱이 먼저 `create_folder` 로 만든다.

## md 로 내보내기 `vault::export_markdown` / `write_markdown_export` (core · iOS 공통) — 2026-12-28

문서 하나를 다른 앱(GitHub, VS Code, Typora 등)에서도 깨지지 않는 표준 markdown 으로 바꾼다. **원본은 바꾸지 않는다.**
구현 `src/vault/export.rs`, 테스트 `tests/export.rs`, CLI `leaf export`.

```rust
export_markdown(vault: &Vault, rel_path) -> Result<ExportedMarkdown>        // 파일은 쓰지 않음. asset 폴더 이름은 원본 stem 기준
write_markdown_export(vault: &Vault, rel_path, dest_md: &Path) -> Result<ExportedMarkdown>
ExportedMarkdown { text: String, assets: Vec<ExportAsset { source, target }> }  // serde Serialize
slugify(text) -> String                                                       // 렌더러 slugify 포팅
```

- `<stem>` = 내보낸 파일 이름에서 마지막 확장자를 뗀 것. `export_markdown` 은 원본 문서 이름, `write_markdown_export` 는 `dest_md` 이름.
  asset 은 `<stem>_files/<파일명>` (`target` 은 내보낸 md 기준 상대경로, `/` 구분). `assets` 는 처음 나온 순서, 같은 원본은 한 번만.
- `write_markdown_export`: `dest_md` 에 `text` 를 쓰고 asset 을 `dest_md` 옆으로 복사. 없는 상위 폴더는 만들고, 있는 파일은 **덮어쓴다**(확인은 호출자).
  asset 이 없으면 `_files` 폴더를 만들지 않는다. 복사 대상이 원본과 같은 파일이면 건너뛴다. 오래된 `_files` 안 파일은 지우지 않는다.
- 거절 (`invalid_path`, 아무것도 쓰지 않음): markdown 이 아닌 문서, 없는 문서, 볼트 밖 경로, `dest_md` 가 원본 문서 자신(같은 파일), 이름 없는 `dest_md`.

### 그대로 두는 곳

- frontmatter (문서 맨 앞 `---` 줄부터 다음 `---` 줄까지. BOM 허용). 코드 블록(``` / ~~~)·인라인 코드 안 (링크 해석 규칙 8번과 같은 판정).
- callout(`> [!note]`), 일반 markdown 링크 `[x](경로)`(문서·파일 모두), 외부 URL 이미지, 못 찾은 일반 이미지.

### 위키링크 `[[대상]]`, `[[대상|라벨]]`, `[[대상#헤딩]]`, `[[대상#헤딩|라벨]]`

`라벨`·`헤딩` 은 앞뒤 공백을 자르고, 빈 값은 없는 것으로 본다. 대상은 위 "링크 해석 규칙"(별칭 포함)으로 찾는다.

| 경우 | 결과 |
|---|---|
| 찾음 | `[라벨](<상대경로#slug>)` (`#slug` 는 헤딩이 있을 때만) |
| 찾음, 라벨 없음 | 라벨 = 표시 이름. 헤딩이 있으면 `표시 이름 › 헤딩` (U+203A, 렌더러와 같음) |
| 대상이 내보내는 문서 자신이고 헤딩 있음 | `[라벨](#slug)` |
| `[[#헤딩]]`, `[[#헤딩\|라벨]]` | `[헤딩](#slug)`, `[라벨](#slug)` |
| 못 찾음 | 링크 없이 텍스트만: 라벨, 없으면 `대상 › 헤딩`, 헤딩도 없으면 `대상` (대상은 쓴 그대로) |

- 표시 이름: 찾은 파일 경로의 마지막 이름. markdown(`.md`·`.markdown`)이면 확장자를 뗀다 (`report.html` 은 그대로).
- 상대경로: 내보내는 문서의 **볼트 안 폴더** 기준 (`wiki/a.md` → `wiki/concepts/b.md` 는 `concepts/b.md`, `index.md` 는 `../index.md`).
  내보낸 파일을 볼트의 같은 자리에 두면 동작한다. 항상 `<...>` 형식으로 쓴다.
- 링크 텍스트·이미지 alt 의 `\` `[` `]` 는 앞에 `\` 를 붙인다.

### 임베드 `![[파일]]`, `![[파일|80]]`, `![[파일|80x60]]`, `![[파일|설명]]`

크기: `|` 뒤가 숫자만이면 너비, `숫자x숫자` 면 너비·높이. 그 밖은 설명(라벨).

| 대상 | 결과 |
|---|---|
| 이미지 (`png jpg jpeg gif svg webp avif heic bmp ico`, 대소문자 무시), 크기 없음 | asset 추가, `![설명](<stem_files/파일명>)`. 설명이 없으면 쓴 대상 그대로(렌더러 alt 와 같음) |
| 이미지, 크기 있음 | asset 추가, `<img src="stem_files/파일명" width="80">`, 높이가 있으면 ` height="60"` 도 |
| markdown 문서 | 위 위키링크와 똑같이 링크로 (크기 라벨은 무시) |
| 그 밖의 파일 (PDF, HTML 등) | asset 추가, `[설명](<stem_files/파일명>)`. 설명이 없거나 크기면 원본 파일명 |
| 못 찾음 | 텍스트만: 설명, 없거나 크기면 쓴 대상 그대로 |

### 일반 이미지 `![alt](경로 "제목")`, `<img src="경로">`

- 경로를 "상대 markdown 링크" 규칙(`Vault::resolve_relative_link`: `/` 시작은 볼트 루트, 퍼센트 디코딩, `#`·`?` 제거)으로 해석해서
  볼트 안의 **markdown 이 아닌** 파일이면 asset 으로 넣고 경로만 바꾼다. 외부 URL(`://`)·못 찾은 경로는 그대로.
- `![...](...)`: 대상(`<...>` 형식이면 꺾쇠 포함)을 `<stem_files/파일명>` 으로. alt·제목은 그대로. `![[` 는 임베드라 여기서 제외. `\![` 도 제외.
- `<img ...>`: 태그 이름 대소문자 무시, 공백 뒤의 `src` 속성 하나(`"`, `'`, 따옴표 없음)의 값만 `stem_files/파일명` 으로. 다른 속성·따옴표는 그대로.

### 경로 인코딩

- markdown `<...>` 안: `%` `#` `?` `<` `>` 만 `%XX` (공백·한글은 그대로). 헤딩 앵커 `#slug` 는 그대로 붙인다.
- HTML `src="..."` 안: 위에 더해 공백 `"` `'` `&` 도 `%XX`.

### asset 파일명 충돌

같은 원본은 같은 이름. 다른 원본이 같은 이름(NFC+소문자 비교, 대소문자만 다른 것 포함)이면 확장자 앞에 `-2`, `-3` … 을 붙인다
(`a/img.png` → `img.png`, `b/img.png` → `img-2.png`, `c/IMG.png` → `IMG-3.png`). 번호는 처음 나온 순서. 확장자가 없거나 `.` 으로 시작하는 이름은 끝에 붙인다.

### slug (`slugify`, `shared/renderer/web/leaf.js` 와 같아야 한다)

1. 앞뒤의 JavaScript `\s` 문자를 자른다: `\t \n \v \f \r`, 공백, U+00A0, U+1680, U+2000–U+200A, U+2028, U+2029, U+202F, U+205F, U+3000, U+FEFF.
2. 유니코드 소문자로 (끝 시그마 `ς` 포함, JS `toLowerCase` 와 같음).
3. 위 공백 문자 연속을 `-` 하나로.
4. 일반 범주 L(Lu Ll Lt Lm Lo)·N(Nd Nl No) 문자와 `-`, `_` 만 남긴다 (결합 문자 Mn·Mc 는 빠진다: `İ` → `i`, `नमस्ते` → `नमसत`).

예: `셀프 어텐션 (Self-Attention)` → `셀프-어텐션-self-attention`, `C++ & Rust!` → `c--rust`, `이모지 🍃 끝` → `이모지--끝`.

### 줄 처리

줄은 `\n` 으로 나누고 다시 `\n` 으로 붙인다(`\r\n` 은 그대로 남는다). 같은 줄에서 바꿀 구간이 겹치면 앞의 것만 쓴다.

## core와 iOS의 남은 차이 (의도된 것)

- 검색: core는 줄 단위 결과 + 파일명 매칭, iOS는 파일당 하나 + 매칭 횟수 + 발음 부호 무시. UI 용도가 달라 통일하지 않는다.
- 위키링크 이름에 포함된 `#헤딩` 제거는 core의 `resolve_wikilink`가 직접 처리하고, iOS는 호출 전에 이미 분리한다.

## git pull 병합 규칙 (core · iOS 공통)

`pull`은 `origin`에서 현재 브랜치를 fetch(`FETCH_HEAD`)한 뒤 `merge_analysis`로 판단한다. detached HEAD면 에러.

| 상황 | 동작 | 결과 |
|---|---|---|
| 이미 최신 | 아무것도 안 함 | `up_to_date` |
| 원격만 앞섬 | fast-forward | `fast_forwarded` |
| 갈라짐, 충돌 없음 | merge 커밋 생성, 부모 = (로컬 HEAD, 원격), 메시지 `Merge remote-tracking branch 'origin/<브랜치>'` | `merged` |
| 갈라짐, 충돌 있음 | **아무것도 바꾸지 않고** 에러 | `conflict` + 충돌 파일 목록 |
| 커밋 안 된 로컬 변경이 pull 로 바뀔 파일과 겹침 | 아무것도 바꾸지 않고 에러 | `local_changes` + 겹치는 파일 목록 |

구현 요령 (libgit2 로 같은 동작을 낼 것):
1. 병합은 **메모리에서 먼저** 한다: `git_merge_commits(ours, theirs)` → 인덱스. `git_index_has_conflicts` 면 충돌 파일(our/their/ancestor 의 path 합집합, 정렬·중복 제거)을 에러에 담고 끝낸다. 작업 트리·인덱스·HEAD 는 건드리지 않으므로 별도의 abort 가 필요 없다. (`git_merge` 로 작업 트리에서 병합하지 않는다.)
2. 충돌이 없으면 인덱스를 트리로 쓴다(`git_index_write_tree_to`).
3. 로컬 변경 검사: (HEAD 트리 → 목표 트리) diff 의 변경 경로 집합과 `status`(untracked 포함) 경로 집합의 교집합이 비어 있지 않으면 `local_changes`. fast-forward 때도 같은 검사를 한다.
4. 작업 트리 반영은 SAFE checkout (`git_checkout_tree` + `GIT_CHECKOUT_SAFE`). 겹치지 않는 로컬 변경은 그대로 남는다. 그다음 fast-forward 면 브랜치 ref 이동, 병합이면 두 부모로 커밋 (`update_ref = HEAD`).
5. 서명은 git config(user.name/email), 없으면 `Leaf <leaf@localhost>`.

에러(`LeafError`)에는 `kind` + `message` + `files`(충돌/겹침 파일 상대경로, 없으면 빈 배열)가 있다.
`push` 가 원격이 앞서 있어 거부되면 `conflict`(files 없음): 앱은 pull 을 먼저 하게 안내한다.

## git 설정 격리 (core · iOS 공통 원칙)

- core 는 사용자의 시스템/전역 git 설정(`~/.gitconfig`, XDG, ProgramData)을 읽지 않는다 (git 함수 첫 호출 때 libgit2 검색 경로를 비운다). 저장소 로컬 `.git/config` 는 읽는다.
- 이유: 전역 `url.<토큰 포함 URL>.insteadOf` 가 있으면 libgit2 가 URL 로 인증을 해서 인자로 받은 자격 증명이 무시된다 (잘못된 토큰으로도 clone/pull 이 성공하는 버그를 실제로 만났다). 앱마다 사용자 설정에 따라 동작이 달라지는 것도 막는다.
- 결과: `commit_all` 의 author 를 None 으로 주면 사용자의 `user.name/email` 이 아니라 저장소 로컬 설정, 없으면 `Leaf <leaf@localhost>` 를 쓴다. 앱은 author 를 직접 넘기는 것이 좋다. credential helper 도 쓰지 않는다: 인증은 항상 인자(`Credentials`)로만.

## 빌드와 배포 (정적 링크)

`core/Cargo.toml` 의 git2 는 `vendored-libgit2` + `vendored-openssl` 이라 libgit2 를 소스에서 정적으로 빌드한다. Homebrew 등 시스템 libgit2/openssl 이 없어도 실행되고, 있어도 쓰지 않는다 (pkg-config 로 시스템 libgit2 를 잡아 동적 링크하던 문제 수정).
- macOS: HTTPS 는 SecureTransport(Security.framework). 바이너리의 동적 의존은 시스템 라이브러리(Security, CoreFoundation, libz, libiconv, libSystem)만. 단, libgit2-sys 가 unix 에서 openssl-sys 를 끌어오므로 정적 OpenSSL 이 함께 링크된다(TLS 에는 안 쓰임). 빌드에 perl 과 make 가 필요하다.
- Windows: WinHTTP 사용, OpenSSL 불필요 (아직 빌드로 확인하지는 못함).
- Linux CLI: 정적 OpenSSL 로 TLS. CA 인증서는 시스템 경로에서 찾는다(openssl-probe).
- 확인: `otool -L target/debug/leaf` 에 `/opt/homebrew` 가 없어야 한다. 공개 저장소 TLS 확인: `cargo test -p leaf-core --test remote -- --ignored https_공개`.

## 원격 URL 규칙 (`git::provider_for_url`, `normalize_remote_url`, `remote_url`, `set_remote_url`)

호스팅 지원은 GitHub 를 제대로 하고 나머지는 `generic` 이다. GitLab/Bitbucket 은 `ProviderKind` 에 종류를 더하고 `provider_kind_for_host` 와 `provider_for_url` 의 match 한 곳씩만 고치면 된다.

- 입력 형태: `https://`, `http://`, `ssh://[user@]host[:port]/path`, `git://`, scp 형식 `[user@]host:path`, scheme 없는 `host/path`(첫 세그먼트에 `.` 이 있을 때). `file://`, `/절대경로`, `./상대`, `~`, `C:\...`, 해석 못 하는 값은 로컬 경로로 보고 건드리지 않는다.
- 호스트는 소문자, 포트와 사용자 정보는 뺀다 (ssh 포트는 https 에 쓸 수 없으므로 버린다).
- `normalize_remote_url`:
  - GitHub(`github.com`, `www.github.com`): 어떤 형태든 앞의 두 세그먼트(owner, repo)만 써서 `https://github.com/<owner>/<repo>.git`. `.git`·`/tree/main`·`/blob/...`·쿼리·프래그먼트·URL 속 사용자/토큰 정보는 모두 버린다. owner/repo 가 없으면 그대로.
  - 그 밖의 호스트: SSH 형식(ssh://, git://, scp)만 `https://<host>/<전체 경로>` 로 바꾸고(`.git` 은 있던 대로), http(s)와 scheme 없는 주소는 그대로.
- `provider_for_url` → `ProviderInfo{kind(github|generic), host, owner, repo, token_url, username_hint, https_url}`. GitHub 는 owner/repo 가 앞 두 세그먼트, generic 은 owner = 마지막을 뺀 경로(GitLab 서브그룹), repo = 마지막(`.git` 제거). `token_url`: GitHub 만 `https://github.com/settings/personal-access-tokens/new`. `username_hint`: GitHub 는 URL 의 사용자명(`git` 제외), 없으면 `git`(PAT 와 함께 비어 있지 않은 아무 값이면 된다). generic 은 URL 의 사용자명(`git` 제외) 또는 없음. 해석 못 하면 kind=generic, host 빈 문자열.
- `remote_url(dir)`: origin URL 또는 None. `set_remote_url(dir, url)`: origin 을 바꾸고 push 전용 URL 이 있으면 지운다. 바꾸기 전 값은 호출자가 보관한다.

## 자동 동기화 `git::sync(dir, cred, author, message) -> SyncOutcome` (core · iOS 공통)

1. 로컬 변경(status 항목)이 있으면 `commit_all`. message 가 없거나 빈 값이면 `Update <N> files` (N = 변경 파일 수).
2. `pull` (위 병합 규칙 그대로). 충돌이면 `conflict` + 파일 목록으로 멈춘다. 1번 커밋은 남고 작업 트리는 바뀌지 않는다. `local_changes` 도 그대로 전달.
3. 마지막 fetch 한 원격 커밋보다 앞선 커밋이 있으면 `push`. `rejected`(원격이 앞섬)이면 pull 후 한 번만 다시 push 하고, 그래도 거절되면 `rejected` 에러.
4. 결과 `SyncOutcome{committed, commit_id, received_files(원격에서 받아 반영된 파일 수), pushed_commits(merge 커밋 포함), merged}`. 변경도 원격 변화도 없으면 전부 0/false.
`push` 가 원격이 앞서 있어 거절되면 `rejected`(이전의 `conflict` 에서 바뀜).
빈 원격: 원격에 현재 브랜치가 없으면 pull 은 `up_to_date` 로 건너뛰고 push 로 브랜치를 만들며 upstream 을 설정한다. 빈 저장소를 clone 하면 성공하고 로컬 브랜치는 `main`(HEAD 가 가리키는 아직 없는 브랜치). 커밋 없는 로컬에 원격이 이미 내용을 가지면 pull 이 원격 브랜치를 체크아웃한다(겹치는 untracked 파일은 `local_changes`).

## 임시·잠금 파일 `vault::is_temp_file(path)` — 2026-12-16

규칙은 이 함수 하나에 있다. 경로를 주면 마지막 이름만 본다.
- `~$*`(Office 잠금), `.~lock.*#`(LibreOffice 잠금), `.DS_Store`, `Thumbs.db`·`desktop.ini`(대소문자 무시)
- 볼트 스캔(트리·파일 목록·검색·MCP)에서 뺀다. `.` 으로 시작하는 항목과 `node_modules` 는 원래 숨긴다.
- git `commit_all`·`commit_paths`(따라서 `sync`)는 이 파일을 새로 스테이징하지 않는다. 이미 추적 중이면 평소대로 갱신한다. `.gitignore` 는 고치지 않는다.
- `status` 는 untracked 인 이 파일을 항목에 넣지 않는다(변경 개수·`sync` 의 커밋 판단에서 빠진다).

## 경로만 커밋 `git::commit_paths(dir, message, paths, author) -> String` — 2026-12-07

- `paths` 는 볼트 상대경로(`/` 구분). 폴더면 그 아래 전부. 인덱스를 HEAD 로 되돌린 뒤 경로에 맞는 추가·수정·삭제만 담아 커밋한다.
  다른 파일의 변경은 작업 트리에 그대로 남는다(미리 stage 해 둔 것은 unstage 된다. Leaf 는 stage 를 쓰지 않는다).
- 맞는 변경이 없으면 `nothing_to_commit`. `paths` 가 비면 `commit_all` 과 같다. author 규칙도 `commit_all` 과 같다.
- CLI `leaf commit -m 메시지 [경로...]` 가 쓴다.

## clone 진행·원격 확인 (`git::clone_with_progress`, `fetch`, `check_remote`) — 2026-12-06

- `clone_with_progress(url, dest, cred, &mut |p: CloneProgress| -> bool)`: `CloneProgress` 는 `Receiving{received_objects, total_objects, received_bytes}` → `Resolving{indexed_deltas, total_deltas}` → `Checkout{done, total}` (iOS `GitProgress` 와 같은 단계). JSON 은 `{"stage":"receiving", ...}`.
  콜백이 false 면 취소 → `ErrorKind::Denied`, 만들던 폴더는 libgit2 가 지운다. Checkout 단계는 중단할 수 없어 반환값을 무시한다. 콜백이 매우 자주 불리므로 화면 갱신은 호출 쪽에서 조절한다.
- `fetch(dir, cred)`: origin fetch 만(원격 추적 브랜치 갱신, 병합 없음). 에러는 Auth / Network / Git(404 등).
- `check_remote(url, cred) -> RemoteCheck{empty, default_branch}`: 저장소 없이 ls-remote 수준으로 접근 확인. `empty` 는 원격 HEAD 가 브랜치를 가리키지 않을 때(새 빈 저장소).
  (git2 0.20 의 `Remote::list()` 는 빈 저장소에서 abort 하므로 쓰지 않고 `default_branch()` 로 판단한다.)

## MCP 서버 (`mcp` 모듈, `leaf mcp`)

사용법과 도구 목록은 `cli/README.md`. 구조:

- `mcp::protocol` — JSON-RPC 2.0 메시지 생성(`request`/`notification`/`response`/`error_response`), `RpcError`, 버전 협상(`negotiate_version`), `Tool`, `ToolResult`. 방향에 의존하지 않아 나중에 만들 **MCP 클라이언트**(앱이 외부 MCP 서버를 플러그인으로 호출)도 그대로 쓴다(`from_json` 들은 클라이언트용).
- `mcp::server` — 전송과 무관한 `Server<P: ToolProvider>`: `handle_line(&str) -> Option<String>` 과 줄 단위 `serve(BufRead, Write)`. 도구 묶음은 `ToolProvider` 트레이트로 갈아 끼운다.
- `mcp::vault_tools::VaultTools` — 볼트 읽기 전용 도구. 호출마다 `refresh()`.
- `mcp::serve_stdio(vault)` — CLI 가 부르는 진입점.

설계 선택:
- **공식 SDK `rmcp` 를 쓰지 않고 serde_json 으로 직접 구현**했다. rmcp 는 tokio 비동기 런타임·schemars·매크로 등을 끌어와 정적 단일 바이너리가 커지고 빌드가 무거워지는데, 필요한 것은 동기 stdio 위의 initialize/ping/tools 세 가지뿐이다(약 300줄). serde_json 은 serde 와 함께 이미 workspace 에 있다. 클라이언트 단계에서 HTTP(Streamable HTTP)·OAuth·sampling 까지 필요해지면 그때 rmcp 로 갈아타는 것을 다시 검토한다.
- **core 에 둔 이유**: CLI 뿐 아니라 desktop 도 같은 서버를 띄울 수 있고(예: 앱이 연 볼트를 MCP 로 노출), 클라이언트가 프로토콜 타입을 재사용한다. 볼트 로직과 같은 크레이트라 도구가 core 내부 규칙(위키링크 해석 등)을 그대로 쓴다.
- 오류 구분: 없는 도구·없는 메서드·잘못된 params 모양·initialize 전 호출은 JSON-RPC error(-32602/-32601/-32600), 도구 실행 실패(없는 문서, 잘못된 인자 값, 볼트 밖 경로)는 `isError: true` 결과 — LLM 이 보고 고칠 수 있게.
- 보안: 문서는 스캔 인덱스(숨김 항목 제외)에서만 찾고, `..`·드라이브 문자·UNC 는 거부, 읽기 직전 canonicalize 해서 볼트 루트 안인지 확인한다(심볼릭 링크 탈출 차단).
- batch(JSON 배열)는 2025-06-18 사양에서 빠졌지만 옛 클라이언트를 위해 각각 처리해 배열로 답한다.

## git 서비스 연결 (`auth` 모듈) — 2026-12-04

설정에서 GitHub/GitLab 계정을 **연결**하고(브라우저 승인 또는 토큰), 그 계정의 저장소 목록에서 골라 clone 하는 기능.
앱의 "로그인"이 아니다: **연결이 하나도 없어도** 로컬 볼트 열기, 공개 저장소 clone, `Credentials` 직접 전달은 전과 똑같이 된다.
서버 없음: client secret 없이 되는 OAuth Device Authorization Grant(RFC 8628)만 쓴다.

### 타입 (모두 serde 직렬화, UniFFI 로 옮기기 쉬운 String/Option/enum/struct)

| 타입 | 내용 | 저장 위치 (앱 몫) |
|---|---|---|
| `ServiceKind` | `github` · `gitlab` · `bitbucket` · `other`(사내 git) | |
| `AuthMethod` | `oauth`(브라우저 승인) · `token`("토큰으로 연결") | |
| `Connection` | `id`, `service`, `host`, `login`, `display_name`, `avatar_url`, `method`, `git_username`, `client_id` | 일반 설정 (비밀 아님) |
| `TokenSet` | `access_token`, `refresh_token?`, `expires_at?`, `refresh_token_expires_at?` (unix 초) | **Keychain 등 보안 저장소**에 JSON 그대로 |
| `DeviceCode` | `user_code`, `verification_uri(_complete)`, `device_code`, `expires_at`, `interval` ... | 메모리 (진행 중에만) |
| `DevicePoll` | `pending` · `slow_down{interval}` · `authorized{tokens}` | |
| `RemoteRepo` | `full_name`, `owner`, `name`, `description`, `private`, `clone_url`, `default_branch`, `updated_at` | |
| `ConnectResult` | `connection` + `tokens` | |

- 연결 id = `<소문자 host>/<소문자 login>` (`connection_id`). 같은 계정을 다시 연결하면 같은 id 라 덮어쓴다. 같은 호스트에 계정 여러 개 가능.
- core 는 아무것도 저장하지 않는다. 토큰이 갱신되면 함수가 새 `TokenSet` 을 돌려주므로 호출자가 다시 저장한다.

### 함수 (`leaf_core::auth`, 모두 동기·블로킹 — 앱은 백그라운드 스레드에서)

| 함수 | 설명 |
|---|---|
| `start_device_flow(http, service, host?, client_id?) -> DeviceCode` | 승인 코드 발급. host 기본 = 서비스 기본 호스트, client_id 기본 = `default_client_id` |
| `poll_device_flow(http, &code) -> DevicePoll` | 한 번 묻기. 앱은 `interval` 초마다 부르고 `slow_down` 이면 간격을 바꾼다 |
| `wait_device_flow(http, &code, sleep) -> TokenSet` | 위 루프 (CLI 용). `sleep(초)` 가 false 를 돌려주면 취소(`denied`) |
| `complete_device_flow(http, &code, tokens) -> ConnectResult` | `/user` 를 읽어 `Connection` 완성 |
| `connect_with_token(http, service, host?, token, username?) -> ConnectResult` | "토큰으로 연결". GitHub/GitLab 은 API 로 확인, Bitbucket/Other 는 네트워크 없이 |
| `refresh_if_needed(http, &conn, &tokens, now) -> Option<TokenSet>` | 만료 60초 전부터 갱신. `Some` 이면 저장. 못 하면 `reconnect_required` |
| `list_repositories(http, &conn, &tokens) -> Vec<RemoteRepo>` | full_name 순, 중복 제거 |
| `credentials(&conn, &tokens) -> Credentials` | `git::clone/pull/push/sync` 에 그대로 |
| `clone_url(&conn, "owner/name" 또는 URL) -> String` | https clone 주소 |
| `connection_for_url(url, &conns, preferred?) -> Option<&Connection>` | 원격 URL 에 쓸 연결 (아래 규칙) |
| `git::repo_connection(dir)`, `git::set_repo_connection(dir, id?)` | 저장소에 고른 연결 id 기억 (`.git/config` 의 `leaf.connection`) |
| `default_client_id`, `supports_oauth`, `supports_repo_list`, `app_install_url`, `revoke_url`, `token_create_url`, `now_unix` | UI 안내용 |

HTTP 는 `auth::http::HttpClient` 트레이트(`send(&HttpRequest) -> HttpResponse`, 4xx 도 응답으로)로 주입한다. 기본 구현은 `DefaultHttp`(기능 `http`, 기본 켜짐).

### 저장소별 연결 고르기 (`connection_for_url`, 앱·CLI 공통)

1. 원격 URL 의 host 와 같은 연결만 후보. 후보가 없으면 None → **자격 증명 없이 진행**(공개 저장소는 그대로 된다).
2. `preferred`(저장소에 기억한 연결 id)가 후보에 있으면 그것.
3. URL owner(첫 세그먼트)가 계정 login 과 같은 연결 (대소문자 무시).
4. URL 의 사용자명(`https://alice@host/...`)이 login 과 같은 연결.
5. 후보 중 첫 번째 (목록 순서는 앱이 정함).

같은 호스트에 계정이 여럿이면 저장소를 등록할 때 고른 연결 id 를 `git::set_repo_connection` 으로 기억해 두고(또는 앱 설정에), 이후 `preferred` 로 넘긴다.

### 에러 (`ErrorKind` 추가분)

| kind | 뜻 | 앱 안내 |
|---|---|---|
| `not_configured` | client_id 없음, 앱에서 Device Flow 꺼짐, client_id 틀림 | "토큰으로 연결" 제안 |
| `unsupported` | 그 서비스에서 안 되는 기능 (Bitbucket 브라우저 승인, Other 저장소 목록) | 토큰 연결 / URL 로 추가 |
| `expired` | 승인 코드 만료 (보통 15분) | 다시 시작 |
| `denied` | 사용자가 거부 또는 취소 | |
| `reconnect_required` | 저장된 OAuth 토큰이 만료·취소되어 갱신 불가, OAuth 연결의 API 401 | "다시 연결" |

토큰 연결의 401 은 기존 `auth`(토큰 재입력). 연결 실패·5xx 는 `network`.

### 호스트별 규칙

**GitHub** (GitHub App, client_id 만):
- Device Flow: `POST https://github.com/login/device/code`(client_id) → `POST https://github.com/login/oauth/access_token`(client_id, device_code, grant_type). GitHub App 은 scope 가 없다(권한은 앱 설정).
- 폴링 오류: `authorization_pending`, `slow_down`(새 interval 포함), `expired_token`(문서 본문엔 `token_expired` 로도 적혀 둘 다 처리), `access_denied`, `device_flow_disabled`, `incorrect_client_credentials`.
- 토큰 만료: 앱 설정에서 "User-to-server token expiration" 을 **끄는 것을 전제**. 켜져 있어도 깨지지 않는다: 8시간 만료 + 6개월 refresh token 이 오고, Device Flow 로 받은 토큰은 **refresh 에 client_secret 이 필요 없다**(문서: "Required unless the user access token was generated using the device flow") → `refresh_if_needed` 가 갱신.
- 저장소 목록: GitHub App 사용자 토큰(`ghu_`)은 `GET /user/installations` → `GET /user/installations/{id}/repositories` (사용자 권한 ∩ 앱 설치 범위). **앱이 설치된 저장소만 보인다** → 목록이 비면 `app_install_url()`(`https://github.com/apps/<slug>/installations/new`)로 설치·저장소 추가를 안내. PAT 등 다른 토큰은 `GET /user/repos`. 페이지는 `Link: rel="next"` 를 따른다(100개씩, 최대 50쪽).
- API 기본 주소: github.com 은 `https://api.github.com`, 그 밖(GHES)은 `https://<host>/api/v3`.
- git 사용자명: 계정 login (토큰이 비밀번호 자리면 GitHub 는 사용자명을 보지 않는다).
- 연결 해제: secret 없이는 토큰 폐기 API 를 못 부르므로 로컬에서 지우고 `revoke_url`(`/settings/apps/authorizations`)을 안내.

**GitLab** (gitlab.com + self-managed):
- Device Flow: `POST https://<host>/oauth/authorize_device`(client_id, scope) → `POST https://<host>/oauth/token`. **GitLab 17.2 도입(기능 플래그), 17.3 기본 켜짐, 17.9 GA.** 그 전 서버는 "토큰으로 연결".
- scope: `read_api read_repository write_repository`.
- 애플리케이션은 **Confidential 체크 해제**(공개 클라이언트)로 등록. access token 2시간 + refresh token. refresh 는 `grant_type=refresh_token, refresh_token, client_id`(secret 없음, 공개 클라이언트 PKCE 예시와 같은 형태 — 실제 등록 후 확인 필요). 갱신하면 이전 refresh token 이 무효가 되므로 **새 TokenSet 을 즉시 저장**하고, 동시에 두 번 갱신하지 않게 한다.
- self-managed 는 서버마다 앱을 따로 등록해야 해서 상수 client_id 를 쓰지 않는다: `LEAF_GITLAB_CLIENT_ID` 또는 `client_id` 인자. 등록이 어려우면 "토큰으로 연결".
- 저장소 목록: `GET /api/v4/projects?membership=true&archived=false`. owner 는 그룹 경로 전체(`group/sub`).
- git 사용자명: OAuth 토큰은 `oauth2`, PAT 는 login.

**Bitbucket**: 지금은 "토큰으로 연결"만(API token, git 사용자명 기본 `x-bitbucket-api-token-auth`, `--user` 로 바꿀 수 있음). 저장소 목록 없음.
Bitbucket Cloud OAuth 는 Device Flow 가 없고, authorization code·refresh 에 client secret 이 필요하다. 이유와 근거는 팀 보고 참고.

**Other** (사내 git): 토큰 연결만, `host` 필수, 저장소 목록 없음 → URL 로 추가.

### client_id

`auth::GITHUB_CLIENT_ID`, `GITHUB_APP_SLUG`, `GITLAB_CLIENT_ID` 상수(지금은 빈 값 = 미설정). 환경변수 `LEAF_GITHUB_CLIENT_ID`, `LEAF_GITHUB_APP_SLUG`, `LEAF_GITLAB_CLIENT_ID` 가 우선한다.
client_id 는 공개 값이라 소스·바이너리에 들어가도 된다(secret 은 쓰지 않는다).

### HTTP 클라이언트 선택: `ureq` 3 + native-tls (`native-tls-no-default`, CA = OS 신뢰 저장소)

- 블로킹이라 tokio 런타임이 필요 없다. 호출은 몇 번뿐이고 core API 가 동기라 맞다 (desktop 은 `spawn_blocking`/스레드에서).
- TLS 를 libgit2 와 같은 스택으로 맞춘다: macOS Security.framework, Windows SChannel, Linux 는 이미 정적 포함된 OpenSSL(`openssl-sys` vendored 를 공유). 바이너리에 새 동적 의존이 생기지 않는다(`otool -L` 확인).
- CA 를 OS 저장소에서 읽어 사내 CA 를 쓰는 self-managed GitLab·프록시 환경에서도 git 과 똑같이 동작한다 (rustls + webpki-roots 는 이 경우 실패).
- reqwest 는 tokio·hyper 를 끌어와 무겁다. 확인: `cargo test -p leaf-core --test auth -- --ignored https_`.

### 앱에서 쓰는 법

- **desktop**: Tauri command 로 위 함수를 감싼다. 흐름: `start_device_flow` → 코드 표시 + `verification_uri` 열기 → 백그라운드에서 `poll_device_flow` 반복(취소 버튼) → `complete_device_flow` → `Connection` 은 앱 설정, `TokenSet` 은 OS 보안 저장소(`keyring` 크레이트 등). git 작업 전에는 `connection_for_url(remote, conns, repo_connection(dir))` → `refresh_if_needed`(Some 이면 저장) → `credentials`. 저장소 추가 화면: `list_repositories` → 선택 → `git::clone(clone_url, dest, credentials)` → `set_repo_connection`.
- **iOS**: 지금은 Swift 로 같은 규칙을 구현한다(엔드포인트·폴링 오류 처리·`connection_for_url` 순서·id 형식·`.git/config` 의 `leaf.connection` 키를 이 문서대로). 테스트 `core/tests/auth.rs` 의 응답 예시를 Swift 테스트에 그대로 쓰면 된다. 나중에 UniFFI 로 core 를 노출하면 `HttpClient` 를 콜백 인터페이스로 바꿔 URLSession 을 끼울 수 있다.
- CLI 구현(`cli/src/connect.rs`, `cli/src/store.rs`)이 같은 흐름의 참고 예다.
