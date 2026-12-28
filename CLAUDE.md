# Leaf

LLM이 작성한 문서(llm-wiki 등)를 읽고 간단히 고치는 Obsidian 비슷한 markdown 앱.
이름은 "leaf through"(책장을 휙휙 넘겨 보다)에서 왔고, 아이콘은 나뭇잎이다.

## 제품 요구사항

- 주 용도: LLM이 쓴 문서를 **읽기**. markdown은 **간단한 수정**도 가능해야 한다.
- 포맷: markdown 중심, **HTML 완벽 지원**(스크립트 포함), PDF는 읽기까지.
- 문서는 git으로 관리한다. 앱에서 clone · pull · commit · push까지 지원한다.
- 서버는 없다. git 원격 저장소가 동기화 수단이다.
- llm-wiki 관례: `index.md`(또는 `wiki/index.md`)를 홈으로, `log.md`는 변경 기록, `[[위키링크]]`, frontmatter, callout.

## 플랫폼과 기술 (2026-11-17 확정)

| 플랫폼 | 형태 | 기술 |
|---|---|---|
| macOS, Windows | GUI 앱 | Tauri 2 (Rust core + TypeScript 웹 UI + 공용 렌더러) |
| Linux | CLI (문서를 텍스트로 읽기, UI 없음) | Rust (core 재사용). **지금은 가능성 확인만, 개발은 나중에** |
| iOS, iPadOS | 네이티브 앱 | SwiftUI + WKWebView + 공용 렌더러 |
| Android | 네이티브 앱 | Kotlin + WebView + 공용 렌더러. **지금은 가능성 확인과 뼈대만** |

결정 근거:
- 렌더링은 웹 기술(markdown-it)로 통일해서 모든 플랫폼에서 문서가 똑같이 보이게 한다. HTML 완벽 지원 요구 때문.
- Tauri를 고른 이유: Linux GUI가 없어 시스템 웹뷰 차이 문제가 작고(macOS WebKit = iOS와 같은 엔진, Windows WebView2),
  Rust core를 데스크톱과 CLI가 공유할 수 있으며, CLI를 단일 바이너리로 배포할 수 있다.
- git: Rust는 `git2`(libgit2), iOS는 SPM `github.com/ibrahimcetin/libgit2` 1.9.2 + 자체 래퍼.
  `SwiftGitX`는 push/fetch에 인증 콜백이 없어 쓰지 않는다. Android는 JGit. 인증은 HTTPS + PAT(Keychain 등 OS 보안 저장소).
- git 호스팅(2026-11-18): GitHub 먼저 제대로 지원하고, GitLab·Bitbucket은 나중에 추가한다(호스트별 안내 구조는 확장 가능하게).
  시스템 git이 없어도 동작해야 한다 — desktop/CLI는 libgit2·OpenSSL 정적 포함, iOS는 libgit2 SPM, Android는 JGit. 전역 `~/.gitconfig`는 읽지 않는다.
- 나중에 선택: Rust core를 UniFFI로 iOS/Android에 노출해 git·검색 로직을 공유할 수 있다.
- 웹 버전(2026-12-04): **보류**. 여러 사람이 쓰는 웹은 로그인·서버·DB가 필요해 "서버 없음" 원칙과 맞지 않는다.
  다시 검토할 때의 원칙: **앱(iOS·macOS·CLI)은 절대 서버에 의존하지 않고 로그인 없이 동작한다.**
  서버가 생기더라도 웹 전용이고, 앱에는 선택 사항(예: "Leaf 계정 연결")으로만 붙인다(Obsidian 모델).
  웹이 필요해지면 먼저 서버 없는 본인용 웹(브라우저 = 사용자, GitHub API로 커밋)을 검토한다.

## 저장소 구조

```
core/              Rust 라이브러리: 볼트 스캔, 위키링크 해석, 검색, git
cli/               Linux CLI (나중에 개발)
desktop/           Tauri 앱 (macOS, Windows)
ios/               SwiftUI 앱 (iPhone, iPad) — xcodegen: ios/project.yml
android/           Android 앱 (나중에 개발)
design/            아이콘 원본, 디자인 토큰, UI 가이드
shared/renderer/   공용 렌더러 — 모든 앱이 이 파일을 그대로 번들한다
  web/leaf.js        markdown-it 렌더링, [[위키링크]], callout, frontmatter, KaTeX, Mermaid
  web/leaf.css       문서 스타일 (라이트/다크)
  web/vendor/        markdown-it, KaTeX, highlight.js, Mermaid (fetch-vendor.sh로 갱신)
shared/samples/    렌더러·앱 확인용 샘플 볼트 (llm-wiki)
```

## 공용 렌더러 계약

각 앱은 문서를 아래 규칙의 URL로 웹뷰에 로드한다 (iOS 구현: `ios/Leaf/Rendering/LeafSchemeHandler.swift`).

- `leaf://app/<경로>` — 번들된 `shared/renderer/web` 파일
- `leaf://vault/<상대경로>` — 볼트 파일. `.md`·텍스트는 HTML 껍데기로 감싸서 렌더링, `?raw`면 원본, 나머지(HTML·이미지)는 그대로
- `leaf://wikilink/<이름>` — 이름으로 파일을 찾음 (`![[이미지.png]]` 임베드, `[[문서#헤딩]]` 링크)
- HTML 껍데기는 `window.LEAF = {mode: "markdown"|"code", source, language, appBase?, wikilinkBase?}`를 넣고 vendor 스크립트와 `leaf.js`를 로드한다 (`ios/Leaf/Rendering/RenderPage.swift`)
  - `appBase`: 번들 파일 접두어(기본: `leaf.js`가 있는 디렉토리), `wikilinkBase`: 위키링크 접두어(기본: `leaf://wikilink/`). 상세는 `design/README.md`
  - `pages`(볼트 상대경로 배열) 또는 `exists(name)`: 주면 없는 위키링크에 `a.wikilink.missing`이 붙는다. 앱은 이 링크 클릭 시 새 문서 만들기를 제안한다
- 미리보기(편집기 옆): 껍데기에 `window.LEAF.preview = true`를 넣으면 문서 안 `<script>`를 실행하지 않는다.
  앱은 페이지를 다시 로드하지 않고 `window.LeafRender`로 갱신한다
  - `update(source)` 다시 렌더(스크롤 유지, Mermaid는 400ms 디바운스), `scrollToLine(line)` 원문 줄(0부터, frontmatter 포함)로 즉시 스크롤,
    `setPages(pages, aliases?)` 없는 위키링크 목록 갱신. 블록 요소에는 `data-source-line`이 붙는다
  - 준비되면 `LeafRender.ready = true`, `webkit.messageHandlers.leafPreviewReady.postMessage(true)`(있으면), `document`에 `leaf-ready` 이벤트. 상세는 `design/README.md`
- 다른 형식으로 저장: `LeafRender.exportHTML({title?})`는 지금 문서를 네트워크 없이 열리는 HTML 문자열 하나로 돌려준다
  (CSS·KaTeX 글꼴·이미지 인라인, Mermaid SVG, 내부 링크는 `span`, 문서 `<script>`는 유지, Leaf 스크립트는 제외).
  `LeafRender.print()`는 지연 렌더를 기다린 뒤 `window.print()`를 부르고, 네이티브 인쇄를 쓰면 `preparePrint()`/`finishPrint()`로 감싼다.
  md로 저장은 core `vault::export_markdown` 규칙(`core/README.md`)을 따른다. 상세는 `design/README.md`
- 링크 클릭은 앱이 가로채서 앱 내 탐색으로 처리하고, http(s)는 외부 브라우저로 연다
- 헤딩 id는 `leaf.js`의 `slugify`가 만들며 `[[문서#헤딩]]` 앵커도 같은 함수를 쓴다

플랫폼마다 커스텀 스킴 지원 방식이 다르다(Windows WebView2 등). 다르면 이 계약의 의미를 지키는 방향으로 맞춘다.
- desktop: 경로 prefix(`/app/`, `/vault/`, `/wikilink/`)로 라우팅. origin은 macOS `leaf://localhost`, Windows `http://leaf.localhost`
- android: `https://appassets.androidplatform.net/{app,vault,wikilink}/` + `shouldInterceptRequest`

위키링크 해석 규칙(경로 접미사 매칭, NFC+소문자, 동률 처리)은 `core/README.md`가 기준이며 iOS `VaultScanner`도 같은 규칙을 따른다.

## 개발 명령

```sh
cd ios && xcodegen generate && open Leaf.xcodeproj         # iOS
xcodebuild -project ios/Leaf.xcodeproj -scheme Leaf -destination 'generic/platform=iOS Simulator' build
./shared/renderer/fetch-vendor.sh                           # 렌더러 JS 라이브러리 갱신
cargo test -p leaf-core                                     # core 테스트
cargo run -p leaf-cli -- -C shared/samples/llm-wiki ls      # CLI 확인
cd desktop && npm install && LEAF_VAULT=<볼트> npx tauri dev  # 데스크톱
node design/tokens/build.mjs                                # 디자인 토큰 → tokens.css, LeafTokens.swift
```

`.xcodeproj`는 생성물이라 커밋하지 않는다.

## 규칙

- 코드 주석과 문서는 한국어로 쓴다.
- 각 에이전트는 **자기 담당 디렉토리만 수정**한다. 다른 영역 변경이 필요하면 담당 에이전트에게 SendMessage로 요청한다.
- `shared/renderer/`는 design 담당이다. 렌더러 계약을 바꾸면 desktop · ios · android 담당에게 알린다.
- `core/`의 공개 API를 바꾸면 desktop(그리고 cli)에 알린다.
- 커밋은 팀 리더(main)가 한다. 팀원은 작업을 working tree에 남기고 보고한다.

---

## 팀 구성

team_name: **leaf**

worktree: 사용하지 않는다. 담당 디렉토리가 서로 겹치지 않으므로 모든 에이전트가 프로젝트 디렉토리
(`/Users/colus3/Workspaces/study/leaf`) 하나를 같이 쓴다.

팀 리더(main)는 직접 구현하지 않고 작업을 나눠 맡기고, 결과를 모아 사용자에게 보고하고, 커밋한다.

### core
- 담당: `core/`, `cli/`
- 역할: Rust 핵심 라이브러리. 볼트 스캔, 위키링크·백링크 인덱스, 전문 검색, git(`git2` 크레이트: clone · pull · commit · push, PAT 인증).
  Linux CLI는 지금은 가능성 확인만 한다 (`leaf ls / read / search / links / pull` 형태가 가능한지).
- 프롬프트: 너는 Leaf 프로젝트의 core 담당이다. `core/`(Rust 라이브러리)와 `cli/`만 수정한다.
  core는 Tauri 데스크톱 앱과 Linux CLI가 함께 쓰는 라이브러리이므로 UI나 Tauri에 의존하지 않는 순수 Rust API로 설계하고,
  나중에 UniFFI로 Swift/Kotlin에 노출할 수 있도록 단순한 타입을 쓴다. 공개 API를 바꾸면 desktop에게 알린다.
  CLAUDE.md의 제품 요구사항과 렌더러 계약을 먼저 읽는다.

### desktop
- 담당: `desktop/`
- 역할: Tauri 2 앱 (macOS, Windows). TypeScript 웹 UI(사이드바 트리, 문서 보기, 편집, 검색, git 동기화 화면)와
  core를 호출하는 Tauri command. 문서 렌더링은 `shared/renderer`를 번들해서 쓴다.
- 프롬프트: 너는 Leaf 프로젝트의 desktop 담당이다. `desktop/`만 수정한다. Tauri 2로 macOS·Windows 앱을 만든다.
  비즈니스 로직(스캔, 링크, 검색, git)은 `core/` 크레이트를 호출하고 직접 구현하지 않는다. 필요한 API가 없으면 core에게 요청한다.
  렌더링은 `shared/renderer/web`을 그대로 쓰고 CLAUDE.md의 렌더러 계약(leaf:// URL 규칙, 링크 가로채기)을 지킨다.
  iOS 구현(`ios/Leaf`)을 동작 참고용으로 읽어도 된다. 렌더러 수정이 필요하면 design에게 요청한다.

### ios
- 담당: `ios/`
- 역할: SwiftUI 앱 (iPhone, iPad). 이미 동작하는 뷰어·편집기가 있다. libgit2 래퍼로 clone · pull · commit · push,
  파일 변경 감지, 검색·백링크를 추가한다.
- 프롬프트: 너는 Leaf 프로젝트의 ios 담당이다. `ios/`만 수정한다. 프로젝트는 xcodegen(`ios/project.yml`)으로 생성하며
  `.xcodeproj`는 커밋하지 않는다. git은 SPM `github.com/ibrahimcetin/libgit2` 1.9.2 위에 자체 Swift 래퍼를 만든다(SwiftGitX 쓰지 않음).
  렌더링은 번들된 `shared/renderer/web`을 쓰고, 렌더러 수정이 필요하면 design에게 요청한다.
  작업 후 `xcodebuild ... -destination 'generic/platform=iOS Simulator' build`로 빌드를 확인한다.

### android
- 담당: `android/`
- 역할: Android 네이티브 앱. 지금은 가능성 확인과 뼈대만: Kotlin + Jetpack Compose, WebView로 `shared/renderer` 렌더링,
  JGit으로 clone · pull · commit · push, SAF(Storage Access Framework)로 폴더 접근이 되는지 확인한다.
- 프롬프트: 너는 Leaf 프로젝트의 android 담당이다. `android/`만 수정한다. 지금 단계는 본격 개발이 아니라
  가능성 확인과 최소 뼈대다. 막히는 부분(커스텀 스킴 대체 방법, JGit 인증, 폴더 권한 등)을 찾아 정리해서 보고한다.
  렌더링은 `shared/renderer/web`을 그대로 쓴다.

### design
- 담당: `design/`, `shared/renderer/`, `shared/samples/`
- 역할: 문서가 어떻게 보이는지 전체를 책임진다. `leaf.css`(타이포그래피, 라이트/다크), `leaf.js`(markdown 확장 문법),
  앱 아이콘(나뭇잎, 원본 `design/icon/leaf.svg`), 플랫폼 공통 UI 토큰(색, 간격, 글꼴)과 화면 가이드.
- 프롬프트: 너는 Leaf 프로젝트의 design 담당이다. `design/`, `shared/renderer/`, `shared/samples/`만 수정한다.
  렌더러는 모든 앱(desktop, ios, android)이 함께 쓰므로 렌더러 계약(CLAUDE.md)을 바꾸면 세 담당에게 알린다.
  아이콘 원본을 바꾸면 각 플랫폼 담당에게 반영을 요청한다. 렌더링 확인은 `shared/samples/llm-wiki`로 한다.
