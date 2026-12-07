#!/usr/bin/env bash
set -euo pipefail

# Builds Sources/DeviceHubLive for macOS and runs its tests on this Mac.
# No simulator and no device are involved.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROCESS_GUARD="$ROOT/BuildSupport/process_guard.sh"
# shellcheck source=BuildSupport/process_guard.sh
source "$PROCESS_GUARD"
devicehub_require_guard test-live-macos 1200 "$0" "$@"
# shellcheck source=BuildSupport/check_xcode_toolchain.sh
source "$ROOT/BuildSupport/check_xcode_toolchain.sh"

# shellcheck source=BuildSupport/xcodebuild_test_output.sh
source "$ROOT/BuildSupport/xcodebuild_test_output.sh"

DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/DeviceHub}"
XCODEGEN_COMMAND="${XCODEGEN_COMMAND:-xcodegen}"
XCODEBUILD_COMMAND="${XCODEBUILD_COMMAND:-/usr/bin/xcodebuild}"

DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
if [[ ! -d "$DEVELOPER_DIR" ]]; then
  echo "Xcode developer directory does not exist: $DEVELOPER_DIR" >&2
  exit 1
fi
export DEVELOPER_DIR
devicehub_check_xcode_toolchain

OUTPUT_ROOT="$DERIVED_DATA_PATH/RunOutputs"
mkdir -p "$OUTPUT_ROOT"
RUN_DIRECTORY="$(mktemp -d "$OUTPUT_ROOT/devicehub-live-macos-test.XXXXXXXX")"

cd "$ROOT"
"$XCODEGEN_COMMAND" generate
set +e
devicehub_run_xcodebuild \
  devicehub-live-macos-tests \
  "$RUN_DIRECTORY/test.log" \
  "$RUN_DIRECTORY/test.xcresult" \
  1080 \
  "$XCODEBUILD_COMMAND" \
  test \
  -project "$ROOT/DeviceHub.xcodeproj" \
  -scheme DeviceHubLiveMac \
  -configuration Debug \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  -parallel-testing-enabled NO \
  -collect-test-diagnostics never \
  -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO
TEST_STATUS=$?
set -e

if ! python3 "$ROOT/BuildSupport/guarded_process.py" \
  --cleanup-selected-xcode-test-service-hub \
  --developer-dir "$DEVELOPER_DIR"; then
  echo "Could not clean up Xcode's detached test service." >&2
  exit 126
fi

exit "$TEST_STATUS"
