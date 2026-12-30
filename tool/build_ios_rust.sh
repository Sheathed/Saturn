#!/usr/bin/env bash
set -euo pipefail

# Builds `native/saturn_audio_core` as a static library for iOS (device or simulator)
# and installs `libsaturn_audio_core.a` into `ios/Runner/` for Xcode static linking.
#
# Run on macOS before `flutter build ios`:
#   ./tool/build_ios_rust.sh            # builds for physical iOS device (arm64)
#   ./tool/build_ios_rust.sh simulator  # builds for iOS Simulator (arm64)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CRATE_DIR="$ROOT_DIR/native/saturn_audio_core"
OUT_LIB="$ROOT_DIR/ios/Runner/libsaturn_audio_core.a"

MODE="${1:-device}"
if [[ "$MODE" == "simulator" ]]; then
  TARGET="aarch64-apple-ios-sim"
else
  TARGET="aarch64-apple-ios"
fi

echo "[saturn_audio_core] Building iOS staticlib for $TARGET..."
export CMAKE_POLICY_VERSION_MINIMUM=3.5
export IPHONEOS_DEPLOYMENT_TARGET=15.0

(
  cd "$CRATE_DIR"
  cargo build --release --target "$TARGET"
)

cp "$CRATE_DIR/target/$TARGET/release/libsaturn_audio_core.a" "$OUT_LIB"
echo "[saturn_audio_core] Installed $OUT_LIB"
