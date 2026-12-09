# Agent control

**In progress.** The Mac controller includes explicit pairing, a daemon,
an MCP adapter, a device allowlist, a per-device input rate limit, and a
local action log.
The `devices`, `connect`, `disconnect`, `status`, `release`, `screenshot`,
`tap`, `swipe`, `drag`, `type`, `key`, and `button` commands reach the daemon
over its socket. A tap, a swipe, `type`, and `key` have each been run once on
one iPad. `drag` and `button` have not been tried on a device.
`mcp` has not been tried with a device.
See [Order of work](#order-of-work) for the implementation sequence.

## Goal

Let an AI coding agent operate a paired iPad or iPhone the way a person does
through the Device Hub app: look at the screen, touch it, type, and press
hardware buttons. The agent gets a small set of verbs (`screenshot`, `tap`,
`swipe`, `drag`, `type`, `key`, `button`, `release`) from a headless
controller that runs on a Mac.

Nothing is plugged into the target, and nothing is installed on it. The
controller uses the same pairing, tunnel, display, and HID path the app
already uses, so the target stays on its normal network.

### Not in the first version

- An accessibility or element tree. The agent works from pixels.
- Audio, clipboard, file transfer, or app installation.
- Controlling a device from another machine over the network.
- Any change to the behavior of the existing iOS and iPadOS app.

## Decisions

| Question | Decision |
| --- | --- |
| Where does the controller run? | On macOS, as a command-line tool named `dh-agent`. |
| Which language? | Swift, linking `DeviceHubKit` and the `device-hub-ffi` Rust library. |
| How do commands reach a session? | A per-user daemon (`dh-agent serve`) holds the sessions. The CLI and the MCP server are clients of it over a Unix socket. |
| What does the CLI print? | One JSON object per command on standard output. |
| How do agents call it? | A stdio MCP server (`dh-agent mcp`) with one tool per verb. |
| Which coordinates does an agent use? | Pixels of the screenshot it was last given. |

### Why macOS

Coding agents already run on the developer's Mac, and a Mac can stay awake
and keep a session open. Running the controller inside the iOS app would put
it behind app lifecycle limits and would need a network listener on the
device to reach it.

### Why Swift and not a Rust-only tool

The Rust crate owns pairing, tunnels, service discovery, display transport,
and HID. Swift owns everything around it that the controller also needs:

- Bonjour browsing, resolution, and TXT validation;
- the Keychain pairing store and its crash-safe provisional records;
- HEVC decoding through VideoToolbox;
- the display-turn and touch-mapping rules in `DeviceHubCore`;
- the keyboard map, including the modifier ordering for shifted keys.

A Rust-only tool would have to write all of that a second time and keep two
copies in step. A Swift executable reuses the tested code instead.

### What already works on macOS, and what does not

Checked against the tree:

- `Packages/DeviceHubKit` already declares macOS as a platform, and
  `mise run test:swift` runs the package tests on the Mac host.
- `mise run test:rust` already builds and tests `device-hub-ffi` for the host.
- `Rust/Artifacts/DeviceHubFFI.xcframework` has a macOS slice
  (`aarch64-apple-darwin`) beside the iOS device and simulator slices.
- `Sources/DeviceHubLive`, the Swift side of the C boundary, builds for macOS
  as the `DeviceHubLiveMac` target, and `mise run test:live-macos` runs its
  tests on the Mac host. The installed-app reporter and the UIKit device-name
  lookup are iOS-only and are left out; the controller needs neither.
- `Sources/DeviceHubPrivateMedia` is compiled for macOS only because the
  shared boundary code names its types. The session path treats it as
  optional and the controller never creates it: video arrives as complete
  HEVC access units from Rust and is decoded by `DeviceHubMedia`.

## Shape

```text
agent (Claude Code, Codex, a script)
│
├── dh-agent mcp            stdio MCP server, one tool per verb
└── dh-agent <verb>         CLI, one JSON object per command
        │  Unix socket, owner-only, one JSON line each way
        ▼
    dh-agent serve          one daemon per user
    ├── DeviceHubAgent      pure core: requests, coordinates, typing plan,
    │                       gating, allowlist, rate limit, action log
    └── session per device
        └── DeviceHubClient → DeviceHubTransport → DeviceHubLive → DeviceHubFFI
```

- **`DeviceHubAgent`** is a new target in `Packages/DeviceHubKit`. It holds
  every decision as pure values and functions, so `mise run test:swift`
  covers it without a device. It depends on `DeviceHubCore` and
  `DeviceHubClient` only, and receives a `DeviceHubClient` like any feature.
  It never sees pair records, addresses, packets, or codec buffers.
  Three parts exist so far: the request and reply types (`AgentRequest`,
  `AgentReply`); `AgentDeviceSession`, which owns at most one session for
  one device and applies the readiness, no-replay, and release rules of the
  [safety model](#safety-model); and `AgentDaemon`, which answers requests
  one at a time and owns the sessions of every device.
- **`DeviceHubAgentShell`** is a second package target for the parts that
  touch the system: the Unix socket server and client, the command line
  (`AgentTool`), and the stdio MCP adapter. It lives in the package so that
  `mise run test:swift` can test it in a temporary directory.
  `AgentLiveClient` gives the controller its own Keychain item and keeps
  diagnostics in memory.
- **`dh-agent`** is a macOS tool target in `project.yml`. It is the process
  around `AgentTool`: signals in, JSON lines out, and composition of the
  live client. It links the Mac build of `Sources/DeviceHubLive` and the
  macOS slice of the XCFramework.
- The existing layering rule holds: the pure core does not know the shell.

### Why a daemon

Opening a session means pair-verify, two TLS layers, a userspace tunnel,
service discovery, and a first frame. That takes seconds, and an agent sends
many small actions. A long-lived owner also gives held input one place to be
released from, and gives "one controller per device" one place to be
enforced. A CLI that opened a session per command could do neither.

## Commands

Outside MCP mode, commands print one JSON object as their result and exit
`0` on success. On failure they print
`{"ok": false, "error": {"code": …, "message": …}}` and exit with a nonzero
status.
Error codes are a fixed list; messages never contain typed text, screen
contents, or addresses. Only `pair` prints progress before its result.
The `mcp` command streams [MCP replies](#mcp-tools) until stdin closes.

| Command | Effect |
| --- | --- |
| `dh-agent serve [--idle-seconds N] [--max-actions-per-second N] [--log-coordinates]` | Run the daemon in the foreground until signalled or idle. The default idle timeout is 900 seconds. The input limit defaults to 10 and accepts 1 to 100. Touch coordinate logging is off by default. |
| `dh-agent connect --device ID` | Open the session for one paired device. Waits up to 10 seconds for the network to show the device, then until the session is open or has failed. |
| `dh-agent disconnect [--device ID]` | Release input, then close the device's session. |
| `dh-agent devices` | List paired devices and whether the network shows each one now. Each entry also reports whether the device is allowed. |
| `dh-agent pair` | Run one explicit pairing attempt and print the code to enter on the target. See [Pairing and identity](#pairing-and-identity). |
| `dh-agent allow DEVICE` | Add the device ID to the local allowlist. |
| `dh-agent deny DEVICE` | Remove the device ID from the local allowlist. |
| `dh-agent mcp` | Serve MCP over standard input and output. |
| `dh-agent status [--device ID]` | Report the session phase, whether input is enabled, and the last close reason when available. |
| `dh-agent screenshot [--device ID] [--max-width N]` | Write the current upright image as a PNG and report its path, width, height, orientation, and the frame's age. |
| `dh-agent tap X Y [--device ID]` | Touch down, then up, at one point. |
| `dh-agent swipe X1 Y1 X2 Y2 [--ms N] [--device ID]` | Touch down, move along a line, then up. Movement defaults to 300 ms and accepts 0 to 10000 ms. |
| `dh-agent drag X1 Y1 X2 Y2 [--ms N] [--hold-ms N] [--device ID]` | Hold before moving. Movement defaults to 600 ms and the hold defaults to 500 ms. Each accepts 0 to 10000 ms. |
| `dh-agent type TEXT [--device ID]` | Type one text argument of 1 to 2000 characters as key taps. Quote it if it contains spaces. |
| `dh-agent key NAME [--mods cmd,shift,…] [--device ID]` | Tap one named key or character. Pass optional modifiers as a comma-separated list. |
| `dh-agent button NAME [--device ID]` | Tap `home`, `lock`, `siri`, `volume-up`, `volume-down`, or `mute`. Requires input readiness and can run before taking a screenshot. |
| `dh-agent release [--device ID]` | Release every key, touch, and button this controller may be holding. |

`--device ID` selects a target on session verbs. It may be omitted when exactly
one device has an open session; `connect` always needs it.

A session is opened only by an explicit `connect`. The daemon never opens
one on its own, and it does not reopen a session that has ended.

### Finding devices

The transport can open a session only for a device its network browse has
found and authenticated. The daemon starts that browse with the first
`devices` or `connect` request, and not before: a daemon that is only asked
for `status` reads no stored pairing and sends nothing on the network. The
browse then runs until the daemon stops. If the transport ends it, the next
`devices` or `connect` starts a new one.

`devices` answers at once with what is known:

```json
{"devices": [{"id": "…", "name": "…", "product_type": "…", "reachable": true, "allowed": true}], "ok": true}
```

Right after the browse starts, a device that is present may still be listed
with `"reachable": false`. `connect` therefore waits for the device itself:
an allowed device without a pairing fails at once with reason `needs_pairing`, and
an allowed, paired device that the network does not show within 10 seconds fails with
reason `device_offline`. Requests run one after another, so other requests
wait during that time. Shutdown does not wait: a `connect` that is still
looking for its device is refused as soon as the daemon is told to stop.

### Socket protocol

The daemon listens on a Unix stream socket,
`~/Library/Application Support/dh-agent/agent.sock`, inside a directory that
only the owner can enter (mode `0700`); the socket itself is mode `0600`.
The daemon also checks that the connecting process has the same user ID.
There is no TCP listener. The daemon refuses to start if the directory
belongs to someone else or lets anyone else in. Setting
`DH_AGENT_SOCKET_DIRECTORY` moves the directory, for the daemon and for the
commands that use it, including `allow` and `deny`. The same checks apply there.

A lock file beside the socket is held for the daemon's lifetime. A second
daemon cannot take it and refuses to start. The system frees the lock when
a daemon dies, so a socket file left by a dead daemon is replaced.

A client sends one line of JSON and reads one line of JSON:

```json
{"v": 1, "verb": "tap", "device": "…", "x": 512, "y": 384}
{"ok": true}
```

One connection carries one request and one reply. A request with an unknown
version, verb, or field is refused, and a line longer than 64 KiB is closed
unanswered. Requests run strictly one after another, across all devices.

On the wire, `type` requires a string field named `text`, and `button`
requires a string field named `name`. The `key` verb requires a string
field named `key` and accepts an optional `mods` array of strings. Omit
`mods` or pass an empty array for no modifiers. These fields are accepted
only by their respective verbs.

A failure reply names one code from a fixed list. The codes so far:

| Code | Meaning |
| --- | --- |
| `bad_request` | A malformed request, an unexpected field, an unknown button name, key name, or modifier, text outside the allowed length, or an empty or multiline ID in an allowlist edit. |
| `unsupported_version` | `v` is not `1`. |
| `unknown_verb` | The verb is not one the controller has. |
| `not_allowed` | The device is outside the allowlist. |
| `not_connected` | No session is open for the device. |
| `rate_limited` | The device has reached its input rate limit. The request is refused immediately. |
| `log_failed` | The daemon could not write the action log. No input was sent. |
| `not_ready` | A session is open, but input is not enabled yet. Nothing is queued. |
| `already_connected` | A session for the device is already open or opening. |
| `connection_failed` | The session could not be opened. |
| `send_failed` | The transport refused or lost the input. |
| `release_failed` | The release-all request could not be sent. |
| `device_required` | No device was named, and none or more than one has an open session. |
| `daemon_unavailable` | The daemon is not running, is shutting down, or closed the connection. |
| `daemon_running` | `serve` was asked to start while a daemon is already running. |
| `socket_unavailable` | The socket directory is unsafe, or its path is too long. |
| `pairing_failed` | The pairing attempt ended without a paired device, or was stopped. |
| `transport_unavailable` | `serve` or `pair` could not build the transport, so it did not start. |
| `store_unavailable` | The stored pairings or local allowlist could not be accessed, or the first pairing-store read timed out or is still pending (`store_timeout`). |
| `no_frame` | A session is open, but no picture of the screen has arrived on this connection yet. |
| `screenshot_failed` | The image could not be encoded or written. |
| `no_screenshot` | The daemon has yet to return a screenshot for the device. |
| `stale_screenshot` | The orientation, native size, or connection has changed since the last screenshot. |
| `out_of_bounds` | A touch point is outside the last screenshot. |
| `untypable_text` | The transport cannot translate a character or key combination. The keyboard request sends nothing. |

A failure that came from the transport also carries `"reason"`, one name
from the transport's own fixed list of errors, for example
`"incorrect_pairing_code"`, `"needs_pairing"`, or `"device_offline"`.

The `status` reply reports `phase` and `input_enabled`. It also reports
`frame_age_ms` when there is a live frame. It includes `close_reason` only
when the device is `disconnected` and a session for that device has ended
since the daemon started. The daemon keeps the reason in memory for that
device and clears it when a new session starts connecting.

`close_reason` uses a fixed vocabulary.

- A transport error uses the same fixed names as `reason` in error replies,
  such as `connection_lost`, `device_busy`, or `peer_authentication_failed`.
- `requested` means the controller closed the session after `disconnect`,
  shutdown, the idle timeout, or removal from the allowlist. After removal,
  `status` can read the reason once the device is allowed again. After shutdown,
  the daemon no longer answers `status`.
- `unknown` means the session ended without an error from the transport.

### MCP tools

`dh-agent mcp` speaks [JSON-RPC 2.0 over stdio][mcp-stdio], one UTF-8 JSON
object per line. It handles `initialize`, `ping`, `tools/list`, and
`tools/call`. Notifications such as `notifications/initialized` receive no
reply. The process exits with status `0` at end of input.
It supports MCP versions `2025-06-18`, `2025-03-26`, and `2024-11-05`.
It returns the client's version if supported and otherwise offers
`2025-06-18`.

Each valid tool call sends one request to the same daemon as the CLI.
The daemon owns the device sessions and access to the pairing store.
Tool schemas use the socket field names and reject undeclared arguments.
In the table, `?` marks an optional field and `device` is a string ID.

| Tool | Input |
| --- | --- |
| `devices` | none |
| `connect` | `device?` (pass the ID from `devices` to open a session) |
| `disconnect` | `device?` |
| `status` | `device?` |
| `release` | `device?` |
| `screenshot` | `device?`, `max_width?` (integer) |
| `tap` | `device?`, `x`, `y` (integers) |
| `swipe` | `device?`, `x1`, `y1`, `x2`, `y2`, `duration_ms?` (integers) |
| `drag` | `device?`, `x1`, `y1`, `x2`, `y2`, `duration_ms?`, `hold_ms?` (integers) |
| `type` | `device?`, `text` (string of 1 to 2000 US-layout characters) |
| `key` | `device?`, `key` (named key or single character), `mods?` (array of `cmd`, `ctrl`, `opt`, `shift`) |
| `button` | `device?`, `name` (one of the six button names) |

`screenshot` returns a PNG image and a text item with its width, height,
orientation, and frame age. The server defaults `max_width` to `1024`
pixels to limit the image sent to the model. Touch coordinates use pixels
of that returned image. Take a new screenshot after `stale_screenshot`.
The PNG path stays local to the controller. `devices` and `status` return
the daemon reply as compact JSON in one text item. Each `devices` entry includes `allowed`.
Other successful tools
return one text item with `ok`.

An unknown tool, a missing required field, or an undeclared argument returns
JSON-RPC error `-32602`. The daemon validates argument values. A daemon
error or a failure to reach it returns a tool result with `isError: true`
and one text item with the fixed controller error code and message.

Use the CLI to `pair` a device and `allow` its ID, then start the daemon
with `serve`. Allowlist edits are local CLI commands outside the MCP tool set.
For client configuration, see [Use the Mac controller from an AI coding agent](../README.md#use-the-mac-controller-from-an-ai-coding-agent).

[mcp-stdio]: https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#stdio

## Screenshots

The screenshot is the newest decoded frame of the live session, turned
upright with the frame's display turn and encoded as PNG. A frame that is
still current may be old, because a target sends no new frames while its
screen does not change; the result includes the frame's age.

The standalone screenshot operation in the Rust library opens its own
session, so it is not used while a control session is open.

The first picture of a session is a still image the target sends before
live video starts; a screenshot taken then returns that still. After a
reconnect, `screenshot` answers `no_frame` until the new connection has
delivered a picture, so an image from the old connection is never returned.

`--max-width` scales the image down for models with a size limit, keeping
its shape. An image already narrower is left alone. The result reports the
size of the image actually written:

```json
{"frame_age_ms": 40, "height": 2064, "ok": true, "orientation": "portrait", "path": "…/screenshots/….png", "width": 1548}
```

`orientation` is `portrait`, `portrait_upside_down`, `landscape_left`, or
`landscape_right`.

Images are written to `screenshots` inside the daemon's owner-only
directory, one owner-only file per device. Each is replaced by the next
screenshot of the same device. The directory is removed when the daemon
starts and when it stops, so nothing is left by a daemon that was killed.
Images are never logged. The daemon's socket reply carries the path.
The MCP server reads the PNG and sends it to the client as image content.

## Coordinates

An agent names a point by its pixel in the last screenshot it was given.
`(0, 0)` is the top-left pixel. The controller maps the centre of each pixel.

The daemon remembers the image size, native panel size, orientation, and
connection generation of the last screenshot it returned for each device.
CLI and MCP clients share this screenshot state and file. Use one client at a
time for screenshots and touches on a device so another capture cannot replace
the image or its geometry between those actions.
The daemon uses the image as the viewport for `RemoteCoordinateMapper`, the app's
touch transform for all four orientations. A screenshot scaled with
`--max-width` still maps across the whole panel.

The daemon refuses points outside the image and checks both endpoints of a
swipe or drag before sending any input. Touches require a screenshot and are
refused if the screen orientation, native panel size, or connection changes
after it was taken. Take a new screenshot before deciding where to touch.

A swipe or drag sends a move about every 16 ms and lifts at the endpoint.
If the gesture fails after attempting touch-down, the controller sends a
release-all request. The gesture holds the daemon's single request queue until
it ends, so the controller bounds the movement and hold durations.

## Keyboard

`type` accepts the printable US-layout characters that `NativeKeyboardMap`
already translates. A line feed (`\n`) or carriage return (`\r`) on its own
taps Return, a tab taps Tab, and a space taps Space. The controller checks
that every character can be translated before sending any taps. Each
character becomes one key tap.
The transport's existing encoder adds Shift for capitals and shifted symbols.

One `type` request holds the daemon queue and accepts 1 to 2000 characters.
The controller adds no pauses between taps. On the command line, `TEXT`
cannot begin with `--`, which starts an option.

`key` taps one named key (`return`, `escape`, `tab`, `delete`, `space`,
`up`, `down`, `left`, or `right`) or one character. It accepts the
modifiers `cmd`, `ctrl`, `opt`, and `shift` and uses the same translation
check as `type`. Both verbs use the normal input readiness gate and can
run without a screenshot.

If a send fails during `type` or the session loses readiness before the
next tap, the controller stops and attempts the release-all barrier before
reporting the failure. The reply gives no count of taps sent. Typed text and
key names never appear in the controller's logs, replies, or error messages.

Other layouts and text input through the pasteboard are open questions.

## Hardware buttons

The controller and app share the Rust HID path, which uses the opposite
physical volume button in upside-down portrait on all targets and in
landscape left on iPads. The transport queries the target's orientation for
volume presses and sends the named button if it cannot get a usable reading.

## Pairing and identity

The controller is its own controller, not a copy of an app install. It has
its own identity and its own pairing records, stored in the Mac login
Keychain under a service name that is distinct from the app's. Pairing with
the controller does not change an existing pairing with the app.

The Keychain item is a generic password with service
`DeviceHub.AgentControl.PairingVault`. Like the app's, it is not synchronized
and belongs to no access group. `pair`, `devices`, and `connect` can open it.

The store's Keychain code is the app's, unchanged. Its add, read, update,
and delete requests were checked once by hand from a command-line program on
macOS, with made-up data, and all succeeded.

The Keychain remembers which program stored an item. A copy of `dh-agent`
at another path is a different program to the Keychain, so macOS asks the
person at the Mac for permission the first time that copy reads the pairing
record. The daemon waits up to 15 seconds for the first pairing-store read in
a request. If the store still hasn't answered, the request fails with
`store_unavailable` and reason `store_timeout`. The daemon keeps serving, and
requests that need that read fail immediately until it finishes. Choose Always
Allow on the Mac's screen and try again. A replaced copy may be asked again.
Nobody can answer the prompt over SSH or from an agent.

Only the first store read for a request has this limit. The daemon waits for
it before starting discovery or opening a session. `devices` can also use a
recent discovery result without reading the store. A prompt during a later
store operation can still make the request wait, for example if you choose
Allow once.

`dh-agent pair` is always an explicit command run by a person. The
controller never starts pairing on its own, and an authentication failure
never falls back into pairing. These are the app's existing rules.

`pair` advertises the controller on the local network under the Mac's name,
and prints one line per step before its result:

```json
{"event": "advertising"}
{"code": "…", "event": "code"}
{"event": "saving"}
{"device": "…", "name": "…", "ok": true, "product_type": "…"}
```

The person chooses the controller on the target and types the code there.
The code is printed on standard output and nowhere else. `device` in the
result is the ID to pass to `dh-agent allow DEVICE` next. Pairing establishes
the target’s trust in the controller. Allowing the device gives the controller
permission to act on it. Ctrl-C stops the attempt and the advertisement.

Pairing and the daemon both write the pairing store, so they never run
together: `pair` takes the daemon's lock, and answers `daemon_running` while
a daemon runs. A daemon likewise refuses to start during a pairing attempt.

The transport requires a diagnostics recorder. The controller's keeps a
bounded buffer in memory, writes no file, and has no upload destination.

## Safety model

The controller sends real input to a real device. It fails closed.

- **Readiness.** Input is sent only while the session, a decoded frame, and
  input readiness all belong to the same connection generation. This is the
  app's existing gate.
- **No replay.** A request that arrives while a session is not ready is
  refused. Nothing is queued across a reconnect.
- **Release.** `release` sends one release-all command for the session's held
  keys and modifiers, touches, and hardware buttons. The daemon also releases
  input when it exits normally, on `SIGINT` and `SIGTERM`, when a session ends,
  and after an idle timeout (no request for `--idle-seconds`). On every exit
  the daemon first stops accepting requests, and a request that was already
  on its way is refused, so nothing can open a session behind the shutdown.
  A process that is killed outright cannot run it; the session's transport
  then closes, and the Rust worker's own cleanup applies. A successful
  release is not proof that the target physically let go.
- **One controller per device.** One daemon runs per user, and it holds at
  most one session per device. A second daemon refuses to start. If another
  host already owns the target's media session, the controller reports the
  device as busy and does not stop that session.
- **Allowlist.** The daemon reads `allowlist` in its socket directory for
  each request that names or resolves to a device. A regular file owned by
  the current user with no group or other permission bits is trusted.
  An empty, missing, or unsafe file allows nothing. The file contains one
  device ID per line and ignores empty lines. If a request finds an open
  session for a removed device, the daemon attempts release and then
  disconnects it. A `release` or `disconnect` request for that session
  completes through this cleanup. Other requests for the device return
  `not_allowed` before discovery or input. Only the local CLI commands
  `allow` and `deny` edit the file, so socket and MCP clients cannot grant
  permission through the daemon. The commands work while the daemon runs
  and while it is stopped.
- **Rate limit.** Each device allows up to 10 accepted input requests in a
  rolling one-second window by default. `--max-actions-per-second` sets a
  limit of 1 to 100. The daemon checks the limit for `tap`, `swipe`,
  `drag`, `type`, `key`, and `button` after validation and readiness,
  just before the log write and the first send. A request refused before
  sending uses no budget. The send attempt still counts if the transport
  reports a failure. Session management, `devices`, `status`, `screenshot`,
  and `release` are outside the limit.
- **Action log.** Before sending an input action, the daemon writes one
  JSON line to `actions.jsonl` in its socket directory. Each line contains
  the UTC time in ISO 8601 format and the input verb. Starting the daemon
  with `--log-coordinates` adds the request's screenshot pixels, `x` and `y`
  for `tap` and `x1`, `y1`, `x2`, and `y2` for `swipe` and `drag`.
  The switch is off by default because a run of taps on an on-screen
  keyboard or passcode pad can reveal what was entered. The setting lasts
  until the daemon exits. Socket and MCP clients cannot change it.
  Durations, button names, typed text and its length, key names, modifiers,
  device identifiers and names, paths, and screen contents are excluded.
  The log is an owner-only regular file (mode `0600`). Before
  a new line would bring it over 1 MiB, the daemon moves the current file
  to `actions.jsonl.1`, replacing the previous copy, and creates a new
  owner-only log. A write or rotation failure returns `log_failed` and
  sends no input. The log stays local to the daemon directory, outside
  the socket protocol and MCP.
- **Local trust boundary.** Any process running as the same user can use the
  socket. The controller does not defend against other software in the same
  account; it does keep other users and the network out.
- **Screen contents.** A screenshot given to an agent leaves the Mac if the
  agent's model runs elsewhere. That choice belongs to the person running
  the agent.

See [Protocol security](ProtocolSecurity.md) for the diagnostics rules
and the local action log exception.

## Testing

- The pure core is tested with Swift Testing against a test
  `DeviceHubClient`: request decoding, coordinate mapping in all four
  orientations, the typing plan, gating, no-replay, release on every exit
  path, the allowlist, the rate limit, and the action log's contents.
- Socket tests cover permissions, peer identity, and framing. MCP tests
  cover JSON-RPC messages, tool schemas and requests, error mapping, and
  screenshot privacy. An integration test runs the MCP command loop against
  a local daemon with a fake transport.
- The Rust suite must pass unchanged on the new macOS target.
- The iOS app's tests, snapshots, and build must be unaffected.
- Fixtures are synthetic. No test needs a device.

Whether an input actually landed can only be observed on a real device. That
acceptance is separate from these tests and needs the device owner's
explicit approval each time.

## Order of work

1. This document.
2. A macOS slice of the `device-hub-ffi` XCFramework.
3. macOS support for the Swift side of the C boundary, with UIKit-only files
   left out of the tool.
4. `dh-agent pair` and `dh-agent serve`.
5. The verbs: `screenshot`, then touch, keyboard, and button with `release`.
6. `dh-agent mcp`, with setup instructions for Claude Code and Codex.
7. The device allowlist.
8. The per-device input rate limit.
9. The action log.

Each step is one reviewable pull request with its tests and documentation.

## Alternatives considered

- **A Rust-only CLI.** Rejected: it would duplicate the Swift discovery,
  Keychain, decoding, geometry, and keyboard code.
- **No daemon; one session per command.** Rejected: seconds of setup per
  action, and no owner for held input between commands.
- **An HTTP or TCP server.** Rejected: it would expose device control to the
  network for no benefit to a local agent.
- **Normalized coordinates in the API.** Rejected: models report positions
  in the pixels of the image they were shown, and converting in the client
  invites mistakes after a rotation.
- **An MCP library.** The stdio adapter implements the required messages
  with Foundation and adds no dependency.

## What device runs showed

These were each seen by hand on one iPad or one iPhone. They are
observations, not guarantees.

- **A locked target looks connected.** After the lock button was pressed,
  the session still reported `connected` with input enabled and kept
  delivering frames, which were black. The controller has no signal that the
  target is locked, so it cannot refuse input while locked. A caller can only
  notice the black image.
- **A target that another controller is viewing drops the newcomer.** While
  another controller was showing the target's screen, a new session from
  this controller reached `connecting` and was closed about three seconds
  later, with no reason reported. When the other controller stopped viewing,
  the same `connect` held. `status` now reports a close reason when the
  transport gives one and reports `unknown` when it gives none.
- **The target keeps showing a session after `disconnect`.** The controller
  releases input and closes its connections, but sends no stop for the
  screen stream. One target went on showing an active screen sharing session
  for hours after the daemon had exited.
- **A target can file two controllers under one paired entry.** Every build
  sends the same placeholder serial number and hardware addresses when it
  pairs. One target listed a newly paired controller's sessions under an
  older controller's name and pairing date, with no entry of its own.
- **The same path works on iPhone.** Pairing, `connect`, `screenshot`,
  `tap`, `swipe`, `type`, `key` and `button` worked unchanged on one iPhone
  in portrait.

## Open questions

- Which session loses when the controller is connected first and another
  controller then starts viewing the same target?
- Should later Keychain operations also time out if they raise a permission prompt?
- How should `disconnect` stop only this controller's own screen stream?
- Should each install send its own serial number and hardware addresses?
- How fast and how reliable is typing long text, and how do other keyboard
  layouts behave?
- Is an element tree reachable over the developer tunnel without an app on
  the target?
