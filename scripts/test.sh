#!/bin/bash
# Runs NAMKit tests on the GPU (xcodebuild compiles MLX's Metal shaders).
# NAM_INPUT_WAV=path/to/input.wav enables the data-prep test.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -z "${NAM_INPUT_WAV:-}" ] && [ -f Support/input.wav ] && export NAM_INPUT_WAV="$PWD/Support/input.wav"
TEST_RUNNER_NAM_INPUT_WAV="${NAM_INPUT_WAV:-}" xcodebuild test -scheme NAMCapture-Package \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode \
  -skipMacroValidation -skipPackagePluginValidation "$@"
