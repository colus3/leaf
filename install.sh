#!/bin/sh
# Leaf CLI(leaf) 설치 스크립트.
#
#   curl -fsSL https://raw.githubusercontent.com/colus3/leaf/main/install.sh | sh
#
# 환경변수
#   LEAF_VERSION       설치할 버전 (예: v0.3.0). 없으면 최신 Release
#   LEAF_INSTALL_DIR   설치 폴더. 없으면 ~/.local/bin
#                      시스템 전체: curl -fsSL .../install.sh | sudo LEAF_INSTALL_DIR=/usr/local/bin sh
#   LEAF_RELEASE_BASE  Release 파일 주소 앞부분 (미러·테스트용, file:// 도 된다)
#
# 지원: Linux x86_64·aarch64 (glibc 2.35 이상), macOS Apple Silicon.
# 받은 파일은 Release 의 SHA256SUMS.txt 로 검증한다. 이후 업데이트는 `leaf update`.
set -eu

REPO="colus3/leaf"
BASE="${LEAF_RELEASE_BASE:-https://github.com/$REPO/releases/download}"
API="https://api.github.com/repos/$REPO/releases/latest"

say() { printf '%s\n' "$*"; }
err() {
  printf '오류: %s\n' "$*" >&2
  exit 1
}

# ---- 내려받기 도구
if command -v curl >/dev/null 2>&1; then
  fetch() { curl -fsSL --retry 2 "$1"; }
  download() { curl -fsSL --retry 2 -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
  fetch() { wget -qO- "$1"; }
  download() { wget -qO "$2" "$1"; }
else
  err "curl 이나 wget 이 필요합니다"
fi

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | sed 's/.*= *//'
  else
    err "SHA-256 도구(sha256sum, shasum, openssl)가 없어 검증할 수 없습니다"
  fi
}

# ---- 플랫폼
os="$(uname -s)"
arch="$(uname -m)"
case "$os/$arch" in
  Linux/x86_64 | Linux/amd64) plat="linux-x86_64" ;;
  Linux/aarch64 | Linux/arm64) plat="linux-aarch64" ;;
  Darwin/arm64 | Darwin/aarch64) plat="apple-silicon" ;;
  Darwin/x86_64)
    # Rosetta 로 돌고 있는 Apple Silicon 이면 arm64 빌드를 쓴다
    if [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
      plat="apple-silicon"
    else
      err "Intel Mac 용 빌드는 아직 없습니다 (Apple Silicon 만 있음)"
    fi
    ;;
  *) err "$os/$arch 용 빌드는 아직 없습니다 (Linux x86_64·aarch64, Apple Silicon Mac 만 있음)" ;;
esac

if [ "$os" = "Linux" ] && command -v ldd >/dev/null 2>&1; then
  if ldd --version 2>&1 | grep -qi musl; then
    say "주의: musl(Alpine 등) 시스템입니다. leaf 는 glibc 2.35 이상에서 돕니다." >&2
  fi
fi

# ---- 버전
tag="${LEAF_VERSION:-}"
if [ -z "$tag" ]; then
  tag="$(fetch "$API" 2>/dev/null | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
  if [ -z "$tag" ] && command -v curl >/dev/null 2>&1; then
    # API 요청 한도를 넘었으면 releases/latest 리다이렉트로 알아낸다
    tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" 2>/dev/null | sed -n 's|.*/tag/||p' || true)"
  fi
  [ -n "$tag" ] || err "최신 버전을 알아내지 못했습니다. LEAF_VERSION=v0.3.0 처럼 지정해 보세요"
fi
case "$tag" in
  v*) ;;
  *) tag="v$tag" ;;
esac
ver="${tag#v}"
file="leaf-$ver-$plat.tar.gz"

# ---- 설치 폴더 (받기 전에 권한부터 확인)
dir="${LEAF_INSTALL_DIR:-$HOME/.local/bin}"
mkdir -p "$dir" 2>/dev/null || err "$dir 를 만들 수 없습니다. 다른 폴더를 LEAF_INSTALL_DIR 로 주거나 sudo 로 실행하세요"
if [ ! -w "$dir" ]; then
  err "$dir 에 쓸 권한이 없습니다. 다음처럼 실행하세요:
  curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh | sudo LEAF_INSTALL_DIR=$dir sh"
fi

# ---- 받기·검증
tmp="$(mktemp -d 2>/dev/null || mktemp -d -t leaf)"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM HUP

say "leaf $ver ($plat) 받는 중..."
download "$BASE/$tag/$file" "$tmp/$file" || err "받지 못했습니다: $BASE/$tag/$file"
download "$BASE/$tag/SHA256SUMS.txt" "$tmp/SHA256SUMS.txt" || err "SHA256SUMS.txt 를 받지 못했습니다"

expected="$(awk -v f="$file" '$2 == f || $2 == "*" f { print $1; exit }' "$tmp/SHA256SUMS.txt")"
[ -n "$expected" ] || err "SHA256SUMS.txt 에 $file 이 없습니다"
actual="$(sha256 "$tmp/$file")"
if [ "$expected" != "$actual" ]; then
  err "SHA-256 이 맞지 않습니다 (기대 $expected, 실제 $actual). 설치하지 않았습니다"
fi
say "SHA-256 확인: $actual"

tar -xzf "$tmp/$file" -C "$tmp"
bin="$tmp/leaf-$ver-$plat/leaf"
[ -f "$bin" ] || err "압축 파일 안에 leaf 가 없습니다"

# ---- 설치
# 같은 폴더에 임시로 복사한 뒤 이름을 바꾼다 (실행 중인 leaf 가 있어도 안전)
cp "$bin" "$dir/.leaf-install.$$"
chmod 755 "$dir/.leaf-install.$$"
if [ "$os" = "Darwin" ]; then
  # 서명·공증 전이라 quarantine 표시가 있으면 macOS 가 실행을 막는다
  xattr -d com.apple.quarantine "$dir/.leaf-install.$$" 2>/dev/null || true
fi
mv -f "$dir/.leaf-install.$$" "$dir/leaf"

installed="$("$dir/leaf" --version 2>/dev/null || true)"
say "설치 완료: $dir/leaf ${installed:+($installed)}"

# ---- PATH 안내
case ":$PATH:" in
  *":$dir:"*)
    found="$(command -v leaf 2>/dev/null || true)"
    if [ -n "$found" ] && [ "$found" != "$dir/leaf" ]; then
      say "주의: PATH 에서 $found 가 먼저 잡힙니다. 지우거나 $dir 를 PATH 앞쪽에 두세요."
    fi
    ;;
  *)
    case "$(basename "${SHELL:-sh}")" in
      zsh) rc="$HOME/.zshrc" ;;
      bash) rc="$HOME/.bashrc" ;;
      *) rc="$HOME/.profile" ;;
    esac
    say ""
    say "$dir 가 PATH 에 없습니다. 다음을 실행한 뒤 새 터미널을 여세요:"
    if [ "$(basename "${SHELL:-sh}")" = "fish" ]; then
      say "  fish_add_path $dir"
    else
      say "  echo 'export PATH=\"$dir:\$PATH\"' >> $rc"
    fi
    ;;
esac

say ""
say "시작하기"
say "  leaf config vault ~/wiki     기본 볼트 정하기 (-C 없이 쓰도록)"
say "  leaf read index              문서 읽기"
say "  leaf help                    전체 명령"
say "  leaf update                  새 버전으로 바꾸기"
