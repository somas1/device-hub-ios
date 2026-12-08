import DeviceHubAgent
import DeviceHubAgentShell
import DeviceHubClient
import DeviceHubCore
import Foundation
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
            return DeviceSession(
                id: DeviceSessionID(rawValue: UUID()),
                device: syntheticDevice(deviceID),
                events: AsyncThrowingStream { _ in },
                frames: AsyncStream { $0.finish() },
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
        _ arguments: String...
    ) async throws -> Task<(String, Int32), Never> {
        let serving = Task { await run("serve", arguments[0], arguments[1]) }
        for _ in 0 ..< 2000 {
            if await run("status", "--device", "a").1 == 0 {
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
        (["status", "--device", "a", "--device", "b"], .badRequest),
        (["serve", "--idle-seconds", "soon"], .badRequest),
        (["serve", "--idle-seconds", "0"], .badRequest),
        (["serve", "--device", "a"], .badRequest),
        (["pair", "--device", "a"], .badRequest)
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
                    #"{"devices":[{"id":"a","name":"Synthetic iPad","product_type":"iPad0,0","reachable":true}],"ok":true}"#
                        + "\n",
                    0
                )
        )

        stop.continuation.yield()
        _ = await serving.value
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
}
