#!/usr/bin/env bash
# Release 본문(markdown)을 표준 출력으로 낸다. 폴더에 실제로 있는 파일만 표·설치법에 넣는다.
# .github/workflows/release.yml 의 release job 이 쓴다.
#
#   ./scripts/release-notes.sh <버전> <산출물 폴더>     # 폴더에 SHA256SUMS.txt 가 있어야 한다
set -euo pipefail

VERSION="$1"
DIR="$2"

has() { [[ -f "$DIR/$1" ]]; }

DMG="Leaf_${VERSION}_apple-silicon.dmg"
MAC_CLI="leaf-${VERSION}-apple-silicon.tar.gz"
LINUX_X64="leaf-${VERSION}-linux-x86_64.tar.gz"
LINUX_ARM="leaf-${VERSION}-linux-aarch64.tar.gz"
WIN_SETUP="Leaf_${VERSION}_windows-x64-setup.exe"
WIN_CLI="leaf-${VERSION}-windows-x86_64.zip"

echo "## Leaf ${VERSION}"
echo
echo "| 파일 | 내용 |"
echo "|---|---|"
has "$DMG" && echo "| \`$DMG\` | macOS 데스크톱 앱 (macOS 11 이상, M1/M2/M3/M4 Mac) |"
has "$MAC_CLI" && echo "| \`$MAC_CLI\` | macOS CLI \`leaf\` (\`leaf mcp\` 포함) |"
has "$LINUX_X64" && echo "| \`$LINUX_X64\` | Linux CLI \`leaf\` (x86_64, glibc 2.35 이상) |"
has "$LINUX_ARM" && echo "| \`$LINUX_ARM\` | Linux CLI \`leaf\` (ARM64, glibc 2.35 이상) |"
has "$WIN_SETUP" && echo "| \`$WIN_SETUP\` | Windows 데스크톱 앱 설치 파일 (Windows 10·11, x64) |"
has "$WIN_CLI" && echo "| \`$WIN_CLI\` | Windows CLI \`leaf.exe\` (x64) |"
echo
missing=("Intel Mac")
has "$WIN_SETUP" || missing+=("Windows")
has "$LINUX_ARM" || missing+=("Linux ARM64")
echo "$(IFS=·; echo "${missing[*]}") 빌드는 아직 없습니다. Linux 는 CLI 만 있습니다."

if has "$DMG"; then
  cat <<NOTES

### 앱 설치 (macOS)
이 빌드는 **Apple 서명·공증이 되어 있지 않습니다.** 처음 열 때 macOS 가 막으면:

1. dmg 를 열고 \`Leaf.app\` 을 \`응용 프로그램\` 폴더로 끌어 놓습니다.
2. Leaf 를 한 번 실행합니다 ("Apple은 'Leaf'에 악성 코드가 없음을 확인할 수 없습니다" 경고 → 완료).
3. **시스템 설정 → 개인정보 보호 및 보안** 맨 아래의 "Leaf 이(가) 차단되었습니다" 옆 **그래도 열기**를 누르고 암호를 입력합니다.
4. 다시 실행해서 **열기**를 누릅니다. 이후로는 그냥 열립니다.

터미널이 편하면: \`xattr -dr com.apple.quarantine /Applications/Leaf.app\`
NOTES
fi

if has "$WIN_SETUP"; then
  cat <<NOTES

### 앱 설치 (Windows)
이 빌드는 **코드 서명이 되어 있지 않습니다.** 설치 파일을 실행했을 때 "Windows의 PC 보호" 창이 뜨면
**추가 정보 → 실행**을 누릅니다. 사용자 계정에 설치되며(관리자 권한 불필요), WebView2 가 없으면 설치 중에 받습니다.

CLI(\`$WIN_CLI\`)는 압축을 풀어 \`leaf.exe\` 를 PATH 에 있는 폴더에 두면 됩니다. 업데이트는 \`leaf update\`.
NOTES
fi

if has "$MAC_CLI" || has "$LINUX_X64" || has "$LINUX_ARM"; then
  cat <<NOTES

### CLI 설치 (Linux · macOS Apple Silicon)
한 줄로 설치합니다. OS·아키텍처를 알아서 고르고 SHA-256 을 확인한 뒤 \`~/.local/bin/leaf\` 에 둡니다.
\`\`\`sh
curl -fsSL https://raw.githubusercontent.com/colus3/leaf/main/install.sh | sh
\`\`\`
- 이 버전으로: \`... | LEAF_VERSION=v${VERSION} sh\`, 시스템 전체: \`... | sudo LEAF_INSTALL_DIR=/usr/local/bin sh\`
- 업데이트: **\`leaf update\`** (확인만: \`leaf update --check\`, 특정 버전으로: \`leaf update --version <태그>\`).
  다른 명령을 쓸 때 하루 한 번 새 버전을 알려 줍니다. 끄려면 \`LEAF_NO_UPDATE_CHECK=1\`.
- Linux 는 시스템 git·OpenSSL 이 없어도 됩니다 (glibc 2.35 이상). macOS 는 설치 스크립트가 quarantine 표시를 지웁니다.

\`\`\`sh
leaf config vault ~/wiki        # 기본 볼트 (-C 없이 쓰도록)
leaf read index                 # 터미널에서 보기 좋게 (파이프면 원문)
leaf connect github             # 화면이 없으면 출력된 주소를 다른 기기 브라우저에서 열고 코드 입력
leaf repo add owner/wiki ~/wiki
leaf status                     # 브랜치·변경 파일
leaf sync -m "메모"             # commit → pull → push
claude mcp add leaf -- ~/.local/bin/leaf -C ~/wiki mcp   # Claude Code 에 MCP 서버로 등록
\`\`\`
NOTES
fi

if has "$LINUX_X64" || has "$LINUX_ARM"; then
  cat <<NOTES

Linux 토큰은 secret-service(GNOME Keyring·KWallet)가 있으면 거기에, **헤드리스 서버처럼 없으면
\`~/.config/leaf/tokens.json\`(권한 600)** 에 저장됩니다. 항상 파일에 두려면 \`LEAF_TOKEN_STORE=file\`.
NOTES
fi

cat <<NOTES

손으로 설치하려면 tar.gz 를 풀어 \`leaf\` 를 PATH 에 있는 폴더로 옮깁니다. 자세한 사용법은 tar.gz 안의 README.txt 와 \`leaf help\`.

### SHA-256
\`\`\`
$(cat "$DIR/SHA256SUMS.txt")
\`\`\`
NOTES
