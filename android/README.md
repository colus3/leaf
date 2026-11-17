# android

Android 네이티브 앱. 지금은 가능성 확인과 뼈대 단계. 담당: android 에이전트.

## 상태
- 뼈대: Kotlin 2.0 + Compose(Material3), AGP 8.7.3, Gradle 8.9 wrapper, minSdk 26, compileSdk 35.
- **빌드 미검증**: 이 머신에 Android SDK가 없어 `./gradlew assembleDebug`가 "SDK location not found"에서 멈춘다. Gradle 설정 단계(플러그인 해석)는 통과했다. 코드는 컴파일해 보지 못했다. SDK 설치 후 `ANDROID_HOME` 지정하고 다시 빌드해야 한다.
- 렌더러(`shared/renderer/web`)와 샘플(`shared/samples/llm-wiki`)은 빌드 시 `app/src/main/assets/`로 복사한다(원본 수정 없음, 복사본은 gitignore).

## 구성
- `LeafWebClient.kt` 렌더러 계약 구현(`shouldInterceptRequest`), `RenderPage.kt` HTML 껍데기, `GitOps.kt` JGit, `Saf.kt` SAF 가져오기, `MainActivity.kt` 최소 UI.

## 된다 / 막힌다 / 대안

### 1. 커스텀 스킴 (렌더러 계약)
- 된다(설계상): 문서 페이지는 `https://appassets.androidplatform.net/{app,vault,wikilink}/…`로 로드하고 `shouldInterceptRequest`에서 계약 의미대로 응답한다. https 가상 호스트라 상대 경로, fetch, 보안 컨텍스트가 정상 동작한다.
- design이 추가한 `window.LEAF.wikilinkBase/appBase`를 껍데기가 https 접두어로 넣는다. mermaid 지연 로드는 leaf.js가 `APP_BASE`(= `window.LEAF.appBase`)를 쓰므로(design 확인) 별도 처리가 필요 없다.
- 막힘 가능: `leaf://` 하위 리소스(img, script)는 `shouldInterceptRequest`가 불리는 것으로 알려져 있으나 fetch/XHR은 비표준 스킴에서 막힌다. 그래서 https 가상 호스트 방식을 기본으로 했다. `leaf://` 링크 클릭은 `shouldOverrideUrlLoading`에서 https로 변환한다.
- `WebViewAssetLoader`는 /app 정적 파일에는 충분하지만 vault의 md 래핑·위키링크 검색이 필요해 직접 가로챘다.
- 미검증: 실제 렌더링(SDK 없음).

### 2. JGit (HTTPS + PAT)
- 된다: `org.eclipse.jgit:6.10.0` 순수 Java. clone/pull/add/commit/push, `UsernamePasswordCredentialsProvider`(GitHub는 사용자명 아무 값 + PAT). Android에서 널리 쓰인다.
- 주의: JGit 7.x는 Java 17 필요·최신 API 레벨 권장이라 minSdk 26 + 6.10을 택했다. slf4j는 nop으로 대체. META-INF 중복 파일은 packaging excludes로 처리. 큰 저장소는 메모리/속도가 느리고, 심볼릭 링크·파일 모드·`.gitattributes` 일부는 제한적이다. SSH는 쓰지 않는다(요구사항 외).
- PAT 저장은 아직 없다: EncryptedSharedPreferences 또는 Android Keystore 사용 예정(지금은 메모리 입력).
- 미검증: 실제 네트워크 동작.

### 3. SAF 폴더
- 막힌다: SAF 트리는 `content://` Uri라 `java.io.File`이 필요한 JGit에 직접 쓸 수 없다. `.git` 디렉토리를 SAF로 다루면 매우 느리고 lock/rename이 불안정하다.
- 대안(채택): 볼트는 앱 내부 저장소(`filesDir/vault`)에 clone한다. 이것이 현실적이다. SAF는 외부 폴더 "가져오기"(`Saf.importTree`)용으로만 둔다. 내보내기/양방향 동기화는 필요하면 별도 설계. 앱 삭제 시 볼트가 사라지므로 push가 백업 수단이다(서버 없는 모델과 일치).
- 또 다른 대안: 외부 저장소 직접 접근(MANAGE_EXTERNAL_STORAGE)은 Play 정책상 비권장.

## 다음 단계 제안
1. SDK 설치 후 빌드·실행으로 렌더링과 mermaid 확인.
2. core(Rust)를 UniFFI로 쓸지 JGit 유지할지 결정(검색·위키링크 해석 공유 가치 vs. NDK 부담).
