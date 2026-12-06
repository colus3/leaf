#!/usr/bin/env bash
# Linux CLI Release 빌드: leaf 바이너리 tar.gz. 데스크톱 GUI 는 Linux 에서 만들지 않는다.
# GitHub Actions(.github/workflows/release.yml)의 Linux job 과 로컬(Linux, Docker 등)이 똑같이 쓴다.
#
#   ./scripts/release-linux.sh            # 결과: target/release-linux/
#   OUT_DIR=/tmp/out ./scripts/release-linux.sh
#   LEAF_ROOT=/path/to/src ./scripts/release-linux.sh   # 다른 체크아웃(예: 예전 태그)의 소스를 빌드
#
# 결과 파일 (아키텍처는 실행한 머신을 따른다: x86_64 또는 aarch64):
#   leaf-<버전>-linux-<아키텍처>.tar.gz   CLI (leaf, README.txt)
#
# 체크섬(SHA256SUMS.txt)은 여러 플랫폼 파일을 모은 뒤 Release job 이 한 번에 만든다.
#
# 의존성: 시스템 git·libgit2·OpenSSL·libdbus 없이 돌도록 모두 정적 포함한다.
#   - git2: vendored-libgit2 + vendored-openssl (core/Cargo.toml). ureq native-tls 도 같은 openssl-sys 를 쓴다.
#   - keyring: sync-secret-service + vendored (libdbus 를 소스에서 빌드해 정적 링크).
#   빌드 머신에는 C 컴파일러, make, perl 만 있으면 된다 (vendored OpenSSL 빌드용).
set -euo pipefail

ROOT="${LEAF_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT/target/release-linux}"

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "Linux 에서만 빌드할 수 있다." >&2
  exit 1
fi

case "$(uname -m)" in
  x86_64 | amd64) ARCH=x86_64 ;;
  aarch64 | arm64) ARCH=aarch64 ;;
  *) echo "지원하지 않는 아키텍처: $(uname -m)" >&2; exit 1 ;;
esac
TARGET="${ARCH}-unknown-linux-gnu"

cd "$ROOT"

# ---- 버전: Cargo workspace 버전 (CLI 는 tauri.conf.json 을 보지 않는다)
VERSION="$(sed -n '/^\[workspace.package\]/,/^\[/{s/^version *= *"\(.*\)"/\1/p;}' Cargo.toml | head -1)"
[[ -n "$VERSION" ]] || { echo "Cargo.toml 에서 버전을 찾지 못함" >&2; exit 1; }
if [[ -n "${RELEASE_TAG:-}" && "${RELEASE_TAG#v}" != "$VERSION" ]]; then
  echo "태그 $RELEASE_TAG 와 버전 $VERSION 이 다르다." >&2
  exit 1
fi

echo "==> leaf $VERSION ($TARGET)"
rustup target add "$TARGET" >/dev/null 2>&1 || true
mkdir -p "$OUT_DIR"
rm -f "$OUT_DIR"/leaf-*-linux-*.tar.gz

# ---- 1. 빌드
# zlib도 정적 포함 (러너에 libz 개발 패키지가 있으면 libz-sys가 시스템 것을 동적 링크한다)
LIBZ_SYS_STATIC=1 cargo build --release --locked -p leaf-cli --target "$TARGET"
BIN="${CARGO_TARGET_DIR:-$ROOT/target}/$TARGET/release/leaf"
[[ -x "$BIN" ]] || { echo "바이너리가 없다: $BIN" >&2; exit 1; }

# ---- 2. 동적 링크 점검: glibc 계열 말고 다른 공유 라이브러리를 요구하면 안 된다
echo "==> 동적 링크"
ldd "$BIN" || true
if ldd "$BIN" | grep -Ei 'libssl|libcrypto|libgit2|libdbus|libssh|libz\.|libsystemd'; then
  echo "정적 포함돼야 할 라이브러리가 동적 링크됐다 (위 목록)." >&2
  exit 1
fi
echo "필요한 glibc 심볼 버전 (가장 높은 것):"
objdump -T "$BIN" 2>/dev/null | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1 || true

# ---- 3. smoke test: 보안 저장소·D-Bus 없이, 샘플 볼트로
echo "==> smoke test"
SMOKE="$(mktemp -d)"
trap 'rm -rf "$SMOKE"' EXIT
export LEAF_CONFIG_DIR="$SMOKE/config"
SAMPLE="$ROOT/shared/samples/llm-wiki"
"$BIN" --version || true   # 예전 태그(0.3.0)는 --version 이 없다
"$BIN" -C "$SAMPLE" ls >"$SMOKE/ls.txt"
grep -q 'index.md' "$SMOKE/ls.txt" || { cat "$SMOKE/ls.txt"; echo "ls 결과에 index.md 가 없다" >&2; exit 1; }
"$BIN" -C "$SAMPLE" read index >/dev/null
"$BIN" -C "$SAMPLE" search wiki >/dev/null
# 헤드리스(D-Bus 세션 버스·secret-service 없음)에서 토큰이 tokens.json(600)으로 넘어가는지 확인.
# 네트워크 없이 되는 사내 git 토큰 연결을 쓴다. LEAF_TOKEN_STORE 는 일부러 비운다.
env -u DBUS_SESSION_BUS_ADDRESS -u LEAF_TOKEN_STORE -u LEAF_GIT_TOKEN \
  "$BIN" connect git --host git.smoke.example --user smoke <<<"smoke-token" >/dev/null
grep -q smoke-token "$LEAF_CONFIG_DIR/tokens.json" || { echo "토큰이 파일로 넘어가지 않았다" >&2; exit 1; }
[[ "$(stat -c %a "$LEAF_CONFIG_DIR/tokens.json")" == 600 ]] || { echo "tokens.json 권한이 600 이 아니다" >&2; exit 1; }
"$BIN" disconnect smoke >/dev/null
[[ ! -e "$LEAF_CONFIG_DIR/tokens.json" ]] || { echo "연결 해제 후 tokens.json 이 남았다" >&2; exit 1; }
# HTTPS clone: 정적 OpenSSL 이 시스템 CA 인증서를 찾는지 확인 (네트워크가 없으면 건너뛴다)
if [[ "${LEAF_SMOKE_NETWORK:-1}" == "1" ]]; then
  "$BIN" repo add https://github.com/octocat/Hello-World.git "$SMOKE/hello" >/dev/null
  [[ -f "$SMOKE/hello/README" ]] || { echo "HTTPS clone 결과가 이상하다" >&2; exit 1; }
fi
echo "smoke test 통과"

# ---- 4. 묶기
PKG="leaf-${VERSION}-linux-${ARCH}"
STAGE="$SMOKE/stage"
mkdir -p "$STAGE/$PKG"
cp "$BIN" "$STAGE/$PKG/leaf"
strip "$STAGE/$PKG/leaf" 2>/dev/null || true
cat > "$STAGE/$PKG/README.txt" <<README
leaf ${VERSION} — Leaf CLI (Linux ${ARCH})

볼트(markdown 문서 폴더)를 터미널에서 읽고, MCP 서버로 AI 도구에 제공한다.
시스템 git·OpenSSL·libgit2 가 없어도 돈다 (모두 정적 포함). glibc 2.35 이상 (Ubuntu 22.04, Debian 12, RHEL 9 등).

설치
  curl -fsSL https://raw.githubusercontent.com/colus3/leaf/main/install.sh | sh
  # 손으로: tar xzf leaf-${VERSION}-linux-${ARCH}.tar.gz && mv leaf-${VERSION}-linux-${ARCH}/leaf ~/.local/bin/
  # 업데이트: leaf update  (쓰기 권한이 없는 곳에 두었으면 sudo leaf update)

사용법 (볼트: -C > LEAF_VAULT > leaf config vault > 현재 폴더)
  leaf config vault ~/wiki          기본 볼트 저장
  leaf ls [경로]                    파일 트리
  leaf read <문서>                  문서 읽기 (터미널이면 보기 좋게, 파이프면 원문)
  leaf search <질의>                전체 검색
  leaf links <문서>                 나가는 링크와 백링크
  leaf status                       브랜치, ahead/behind, 변경 파일
  leaf commit -m 메시지 [경로...]   커밋 (경로가 없으면 전부)
  leaf sync [-m 메시지]             commit → pull → push
  leaf pull / leaf push
  leaf mcp                          볼트를 MCP 서버로 제공 (stdio, 읽기 전용)
  leaf update                       새 버전으로 바꾸기 (--check: 확인만)
  leaf completions <bash|zsh>       셸 자동완성
  leaf help [명령]                  전체 명령, 명령별 도움말

git 서비스 연결
  leaf connect github               브라우저 승인 (화면이 없으면 출력된 주소를 다른 기기에서 열고 코드 입력)
  leaf connect github --token       PAT 로 연결 (토큰을 물어본다. 환경변수 LEAF_GIT_TOKEN 도 된다)
  leaf connect gitlab --host gitlab.example.com
  leaf repo list                    연결한 계정의 저장소
  leaf repo add owner/name ~/wiki   clone 하고 등록
  leaf connections / leaf disconnect <연결>

  연결 정보는 ~/.config/leaf/connections.json (XDG_CONFIG_HOME, LEAF_CONFIG_DIR 로 바꿀 수 있음).
  토큰은 데스크톱 세션이면 secret-service(GNOME Keyring, KWallet 등)에 저장하고,
  헤드리스 서버처럼 secret-service 가 없으면 ~/.config/leaf/tokens.json (권한 600)에 저장한다.
  항상 파일에 두려면 LEAF_TOKEN_STORE=file.
  연결 없이 한 번만 쓰려면 LEAF_GIT_USER / LEAF_GIT_TOKEN 환경변수.

Claude Code 에 MCP 서버로 등록
  claude mcp add leaf -- /usr/local/bin/leaf -C ~/wiki mcp
  # 모든 프로젝트에서: claude mcp add --scope user leaf -- /usr/local/bin/leaf -C ~/wiki mcp

다른 MCP 클라이언트 (절대경로로)
  { "mcpServers": { "leaf": { "command": "/usr/local/bin/leaf", "args": ["-C", "/home/me/wiki", "mcp"] } } }
README
tar -C "$STAGE" -czf "$OUT_DIR/$PKG.tar.gz" "$PKG"

echo "==> 완료: $OUT_DIR"
ls -lh "$OUT_DIR"
