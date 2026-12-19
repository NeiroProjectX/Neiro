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
ARCHIVE_STAMP="$(python3 - "$ROOT" "$CACHE_VARIANT" "${IPHONEOS_DEPLOYMENT_TARGET:-17.0}" "${SDKROOT##*/}" <<'PY'
import hashlib, os, sys
root, variant, target, sdk = sys.argv[1:5]
h = hashlib.sha256(f"{variant}|{target}|{sdk}\n".encode())
for rel in ("tools/build_archive_dependencies.sh", "NeiroApp/NativeArchive", "ThirdParty"):
    full = os.path.join(root, rel)
    if os.path.isfile(full):
        files = [full]
    elif os.path.isdir(full):
        files = sorted(
            os.path.join(dp, fn)
            for dp, _, fns in os.walk(full)
            for fn in fns
        )
    else:
        files = []
    for path in files:
        if not os.path.isfile(path):
            continue
        h.update(os.path.relpath(path, root).encode())
        with open(path, "rb") as f:
            while chunk := f.read(65536):
                h.update(chunk)
print(h.hexdigest())
PY
)"
CACHE_ROOT="${NEIRO_ARCHIVE_CACHE_DIR:-$WORK/cache}"
CACHE_LIB="$CACHE_ROOT/$CACHE_VARIANT/libneiroarchive_combined.a"
CACHE_STAMP_FILE="$CACHE_ROOT/$CACHE_VARIANT/libneiroarchive_combined.sha256"
if [[ -s "$CACHE_LIB" && -f "$CACHE_STAMP_FILE" && "$(cat "$CACHE_STAMP_FILE")" == "$ARCHIVE_STAMP" ]]; then
  cp "$CACHE_LIB" "$OUTPUT/libneiroarchive_combined.a"
  exit 0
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

mkdir -p "$(dirname "$CACHE_LIB")"
cp "$OUTPUT/libneiroarchive_combined.a" "$CACHE_LIB"
printf '%s\n' "$ARCHIVE_STAMP" > "$CACHE_STAMP_FILE"
