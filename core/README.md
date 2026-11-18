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
