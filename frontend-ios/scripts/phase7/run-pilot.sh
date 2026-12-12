#!/bin/bash
set -euo pipefail
: "${ART:?}" "${ROOT:?}" "${REV:?}" "${PORT:?}" "${UDID:?}" "${XCTESTRUN:?}" "${CAPTURE_CLASS:?}" "${METHOD:?}" "${RUN:?}"
apple() {
    /usr/bin/env -i HOME="$HOME" TMPDIR="$ART/tmp" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer "$@"
}
sim() { apple /usr/bin/xcrun simctl "$@"; }
case "$REV:$PORT:$CAPTURE_CLASS:$METHOD" in
    baseline:3942:CalCoScreenshotTourUITests:testScreenshotTour) ;;
    current:3943:CalCoVisualCaptureUITests:testScreenTour) ;;
    *) echo "Not a permitted pilot method/port combination." >&2; exit 1 ;;
esac
sim list devices -j | python3 -I -c '
import json, sys
devices = [item for group in json.load(sys.stdin)["devices"].values() for item in group]
matches = [item for item in devices if item["udid"] == sys.argv[1]]
assert len(matches) == 1 and matches[0]["name"] == "CalCo P7 " + sys.argv[2] + " mini"
assert matches[0]["isAvailable"] and matches[0]["state"] == "Shutdown"
' "$UDID" "$REV"
FIXTURE_PID=
XCODE_PID=
cleanup() {
    if [ -n "$XCODE_PID" ]; then
        kill "$XCODE_PID" 2>/dev/null || true
        wait "$XCODE_PID" 2>/dev/null || true
    fi
    if [ -n "$FIXTURE_PID" ]; then
        kill "$FIXTURE_PID" 2>/dev/null || true
        wait "$FIXTURE_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if /usr/sbin/lsof -nP -iTCP:"$PORT" -sTCP:LISTEN; then
    echo "Port occupied; stopping." >&2
    exit 1
fi
mkdir "$RUN"
date -u +%FT%TZ > "$RUN/started.txt"
python3 -I "$ART/tools/fixture-recorder.py" \
    --fixture "$ROOT/frontend-ios/UITests/NativeCompletionQAMockServer.py" \
    --port "$PORT" --requests "$RUN/requests.jsonl" > "$RUN/fixture.log" 2>&1 &
FIXTURE_PID=$!
check() { python3 -I "$ART/tools/check-fixture.py" --port "$PORT" --pid "$FIXTURE_PID"; }
check
sim boot "$UDID"
sim bootstatus "$UDID" -b
sim ui "$UDID" appearance light
sim ui "$UDID" content_size large
check
apple /usr/bin/env TEST_RUNNER_CALCO_FIXTURE_PORT="$PORT" TEST_RUNNER_CALCO_VISUAL_QA=1 \
    /usr/bin/xcodebuild test-without-building -xctestrun "$XCTESTRUN" \
    -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath "$RUN/test-dd" \
    -resultBundlePath "$RUN/result.xcresult" -parallel-testing-enabled NO \
    "-only-testing:CalCoUITests/$CAPTURE_CLASS/$METHOD" > "$RUN/test.log" 2>&1 &
XCODE_PID=$!
wait "$XCODE_PID"
XCODE_PID=
check
apple /usr/bin/xcrun xcresulttool export attachments --path "$RUN/result.xcresult" \
    --output-path "$RUN/attachments" > "$RUN/export.log" 2>&1
check
sim shutdown "$UDID"
date -u +%FT%TZ > "$RUN/finished.txt"
