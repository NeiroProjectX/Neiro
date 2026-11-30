#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_dir="${NEIRO_DSP_BUILD_DIR:-$repo_dir/build/audio-dsp}"
compiler="${CC:-cc}"
sanitizer="${NEIRO_DSP_SANITIZER:-none}"
flags=(-std=c11 -Wall -Wextra -Werror -O2)
libraries=(-lm -pthread)

case "$sanitizer" in
  none) ;;
  address|undefined|thread)
    flags+=(-g "-fsanitize=$sanitizer" -fno-sanitize-recover=all)
    ;;
  *) printf 'Unsupported sanitizer: %s\n' "$sanitizer" >&2; exit 2 ;;
esac

if [[ "$(uname -s)" == Darwin ]]; then
  libraries+=(-framework Accelerate -framework MediaToolbox -framework CoreMedia -framework CoreFoundation)
  printf '%s\n' 'Testing the Apple Accelerate DSP backend. This does not exercise AVPlayer or a real audio route.'
else
  printf '%s\n' 'Testing the portable coefficient/state verification backend. This does not validate Apple Accelerate or MTAudioProcessingTap.'
fi

mkdir -p "$build_dir"
"$compiler" "${flags[@]}" \
  "$repo_dir/NeiroApp/Sources/Services/AudioDSPCore.c" \
  "$repo_dir/tools/audio_dsp_tests.c" \
  "${libraries[@]}" -o "$build_dir/audio_dsp_tests"
"$build_dir/audio_dsp_tests"
