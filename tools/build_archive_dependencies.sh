#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v cmake >/dev/null || { echo 'CMake 3.20+ is required to build subtitle decoders (brew install cmake).' >&2; exit 2; }
command -v python3 >/dev/null || { echo 'Python 3.11+ is required to verify subtitle decoder sources.' >&2; exit 2; }
command -v xcrun >/dev/null || { echo 'The iOS archive dependency build requires Xcode.' >&2; exit 2; }

: "${BUILT_PRODUCTS_DIR:?Run this script from the NeiroArchiveDependencies Xcode target}"
: "${TARGET_TEMP_DIR:?Missing Xcode target temporary directory}"
: "${SDKROOT:?Missing Xcode SDK path}"
: "${ARCHS:?Missing Xcode architectures}"

OUTPUT="$BUILT_PRODUCTS_DIR/NeiroArchiveNative"
WORK="$TARGET_TEMP_DIR/SubtitleArchive"
mkdir -p "$OUTPUT" "$WORK"

CACHE_VARIANT="${CONFIGURATION:-Release}-${PLATFORM_NAME:-unknown}-${ARCHS// /-}"
CACHE_LIB=""
if [[ -n "${NEIRO_ARCHIVE_CACHE_DIR:-}" ]]; then
  CACHE_LIB="$NEIRO_ARCHIVE_CACHE_DIR/$CACHE_VARIANT/libneiroarchive_combined.a"
  if [[ -s "$CACHE_LIB" ]]; then
    cp "$CACHE_LIB" "$OUTPUT/libneiroarchive_combined.a"
    exit 0
  fi
fi

LIBRARIES=()
for ARCH in $ARCHS; do
  NATIVE_BUILD="$WORK/$ARCH"
  cmake -S "$ROOT/NeiroApp/NativeArchive" -B "$NATIVE_BUILD" \
    -DCMAKE_BUILD_TYPE="${CONFIGURATION:-Release}" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_SYSROOT="$SDKROOT" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}" \
    -DCMAKE_C_COMPILER="$(xcrun --find clang)" \
    -DCMAKE_CXX_COMPILER="$(xcrun --find clang++)" \
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
    -DENABLE_WERROR=OFF
  cmake --build "$NATIVE_BUILD" --target neiroarchive --parallel "${NEIRO_ARCHIVE_BUILD_JOBS:-4}"
  COMBINED="$NATIVE_BUILD/libneiroarchive_combined.a"
  xcrun libtool -static -o "$COMBINED" \
    "$NATIVE_BUILD/libneiroarchive.a" \
    "$NATIVE_BUILD/libneiro_unrar.a" \
    "$NATIVE_BUILD/libarchive/libarchive/libarchive.a" \
    "$NATIVE_BUILD/xz/liblzma.a" \
    "$NATIVE_BUILD/zlib/libz.a"
  LIBRARIES+=("$COMBINED")
done
xcrun lipo -create "${LIBRARIES[@]}" -output "$OUTPUT/libneiroarchive_combined.a"

if [[ -n "$CACHE_LIB" ]]; then
  mkdir -p "$(dirname "$CACHE_LIB")"
  cp "$OUTPUT/libneiroarchive_combined.a" "$CACHE_LIB"
fi
