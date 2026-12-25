#!/bin/bash
# 테스트, 맥 앱 빌드, iPad 앱 빌드를 한 번에 확인한다.
#
#   ./Scripts/check_all.sh          테스트 + 맥 빌드 + iPad 빌드
#   ./Scripts/check_all.sh --full   위에 더해 60초 자체 점검까지
#
# 자세한 결과는 .build/check/ 에 남는다. 시스템 설정이나 다른 폴더는 건드리지 않는다.

cd "$(dirname "$0")/.." || exit 1

# 확인하는 동안에만 맥이 잠들지 않게 한다.
if [ "${BEAM_CHECK_AWAKE:-}" != "1" ] && command -v caffeinate > /dev/null; then
    export BEAM_CHECK_AWAKE=1
    exec caffeinate -i /bin/bash "$0" "$@"
fi

OUT=".build/check"
SUMMARY="$OUT/summary.txt"
mkdir -p "$OUT"

{
    echo "commit  $(git rev-parse --short HEAD) $(git diff --quiet HEAD || echo '(저장 안 된 변경 있음)')"
    echo "date    $(date '+%Y-%m-%d %H:%M')"
    echo "xcode   $(xcodebuild -version | tr '\n' ' ')"
    echo "swift   $(swift --version 2> /dev/null | head -1)"
} > "$SUMMARY"

FAILED=0

run_step() {
    local title="$1" log="$OUT/$2.log" began code took result
    shift 2
    printf '%s ... ' "$title"
    began=$(date +%s)
    "$@" > "$log" 2>&1
    code=$?
    took=$(($(date +%s) - began))
    if [ $code -eq 0 ]; then
        result="성공"
    else
        result="실패"
        FAILED=1
    fi
    echo "$result (${took}초)"
    echo "$title: $result (exit $code, ${took}초)" >> "$SUMMARY"
}

run_step "테스트" test swift test
run_step "맥 앱 빌드" mac swift build
mkdir -p .build/ipad-derived
touch .build/ipad-derived/.metadata_never_index
run_step "iPad 앱 빌드" ipad xcodebuild \
    -project iPadClient/BeamClient.xcodeproj -scheme BeamClient \
    -destination 'generic/platform=iOS' -derivedDataPath .build/ipad-derived \
    CODE_SIGNING_ALLOWED=NO build
for app in .build/ipad-derived/Build/Products/*-iphoneos/BeamDesk.app; do
    [ -d "$app" ] || continue
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$app" > /dev/null 2>&1 || true
    rm -rf "$app"
done

if [ "${1:-}" = "--full" ]; then
    run_step "자체 점검 (약 4분)" selfcheck swift run -c release BeamSelfCheck --duration 60
fi

echo
if [ $FAILED -eq 0 ]; then
    echo "모두 통과했어요."
else
    echo "실패한 항목이 있어요. 자세한 내용: $PWD/$OUT"
fi
exit $FAILED
