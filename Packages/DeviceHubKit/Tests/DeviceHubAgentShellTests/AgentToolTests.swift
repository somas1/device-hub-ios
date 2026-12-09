import CoreGraphics
import DeviceHubAgent
import DeviceHubAgentShell
import DeviceHubClient
import DeviceHubCore
import Foundation
import Synchronization
import Testing

/// Records what the fake transport was asked to do, in order.
private actor TransportLog {
    private(set) var entries: [String] = []

    func record(_ entry: String) {
        entries.append(entry)
    }
}

/// Collects the progress lines a command prints before its result.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var all: [String] {
        lock.withLock { lines }
    }

    func append(_ line: Data) {
        lock.withLock { lines.append(String(bytes: line, encoding: .utf8) ?? "") }
    }
}

private func syntheticDevice(_ id: DeviceID) -> DeviceSummary {
    DeviceSummary(
        id: id,
        name: "Synthetic iPad",
        productType: "iPad0,0",
        operatingSystemVersion: nil,
        pairingState: .paired,
        reachability: .reachable
    )
}

/// A blank 4 by 2 frame for one connection.
private func syntheticFrame(generation: UUID) -> RemoteDisplayFrame {
    let context = CGContext(
        data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    // A bitmap context of this fixed shape always makes an image.
    // swiftlint:disable:next force_unwrapping
    let image = context!.makeImage()!
    return RemoteDisplayFrame(
        // The first still image, so `status` reports no live frame age.
        metadata: .screenshot(ScreenshotMetadata(
            generation: SessionGeneration(rawValue: generation),
            receivedAt: Date(),
            pixelSize: PixelSize(width: 2, height: 4), orientation: .landscapeLeft
        )),
        image: image,
        displayTurn: .upright
    )
}

private struct ClientUnavailable: Error {}

struct AgentToolTests {
    private let location = makeSocketLocation()
    private let log = TransportLog()
    private let stop = AsyncStream<Void>.makeStream()
    private let pairing = AsyncThrowingStream<PairingEvent, Error>.makeStream()
    private let progress = Lines()

    /// A fake transport: sessions that record what they are asked, and one
    /// pairing attempt the test drives by hand.
    private func makeClient() -> DeviceHubClient {
        var client = DeviceHubClient()
        client.connect = { [log] deviceID in
            await log.record("connect")
            let id = UUID()
            return DeviceSession(
                id: DeviceSessionID(rawValue: id),
                device: syntheticDevice(deviceID),
                events: AsyncThrowingStream { _ in },
                frames: AsyncStream { $0.yield(syntheticFrame(generation: id)) },
                command: { _ in await log.record("release") },
                disconnect: { await log.record("disconnect") }
            )
        }
        client.pairedDevices = {
            [syntheticDevice(DeviceID(rawValue: "a"))]
        }
        client.availability = {
            AsyncStream { $0.yield([syntheticDevice(DeviceID(rawValue: "a"))]) }
        }
        client.pair = { [log, pairing] _ in
            let attempt = AsyncThrowingStream<PairingEvent, Error>.makeStream()
            let forwarding = Task {
                await log.record("pair")
                do {
                    for try await event in pairing.stream {
                        attempt.continuation.yield(event)
                    }
                    attempt.continuation.finish()
                } catch {
                    attempt.continuation.finish(throwing: error)
                }
            }
            attempt.continuation.onTermination = { reason in
                forwarding.cancel()
                if case .cancelled = reason {
                    Task { await log.record("pair cancelled") }
                }
            }
            return attempt.stream
        }
        return client
    }

    private func run(
        _ arguments: [String],
        client: (@Sendable () async throws -> DeviceHubClient)? = nil
    ) async -> (String, Int32) {
        let result = await AgentTool.run(
            arguments: arguments,
            location: location,
            client: client ?? { makeClient() },
            stop: stop.stream,
            progress: { [progress] in progress.append($0) }
        )
        return (String(bytes: result.output, encoding: .utf8) ?? "", result.exitCode)
    }

    private func run(_ arguments: String...) async -> (String, Int32) {
        await run(arguments)
    }

    private func logged(_ entry: String) async throws {
        for _ in 0 ..< 2000 {
            if await log.entries.contains(entry) {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the transport was never asked to \(entry)")
    }

    private func failure(
        _ code: AgentErrorCode,
        reason: DeviceHubError? = nil
    ) -> String {
        let line = AgentReply.failure(AgentError(code, reason: reason)).line
        return String(bytes: line, encoding: .utf8) ?? ""
    }

    /// Starts `serve` and returns once its socket accepts requests.
    private func startServing(
        allowed: [String] = ["a", "b"],
        _ arguments: String...
    ) async throws -> Task<(String, Int32), Never> {
        // Seed the real shell's policy file without depending on the edit commands.
        if !allowed.isEmpty {
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: location.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let list = location.directory.appending(path: "allowlist")
            try Data(allowed.joined(separator: "\n").utf8).write(to: list)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: list.path)
        }
        let serving = Task { await run(["serve"] + arguments) }
        for _ in 0 ..< 2000 {
            let status = await run("status", "--device", "a")
            if status.1 == 0 || status.0.contains(#""code":"not_allowed""#) {
                return serving
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the daemon never answered")
        return serving
    }

    @Test(arguments: [
        ([], AgentErrorCode.badRequest),
        (["bogus"], .unknownVerb),
        (["status", "--device"], .badRequest),
        (["status", "device", "a"], .badRequest),
        (["status", "--colour", "red"], .badRequest),
        (["screenshot", "--max-width", "wide"], .badRequest),
        (["tap", "5"], .badRequest),
        (["tap", "5", "five"], .badRequest),
        (["tap", "5", "5", "5"], .badRequest),
        (["swipe", "1", "2", "3"], .badRequest),
        (["status", "7"], .badRequest),
        (["swipe", "1", "2", "3", "4", "--ms", "soon"], .badRequest),
        (["status", "--device", "a", "--device", "b"], .badRequest),
        (["serve", "--idle-seconds", "soon"], .badRequest),
        (["serve", "--idle-seconds", "0"], .badRequest),
        (["serve", "--device", "a"], .badRequest),
        (["pair", "--device", "a"], .badRequest),
        (["type"], .badRequest),
        (["type", "a", "7"], .badRequest),
        (["type", "--synthetic"], .badRequest),
        (["key"], .badRequest),
        (["key", "a", "7"], .badRequest)
    ])
    func aBadCommandLineIsRefusedWithoutTouchingTheSocket(
        arguments: [String],
        code: AgentErrorCode
    ) async {
        let result = await AgentTool.run(
            arguments: arguments,
            location: location,
            client: { throw ClientUnavailable() },
            stop: stop.stream
        )

        #expect(String(bytes: result.output, encoding: .utf8) == failure(code))
        #expect(result.exitCode == 1)
        #expect(
            !FileManager.default.fileExists(
                atPath: location.directory.path(percentEncoded: false)
            )
        )
    }

    @Test
    func aRequestWithNoDaemonRunningFails() async {
        let (output, exitCode) = await run("status", "--device", "a")

        #expect(output == failure(.daemonUnavailable))
        #expect(exitCode == 1)
    }

    @Test
    func requestsReachTheDaemonAndAStopSignalReleasesEverySession() async throws {
        let serving = try await startServing("--idle-seconds", "600")

        #expect(await run("connect", "--device", "a") == ("{\"ok\":true}\n", 0))
        #expect(
            await run("status")
                == (
                    #"{"input_enabled":false,"ok":true,"phase":"connecting"}"#
                        + "\n",
                    0
                )
        )
        #expect(
            await run("connect", "--device", "a")
                == (failure(.alreadyConnected), 1)
        )
        #expect(await run("serve") == (failure(.daemonRunning), 1))

        stop.continuation.yield()

        #expect(await serving.value == ("{\"ok\":true}\n", 0))
        #expect(await log.entries == ["connect", "release", "disconnect"])
        #expect(await run("status", "--device", "a").0 == failure(.daemonUnavailable))
    }

    @Test
    func anIdleDaemonReleasesEverySessionAndExits() async throws {
        let serving = try await startServing("--idle-seconds", "1")
        #expect(await run("connect", "--device", "a").1 == 0)

        #expect(await serving.value == ("{\"ok\":true}\n", 0))
        #expect(await log.entries == ["connect", "release", "disconnect"])
    }

    @Test
    func theDaemonRefusesToStartWithoutATransport() async {
        let result = await run(["serve"], client: { throw ClientUnavailable() })

        #expect(result == (failure(.transportUnavailable), 1))
        #expect(await run("status", "--device", "a").0 == failure(.daemonUnavailable))
    }

    @Test
    func devicesAsksTheDaemon() async throws {
        let serving = try await startServing("--idle-seconds", "600")

        #expect(
            await run("devices")
                == (
                    #"{"devices":[{"allowed":true,"id":"a","name":"Synthetic iPad","product_type":"iPad0,0","reachable":true}],"ok":true}"#
                        + "\n",
                    0
                )
        )

        stop.continuation.yield()
        _ = await serving.value
    }

    @Test
    func mcpListsToolsAndCallsTheSocketWithoutBuildingATransport() async throws {
        let serving = try await startServing("--idle-seconds", "600")
        let replies = Lines()
        let input = Mutex([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"devices"}}"#
        ][...])
        let result = await AgentTool.run(
            arguments: ["mcp"],
            location: location,
            client: {
                Issue.record("mcp tried to build the transport")
                throw ClientUnavailable()
            },
            stop: stop.stream,
            readInput: { input.withLock { $0.popFirst() } },
            progress: { replies.append($0) }
        )
        stop.continuation.yield()
        _ = await serving.value

        #expect(result.exitCode == 0)
        #expect(result.output.isEmpty)
        let messages = try replies.all.map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        #expect(messages.compactMap { $0["id"] as? Int } == [1, 2, 3])
        try #require(messages.count == 3)
        let initResult = try #require(messages[0]["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == "2025-06-18")
        let list = try #require(messages[1]["result"] as? [String: Any])
        #expect((list["tools"] as? [[String: Any]])?.count == 12)
        let call = try #require(messages[2]["result"] as? [String: Any])
        let items = try #require(call["content"] as? [[String: String]])
        let text = try #require(items.first?["text"])
        let roster = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let devices = try #require(roster["devices"] as? [[String: Any]])
        #expect(devices.compactMap { $0["id"] as? String } == ["a"])
        #expect(devices.compactMap { $0["allowed"] as? Bool } == [true])
        #expect(await log.entries.isEmpty)
    }

    @Test
    func pairPrintsEachStepAndThenThePairedDevice() async throws {
        let code = try #require(PairingCode("123456"))
        pairing.continuation.yield(.advertising)
        pairing.continuation.yield(.waitingForCodeEntry(code: code))
        pairing.continuation.yield(.saving)
        pairing.continuation.yield(.paired(syntheticDevice(DeviceID(rawValue: "device-a"))))

        let (output, exitCode) = await run("pair")

        #expect(
            progress.all == [
                "{\"event\":\"advertising\"}\n",
                "{\"code\":\"123456\",\"event\":\"code\"}\n",
                "{\"event\":\"saving\"}\n"
            ]
        )
        #expect(
            output
                == #"{"device":"device-a","name":"Synthetic iPad","ok":true,"product_type":"iPad0,0"}"#
                + "\n"
        )
        #expect(exitCode == 0)
        #expect(!FileManager.default.fileExists(atPath: location.directory.appending(path: "allowlist").path))
        // The lock is free again: a daemon can start after pairing.
        try AgentSocketServer(location: location) { $0 }.stop()
    }

    @Test
    func aFailedPairingReportsItsReason() async {
        pairing.continuation.finish(throwing: DeviceHubError.incorrectPairingCode)

        #expect(
            await run("pair")
                == (failure(.pairingFailed, reason: .incorrectPairingCode), 1)
        )
    }

    @Test
    func pairingThatEndsWithoutADeviceFails() async {
        pairing.continuation.yield(.advertising)
        pairing.continuation.finish()

        #expect(await run("pair") == (failure(.pairingFailed), 1))
    }

    @Test
    func aTransportThatCannotBeBuiltFailsThePairing() async {
        let result = await run(["pair"], client: { throw ClientUnavailable() })

        #expect(result == (failure(.transportUnavailable), 1))
    }

    @Test
    func aStopSignalCancelsThePairingAttempt() async throws {
        let pairingRun = Task { await run("pair") }
        try await logged("pair")

        stop.continuation.yield()

        #expect(await pairingRun.value == (failure(.pairingFailed), 1))
        try await logged("pair cancelled")
    }

    @Test
    func pairingAndTheDaemonNeverRunTogether() async throws {
        // Both write the same pairing store, so each refuses while the other
        // holds the lock.
        let serving = try await startServing("--idle-seconds", "600")
        #expect(await run("pair") == (failure(.daemonRunning), 1))
        #expect(await !log.entries.contains("pair"))
        stop.continuation.yield()
        _ = await serving.value

        let other = AsyncStream<Void>.makeStream()
        let pairingRun = Task {
            await AgentTool.run(
                arguments: ["pair"],
                location: location,
                client: { makeClient() },
                stop: other.stream
            )
        }
        try await logged("pair")
        #expect(await run("serve") == (failure(.daemonRunning), 1))

        other.continuation.yield()
        _ = await pairingRun.value
    }

    @Test
    func screenshotWritesAnOwnerOnlyFileThatIsGoneWhenTheDaemonStops() async throws {
        let serving = try await startServing("--idle-seconds", "600")
        _ = await run("connect", "--device", "a")

        var reply: [String: Any] = [:]
        for _ in 0 ..< 2000 where reply["path"] == nil {
            let output = await run("screenshot", "--max-width", "2").0
            reply = try #require(
                JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
            )
            try await Task.sleep(for: .milliseconds(1))
        }

        let path = try #require(reply["path"] as? String)
        #expect(reply["width"] as? Int == 2)
        #expect(reply["height"] as? Int == 1)
        #expect(reply["orientation"] as? String == "landscape_left")
        #expect(path.hasPrefix(location.directory.path(percentEncoded: false)))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        stop.continuation.yield()
        _ = await serving.value
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test
    func touchCommandsReachTheDaemonWithTheirNumbers() async throws {
        let serving = try await startServing("--idle-seconds", "600")
        _ = await run("connect", "--device", "a")

        // The fake session is never ready for input, so each touch is
        // refused by the session, which shows the request was understood.
        var reply = ""
        for _ in 0 ..< 2000 where !reply.contains("path") {
            reply = await run("screenshot").0
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await run("tap", "1", "1") == (failure(.notReady), 1))
        #expect(await run("tap", "9", "1") == (failure(.outOfBounds), 1))
        let swipe = await run("swipe", "0", "0", "3", "1", "--ms", "20")
        let drag = await run("drag", "0", "0", "3", "1", "--ms", "20", "--hold-ms", "5", "--device", "a")
        #expect(swipe == (failure(.notReady), 1))
        #expect(drag == (failure(.notReady), 1))
        #expect(
            await run("swipe", "0", "0", "3", "1", "--hold-ms", "5")
                == (failure(.badRequest), 1)
        )

        stop.continuation.yield()
        _ = await serving.value
    }

    @Test
    func keyboardCommandsReachTheDaemonAndUseItsTranslationCheck() async throws {
        let serving = try await startServing("--idle-seconds", "600")
        #expect(await run("connect", "--device", "a") == ("{\"ok\":true}\n", 0))

        #expect(await run("type", "7 aB!?", "--device", "a") == (failure(.notReady), 1))
        #expect(await run("type", "7") == (failure(.notReady), 1))
        #expect(await run("key", "0") == (failure(.notReady), 1))
        #expect(await run("key", "tab", "--mods", "cmd,shift") == (failure(.notReady), 1))
        #expect(await run("key", "tab", "--mods", "cmd,,shift") == (failure(.badRequest), 1))
        #expect(await run("key", "tab", "--mods", "") == (failure(.badRequest), 1))
        #expect(await run("type", "x", "--mods", "cmd") == (failure(.badRequest), 1))
        #expect(await run("type", "") == (failure(.badRequest), 1))
        #expect(await run("key", "synthetic_unknown_key") == (failure(.badRequest), 1))
        let untypable = #"{"error":{"code":"untypable_text","message":"The keyboard input cannot be translated."},"ok":false}"# + "\n"
        #expect(await run("type", "7🧪") == (untypable, 1))
        #expect(await run("key", "é") == (untypable, 1))
        #expect(await log.entries == ["connect"])
        #expect(progress.all.isEmpty)

        stop.continuation.yield()
        _ = await serving.value
    }

    @Test(arguments: [
        ["button"], ["button", "--device", "a"], ["button", "home", "lock"],
        ["button", "synthetic_unknown_button"], ["button", ""], ["button", "home", "--ms", "2"]
    ])
    func badButtonArgumentsShowUsageWithoutSending(arguments: [String]) async throws {
        let requests = Lines()
        let server = try AgentSocketServer(location: location) { line in
            requests.append(line)
            return AgentReply.done.line
        }
        defer { server.stop() }

        let (output, exitCode) = await run(arguments, client: { throw ClientUnavailable() })

        #expect(exitCode == 1)
        #expect(output.contains(#""code":"bad_request""#))
        #expect(output.contains("dh-agent button NAME [--device ID]"))
        #expect(output.contains("home, lock, siri, volume-up, volume-down, mute"))
        #expect(requests.all.isEmpty)
    }

    @Test
    func buttonCommandsReachTheDaemonWithAnOptionalDevice() async throws {
        let serving = try await startServing("--idle-seconds", "600")
        #expect(await run("connect", "--device", "a") == ("{\"ok\":true}\n", 0))

        #expect(await run("button", "volume-up") == (failure(.notReady), 1))
        #expect(await run("button", "home", "--device", "b") == (failure(.notConnected), 1))
        #expect(await log.entries == ["connect"])

        stop.continuation.yield()
        _ = await serving.value
    }
}

extension AgentToolTests {
    @Test(arguments: ["missing", "empty", "group-writable", "directory", "symlink", "invalid UTF-8", "valid"])
    func theDaemonTrustsOnlyAValidPrivateAllowlist(kind: String) async throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: location.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: location.directory) }
        let list = location.directory.appending(path: "allowlist")
        switch kind {
        case "missing":
            break
        case "empty":
            try Data().write(to: list)
        case "directory":
            try fileManager.createDirectory(at: list, withIntermediateDirectories: false)
        case "symlink":
            let source = location.directory.appending(path: "fixture")
            try Data("a\n".utf8).write(to: source)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
            try fileManager.createSymbolicLink(at: list, withDestinationURL: source)
        case "invalid UTF-8":
            try Data([0x61, 0x0A, 0xFF]).write(to: list)
        default:
            try Data("a\n\na\n\r\n".utf8).write(to: list)
        }
        if !["missing", "symlink"].contains(kind) {
            try fileManager.setAttributes([.posixPermissions: kind == "group-writable" ? 0o620 : 0o600], ofItemAtPath: list.path)
        }
        let serving = try await startServing(allowed: [], "--idle-seconds", "600")
        let status = await run("status", "--device", "a")
        stop.continuation.yield()
        _ = await serving.value

        if kind == "valid" {
            #expect(status.1 == 0)
        } else {
            #expect(status.1 == 1)
            #expect(status.0.contains(#""code":"not_allowed""#))
        }
        #expect(await log.entries.isEmpty)
    }

    @Test(arguments: [
        ["allow"], ["deny"], ["allow", ""], ["deny", ""],
        ["allow", "a\nb"], ["deny", "a\rb"], ["allow", "a", "b"], ["deny", "a", "--device", "b"]
    ])
    func malformedAllowlistEditsFailWithoutCreatingTheDirectory(arguments: [String]) async {
        let result = await run(arguments)
        #expect(result == (failure(.badRequest), 1))
        #expect(!FileManager.default.fileExists(atPath: location.directory.path))
    }

    @Test
    func allowAndDenyRoundTripWithoutADaemonOrTransport() async throws {
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let edits = [
            ["allow", "a"], ["allow", "b"], ["allow", "a"], ["deny", "b"],
            ["deny", "b"], ["deny", "a"], ["deny", "a"], ["allow", "a"]
        ]
        for edit in edits {
            let result = await run(edit, client: {
                Issue.record("allowlist edit tried to build the transport")
                throw ClientUnavailable()
            })
            #expect(result == ("{\"ok\":true}\n", 0))
        }
        let list = location.directory.appending(path: "allowlist")
        #expect(try String(contentsOf: list, encoding: .utf8) == "a\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: list.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(!FileManager.default.fileExists(atPath: location.directory.appending(path: "agent.sock").path))
    }

    @Test(arguments: ["status", "screenshot", "button", "release", "disconnect", "devices"])
    func theNextRequestClosesARevokedSession(verb: String) async throws {
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let serving = try await startServing("--idle-seconds", "600")
        #expect(await run("connect", "--device", "a").1 == 0)
        #expect(await run("deny", "a").1 == 0)

        let result = await run(verb == "button" ? [verb, "home"] : [verb])
        let entries = await log.entries
        let listed = await run("devices")
        stop.continuation.yield()
        _ = await serving.value

        if ["release", "disconnect", "devices"].contains(verb) {
            #expect(result.1 == 0)
        } else {
            #expect(result.0.contains(#""code":"not_allowed""#))
            #expect(result.1 == 1)
        }
        #expect(entries == ["connect", "release", "disconnect"])
        #expect(listed.0.contains(#""allowed":false"#))
    }

    @Test(arguments: ["0", "-1", "101", "1.5", "soon", "", "1", "100"])
    func serveChecksTheActionRateOption(value: String) async {
        defer { try? FileManager.default.removeItem(at: location.directory) }
        stop.continuation.finish()

        let result = await run("serve", "--max-actions-per-second", value)
        if ["1", "100"].contains(value) {
            #expect(result == ("{\"ok\":true}\n", 0))
        } else {
            #expect(result == (failure(.badRequest), 1))
            #expect(!FileManager.default.fileExists(atPath: location.directory.path))
        }
    }
}
