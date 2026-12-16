#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
cargo build --manifest-path "$ROOT_DIR/Cargo.toml" --release -p tailcore-ffi
ls -lh "$ROOT_DIR/target/release/libtailcore_ffi.a"
