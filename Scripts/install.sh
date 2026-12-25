#!/bin/bash
# 맥 앱과 iPad 앱을 새로 빌드해서 설치한다. iPad는 케이블로 연결하거나 같은 Wi-Fi에 두고 잠금을 풀어 둔다.
# 사용법: ./Scripts/install.sh         (둘 다)
#         ./Scripts/install.sh mac     (맥 앱만)
#         ./Scripts/install.sh ipad    (iPad 앱만. 무료 계정으로 설치한 앱의 7일을 새로 채울 때)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

LOGS=".build/install"
MAC_APP_SRC="dist/BeamDesk Host.app"
MAC_APP_DST="/Applications/BeamDesk Host.app"
IPAD_APP=".build/ipad-derived/Build/Products/Release-iphoneos/BeamDesk.app"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
mkdir -p "$LOGS"

# macOS 앱 검색(Spotlight/LaunchServices)에 지원되지 않는 iOS 빌드 산출물이 🚫 아이콘으로 뜨지 않게 정리한다.
cleanup_ios_app_bundles() {
    local app
    mkdir -p .build/ipad-derived
    touch .build/ipad-derived/.metadata_never_index
    for app in .build/ipad-derived/Build/Products/*-iphoneos/BeamDesk.app; do
        [ -d "$app" ] || continue
        "$LSREGISTER" -u "$app" > /dev/null 2>&1 || true
        rm -rf "$app"
    done
}

# 한 단계를 돌리고, 실패하면 기록의 끝부분을 보여 주고 멈춘다.
run() {
    local title="$1" log="$LOGS/$2.log"
    shift 2
    printf '%s ... ' "$title"
    if "$@" > "$log" 2>&1; then
        echo "됐어요"
    else
        echo "실패했어요"
        echo
        grep -E "error:|ERROR:|오류" "$log" | sort -u | head -12
        echo "--- 기록의 끝 ($log)"
        tail -n 15 "$log"
        exit 1
    fi
}

install_mac() {
    run "맥 앱 빌드" mac ./Scripts/build_mac_app.sh
    if pkill -x BeamHost; then
        for _ in $(seq 20); do
            pgrep -x BeamHost > /dev/null || break
            sleep 0.25
        done
        pkill -9 -x BeamHost
    fi
    # 응용 프로그램 폴더에 설치해 Spotlight·앱 검색에서 바로 실행할 수 있게 한다.
    rm -rf "$MAC_APP_DST"
    run "맥 앱 설치" mac-install ditto "$MAC_APP_SRC" "$MAC_APP_DST"
    "$LSREGISTER" -u "$PWD/$MAC_APP_SRC" > /dev/null 2>&1 || true
    "$LSREGISTER" -f "$MAC_APP_DST" > /dev/null 2>&1 || true
    mdimport "$MAC_APP_DST" > /dev/null 2>&1 || true
    # 연결이 얼마나 빠르고 고른지 숫자만 적어 둔다(입력 내용, 화면, 주소는 없음). 느릴 때 원인을 찾는 데 쓴다.
    defaults write com.beamdesk.machost connectionLogFolder "$PWD/.build/connection-log"
    # 앱을 막 끈 뒤에는 macOS가 아직 켜져 있다고 여겨서 열지 못할 때가 있다(-600). 그래서 몇 번 더 해 본다.
    for _ in $(seq 20); do
        if open "$MAC_APP_DST" 2> /dev/null; then
            echo "맥 앱을 /Applications에 설치하고 새 버전으로 켰어요. 창에서 [호스트 시작]이 보이면 눌러 주세요."
            return
        fi
        sleep 0.5
    done
    echo "맥 앱은 /Applications에 설치했는데 켜지 못했어요. 응용 프로그램 폴더의 BeamDesk Host를 두 번 눌러 켜 주세요."
}

# Xcode와 짝지어진 iPad의 UDID를 하나 고른다. 지금 닿는 기기가 먼저다.
find_ipad() {
    local list="$LOGS/devices.json" index=0 not_reachable=""
    device() { plutil -extract "result.devices.$index.$1" raw -o - "$list" 2> /dev/null; }

    xcrun devicectl list devices --json-output "$list" > "$LOGS/devices.log" 2>&1
    while device identifier > /dev/null; do
        if [ "$(device hardwareProperties.deviceType)" = "iPad" ]; then
            if [ "$(device connectionProperties.tunnelState)" != "unavailable" ]; then
                device hardwareProperties.udid
                return
            fi
            not_reachable="${not_reachable:-$(device hardwareProperties.udid)}"
        fi
        index=$((index + 1))
    done
    echo "$not_reachable"
}

# iPad 앱의 프로필(설치 허가 파일)을 다른 폴더로 옮긴다. 다른 앱의 것은 건드리지 않는다.
move_profiles() {
    local profile
    mkdir -p "$2"
    for profile in "$1"/*.mobileprovision; do
        LC_ALL=C grep -qaF ".com.beamdesk.ipadclient<" "$profile" 2> /dev/null && mv "$profile" "$2/"
    done
}

xcodebuild_ipad() {
    xcodebuild -project iPadClient/BeamClient.xcodeproj -scheme BeamClient \
        -destination "id=$1" -derivedDataPath .build/ipad-derived -allowProvisioningUpdates build
}

# 무료 계정으로 설치한 앱은 프로필을 만든 지 7일이 지나면 열리지 않는데, Xcode는 유효한 프로필이 남아 있으면 새로 받지 않는다.
# 그래서 치워 두고 빌드한다. 새로 받지 못하면(인터넷이 안 될 때 등) 되돌려 놓고 그것으로 빌드한다.
build_ipad() {
    local old="$LOGS/old-profiles"
    move_profiles "$PROFILES" "$old"
    if xcodebuild_ipad "$1"; then
        rm -rf "$old"
    else
        move_profiles "$old" "$PROFILES"
        xcodebuild_ipad "$1"
    fi
}

# 방금 빌드한 iPad 앱이 언제까지 열리는지
ipad_expiry() {
    local utc
    utc="$(security cms -D -i "$IPAD_APP/embedded.mobileprovision" | plutil -extract ExpirationDate raw -o - -)"
    date -r "$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$utc" +%s)" '+%-m월 %-d일 %H시 %M분'
}

install_ipad() {
    local udid expiry
    udid="$(find_ipad)"
    if [ -z "$udid" ]; then
        echo "iPad를 찾지 못했어요. 케이블로 연결하고 잠금을 푼 뒤 다시 해 주세요."
        exit 1
    fi
    mkdir -p .build/ipad-derived
    touch .build/ipad-derived/.metadata_never_index
    trap cleanup_ios_app_bundles EXIT
    run "iPad 앱 빌드" ipad build_ipad "$udid"
    run "iPad에 설치" ipad-install xcrun devicectl device install app --device "$udid" "$IPAD_APP"
    echo "iPad 홈 화면의 BeamDesk 아이콘을 눌러 켜 주세요."
    expiry="$(ipad_expiry 2> /dev/null)"
    cleanup_ios_app_bundles
    trap - EXIT
    if [ -n "$expiry" ]; then
        echo "iPad 앱은 ${expiry}까지 열려요. 그 전에 ./Scripts/install.sh ipad를 돌리면 다시 늘어나요."
    fi
}

case "${1:-all}" in
    all) install_mac && install_ipad ;;
    mac) install_mac ;;
    ipad) install_ipad ;;
    *) sed -n '2,5p' Scripts/install.sh | sed 's/^# //'; exit 1 ;;
esac
