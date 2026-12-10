# Testing

Compilation proves that the layers fit together. Device Hub's tests also cover
state transitions, parser boundaries, media generations, input transforms,
teardown, and the real device path.

## Local verification

Use the repository's `mise` tasks rather than invoking individual toolchains
with ad hoc flags:

```sh
mise run test
mise run lint
mise run previews
mise run build
```

Run `mise run ci` before submitting a change. Documentation-only changes run
fast repository checks; product changes run the complete Swift and Rust test,
source-check, generated-project, app-build, and visual validation suite. Set
`DEVICE_HUB_FULL_CI=1` to force every gate locally.

Publication uses `git signoff-push`, which runs `mise run ci` against the exact
clean commit before pushing. There is no GitHub Actions workflow. The complete
gate runs SwiftFormat, SwiftLint, ShellCheck, jscpd, Periphery, Rust tests,
Swift package tests, protocol verification, previews, and the unsigned Release
build. Heavy builds and simulator-bound verification run serially.

`mise run format:check` passes SwiftFormat the tracked Swift files by name.
SwiftFormat skips files that carry the macOS hidden flag when it scans a
folder, and files in some checkouts (for example under `.worktrees/`) can end
up with that flag. The check fails if no files were checked.

## Mac host tests of the native boundary

`mise run test:live-macos` builds `Sources/DeviceHubLive` (the Swift side of
the C boundary) for macOS and runs `Tests/DeviceHubLiveTests` on this Mac. It
uses no simulator and no device, and it is part of `mise run test`. The test
bundle links the macOS slice of the Rust XCFramework, so the run also proves
that slice links.

The same run builds the `dh-agent` tool and checks the real process:

- once with a verb it does not have, which it refuses before it touches a
  socket or a device;
- once as a daemon in a private temporary directory, which the script stops
  with `SIGTERM`. The daemon must exit with status `0`, print one success
  line, and remove its socket. Only a real process can show that the
  signal path works. The script expects `not_allowed` from `status` with
  no allowlist, so it reads no stored pairing, starts no network browse,
  and reaches no device;
- once as an MCP server with no daemon running. The script sends
  `initialize` and `tools/list`, closes stdin, and checks two reply lines,
  all 12 tools, exit status `0`, and empty stderr.

The script never runs `dh-agent pair`: pairing advertises on the network and
writes to the login Keychain. The package tests drive it with a test
transport instead.

The rest of the tool's behaviour is tested in the package
(`DeviceHubAgentTests` and `DeviceHubAgentShellTests`, part of
`mise run test:swift`); the socket tests use a fresh directory under the
temporary directory.

Pairing-store timeout tests hold a synthetic roster read open. They check
that `devices` and `connect` time out before discovery or a session starts,
later requests fail fast while the read is pending, and `status` still
answers. They also check a retry after the read finishes. Socket tests cover
both a stop signal and idle shutdown while the read is still pending. All of
these tests use a fake store.

The controller's test transports deliver decoded frames on a session's frame
stream, as the real transport does, never as session events. Screenshot tests
use small synthetic images made in the test: one red corner on a blue field
shows which way an image was turned. No test uses a real screen.

Gesture timing tests replace the pauses with a recorder, so the tests run
without waiting for a hold or movement. Geometry tests cover all four
orientations against the app's own coordinate mapper.

Keyboard tests use synthetic text and fake sessions to check strict request
and CLI parsing, redaction, whole-string validation before sending, one tap
per character, readiness, and release after an interrupted send. Shell tests
exercise the adapter against the same US-layout map the native encoder uses.

Button tests check all six tap mappings in fake sessions, strict request
fields, and refusal without replay when input is unavailable. CLI tests use
a local socket to check that invalid arguments return usage before sending.

Allowlist tests check default denial, rejection before transport work,
and release followed by disconnect after revocation. Shell tests exercise
local edits, malformed IDs and files, file permissions, and daemon reads
in temporary directories. Pairing tests check that pairing leaves the
allowlist untouched.

Rate limit tests advance a fake clock through the exact one-second boundary.
They check all six input verbs, independent device budgets, rejected requests,
reconnects, and release at the limit. CLI tests check the configuration bounds.

Action log tests read the file from the fake transport as input is sent.
They check that each line contains only a timestamp and verb by default.
With `--log-coordinates`, they check that only touch actions add their
requested screenshot pixels. They also check owner-only permissions and
refusal when the logger is missing or the file is unsafe. A tiny rotation
limit exercises replacement of the previous file and failure to rotate.

`AgentMCPServerTests` feed JSON lines directly into the MCP translator
with injected daemon and file operations. They cover version negotiation,
tool schemas and daemon requests, fixed errors, and screenshot image and
metadata delivery with the file path omitted. An `AgentToolTests` case
runs the MCP loop through EOF against the real Unix socket daemon with a
fake transport, checking initialization, tool discovery, and a `devices`
call. The test fails if the MCP command tries to build its own transport.

Run `mise run setup` in a new checkout or worktree before this task. If
Xcode plans a build while `Rust/Artifacts/DeviceHubFFI.xcframework` is
missing, it can keep reporting the framework as missing after it is built.

The Mac build uses three targets of its own in `project.yml`
(`DeviceHubPrivateMediaMac`, `DeviceHubLiveMac`, `DeviceHubLiveMacTests`) and
the `DeviceHubLiveMac` scheme. The iOS targets and the `DeviceHub` scheme are
not shared with it. Two things are iOS-only and stay out of the Mac build:
the installed-app reporter with its tests, and the UIKit keyboard responder
tests. In `DeviceHubCurrentDeviceName.swift` the UIKit and MobileGestalt
lookups sit behind `#if canImport(UIKit)`; the rest of the file is shared.

## Simulator ownership

`mise run test:app`, `mise run test:media`, and snapshot recording each own one
fresh simulator for that test run. The app-test script first builds for the
generic iOS Simulator destination, then creates and boots the selected device.
On home Macs, setup applies `~/.config/simslim/codex.json` to that exact UDID
and immediately verifies it before boot. Each device name contains ` - Codex `
so an interrupted run can be distinguished from other simulators. GitHub-hosted
runners without SimSlim and its profile use the same exact-device lifecycle
without the host-specific profile.

Visual references are recorded and compared on the helper's default iPhone
model (currently iPhone 17 Pro). The matrix supplies iPhone and iPad view sizes
and traits. Use an iPad simulator for interactive window-resize checks, not to
record the shared references: UIKit text rasterization still depends on the
underlying simulator's display scale.

Native XCTest and snapshot runs keep one raw log and `.xcresult` per pass under
`DERIVED_DATA_PATH/TestEvidence/DeviceHub` by default. Set
`DEVICE_HUB_TEST_EVIDENCE_DIR` to an absolute caller-owned evidence folder
outside the repository instead. The shared runner prints a compact status,
elapsed time, and artifact paths; failures include a bounded diagnostic excerpt
while the full log and result bundle stay in that evidence folder. Swift
package, Rust, protocol, and app-build logs stay under
`DERIVED_DATA_PATH/RunOutputs`.
`test-app` reuses one `DERIVED_DATA_PATH` for preflight, live tests, snapshots,
and the final app build. Dead-code analysis keeps its package index under that
root's `Periphery/DeviceHubKit` child.

The setup helper is also available for a one-off UI run. It prints the exact
UDID and task-owned name as tab-separated fields; pass both back unchanged for
validation and cleanup. A specific model can be selected by its exact Xcode
device-type name:

```sh
IFS=$'\t' read -r UDID CREATED SIM_NAME < <(
  python3 BuildSupport/simulator_setup.py prepare --name device-hub-ui \
    --device-type 'iPad Pro 13-inch (M4)'
)
python3 BuildSupport/simulator_setup.py validate-task --udid "$UDID" --name "$SIM_NAME"
python3 BuildSupport/simulator_setup.py cleanup --udid "$UDID" --name "$SIM_NAME"
```

The default is the standard iPhone (currently iPhone 17 Pro) on the newest
installed iOS 27.0-or-later runtime that supports it. A newer runtime that
offers only another model, such as the two-screen iPhone Duo, is used only
when that model is asked for with `--device-type`, or when no installed
runtime supports the standard iPhone. The app smoke test drives the first
screen through AXe, which was observed not to focus a text field on the
iPhone Duo's cover display, so the two-screen model is opt-in. To test the
stable floor explicitly, add `--runtime-version 27.0` and choose a phone or
iPad listed as supported by that runtime, for example:

```sh
python3 BuildSupport/simulator_setup.py prepare --name device-hub-ios-270 \
  --runtime-version 27.0 --device-type 'iPhone 17 Pro'
```

The helper checks Xcode's supported-device metadata before creating the exact
runtime/model pair. The iPhone Duo remains a 27.1 runtime device.

Cleanup restores and verifies stock simulator services through SimSlim before
shutting down and deleting only that exact task-owned UDID. If a run is
interrupted or cleanup cannot be proven, inspect that device's exact identity
and state, then use the helper's `cleanup` command with its original UDID and
name before retrying. Do not add a host-wide lease, lock, or watcher.

The old `codex-simulator-lease` prerequisite in the repository agent guide is
retired. The maintained `BuildSupport/simulator_setup.py` helper owns allocation,
SimSlim verification, and exact-device cleanup. Coordinate a shared renderer
with its current owner before changing pose; never create a second device to
work around that owner's active use.

For Duo folded-control verification, build generically first, then use a real
27.1 `iPhone Duo` from the helper and launch `--device-hub-fixture live`. Capture
the actual half-open hierarchy and run:

```sh
python3 BuildSupport/accessibility_contract.py --screen folded-live /absolute/path/to/half-open-axe.json
```

The unfixed app lacks Home, Lock, Keyboard, Rotate, and Remote Controls outside
the menu. After the change, the direct controls must occupy the lower area and
the same session's remote image the upper area. Check both themes, rotate,
open/close the native keyboard, and fold back to flat/cover without relaunching.
Run the existing `--screen live` check after flattening to prove the bottom
controls disappear. Inspect the screenshots as well as the hierarchy; this
text-only contract cannot establish pose, geometry, or remote hit accuracy.

To add only a new snapshot method's references, run
`DEVICE_HUB_RECORD_SNAPSHOTS=1 DEVICE_HUB_RECORD_SNAPSHOT_TEST=RemoteSessionFoldedControlsSnapshotTests Scripts/test-app.sh`.
The selector narrows only recording; the subsequent verification still runs
every visual snapshot. Inspect existing reference changes before accepting any.

## Regression strategy

For a reproducible defect:

1. Capture the failure at the smallest owning boundary.
2. Add a regression and verify that it fails.
3. Fix the underlying cause.
4. Rerun the focused regression and the real reproduction.
5. Run the broader task for every affected layer.

Prefer real fixtures and temporary directories. Stub live network and device
services only where deterministic tests cannot own them.

`RemoteSessionStopPolicyTests` covers roster and selection changes, pairing,
Retry, lifecycle, and cleanup around Stop Viewing. It verifies that an
eligible explicit Start can connect when an offline target returns.
`RemoteCanvasStopPresentationTests` checks the stopped placeholder copy and
when it offers Start.

## Protocol coverage

The protocol suites should prove that:

- cancelling pairing removes the advertisement and commits no record;
- relaunching can reconnect with an existing pair record;
- provisional pairing records recover safely across interruption;
- forged pairing and pair-verify signatures are rejected;
- authentication failure never starts pairing implicitly;
- malformed lengths, padding, packets, and codec units fail closed;
- screenshot delivery precedes the live display transition;
- orientation and letterbox transforms map to the intended target pixel;
- turning the iPad without a new video configuration relabels the following
  frames once, a Rotate reply does the same, a failed or unusable orientation
  check keeps the session and the last orientation, a check that is never
  answered stops further checks, and a portrait-shaped
  stream is never labelled landscape (the Rust tests drive the real control
  loop with a scripted orientation service);
- cancellation releases touches, buttons, keys, and modifiers;
- stale events from an earlier connection generation are ignored;
- teardown reaches EOF without callbacks, leaks, or lingering advertisements;
- an unknown media owner returns Device Busy instead of being stopped;
- diagnostics remain typed, bounded, and redacted.

Session teardown is covered in the Swift package tests:
`DeviceSessionCoordinatorCleanupTests`, `RemoteSessionCleanupOutcomeTests`,
`RemoteSessionTeardownLifetimeTests`, `InputCleanupOutcomeTests`,
`NativeCommandExecutorTests`, and `TerminalCleanupCoordinatorTests`. They
check that an explicit release failure is kept, queued input is rejected after
it, disconnect throws and is idempotent (also after the transport owner is
destroyed), a replacement session waits for the old close, a removed session
keeps its cleanup owner, stale outcomes cannot change a successor, the warning
stays until Retry, and Retry replays nothing. A release arriving during
shutdown must join that shutdown's cleanup, with exact no-duplicate send and
cancel counts, and a successful cleanup must close without an error. These are
synthetic tests: they prove local reporting and fail-closed behavior, not that
a device physically released input.

The Rust suite covers the worker side with Tokio's paused clock. It injects a
release I/O failure and a socket that never completes, and checks the existing
three-second cleanup deadline. Ready-loop tests partially write and then stall
touch and button down and tap commands, cancel, and require bounded
unconfirmed cleanup, closed input readiness, and no later queued write.
Keyboard tests keep possibly delivered key state after their write is dropped,
and a failed release followed by a stalled one must keep the first failure.
Session tests cover kept cleanup failures through cancellation and its error
out, repeated cancel and free, and repeated cancellation after a worker panic
or with no callback dispatcher. Like the Swift tests, these do not show that a
device physically released input.

The Rust connection teardown tests run the live control and screenshot
paths over a synthetic tunnel peer. They read TCP packets and tunnel EOF
after the worker's current-thread runtime has exited. They check that
cancellation delivers held input release before service FINs and that
DisplayService receives no teardown request. They also cover a stalled
tunnel shutdown under the shared three-second connection close deadline,
preservation of input release success and failure, and the screenshot
service FIN. The effect on a real target's sharing indicator is unverified.

## Native video failure classification

`NativeVideoBoundaryTests.nativeFailureConsumerOrdering` uses real native
control and video streams to consume the same typed native failure media-first
and control-first. A native failure must keep its existing native mapping
rather than become a decoder error just because the media consumer runs
first. Decoder and bridge contract failures keep their existing
classification. The synthetic fixture does not execute the native callback
context, FFI or physical teardown, and it does not establish the cause of a
live display failure. Run it through `mise run test:swift`.

## Continuous trackpad scrolling

`RemoteScrollGestureTests` runs on the host and covers cumulative translation
from the pointer, drag and scroll contact ownership, cancellation, input
revocation, invalid geometry, and the existing coordinate mapper.
`RemoteTrackpadScrollTests` runs under the `DeviceHubVisualSnapshotTests` suite
selected by `mise run test:app`. Its synthetic UIKit callbacks check the
continuous-only recognizer configuration, immediate forwarding of the first
displacement, and release on terminal callbacks.

Use a physical trackpad to verify scroll direction, lift behavior, interaction
with clicks and drags, and the remote device's response.

## More menu stability

The session view redraws on every video frame. `RemoteSessionMenuEquatableTests`
checks that the More menu compares equal when only its closures are new and
differs when any visible content changes, so SwiftUI does not rebuild an open
menu between frames. `FoldedControlsEquatableTests` checks the same
for the folded controls, which hold the Clipboard menu. Whether an open menu stays steady during live video can
only be confirmed by hand on a device.

## Visual coverage

Render and inspect the preview or snapshot matrix for:

- iPhone portrait and landscape;
- iPad full screen and narrow Stage Manager windows;
- light and dark appearance;
- empty, pairing, connecting, live, offline, locked, Developer Mode off,
  local-network denied, Device Busy, and viewing-only states;
- accessibility text sizes, VoiceOver order, Reduce Motion, and increased
  contrast.

Clipping, overlap, unreadable hierarchy, dead controls, obscured remote pixels,
and stale-screen ambiguity block completion.

Use `mise run snapshots:record` when an intentional visual change requires new
iOS reference images. The task records the matrix and immediately reruns it in
comparison mode so stale or incomplete references cannot pass silently.

The committed references were recorded with Xcode 27.2 and its iOS 27.2 SDK.
Text metrics shift slightly between SDK versions, so the snapshot comparison
can fail with another Xcode even though the build is supported. When the
project moves to a different Xcode, re-record with `mise run snapshots:record`
and inspect every changed image: accept only text and spacing drift, never
missing, clipped, or overlapping content.

App integration launches the live fixture on a fresh iPhone simulator at compact
width and checks that Home, Lock, Keyboard, and Rotate appear only after opening
More Controls. Snapshot tests cover the five-button bar at regular width with
input enabled and disabled. Unit tests check that Rotate stays in More at both
widths. The live fixture uses the production navigation root and never connects
to a real device. Its session event and frame streams stay open until the app
disconnects; a completed event stream means the remote session ended. The
fixture's Settings-like display is mock service data, not a screenshot from a
physical device.

The visual suite also covers a portrait iPad encoded sideways in a landscape
frame. Run `DEVICE_HUB_RECORD_SNAPSHOT_TEST='DeviceHubVisualSnapshotTests/landscapeCodedPortraitIPad()' mise run snapshots:record`
to record just that reference and then compare the full matrix.

## Authorized-device verification

Protocol work should also be exercised on dedicated hardware owned by the
tester or explicitly authorized for the test. Verify visible target reactions
for taps, drags, keyboard input, and hardware controls; orientation and
letterbox accuracy; reconnection; sustained-motion quality; and bounded
teardown.

Preserve existing pairing identity and app data by default. Resetting pairing,
replacing identity, uninstalling the app, or deleting target data is not part
of ordinary verification.
