#!/bin/zsh
# Leaf iOS 앱을 빌드해서 TestFlight(App Store Connect)에 올린다.
#
#   ./testflight.sh               # 빌드 번호 올리기 → 아카이브 → 서명된 IPA → 업로드
#   ./testflight.sh --dry-run     # 업로드 직전까지 (서명된 IPA 생성 + altool --validate-app 검증)
#   ./testflight.sh --build-number 42   # 빌드 번호를 직접 지정
#
# 빌드 번호: max(project.yml의 CURRENT_PROJECT_VERSION, App Store Connect의 최대 빌드 번호) + 1.
#   결과를 project.yml에 써 두므로 커밋하면 다음 실행과 다른 Mac에서도 이어진다.
#   App Store Connect 조회가 실패하면 project.yml + 1로 진행한다(경고만).
#   --dry-run도 번호를 올리고 되돌리지 않는다.
#
# 왜 xcodebuild -exportArchive로 서명하지 않나:
#   Apple Distribution 인증서가 다른 프로젝트(work_cal) CI 키체인(workcal-ci.keychain-db)에도 있고,
#   그 CI가 실행될 때마다 그 키체인을 검색 순서 맨 앞에 넣는다. 그 키체인은 잠겨 있어서 codesign이 거기 키를 집으면
#   errSecInternalComponent로 실패한다. -exportArchive(그리고 Xcode Organizer)는 키체인을 지정할 수 없다.
#   키체인 순서는 바꾸지 않기로 했으므로(다른 프로젝트 CI에 영향), 아카이브와 배포 서명 모두
#   로그인 키체인을 명시해서 서명하고 altool로 올린다. 그래서 검색 순서와 무관하게 동작한다.
#   이 스크립트는 키체인 순서 변경·잠금 해제를 하지 않는다.
#
# 필요한 것:
#   - ios/.testflight.env (또는 환경변수) — LEAF_ASC_KEY_ID, LEAF_ASC_ISSUER_ID. 예시: ios/.testflight.env.example
#   - ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 (App Store Connect 팀 키, App Manager 이상)
#   - 로그인 키체인의 Apple Distribution 인증서, App Store 배포 프로비저닝 프로필(com.donghwan.leaf)
set -euo pipefail
cd "$(dirname "$0")"

# ---------- 옵션 ----------
DRY_RUN=0
BUILD_NUMBER_OVERRIDE=""
while (( $# )); do
    case "$1" in
        --dry-run|--no-upload) DRY_RUN=1 ;;
        --build-number) shift; BUILD_NUMBER_OVERRIDE="${1:-}" ;;
        -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "❌ 알 수 없는 옵션: $1 (--help 참고)"; exit 2 ;;
    esac
    shift
done

# ---------- 고정 값 ----------
SCHEME="Leaf"
APP_NAME="Leaf"
BUNDLE_ID="com.donghwan.leaf"
TEAM="3W5SGW285C"
IDENTITY="${LEAF_SIGN_IDENTITY:-Apple Distribution: Donghwan Lee ($TEAM)}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
WORK="build/testflight"
LOG="$WORK/logs"

step() { print -P "%B▶︎ $*%b"; }
die()  { print -u2 "❌ $*"; exit 1; }

# 로그에서 핵심 오류만 보여 주고, 아는 원인이면 설명을 덧붙인다.
explain_failure() {
    local log="$1" what="$2"
    print -u2 "❌ $what 실패 — 전체 로그: ios/$log"
    print -u2 "---- 핵심 오류 ----"
    { grep -E "error:|errSec|\*\* (ARCHIVE|BUILD) FAILED|ERROR|No profile|No signing certificate|requires a provisioning profile" "$log" \
        | grep -v "^note:" | sort -u | tail -15 } >&2 || tail -20 "$log" >&2
    print -u2 "-------------------"
    if grep -q "errSecInternalComponent" "$log"; then
        print -u2 "원인: codesign이 잠긴 다른 키체인(work_cal CI의 workcal-ci.keychain-db)에 있는 같은 인증서의 키를 집었다."
        print -u2 "      이 스크립트는 --keychain으로 로그인 키체인을 지정하지만, 그래도 나면 로그인 키체인이 잠겼거나"
        print -u2 "      codesign의 키 접근이 거부된 것이다. 로그인 키체인 잠금을 풀고(키체인 접근 앱) 다시 실행한다."
        print -u2 "      키체인 검색 순서는 바꾸지 않는다(work_cal CI가 다시 맨 앞에 넣는다)."
    fi
    if grep -qE "No profile|requires a provisioning profile|No Accounts|No signing certificate" "$log"; then
        print -u2 "원인: 개발용 서명/프로필을 못 만들었다. Xcode → Settings → Accounts에 팀($TEAM)이 로그인돼 있는지,"
        print -u2 "      API 키 역할이 App Manager 이상인지 확인한다."
    fi
    exit 1
}

# ---------- 인증 설정 ----------
# 환경변수가 있으면 우선, 없으면 ios/.testflight.env
if [[ -f .testflight.env ]]; then
    while IFS='=' read -r k v; do
        [[ "$k" == LEAF_ASC_KEY_ID || "$k" == LEAF_ASC_ISSUER_ID ]] || continue
        [[ -n "${(P)k:-}" ]] || typeset -gx "$k=${v//[\"\' ]/}"
    done < .testflight.env
fi
if [[ -z "${LEAF_ASC_KEY_ID:-}" || -z "${LEAF_ASC_ISSUER_ID:-}" ]]; then
    die "App Store Connect API 키 설정이 없다.
   ios/.testflight.env.example을 ios/.testflight.env로 복사하고 값을 채우거나 환경변수로 준다:
     LEAF_ASC_KEY_ID=<키 ID>        (App Store Connect → 사용자 및 액세스 → 통합 → 팀 키)
     LEAF_ASC_ISSUER_ID=<Issuer ID> (같은 화면 위쪽)
   ios/.testflight.env는 gitignore되어 커밋되지 않는다."
fi
KEY_FILE="$HOME/.appstoreconnect/private_keys/AuthKey_$LEAF_ASC_KEY_ID.p8"
[[ -f "$KEY_FILE" ]] || die "API 키 파일이 없다: $KEY_FILE
   App Store Connect에서 내려받은 AuthKey_$LEAF_ASC_KEY_ID.p8을 그 위치에 둔다 (altool도 그 경로에서 찾는다)."

# ---------- 서명 준비물 확인 ----------
security find-identity -v -p codesigning "$KEYCHAIN" | grep -qF "\"$IDENTITY\"" \
    || die "로그인 키체인에 서명 인증서가 없다: $IDENTITY
   (다른 키체인에만 있는 인증서는 쓰지 않는다. Xcode → Settings → Accounts → Manage Certificates에서 Apple Distribution을 만든다)"

# App Store 배포용 프로필: 앱 ID가 맞고, 기기 목록이 없고(=App Store), get-task-allow가 false이며 만료 전인 것 중 만료가 가장 늦은 것
PROFILE="" PROFILE_EXP=""
NOW_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.mobileprovision(N) \
         "$HOME/Library/MobileDevice/Provisioning Profiles/"*.mobileprovision(N); do
    p=$(security cms -D -i "$f" 2>/dev/null) || continue
    [[ $(plutil -extract Entitlements.application-identifier raw - <<<"$p" 2>/dev/null) == "$TEAM.$BUNDLE_ID" ]] || continue
    plutil -extract ProvisionedDevices raw - <<<"$p" >/dev/null 2>&1 && continue
    [[ $(plutil -extract ProvisionsAllDevices raw - <<<"$p" 2>/dev/null) == true ]] && continue
    [[ $(plutil -extract Entitlements.get-task-allow raw - <<<"$p" 2>/dev/null) == false ]] || continue
    exp=$(plutil -extract ExpirationDate raw - <<<"$p")
    [[ "$exp" > "$NOW_UTC" && "$exp" > "$PROFILE_EXP" ]] && { PROFILE="$f"; PROFILE_EXP="$exp"; }
done
[[ -n "$PROFILE" ]] || die "유효한 App Store 배포 프로필($BUNDLE_ID)이 없다.
   Xcode에서 Product → Archive → Distribute App → App Store Connect를 한 번 시도하면 자동으로 만들어진다
   (배포 서명 단계에서 실패해도 프로필은 남는다)."

# ---------- 빌드 번호 ----------
CURRENT=$(sed -nE 's/^ *CURRENT_PROJECT_VERSION: *"?([0-9]+)"?.*/\1/p' project.yml | head -1)
[[ -n "$CURRENT" ]] || die "project.yml에서 CURRENT_PROJECT_VERSION(정수)을 찾지 못했다"
MARKETING=$(sed -nE 's/^ *MARKETING_VERSION: *"?([^"]+)"?.*/\1/p' project.yml | head -1)
mkdir -p "$LOG"
if [[ -n "$BUILD_NUMBER_OVERRIDE" ]]; then
    [[ "$BUILD_NUMBER_OVERRIDE" == <-> ]] || die "--build-number는 정수여야 한다: $BUILD_NUMBER_OVERRIDE"
    BUILD_NUMBER="$BUILD_NUMBER_OVERRIDE"
else
    step "App Store Connect에서 최신 빌드 번호 조회"
    if ASC_MAX=$(xcrun swift scripts/asc-latest-build.swift "$BUNDLE_ID" "$LEAF_ASC_KEY_ID" "$LEAF_ASC_ISSUER_ID" "$KEY_FILE" 2>"$LOG/asc.log"); then
        print "   App Store Connect 최대 빌드: $ASC_MAX, project.yml: $CURRENT"
    else
        print -u2 "⚠️  조회 실패 — project.yml 기준으로 진행한다: $(tail -1 "$LOG/asc.log")"
        ASC_MAX=0
    fi
    BUILD_NUMBER=$(( (ASC_MAX > CURRENT ? ASC_MAX : CURRENT) + 1 ))
fi
if [[ "$BUILD_NUMBER" != "$CURRENT" ]]; then
    sed -i '' -E "s/^( *CURRENT_PROJECT_VERSION: *)\"?[0-9]+\"?/\1\"$BUILD_NUMBER\"/" project.yml
    print "   project.yml CURRENT_PROJECT_VERSION: $CURRENT → $BUILD_NUMBER (커밋해 둘 것)"
fi

# ---------- 아카이브 ----------
rm -rf "$WORK/$APP_NAME.xcarchive" "$WORK/ipa" "$WORK/$APP_NAME.ipa"
mkdir -p "$WORK/ipa/Payload"
step "xcodegen generate"
xcodegen generate -q > "$LOG/xcodegen.log" 2>&1 || explain_failure "$LOG/xcodegen.log" "xcodegen"

step "아카이브 — $MARKETING ($BUILD_NUMBER), 로그인 키체인으로 개발 서명"
xcodebuild archive -project "$APP_NAME.xcodeproj" -scheme "$SCHEME" -configuration Release \
    -destination generic/platform=iOS -archivePath "$WORK/$APP_NAME.xcarchive" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$KEY_FILE" -authenticationKeyID "$LEAF_ASC_KEY_ID" -authenticationKeyIssuerID "$LEAF_ASC_ISSUER_ID" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    OTHER_CODE_SIGN_FLAGS="--keychain $KEYCHAIN" \
    > "$LOG/archive.log" 2>&1 || explain_failure "$LOG/archive.log" "아카이브"

# ---------- 배포 서명 ----------
step "배포 서명 — $IDENTITY (로그인 키체인)"
SRC_APP="$WORK/$APP_NAME.xcarchive/Products/Applications/$APP_NAME.app"
APP="$WORK/ipa/Payload/$APP_NAME.app"
[[ -d "$SRC_APP" ]] || die "아카이브에 앱이 없다: $SRC_APP"
cp -R "$SRC_APP" "$APP"
[[ -z "$(print -l "$APP"/PlugIns/*(N))" ]] || die "앱 확장(PlugIns)이 생겼다. 확장마다 배포 프로필이 필요하니 이 스크립트에 추가해야 한다."
cp "$PROFILE" "$APP/embedded.mobileprovision"

# 엔타이틀먼트: 아카이브(개발 서명)의 것을 바탕으로 배포용 값으로 바꾼다
ENT="$WORK/entitlements.plist"
codesign -d --entitlements - --xml "$SRC_APP" > "$ENT" 2>/dev/null
[[ -s "$ENT" ]] || printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n' > "$ENT"
# 키 이름에 점이 있어 plutil 키 경로로는 못 쓴다 → PlistBuddy
set_ent() {
    /usr/libexec/PlistBuddy -c "Delete :$1" "$ENT" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :$1 $2 $3" "$ENT"
}
set_ent application-identifier string "$TEAM.$BUNDLE_ID"
set_ent com.apple.developer.team-identifier string "$TEAM"
set_ent get-task-allow bool false
set_ent beta-reports-active bool true

{
    for f in "$APP"/Frameworks/*(N); do   # 내장 프레임워크·dylib 먼저
        codesign -f -s "$IDENTITY" --keychain "$KEYCHAIN" --timestamp=none --generate-entitlement-der "$f"
    done
    codesign -f -s "$IDENTITY" --keychain "$KEYCHAIN" --entitlements "$ENT" --generate-entitlement-der "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
} > "$LOG/codesign.log" 2>&1 || explain_failure "$LOG/codesign.log" "배포 서명"

(cd "$WORK/ipa" && zip -qry "../$APP_NAME.ipa" Payload)
IPA="$WORK/$APP_NAME.ipa"

# ---------- 확인 ----------
SIGNED_AUTH=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)
SIGNED_ID=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Identifier=//p')
PLIST_BUILD=$(plutil -extract CFBundleVersion raw "$APP/Info.plist")
PLIST_VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Info.plist")
print "   서명: $SIGNED_AUTH"
print "   번들 ID: $SIGNED_ID, 버전: $PLIST_VERSION ($PLIST_BUILD)"
print "   IPA: ios/$IPA ($(du -h "$IPA" | cut -f1 | tr -d ' '))"
[[ "$SIGNED_AUTH" == "$IDENTITY" ]] || die "서명 주체가 예상과 다르다: $SIGNED_AUTH"
[[ "$SIGNED_ID" == "$BUNDLE_ID" ]]   || die "번들 ID가 예상과 다르다: $SIGNED_ID"
[[ "$PLIST_BUILD" == "$BUILD_NUMBER" ]] || die "빌드 번호가 예상과 다르다: $PLIST_BUILD (기대 $BUILD_NUMBER)"

ALTOOL_AUTH=(--apiKey "$LEAF_ASC_KEY_ID" --apiIssuer "$LEAF_ASC_ISSUER_ID")
altool_failure() {
    print -u2 "❌ $1 실패 — 전체 로그: ios/$2"
    grep -iE "error|fail|ITMS-|rejected" "$2" | sort -u | tail -15 >&2 || tail -30 "$2" >&2
    if grep -q "ITMS-90189\|bundle version must be higher\|has already been used" "$2"; then
        print -u2 "원인: 이미 쓴 빌드 번호다. ./testflight.sh --build-number <더 큰 수>로 다시 실행한다."
    fi
    if grep -qiE "401|NOT_AUTHORIZED|authentication" "$2"; then
        print -u2 "원인: API 키 인증 실패. ios/.testflight.env의 키 ID·Issuer ID와 키 역할(App Manager 이상)을 확인한다."
    fi
    exit 1
}

if (( DRY_RUN )); then
    step "검증 (altool --validate-app, 업로드하지 않음)"
    xcrun altool --validate-app "$IPA" "${ALTOOL_AUTH[@]}" > "$LOG/validate.log" 2>&1 || true
    grep -qiE "No errors validating|VALIDATION SUCCEEDED" "$LOG/validate.log" || altool_failure "검증" "$LOG/validate.log"
    print "✅ dry-run 완료: 서명된 IPA가 검증을 통과했다 (업로드 안 함). project.yml 빌드 번호는 ${BUILD_NUMBER}로 남아 있다."
    exit 0
fi

step "업로드"
xcrun altool --upload-package "$IPA" "${ALTOOL_AUTH[@]}" > "$LOG/upload.log" 2>&1 || true
grep -qiE "No errors uploading|UPLOAD SUCCEEDED" "$LOG/upload.log" || altool_failure "업로드" "$LOG/upload.log"
print "✅ $MARKETING ($BUILD_NUMBER) 업로드 완료. Apple 처리에 10~30분 걸린 뒤 TestFlight에 나타난다."
print "   project.yml 빌드 번호 변경을 커밋해 둔다."
