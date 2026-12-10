# Architecture

## Shape

Device Hub follows a functional-core, imperative-shell architecture:

```text
DeviceHubApp
└── DeviceHubUI
    └── DeviceHubFeature
        ├── DeviceHubCore
        ├── DeviceHubDiagnostics
        └── DeviceHubClient
            └── DeviceHubTransport
                ├── DeviceHubPersistence
                ├── DeviceHubMedia
                └── DeviceHubFFI.xcframework
                    └── pinned and patched idevice
```

- `DeviceHubApp` composes dependencies and lifecycle only.
- `DeviceHubCore` owns pure values and derivations.
- `DeviceHubFeature` owns explicit TCA state, actions, effects, and cancellation.
- `DeviceHubUI` renders feature state and sends user intents.
- `DeviceHubClient` is the only contract visible to product features.
- `DeviceHubTransport` owns Swift/Rust lifetime bridging.
- `DeviceHubMedia` owns the complete-access-unit VideoToolbox boundary and
  latest-frame delivery.
- Swift owns Foundation/Network.framework Bonjour advertisement, browsing,
  resolution, and TXT validation. Rust owns pairing, tunnels, Remote Service
  Discovery, media, HID, and their structured tasks after Swift supplies a
  validated endpoint.
- `DeviceHubDiagnostics` accepts only a deliberately redacted event vocabulary.
- `DeviceHubAgent` is the pure core of the planned Mac controller described
  in [Agent control](AgentControl.md). It depends on `DeviceHubCore` and
  `DeviceHubClient` only, and the app does not link it.
- `DeviceHubAgentShell` is the controller's Unix socket, command line, and
  the parts of its live transport that differ from the app's. The `dh-agent`
  macOS tool target in `project.yml` is a thin `main` around it that also
  links the Mac build of `Sources/DeviceHubLive`. The app does not link
  either.

The app and every package hard-target iOS/iPadOS 27.0. There are no legacy
transport modes; any availability check must protect a specific API introduced
after the deployment floor.

## Session ownership

Each remote-session scene owns one active target. Every connection receives a
new `SessionGeneration` value. Asynchronous events carry that generation, and
reducers reject events from any prior generation. This ownership model keeps
sessions isolated and allows future iPadOS windows to host independent
connections.

Changing targets performs this sequence:

1. Disable input immediately.
2. Invalidate the current generation.
3. Release held touches, buttons, keys, and modifiers.
4. Cancel media.
5. Await bounded, idempotent teardown of the service streams, tunnel, and
   RemotePairing connection, in that order.
6. Clear the old image.
7. Create the next generation.

When the app becomes active again after being inactive with no session, it uses
the running availability stream's roster to reconnect a reachable paired
selection or waits for a reachable snapshot. If availability observation has
ended, it reloads the roster to start observation again.

Stop Viewing lasts for the lifetime of the feature across roster, selection,
and lifecycle changes. Automatic reconnection and cleanup completion honor
it. Only Start Viewing clears it, with an active app, a paired selection,
settled input cleanup, and no unacknowledged cleanup failure. Retry can
acknowledge failed cleanup while viewing stays stopped.

Freeing a Rust session cancels and joins its structured tasks. Its callback
context cannot be invoked after the corresponding free operation returns.
The Swift video consumer cancels its ingress bridge as soon as it exits,
refusing late access units while the rest of session teardown runs.

### Input cleanup outcome

`DeviceSession.disconnect` and the coordinator's `close` are async throwing.
All callers share one settled release-then-disconnect task: a release failure
does not skip the disconnect, and a replacement session cannot connect until
the previous close has settled. Only an explicit Retry acknowledges a failed
outcome and creates fresh ownership; no old commands or contacts carry over.

That shared task runs inside protected background time
(`BackgroundExecutionClient`), so every close path, including leaving the
foreground and a connection cancelled by backgrounding, can finish releasing
input and disconnecting before iOS suspends the app. The app installs a
UIKit background task that ends when the work finishes or when iOS signals
that background time is expiring; elsewhere the client just runs the work.
Protection keeps the process running; it does not change the reported
outcome, and expiry before the work finishes is not detected.

A terminal release joins its transport owner's complete cleanup task,
including native cancellation and device-claim release, instead of sending a
new command to a closed lane. The session control keeps an explicit settled
success or failure after cleanup, even when its weak transport owner is gone.
Only release may use that result; no recorded result and ordinary commands
still fail closed, and a failure cannot be replaced by a later success. The
session facade rejects every command, including release, during and after its
own disconnect.

The feature keeps the exact attempt and session cleanup owner after removing
the visible session. A matching teardown failure latches `inputCleanupFailed`
("Input Release Is Unconfirmed"). Late frames, readiness, foreground, roster
updates, selection, and Start Viewing cannot clear it, and cleanup results
from a superseded attempt cannot change its successor. A successful cleanup
is not proof that the device physically released input.

When a session ends (its event stream finishes or fails, or an update ends
it), the feature hands its cleanup to the coordinator and then drops the
visible session's transport identity. Late frames, updates, and command
results from the closed session no longer match it, so they cannot clear its
terminal error or re-enable input; the cleanup owner keeps the identity, so
that session's cleanup outcome is still reported.

The Rust worker's final input cleanup returns its outcome under one total
three-second deadline, still attempting the remaining known releases after a
failure. The first known release failure is kept in a slot shared by the
input cleanup state and the session's event emitter, so it survives a later
successful release, an interrupted cleanup future, and the suppression of
terminal callbacks during cancel and free. A cleanup failure takes priority
over an unrelated stream failure.

After input cleanup, the Rust worker keeps its runtime alive under a separate
three-second connection close deadline. The adapter drains the session's
queued service FINs, then the worker shuts down the tunnel transport and
the RemotePairing socket. Screenshot completion uses the same connection
sequence. Finishing teardown leaves the existing input release outcome intact.

Cancellation races the whole ready control loop, including awaited HID,
orientation, and media-control writes. If input was opened, the worker still
runs its cleanup instead of being dropped. Presses that may have been
delivered are recorded before their writes are awaited, and release state is
cleared only after a successful release. A caught worker panic after input
opened counts as an unknown release outcome. `dh_session_cancel` joins the
worker and returns the kept cleanup failure through its existing status and
error-out, also after the session has ended. `dh_session_free` proves the
handle was destroyed, not that the device released input.

## Dependency rules

- Features never receive raw Rust pointers, pair records, network addresses,
  RSD ports, service handles, RTP packets, or codec buffers.
- The live client does not silently become a fixture client.
- Test clients fail loudly for every unimplemented endpoint.
- Errors cross module boundaries as typed, redacted domain errors with a stage
  and retry classification.
- Long-lived observations use `AsyncStream` or `AsyncThrowingStream` with an
  explicit termination path.

## Build system

- mise is the supported entry point for setup, generation, builds, tests,
  linting, previews, and archives.
- XcodeGen owns the Xcode project definition.
- Reusable code remains in the local Swift package.
- Swift Testing is the only test framework.
- SwiftFormat, SwiftLint, Periphery, jscpd, XcodeGen, and AXe are verification
  gates.
- Rust source and `Cargo.lock` are pinned; the XCFramework is reproducibly built
  for arm64 device, arm64 simulator, and arm64 macOS. The app links only the
  iOS slices; the macOS slice serves host command-line tools.
- `Sources/DeviceHubLive` also builds as a macOS static library
  (`DeviceHubLiveMac` in `project.yml`) from the same files, so a host tool
  can use the same C boundary. Nothing in the iOS app depends on that target.
- Signing configuration is local and never committed. Unsigned simulator builds
  and locally signed device archives use the same generated project.

## Display geometry

Native dimensions describe the target's portrait touch space, even when a
portrait target encodes landscape-shaped frames. The decoder validates each
frame and carries its display turn on `RemoteDisplayFrame`. When a landscape-right
iPad frame already has the expected dimensions, the decoder selects a half turn.
This rule comes from one tested 13-inch iPad model. The canvas uses the display
turn as an image orientation without rotating pixel buffers. Layout and touch
mapping use the corrected native size and target orientation.

The target orientation comes from the Rust worker. It reads it at each new
video configuration, which must succeed, and between configurations about once
a second and after each Rotate, which may fail without ending the session. The
second path exists because turning some iPads does not change the video
configuration. See [Protocol security](ProtocolSecurity.md) for the rules.
