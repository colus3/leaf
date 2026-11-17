# Leaf 🍃

LLM이 쓴 문서(llm-wiki 등)를 "leaf through" 하듯 읽고, 간단히 고치는 markdown 앱.

| 플랫폼 | 형태 | 디렉토리 |
|---|---|---|
| macOS, Windows | Tauri 앱 | `desktop/` |
| iOS, iPadOS | SwiftUI 앱 | `ios/` |
| Android | 네이티브 앱 (예정) | `android/` |
| Linux | CLI (예정) | `cli/` |

공통: Rust 핵심 라이브러리 `core/`, 공용 렌더러 `shared/renderer/`, 디자인 `design/`.
자세한 구조와 결정 사항은 [CLAUDE.md](CLAUDE.md) 참고.

## 현재 상태

- ✅ iOS/iPadOS: 폴더 열기, 파일 트리, md/HTML/PDF/이미지/코드 보기, 위키링크, markdown·텍스트 간단 편집(자동 저장)
- ✅ 공용 렌더러: frontmatter, `[[위키링크]]`, callout, KaTeX, Mermaid, 코드 하이라이트, 각주, 체크리스트
- ⏳ core(Rust), desktop(Tauri), git 연동, 검색·백링크
- 🔍 Android, Linux CLI: 가능성 확인 단계

## 빌드 (iOS)

```sh
cd ios && xcodegen generate && open Leaf.xcodeproj
```
