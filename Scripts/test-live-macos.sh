#!/usr/bin/env bash
set -euo pipefail

# Builds Sources/DeviceHubLive and the dh-agent tool for macOS, runs the
# boundary tests on this Mac, and checks the built tool.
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

if (( TEST_STATUS != 0 )); then
  exit "$TEST_STATUS"
fi

# Launch the built tool. This command line is refused before any socket or
# device is touched, so it proves that the tool links and starts.
TOOL="$DERIVED_DATA_PATH/Build/Products/Debug/dh-agent"
set +e
TOOL_OUTPUT="$("$TOOL" no-such-verb)"
TOOL_STATUS=$?
set -e
if (( TOOL_STATUS != 1 )) || [[ "$TOOL_OUTPUT" != *'"unknown_verb"'* ]]; then
  echo "dh-agent did not refuse an unknown verb as expected (exit $TOOL_STATUS)." >&2
  exit 1
fi

# Run a real daemon in a private directory and stop it with SIGTERM. It has
# no pairing, so it cannot reach a device. It must exit cleanly, print one
# success line, and remove its socket.
SOCKET_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/dh-agent-check.XXXXXX")"
export DH_AGENT_SOCKET_DIRECTORY="$SOCKET_DIRECTORY"
"$TOOL" serve >"$RUN_DIRECTORY/serve.out" &
SERVE_PID=$!
SERVE_READY=0
for _ in $(seq 1 100); do
  SERVE_PROBE="$("$TOOL" status --device synthetic 2>/dev/null)" || true
  if [[ "$SERVE_PROBE" == *'"not_allowed"'* ]]; then
    SERVE_READY=1
    break
  fi
  sleep 0.1
done
if (( SERVE_READY == 1 )); then
  kill -TERM "$SERVE_PID"
else
  kill -KILL "$SERVE_PID" 2>/dev/null || true
fi
set +e
wait "$SERVE_PID"
SERVE_STATUS=$?
set -e
SERVE_OUTPUT="$(<"$RUN_DIRECTORY/serve.out")"
SOCKET_LEFT=0
[[ -e "$SOCKET_DIRECTORY/agent.sock" ]] && SOCKET_LEFT=1
rm -f "$SOCKET_DIRECTORY/agent.sock" "$SOCKET_DIRECTORY/agent.lock"
rmdir "$SOCKET_DIRECTORY"
if (( SERVE_READY != 1 || SERVE_STATUS != 0 || SOCKET_LEFT != 0 )) \
  || [[ "$SERVE_OUTPUT" != '{"ok":true}' ]]; then
  echo "dh-agent serve did not start, or did not stop cleanly on SIGTERM" \
    "(ready $SERVE_READY, exit $SERVE_STATUS, socket left $SOCKET_LEFT)." >&2
  exit 1
fi
echo "dh-agent launch and signal checks passed."

# MCP tool discovery works with no daemon running and exits on stdin EOF.
MCP_SOCKET_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/dh-agent-mcp-check.XXXXXX")"
set +e
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke-test","version":"1"}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | DH_AGENT_SOCKET_DIRECTORY="$MCP_SOCKET_DIRECTORY" "$TOOL" mcp \
    >"$RUN_DIRECTORY/mcp.out" 2>"$RUN_DIRECTORY/mcp.err"
MCP_STATUS=$?
set -e
rmdir "$MCP_SOCKET_DIRECTORY"
if (( MCP_STATUS != 0 )) || [[ -s "$RUN_DIRECTORY/mcp.err" ]]; then
  echo "dh-agent mcp did not exit cleanly with empty stderr (exit $MCP_STATUS)." >&2
  exit 1
fi
python3 - "$RUN_DIRECTORY/mcp.out" <<'PYTHON'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as output:
    lines = output.readlines()
assert len(lines) == 2 and all(line.endswith("\n") for line in lines), "Expected two MCP reply lines"
initialized, listed = map(json.loads, lines)
assert initialized["id"] == 1 and initialized["result"]["protocolVersion"] == "2025-06-18"
assert listed["id"] == 2 and len(listed["result"]["tools"]) == 12, "Expected 12 MCP tools"
PYTHON
echo "dh-agent MCP check passed."
