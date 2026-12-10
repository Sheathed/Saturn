#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles `native/saturn_audio_core` for Android ABIs using the Android NDK
# and installs `libsaturn_audio_core.so` into `android/app/src/main/jniLibs/<abi>/`.
#
# Environment overrides:
#   ANDROID_NDK_HOME     - explicit path to NDK root (auto-detected if unset)
#   SATURN_ANDROID_ABIS  - space-separated ABIs to build (default: "arm64-v8a armeabi-v7a x86_64")
#   SATURN_ANDROID_API   - Android minSdk API level (default: 28)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CRATE_DIR="$ROOT_DIR/native/saturn_audio_core"
JNI_LIBS_DIR="$ROOT_DIR/android/app/src/main/jniLibs"
API_LEVEL="${SATURN_ANDROID_API:-28}"
ABIS="${SATURN_ANDROID_ABIS:-arm64-v8a armeabi-v7a x86_64}"

find_ndk() {
  if [[ -n "${ANDROID_NDK_HOME:-}" && -d "$ANDROID_NDK_HOME" ]]; then
    echo "$ANDROID_NDK_HOME"
    return
  fi
  if [[ -n "${ANDROID_NDK_ROOT:-}" && -d "$ANDROID_NDK_ROOT" ]]; then
    echo "$ANDROID_NDK_ROOT"
    return
  fi
  local sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
  if [[ -d "$sdk/ndk" ]]; then
    local latest
    latest="$(ls -1 "$sdk/ndk" | sort -V | tail -n 1)"
    if [[ -n "$latest" && -d "$sdk/ndk/$latest" ]]; then
      echo "$sdk/ndk/$latest"
      return
    fi
  fi
  echo ""
}

NDK="$(find_ndk)"
if [[ -z "$NDK" ]]; then
  echo "ERROR: Android NDK not found. Set ANDROID_NDK_HOME or install NDK under \$ANDROID_HOME/ndk." >&2
  exit 1
fi

HOST_TAG="linux-x86_64"
case "$(uname -s)" in
  Darwin*) HOST_TAG="darwin-x86_64" ;;
  MINGW*|MSYS*|CYGWIN*) HOST_TAG="windows-x86_64" ;;
esac

TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/$HOST_TAG/bin"
SYSROOT="$NDK/toolchains/llvm/prebuilt/$HOST_TAG/sysroot"
if [[ ! -d "$TOOLCHAIN" ]]; then
  echo "ERROR: NDK LLVM toolchain not found at $TOOLCHAIN" >&2
  exit 1
fi

export ANDROID_NDK_HOME="$NDK"
export ANDROID_NDK="$NDK"
# Needed for CMake 4.x compatibility with audiopus_sys / oboe-sys CMakeLists.txt
export CMAKE_POLICY_VERSION_MINIMUM=3.5

build_abi() {
  local abi="$1"
  local target=""
  local clang_prefix=""
  local target_env=""
  local target_upper=""

  case "$abi" in
    arm64-v8a)
      target="aarch64-linux-android"
      clang_prefix="aarch64-linux-android${API_LEVEL}"
      target_env="aarch64_linux_android"
      target_upper="AARCH64_LINUX_ANDROID"
      ;;
    armeabi-v7a)
      target="armv7-linux-androideabi"
      clang_prefix="armv7a-linux-androideabi${API_LEVEL}"
      target_env="armv7_linux_androideabi"
      target_upper="ARMV7_LINUX_ANDROIDEABI"
      ;;
    x86_64)
      target="x86_64-linux-android"
      clang_prefix="x86_64-linux-android${API_LEVEL}"
      target_env="x86_64_linux_android"
      target_upper="X86_64_LINUX_ANDROID"
      ;;
    x86)
      target="i686-linux-android"
      clang_prefix="i686-linux-android${API_LEVEL}"
      target_env="i686_linux_android"
      target_upper="I686_LINUX_ANDROID"
      ;;
    *)
      echo "ERROR: Unsupported Android ABI: $abi" >&2
      exit 1
      ;;
  esac

  echo "[saturn_audio_core] Building $abi ($target) with NDK $(basename "$NDK")..."

  (
    cd "$CRATE_DIR"
    local sysroot_triple="$target"
    if [[ "$abi" == "armeabi-v7a" ]]; then
      sysroot_triple="arm-linux-androideabi"
    fi
    export "CC_${target_env}=$TOOLCHAIN/${clang_prefix}-clang"
    export "CXX_${target_env}=$TOOLCHAIN/${clang_prefix}-clang++"
    export "AR_${target_env}=$TOOLCHAIN/llvm-ar"
    export "CARGO_TARGET_${target_upper}_LINKER=$TOOLCHAIN/${clang_prefix}-clang"
    # Point bindgen (used by rquickjs-sys on Android) at the NDK sysroot instead of host /usr/include
    local bindgen_args="--sysroot=$SYSROOT -I$SYSROOT/usr/include -I$SYSROOT/usr/include/$sysroot_triple"
    export "BINDGEN_EXTRA_CLANG_ARGS_${target_env}=$bindgen_args"
    export BINDGEN_EXTRA_CLANG_ARGS="$bindgen_args"
    # 16KB ELF page-size alignment for Android 15+ devices + static C++ runtime
    # for Oboe's C++ symbols (e.g. __cxa_pure_virtual) without needing libc++_shared.so
    export RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384 -C link-arg=-lc++_static -C link-arg=-lc++abi"

    cargo build --release --target "$target"
  )

  mkdir -p "$JNI_LIBS_DIR/$abi"
  cp "$CRATE_DIR/target/$target/release/libsaturn_audio_core.so" "$JNI_LIBS_DIR/$abi/libsaturn_audio_core.so"
  echo "[saturn_audio_core] Installed $JNI_LIBS_DIR/$abi/libsaturn_audio_core.so"
}

for abi in $ABIS; do
  build_abi "$abi"
done
