# Device Hub iOS

> **About this fork.** This is [somas1](https://github.com/somas1)'s fork of
> [JaviSoto/device-hub-ios](https://github.com/JaviSoto/device-hub-ios). It aims
> to add Apple Vision Pro as a controller, alongside iPhone and iPad. Changes
> arrive here gradually, one reviewed topic at a time, so this fork may lag
> behind the private work it comes from. See [Credits](#credits) for everyone
> whose work it builds on.

![Device Hub iOS running on iPad and controlling an iPhone](Docs/Images/device-hub-ipad.png)

![iOS and iPadOS 27.0+](https://img.shields.io/badge/iOS%20%26%20iPadOS-27.0%2B-000000?logo=apple&logoColor=white)
![Swift 6.4](https://img.shields.io/badge/Swift-6.4-F05138?logo=swift&logoColor=white)
[![License: MIT](https://img.shields.io/badge/License-MIT-2ea44f.svg)](LICENSE)

This repository contains a port of Apple's new
[Device Hub](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub)
app included with Xcode 27, built to run on iOS and iPadOS.

Device Hub pairs with a compatible Apple device, displays its screen, and
controls it from another iPhone or iPad. The implementation builds on the
open-source [`idevice`](https://github.com/jkcoxson/idevice) protocol stack and
uses private, undocumented Apple interfaces.

## Features

- Discover, pair, and reconnect to compatible devices on the local network.
- View a clean initial screenshot followed by a live HEVC display stream.
- Send taps, drags, and keyboard input.
- Scroll with two fingers on a trackpad over the remote screen to send a
  one-finger swipe starting at the pointer.
- With a device selected at regular width, Home, Lock, Volume Up, Volume Down,
  and Mute sit beside More. Rotate and Siri are in More.
- Preserve controller identity and pairing records securely in Keychain.
- Adapt the remote experience across iPhone, iPad, portrait, landscape, and
  narrow iPad windows. Portrait iPads remain upright even when their video
  frames are encoded sideways.

## Requirements

- macOS with Xcode 27.1 or later and the iOS 27.1 SDK or later
- An iPhone or iPad running iOS or iPadOS 27.0 or later
- A compatible target device with Developer Mode enabled
- An Apple development signing identity for device installation
- Local-network connectivity between the controller and target

Device Hub targets iOS and iPadOS 27.0. The build still requires Xcode 27.1
and its iOS 27.1 SDK; simulator checks can select the 27.0 stable runtime or
the 27.1 iPhone Duo runtime. Protocol compatibility remains separate from the
app's deployment target.

Build, test, archive, and release entry points check the selected Xcode and
installed iPhoneOS SDK before compiling. Set `DEVELOPER_DIR` to an Xcode 27.1
or later installation when that is not the machine's selected Xcode, for
example `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

The build and test scripts use small support tools kept in this repository at
`BuildSupport/shared/scripts`: a logged command runner, the Xcode and SDK
version check, and the Swift lint wrapper with its adaptive-layout rule (lay out
by available size, not by device type). Set `SHARED_IOS_SUPPORT_DIR` to use a
different copy of these tools. The signed release path
(`Scripts/build-device-ipa.sh`) still needs the original author's private
`ios-build-support` checkout.

## Getting started

The Xcode project is generated with
[XcodeGen](https://github.com/yonaskolb/XcodeGen). Development tools and common
workflows are managed by [mise](https://mise.jdx.dev/).

```sh
git clone https://github.com/JaviSoto/device-hub-ios.git
cd device-hub-ios
mise trust
mise install
mise run setup
mise run build
```

The default build is unsigned. For a signed device build, copy
`Config/Local.xcconfig.example` to `Config/Local.xcconfig`, then set
`DEVICE_HUB_BUNDLE_IDENTIFIER` and `DEVICE_HUB_DEVELOPMENT_TEAM` for your
Apple Developer account. `Local.xcconfig` is gitignored;
`Config/Project.xcconfig` contains the portable project defaults.

Available tasks:

| Task | Purpose |
| --- | --- |
| `mise run setup` | Prepare dependencies and generated build inputs |
| `mise run generate` | Regenerate the Xcode project |
| `mise run build` | Build the app for development |
| `mise run test` | Run the test suites |
| `mise run lint` | Run formatting, lint, and static-analysis checks |
| `mise run previews` | Render the visual review matrix |
| `mise run snapshots:record` | Regenerate and verify iOS visual snapshots |
| `mise run archive` | Create an app archive with local signing settings |
| `mise run ci` | Run the appropriate local verification suite for the current changes |

Run `mise tasks` for the full task list.

## Use the Mac controller from an AI coding agent

After `mise run setup`, run `mise run test:live-macos` to build the Mac tool.
Find `dh-agent` in `Build/Products/Debug` under the task's DerivedData
directory. Later builds replace that file, so copy it to a folder of your
own, such as `~/.local/bin`, and use the copy's absolute path in your
client's setup.

To update the copy after a rebuild, copy the new build to a new name in
that folder and then rename it over the old one, for example
`cp dh-agent ~/.local/bin/dh-agent.new && mv ~/.local/bin/dh-agent.new ~/.local/bin/dh-agent`.
Copying straight over the old file can make macOS stop the tool the moment
it starts, with no output.

The first time a new copy connects to a paired device, macOS may show a
Keychain permission prompt on the Mac's screen. If the first read waits
more than 15 seconds, the request fails with a message about the prompt.
Choose Always Allow on the Mac and try again.

For Claude Code, run

```sh
claude mcp add device-hub -- /path/to/dh-agent mcp
```

For Codex, run

```sh
codex mcp add device-hub -- /path/to/dh-agent mcp
```

This adds the following table to `~/.codex/config.toml`

```toml
[mcp_servers.device-hub]
command = "/path/to/dh-agent"
args = ["mcp"]
```

Codex asks for approval before each tool call. A non-interactive
`codex exec` run has nobody to ask and cancels the call unless you start it
with an approval option such as `--approve-for-me`.

For the Antigravity CLI, run

```sh
agy mcp add device-hub /path/to/dh-agent mcp
```

Each client starts its own `dh-agent mcp` process. Until the daemon is
running, every tool answers `daemon_unavailable`, which is a quick way to
check the setup without touching a device.

Run `dh-agent pair` once for the device, then run `dh-agent allow DEVICE`
with the ID returned by pairing. The allowlist controls which paired
devices agents can view and operate. Leave `dh-agent serve` running on the
Mac. In the client, use `devices` to find the allowed device, `connect`
with its ID, then `screenshot` and the input tools.

See the [controller safety model](Docs/AgentControl.md#safety-model).

## Private builds.lan releases

Create a signed, ad hoc IPA and publish it to the same Builds.lan service used
by the native Builds app and website:

```sh
Scripts/release.sh --release-notes-file /absolute/path/release-notes.md
```

The command builds one artifact, records its source revision, and sends it to
`POST https://api.builds.lan/v1/builds/ios` through the canonical uploader at
`Scripts/upload-builds-lan-api.py` under `BUILDS_NATIVE_DIR` (default:
`~/code/builds-native`). On JaviMini, set `BUILDS_NATIVE_DIR` to the existing
`/Volumes/RunnerCache/code/builds-native` checkout.
It does not install the app on a device or use a second catalog or publication
route. Release notes are required and must contain only the user-visible
changes since the previous Device Hub build.

By default, signing reads the existing App Store Connect fields (`issuer_id`,
`key_id`, and `key`) through `codex-secret`'s private file descriptor, and the
publisher reads the existing Builds upload `token` the same way. The normal
release path requires this private-descriptor route and does not put secrets in
arguments or environment variables. Explicit mode-0600 file overrides remain
available through `APPLE_API_KEY_JSON` and `BUILDS_LAN_UPLOAD_TOKEN_FILE`.
Builds use the
currently selected Xcode and the native DerivedData path at
`~/Library/Developer/Xcode/DerivedData/DeviceHub`; archive logs and the
`.xcresult` are saved outside the repository under
`DeviceHubRelease/<timestamp>`. An explicitly configured RunnerCache path is
also accepted when that volume is mounted.

The publisher verifies HTTPS with the existing LAN CA bundled in BuildsKit.
Set `BUILDS_LAN_CA_FILE` only to select another trusted local CA certificate.
Python's default certificate store does not include Mini's macOS LAN trust.
`PROFILE_UUID` can reuse an existing Device Hub profile after its bundle,
team, certificate, expiry, and device coverage have been verified.

## Project structure

```text
DeviceHubApp
└── DeviceHubUI                    SwiftUI remote experience
    └── DeviceHubFeature           State, actions, and effects
        ├── DeviceHubCore          Pure domain values and transforms
        ├── DeviceHubDiagnostics   Typed, redacted diagnostics
        └── DeviceHubClient        Product-facing client contract
            └── DeviceHubTransport Swift/Rust session boundary
                ├── Keychain persistence
                ├── HEVC media pipeline
                └── DeviceHubFFI.xcframework
                    └── pinned idevice source and patches
```

Swift owns the app lifecycle, interface, Bonjour discovery, endpoint
validation, Keychain persistence, feature state, and decoded-frame delivery.
Rust owns pairing, authenticated tunnels, Remote Service Discovery, CoreDevice
services, display transport, and HID input.

More documentation:

- [Architecture](Docs/Architecture.md)
- [Agent control](Docs/AgentControl.md) (in progress)
- [Product](Docs/Product.md)
- [Protocol and security](Docs/ProtocolSecurity.md)
- [Design system](Docs/Design.md)
- [Testing](Docs/Testing.md)
- [Contributing](CONTRIBUTING.md)

## Built on

- [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice) provides the Rust
  protocol foundation for pairing, CoreDevice tunnels, display, and HID.
- [The Composable Architecture](https://github.com/pointfreeco/swift-composable-architecture)
  provides explicit feature state, actions, effects, and cancellation.
- [Swift Dependencies](https://github.com/pointfreeco/swift-dependencies)
  provides controlled live and test dependencies.
- [SnapshotTesting](https://github.com/pointfreeco/swift-snapshot-testing),
  [Custom Dump](https://github.com/pointfreeco/swift-custom-dump), and
  [Issue Reporting](https://github.com/pointfreeco/xctest-dynamic-overlay)
  support deterministic testing and diagnostics.

Exact dependency revisions and notices are recorded in
[Swift package licenses](Licenses/Swift.md) and the
[`idevice` MIT notice](Licenses/idevice-MIT.txt).

## Future directions

- Multiple simultaneous remote sessions in separate iPadOS windows
- Explicit clipboard and file transfer

## Contributing and security

Contributions are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) for
the project architecture and development workflow.

Please report security issues privately as described in
[SECURITY.md](SECURITY.md). Do not include pairing material, device
identifiers, network addresses, screenshots, screen contents, or raw protocol
traffic in public issues.

## Legal and responsible use

Device Hub is an unofficial project and is not affiliated with, endorsed by,
sponsored by, or distributed by Apple Inc. Apple, Xcode, macOS, iOS, iPadOS,
iPhone, iPad, Apple Vision Pro, and visionOS are trademarks of Apple Inc.

Use Device Hub only with devices you own or are explicitly authorized to
control. Private and undocumented interfaces are unsupported and may change
without notice. You are responsible for complying with applicable laws,
platform terms, signing requirements, and device-management policies.

## License

Device Hub is available under the [MIT License](LICENSE). Third-party
components remain subject to their own licenses and notices.

## Credits

Device Hub was built by **Codex**, powered by **GPT-5.6 Sol**, under
[Javier Soto](https://github.com/JaviSoto)'s direction.

This fork is maintained by [somas1](https://github.com/somas1), with help from
AI coding agents including **Claude** (Anthropic) and **Codex** (OpenAI). It
also builds on:

- [Javier Soto](https://github.com/JaviSoto)'s original
  [Device Hub iOS](https://github.com/JaviSoto/device-hub-ios), which this fork
  follows and sends generic fixes back to.
- [Jackson Coxson](https://github.com/jkcoxson) and the contributors to
  [`idevice`](https://github.com/jkcoxson/idevice), the protocol stack that
  makes talking to Apple devices possible.
- [mh-mobile](https://github.com/mh-mobile)'s fork,
  [device-hub-ios-agent](https://github.com/mh-mobile/device-hub-ios-agent),
  whose reliability, audio and agent-control work this fork studies and may
  adopt. Any commit taken from it keeps its original author.
- The Point-Free libraries and other packages listed under
  [Built on](#built-on).
