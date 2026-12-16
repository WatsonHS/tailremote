#!/usr/bin/env bash
# TailRemote iOS Automated Pre-Flight Self-Test Gate
#
# Runs BEFORE every device install so crashes (e.g. TCC mic access), black-screen rendering
# regressions, HEVC decoder breakages, and Wi-Fi -> Cellular switchover bugs are caught
# automatically instead of manually on the user's phone.
#
# Usage:
#   ./ios/scripts/self_test.sh                       # Run Go -race tests + full iOS Simulator E2E test suite
#   ./ios/scripts/self_test.sh --rebuild-go          # Also rebuild TailBridge.xcframework first
#   ./ios/scripts/self_test.sh --install-device [UDID]  # Also build Debug, install on physical iPhone & verify live launch + zero new crashes
#   ./ios/scripts/self_test.sh --pull-log [UDID]     # Pull persistent rolling debug log (including offline 5G sessions) from physical iPhone
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
IOS_DIR="$ROOT_DIR/ios"
APP_DIR="$IOS_DIR/app"
GOWORK_PATH="$IOS_DIR/.build/xcframework/go.work"
BUNDLE_ID="com.huangsheng.tailremote.ios"
DEFAULT_SIM_UDID="E7E8039F-25C0-4F40-B9E4-83F2C9612F94"
DEFAULT_DEV_UDID="00008160-001139E83A40000A"
DERIVED_DATA="$IOS_DIR/.build/DerivedData-SelfTest"

REBUILD_GO=0
INSTALL_DEVICE=0
PULL_LOG=0
DEVICE_UDID="$DEFAULT_DEV_UDID"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild-go)
      REBUILD_GO=1
      shift
      ;;
    --install-device)
      INSTALL_DEVICE=1
      if [[ $# -ge 2 && "$2" != --* ]]; then
        DEVICE_UDID="$2"
        shift 2
      else
        shift
      fi
      ;;
    --pull-log)
      PULL_LOG=1
      if [[ $# -ge 2 && "$2" != --* ]]; then
        DEVICE_UDID="$2"
        shift 2
      else
        shift
      fi
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$PULL_LOG" -eq 1 ]]; then
  OUT_LOG="/tmp/tailremote-ios-device-debug.log"
  echo "==> Pulling persistent debug log from device $DEVICE_UDID..."
  xcrun devicectl device copy from \
    --device "$DEVICE_UDID" \
    --domain-type appDataContainer \
    --domain-identifier "$BUNDLE_ID" \
    --source "Library/Caches/tailremote-debug.log" \
    --destination "$OUT_LOG"
  echo "==> Saved to $OUT_LOG (tail -n 80):"
  tail -n 80 "$OUT_LOG"
  exit 0
fi

if [[ "$REBUILD_GO" -eq 1 || ! -f "$GOWORK_PATH" ]]; then
  echo "==> [1/4] Rebuilding TailBridge.xcframework..."
  "$IOS_DIR/scripts/build_xcframework.sh"
fi

echo "==> [1/4] Running Go core tests with -race (UDP relay, SDP rewrite, netns IP_BOUND_IF, relay dynamic throttle)..."
(cd "$IOS_DIR/core" && GOWORK="$GOWORK_PATH" go test -v -race ./...)

echo "==> [2/4] Regenerating Xcode project via xcodegen..."
(cd "$APP_DIR" && xcodegen generate)

SIM_UDID="$DEFAULT_SIM_UDID"
if ! xcrun simctl list devices | grep -q "$SIM_UDID"; then
  SIM_UDID="$(xcrun simctl list devices available | awk -F '[()]' '/iPhone/ {print $2; exit}')"
fi
echo "==> [3/4] Running full iOS Simulator E2E test suite (WebRTC decode+non-black render, HEVC VT, zero-mic audio, Wi-Fi->5G selector) on $SIM_UDID..."
if command -v xcbeautify >/dev/null 2>&1; then
  set -o pipefail
  xcodebuild test \
    -project "$APP_DIR/TailRemoteIOS.xcodeproj" \
    -scheme TailRemoteIOS \
    -destination "platform=iOS Simulator,id=$SIM_UDID" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    | xcbeautify
else
  xcodebuild test \
    -project "$APP_DIR/TailRemoteIOS.xcodeproj" \
    -scheme TailRemoteIOS \
    -destination "platform=iOS Simulator,id=$SIM_UDID" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO
fi

if [[ "$INSTALL_DEVICE" -eq 1 ]]; then
  echo "==> [4/4] Building Debug TailRemoteIOS.app for physical device $DEVICE_UDID..."
  xcodebuild build \
    -project "$APP_DIR/TailRemoteIOS.xcodeproj" \
    -scheme TailRemoteIOS \
    -configuration Debug \
    -destination "id=$DEVICE_UDID" \
    -derivedDataPath "$DERIVED_DATA" \
    -allowProvisioningUpdates

  APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphoneos/TailRemoteIOS.app"
  echo "==> Installing Debug app onto $DEVICE_UDID..."
  xcrun devicectl device install app --device "$DEVICE_UDID" "$APP_PATH"

  echo "==> Smoke-checking device launch & crash logs (8s)..."
  BEFORE_CRASHES="$(xcrun devicectl device info files --device "$DEVICE_UDID" --domain-type systemCrashLogs --subdirectory "" 2>/dev/null | grep -c 'TailRemoteIOS' || true)"
  LAUNCH_LOG="/tmp/tailremote-ios-preflight-launch.log"
  rm -f "$LAUNCH_LOG"
  (
    xcrun devicectl device process launch --device "$DEVICE_UDID" --terminate-existing --console "$BUNDLE_ID" >"$LAUNCH_LOG" 2>&1
  ) &
  LPID=$!
  sleep 8
  if kill -0 "$LPID" 2>/dev/null; then
    kill "$LPID" 2>/dev/null || true
    wait "$LPID" 2>/dev/null || true
    echo "==> App stayed alive for 8s smoke window."
  else
    wait "$LPID" || true
    if grep -q "FBSOpenApplicationErrorDomain.*Locked\|Locked" "$LAUNCH_LOG" 2>/dev/null; then
      echo "==> Device screen is locked (install succeeded; unlock phone to stream live console)."
    else
      echo "==> WARNING: App process exited within 8s! Output:" >&2
      cat "$LAUNCH_LOG" >&2
      exit 1
    fi
  fi
  AFTER_CRASHES="$(xcrun devicectl device info files --device "$DEVICE_UDID" --domain-type systemCrashLogs --subdirectory "" 2>/dev/null | grep -c 'TailRemoteIOS' || true)"
  if [[ "$AFTER_CRASHES" -gt "$BEFORE_CRASHES" ]]; then
    echo "==> FAIL: New TailRemoteIOS crash report detected on device ($BEFORE_CRASHES -> $AFTER_CRASHES)!" >&2
    exit 1
  fi
  echo "==> Pre-flight PASSED: 0 new crashes."
fi

echo "==> ALL SELF-TEST GATES PASSED."
