#!/usr/bin/env bash
# macOS(Apple Silicon) Release 빌드: Tauri 앱 dmg + CLI tar.gz.
# 로컬과 GitHub Actions(.github/workflows/release-macos.yml)가 이 스크립트를 똑같이 쓴다.
#
#   ./scripts/release-macos.sh            # 결과: target/release-macos/
#   OUT_DIR=/tmp/out ./scripts/release-macos.sh
#
# 결과 파일:
#   Leaf_<버전>_apple-silicon.dmg         데스크톱 앱
#   leaf-<버전>-apple-silicon.tar.gz      CLI (leaf, README.txt)
#   SHA256SUMS.txt
#
# 서명·공증은 아직 하지 않는다. 나중에 붙일 때는 Tauri 표준 환경변수
# (APPLE_SIGNING_IDENTITY, APPLE_CERTIFICATE, APPLE_ID/APPLE_PASSWORD/APPLE_TEAM_ID 등)를
# 설정하면 `tauri build`가 앱 서명·공증을 처리하고, CLI는 아래 sign_cli 자리에서 codesign 한다.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="aarch64-apple-darwin"
ARCH_LABEL="apple-silicon"
OUT_DIR="${OUT_DIR:-$ROOT/target/release-macos}"

cd "$ROOT"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "macOS 에서만 빌드할 수 있다." >&2
  exit 1
fi

# ---- 버전: tauri.conf.json 과 Cargo workspace 버전이 같아야 한다
APP_VERSION="$(node -p 'require("./desktop/src-tauri/tauri.conf.json").version')"
CARGO_VERSION="$(sed -n '/^\[workspace.package\]/,/^\[/{s/^version *= *"\(.*\)"/\1/p;}' Cargo.toml | head -1)"
if [[ -z "$APP_VERSION" || "$APP_VERSION" != "$CARGO_VERSION" ]]; then
  echo "버전 불일치: tauri.conf.json=$APP_VERSION, Cargo.toml workspace=$CARGO_VERSION" >&2
  exit 1
fi
VERSION="$APP_VERSION"

# 태그 빌드(CI)면 태그와 버전이 맞는지 확인한다 (v0.1.0 ↔ 0.1.0).
if [[ -n "${RELEASE_TAG:-}" && "${RELEASE_TAG#v}" != "$VERSION" ]]; then
  echo "태그 $RELEASE_TAG 와 앱 버전 $VERSION 이 다르다." >&2
  exit 1
fi

echo "==> Leaf $VERSION ($TARGET)"
rustup target add "$TARGET" >/dev/null 2>&1 || true
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# 최소 macOS 버전을 Rust 쪽(CLI 포함)에도 맞춘다. tauri.conf.json bundle.macOS.minimumSystemVersion 과 같게.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"

# ---- 1. 데스크톱 앱 (Leaf.app → dmg)
# Tauri 의 dmg 번들러(bundle_dmg.sh)는 Finder 를 AppleScript 로 조작해 창 배치를 꾸미는데,
# 자동화 권한이 없거나 화면이 없는 환경(CI, 원격 셸)에서 AppleEvent 시간 초과로 실패한다.
# 그래서 Tauri 로는 .app 만 만들고 dmg 는 hdiutil 로 직접 만든다 (Leaf.app + 응용 프로그램 바로가기).
echo "==> 데스크톱 앱 빌드"
(
  cd desktop
  if [[ -n "${CI:-}" ]]; then npm ci; else [[ -d node_modules ]] || npm install; fi
  npx tauri build --target "$TARGET" --bundles app
)
APP_SRC="$ROOT/target/$TARGET/release/bundle/macos/Leaf.app"
[[ -d "$APP_SRC" ]] || { echo "Leaf.app 이 없다: $APP_SRC" >&2; exit 1; }
# 서명 확인. tauri.conf.json 의 signingIdentity "-" 로 ad-hoc 서명된다.
# 번들 서명이 깨져 있으면 받은 사람의 Mac 이 "손상되었기 때문에 열 수 없습니다"라고만 하고
# "그래도 열기"를 주지 않으므로 여기서 막는다.
codesign --verify --deep --strict "$APP_SRC"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
DMG_ROOT="$STAGE/dmg"
mkdir -p "$DMG_ROOT"
ditto "$APP_SRC" "$DMG_ROOT/Leaf.app"
ln -s /Applications "$DMG_ROOT/Applications"
DMG="$OUT_DIR/Leaf_${VERSION}_${ARCH_LABEL}.dmg"
hdiutil create -quiet -volname "Leaf" -srcfolder "$DMG_ROOT" -fs HFS+ -format UDZO -ov "$DMG"
# 서명 자리: Developer ID 가 생기면 dmg 도 서명·공증한다.
#   codesign --sign "$APPLE_SIGNING_IDENTITY" --timestamp "$DMG"
#   xcrun notarytool submit "$DMG" --wait ... && xcrun stapler staple "$DMG"

# ---- 2. CLI (tar.gz)
echo "==> CLI 빌드"
cargo build --release --locked -p leaf-cli --target "$TARGET"
CLI_BIN="$ROOT/target/$TARGET/release/leaf"

sign_cli() {
  # 서명 자리: Developer ID 가 생기면 아래처럼 서명하고 notarytool 로 공증한다(zip 으로 제출).
  #   codesign --force --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY" "$1"
  :
}

PKG="leaf-${VERSION}-${ARCH_LABEL}"
mkdir -p "$STAGE/$PKG"
cp "$CLI_BIN" "$STAGE/$PKG/leaf"
sign_cli "$STAGE/$PKG/leaf"
cat > "$STAGE/$PKG/README.txt" <<README
leaf ${VERSION} — Leaf CLI (macOS Apple Silicon)

볼트(markdown 문서 폴더)를 터미널에서 읽고, MCP 서버로 AI 도구에 제공한다.

설치
  curl -fsSL https://raw.githubusercontent.com/colus3/leaf/main/install.sh | sh
  # 손으로 풀었다면 서명되지 않은 바이너리라 macOS 가 막는다: xattr -d com.apple.quarantine ./leaf
  #   그 뒤 PATH 에 있는 폴더(~/.local/bin, /usr/local/bin 등)로 옮긴다.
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
  PAT 는 leaf connect github --token 또는 환경변수 LEAF_GIT_USER / LEAF_GIT_TOKEN

Claude Code 에 MCP 서버로 등록
  claude mcp add leaf -- /usr/local/bin/leaf -C ~/wiki mcp
  # 모든 프로젝트에서: claude mcp add --scope user leaf -- /usr/local/bin/leaf -C ~/wiki mcp

Claude Desktop (~/Library/Application Support/Claude/claude_desktop_config.json, 절대경로로)
  { "mcpServers": { "leaf": { "command": "/usr/local/bin/leaf", "args": ["-C", "/Users/me/wiki", "mcp"] } } }
README
tar -C "$STAGE" -czf "$OUT_DIR/$PKG.tar.gz" "$PKG"

# ---- 3. 체크섬
( cd "$OUT_DIR" && shasum -a 256 ./*.dmg ./*.tar.gz | sed 's| \./| |' > SHA256SUMS.txt )

echo "==> 완료: $OUT_DIR"
ls -lh "$OUT_DIR"
