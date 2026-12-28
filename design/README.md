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
