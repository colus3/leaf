# design

아이콘 원본, 디자인 토큰, 화면 가이드. 공용 렌더러는 `shared/renderer/`. 담당: design 에이전트.

| 경로 | 내용 |
|---|---|
| `icon/leaf.svg` | 아이콘 원본 (1024 viewBox, 배경 없음) |
| `icon/export/` | 플랫폼별 아이콘 생성용 PNG. 아래 "아이콘" 참고 |
| `tokens/tokens.json` | 색·간격·반경·크기·글꼴 원본 (라이트/다크) |
| `tokens/tokens.css` | desktop용 CSS 변수 (`--leaf-*`). 생성물 |
| `tokens/LeafTokens.swift` | ios용 SwiftUI 상수 (`LeafColor`, `LeafSpace`, ...). 생성물 |
| `tokens/build.mjs` | `node design/tokens/build.mjs`로 위 두 생성물 재생성 |
| `ui-guide.md` | 화면 가이드 (사이드바, 문서 보기, 편집, 검색, 백링크, git 상태) |

## 아이콘

- `icon/export/leaf-1024.png` 투명 배경 1024. macOS/Windows(Tauri `tauri icon`)의 입력으로 쓴다.
- `icon/export/leaf-1024-opaque.png` 크림색(#F4F1E6) 불투명 1024. iOS 앱 아이콘(알파 불가)용.
- `icon/export/leaf-android-foreground-1024.png` + `leaf-android-background-1024.png` Android adaptive icon. 잎을 안전 영역(66%) 안에 넣은 버전.
- `leaf-512.png`, `leaf-256.png` 미리보기·문서·Linux용.
- 원본 SVG를 바꾸면 위 PNG를 `rsvg-convert`로 다시 만들고 각 플랫폼 담당에 알린다.

## 렌더러 설정 (window.LEAF)

`leaf.js`는 URL을 하드코딩하지 않는다. 앱이 HTML 껍데기에서 `window.LEAF`에 넣어 바꿀 수 있다.

| 키 | 기본값 | 용도 |
|---|---|---|
| `mode`, `source`, `language` | (기존 계약) | 렌더링 대상 |
| `wikilinkBase` | `leaf://wikilink/` | `[[링크]]`, `![[임베드]]`가 만드는 URL 접두어. 예: `http://leaf.localhost/wikilink/`, `/wikilink/` |
| `pages` | (없음) | 볼트 파일 상대경로 배열. 주면 없는 위키링크에 `a.wikilink.missing`을 붙인다 |
| `aliases` | (없음) | frontmatter `aliases` 문자열 배열(볼트 전체 합집합). 없는 링크 판정에서 `pages`와 함께 쓴다. 별칭은 접미사·확장자 변형 없이 NFC+소문자 그대로가 키 |
| `exists` | (없음) | `exists(name)` -> boolean 함수. `pages` 대신 사용 가능 |
| `appBase` | leaf.js가 로드된 디렉토리 | mermaid 같은 지연 로드 번들의 접두어 |
| `preview` | `false` | `true`면 미리보기 모드. 문서 안 `<script>`를 실행하지 않는다(제거). 나머지 HTML·링크 처리는 같다 |

`<html data-theme="light|dark">`를 주면 시스템 설정 대신 그 테마로 고정된다. 안 주면 `prefers-color-scheme`을 따른다.
기존 iOS 껍데기는 아무것도 안 바꿔도 그대로 동작한다.

## 미리보기 API (window.LeafRender)

편집기 옆 미리보기가 페이지를 다시 로드하지 않고 렌더링만 갱신할 때 쓴다. 일반 보기에서도 존재하고 동작한다.
껍데기는 일반 보기와 같고 `window.LEAF.preview = true`만 더 넣는다.

| API | 설명 |
|---|---|
| `LeafRender.update(source)` | `#leaf-doc`을 현재 모드로 다시 렌더한다. 스크롤 위치 유지. frontmatter·callout·헤딩 id·없는 위키링크·KaTeX·하이라이트 모두 적용. Mermaid는 마지막 update 후 400ms에 그리고, 이미 그린 다이어그램(같은 원문)은 캐시로 바로 채운다 |
| `LeafRender.scrollToLine(line)` | 원문 줄 번호(0부터, frontmatter 포함) 블록으로 즉시 스크롤. 그 줄에서 시작하는 블록이 없으면 이전의 가장 가까운 블록. frontmatter·첫 블록이면 맨 위 |
| `LeafRender.setPages(pages, aliases?)` | 없는 위키링크 판정 목록(`LEAF.pages`, `LEAF.aliases`와 같은 형식)을 바꾸고 현재 문서에 바로 다시 적용 |
| `LeafRender.ready` | 렌더러 준비가 끝나면 `true` |

준비 알림: 첫 렌더 뒤 `window.webkit.messageHandlers.leafPreviewReady`가 있으면 `postMessage(true)`, 그리고 `document`에 `leaf-ready` 이벤트를 보낸다.

줄 매핑: 블록 요소(문단·헤딩·목록·항목·표·인용/callout·코드 `<pre>`·mermaid)에 `data-source-line="<원문 줄>"`이 붙는다.
frontmatter 표는 `0`. 최상위 HTML 블록 앞에는 숨은 표식 `<leaf-line hidden data-source-line>`이 들어간다.
markdown-it 인스턴스와 위키링크 조회 집합은 한 번 만들어 재사용한다(입력마다 렌더하므로).

## 내보내기·인쇄 API (window.LeafRender)

문서 하나를 HTML 파일이나 PDF(인쇄)로 내보낼 때 쓴다. 일반 보기·미리보기 모두에서 동작한다. md 내보내기는 원문을 그대로 저장하면 되므로 렌더러가 관여하지 않는다.

| API | 설명 |
|---|---|
| `LeafRender.exportHTML(options?: {title?})` → `Promise<string>` | 지금 문서(`LEAF.source`, markdown·code 모드)를 **네트워크 없이 열리는 HTML 파일 하나**로 만든다. 아래 규칙 참고 |
| `LeafRender.print()` → `Promise` | 지연 렌더(Mermaid 디바운스·로딩, 글꼴, 이미지 최대 5초)가 끝난 뒤 `window.print()`. 다크 화면이면 Mermaid를 밝은 테마로 바꿔 그렸다가 `afterprint`에서 되돌린다 |
| `LeafRender.preparePrint()` → `Promise` | `print()`에서 `window.print()`만 뺀 것. 앱이 웹뷰 네이티브 인쇄(WKWebView `printOperation`, Tauri `print()` 등)를 쓸 때 먼저 await 한다 |
| `LeafRender.finishPrint()` | `preparePrint()`로 바꾼 Mermaid를 되돌린다. 네이티브 인쇄가 끝나면 부른다(`afterprint`가 오지 않는 환경 대비) |

exportHTML 규칙:
- 원문을 별도(inert) 문서에 다시 렌더해서 만든다. 화면 DOM을 복사하지 않는 이유: 문서 스크립트가 이미 바꾼 결과가 내보낸 파일에서 또 실행되지 않게, 미리보기가 지운 스크립트도 되살리기 위해.
- 스타일은 `<style>`로 인라인한다. 순서는 앱 껍데기와 같이 KaTeX → highlight.js → `leaf.css`.
  - KaTeX CSS는 수식이 있을 때만 넣는다. 글꼴은 화면에서 실제로 로드된 것(`document.fonts`)의 woff2만 data: URL로 넣는다(모르면 전부).
  - highlight.js는 코드 블록이 있을 때만: `github.css` + `@media screen and (prefers-color-scheme: dark)`로 감싼 `github-dark.css`.
  - `data-theme`은 넣지 않는다. 내보낸 파일은 보는 사람의 시스템 라이트/다크를 따른다.
- Mermaid는 라이트(`default`)·다크 테마 SVG 두 벌(`span.leaf-mermaid-light` / `span.leaf-mermaid-dark`)을 넣고 CSS가 고른다. 인쇄는 라이트.
  SVG 안의 id(화살표 marker 등)는 SVG마다 접두어를 붙여 겹치지 않게 한다.
- 내부 URL = `leaf:`·`file:` 스킴, `wikilinkBase`로 시작, 앱과 같은 origin(`/vault/`, `/wikilink/`, 상대경로 포함).
  - `img[src]`(SVG 포함)가 내부 URL이면 `fetch`해서 data: URL로 바꾼다(`srcset`은 지움). 실패하면 원래 src를 둔다.
  - `<a>`가 내부 URL이면 `<span>`으로 바꾼다(href·target 등 링크 속성만 빼고 class 등은 유지). `a.wikilink` → `span.wikilink`, 그 밖은 `span.leaf-link`.
    같은 문서를 가리키면 `#앵커`로 남긴다. `#앵커`·http(s)·mailto 등은 그대로.
  - 문서 HTML의 `<script src>`·`<link rel=stylesheet>`가 내부 URL이면 내용을 인라인한다(실패하면 그대로).
- 지우는 것: `leaf-line`, `data-source-line`, `data-page`, `data-processed`, `a.wikilink`의 `missing`. Leaf 자체 스크립트(vendor, leaf.js, bridge)는 넣지 않는다. 문서 안 `<script>`는 원문 그대로 유지(파일을 열면 실행된다).
- `<title>` = `options.title` → 첫 h1 → `Leaf 문서`. `<meta charset>`, viewport, `color-scheme`, `<meta name="generator" content="Leaf">`.
- 크기 예: `shared/samples/llm-wiki` `wiki/Syntax.md` 약 150KB(KaTeX CSS+글꼴 3개 ≈ 80KB, Mermaid 두 벌 ≈ 42KB), `Transformer.md` 약 123KB.

필요한 것: `fetch`로 `appBase`·볼트 URL을 읽을 수 있어야 한다. 페이지와 출처가 다르면(iOS `leaf://vault` ↔ `leaf://app`) 응답에 `Access-Control-Allow-Origin`이 있어야 한다(iOS 스킴 핸들러는 이미 `*`).
`fetch`가 안 되면 CSS는 로드된 스타일시트의 규칙으로 대신하지만 글꼴·이미지는 원래 URL로 남는다.

인쇄 CSS(`leaf.css`의 `@media print`): 다크 설정과 상관없이 밝은 색, `@page` 여백 16/15/18mm, 본문 10.5pt, 화면 여백·최대 폭 제거,
헤딩 뒤 페이지 나눔 피함, 코드·표 행·이미지·callout·수식·Mermaid는 페이지 사이에서 잘리지 않게(`break-inside: avoid`),
코드는 줄바꿈(`pre-wrap`), 가로 스크롤하던 표·수식은 펼침, 링크는 accent 색 + 밑줄, 배경색 인쇄(`print-color-adjust: exact`).

앱 껍데기 권장: highlight.js 테마 `<link>`의 media를 `github.css` → `print, (prefers-color-scheme: light)`,
`github-dark.css` → `screen and (prefers-color-scheme: dark)`로 두면 다크 화면에서 인쇄해도 코드 색이 밝은 테마로 나온다.
