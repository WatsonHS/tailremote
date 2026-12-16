#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CORE_DIR="$ROOT_DIR/core"
BUILD_DIR="$ROOT_DIR/.build/xcframework"
OUT_DIR="$ROOT_DIR/Frameworks"
XCFRAMEWORK="$OUT_DIR/TailBridge.xcframework"

MIN_IOS_VERSION="${MIN_IOS_VERSION:-16.0}"

# Omit desktop/server-only Tailscale features to keep the iOS static archive lean and sandbox-safe.
TS_TAGS="ts_omit_ssh,ts_omit_taildrop,ts_omit_webclient,ts_omit_aws,ts_omit_kube,ts_omit_bird,ts_omit_tap,ts_omit_tpm,ts_omit_completion,ts_omit_clientupdate,ts_omit_drive,ts_omit_relayserver,ts_omit_systray,ts_omit_serve,ts_omit_funnel,ts_omit_capture"

chmod -R u+w "$BUILD_DIR" 2>/dev/null || true
rm -rf "$BUILD_DIR" "$XCFRAMEWORK"
mkdir -p "$BUILD_DIR/ios/headers" "$BUILD_DIR/sim/headers" "$OUT_DIR"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
IOS_CLANG="$(xcrun --sdk iphoneos --find clang)"
SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
SIM_CLANG="$(xcrun --sdk iphonesimulator --find clang)"

# Clone tailscale.com module via APFS CoW outside GOMODCACHE and patch netns_darwin.go
# so ONLY UDP sockets (magicsock WireGuard + STUN) bind to the active physical interface
# when UDP direct bypass is enabled, while TCP controlplane/DERP stay Fake-IP proxy compatible.
TS_MOD_DIR="$(cd "$CORE_DIR" && go list -m -f '{{.Dir}}' tailscale.com)"
PION_MOD_DIR="$(cd "$CORE_DIR" && go list -m -f '{{.Dir}}' github.com/pion/webrtc/v4)"
GO_VER="$(awk '/^go / {print $2; exit}' "$CORE_DIR/go.mod")"
TS_PATCH_DIR="$BUILD_DIR/ts-patched"
PION_PATCH_DIR="$BUILD_DIR/pion-webrtc-patched"
WORK_FILE="$BUILD_DIR/go.work"
cp -cR "$TS_MOD_DIR" "$TS_PATCH_DIR" 2>/dev/null || cp -R "$TS_MOD_DIR" "$TS_PATCH_DIR"
cp -cR "$PION_MOD_DIR" "$PION_PATCH_DIR" 2>/dev/null || cp -R "$PION_MOD_DIR" "$PION_PATCH_DIR"
python3 "$ROOT_DIR/scripts/patch_tailscale_magicsock.py" "$CORE_DIR" "$TS_PATCH_DIR" "$PION_PATCH_DIR"
cat > "$WORK_FILE" <<EOF
go $GO_VER

use $CORE_DIR

replace tailscale.com => $TS_PATCH_DIR
replace github.com/pion/webrtc/v4 => $PION_PATCH_DIR
EOF
echo "==> Using UDP-only netns workspace: $WORK_FILE (go $GO_VER)"

build_slice() {
    local slice_name="$1"
    local sdk_path="$2"
    local clang_bin="$3"
    local target_triple="$4"
    local out_subdir="$5"

    echo "==> Building TailBridge ($slice_name: $target_triple)..."
    local cc_wrapper="$BUILD_DIR/cc_${slice_name}.sh"
    cat > "$cc_wrapper" <<EOF
#!/usr/bin/env bash
exec "$clang_bin" -isysroot "$sdk_path" -target "$target_triple" "\$@"
EOF
    chmod +x "$cc_wrapper"

    (
        cd "$CORE_DIR"
        GOWORK="$WORK_FILE" \
        CGO_ENABLED=1 \
        GOOS=ios \
        GOARCH=arm64 \
        CC="$cc_wrapper" \
        CXX="$cc_wrapper" \
        CGO_CFLAGS="-fobjc-arc -isysroot $sdk_path -target $target_triple" \
        CGO_LDFLAGS="-isysroot $sdk_path -target $target_triple" \
        go build \
            -buildmode=c-archive \
            -tags "$TS_TAGS" \
            -trimpath \
            -o "$out_subdir/libtailbridge.a" \
            ./capi
    )

    mv "$out_subdir/libtailbridge.h" "$out_subdir/headers/libtailbridge.h"
    cp "$CORE_DIR/capi/tailbridge_types.h" "$out_subdir/headers/tailbridge_types.h"
    cat > "$out_subdir/headers/module.modulemap" <<'EOF'
module TailBridge {
    header "libtailbridge.h"
    export *
}
EOF
}

build_slice "iphoneos-arm64" "$IOS_SDK" "$IOS_CLANG" "arm64-apple-ios${MIN_IOS_VERSION}" "$BUILD_DIR/ios"
build_slice "iphonesimulator-arm64" "$SIM_SDK" "$SIM_CLANG" "arm64-apple-ios${MIN_IOS_VERSION}-simulator" "$BUILD_DIR/sim"

echo "==> Packaging TailBridge.xcframework..."
xcodebuild -create-xcframework \
    -library "$BUILD_DIR/ios/libtailbridge.a" \
    -headers "$BUILD_DIR/ios/headers" \
    -library "$BUILD_DIR/sim/libtailbridge.a" \
    -headers "$BUILD_DIR/sim/headers" \
    -output "$XCFRAMEWORK"

echo "==> Done: $XCFRAMEWORK"
ls -lh "$BUILD_DIR/ios/libtailbridge.a" "$BUILD_DIR/sim/libtailbridge.a"
