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

struct AgentToolTests {
    private let location = makeSocketLocation()
    private let log = TransportLog()
    private let stop = AsyncStream<Void>.makeStream()

    private func run(_ arguments: String...) async -> (String, Int32) {
        let result = await AgentTool.run(
            arguments: arguments,
            location: location,
            connect: { [log] deviceID in
                await log.record("connect")
                return DeviceSession(
                    id: DeviceSessionID(rawValue: UUID()),
                    device: DeviceSummary(
                        id: deviceID,
                        name: "Synthetic iPad",
                        productType: "iPad0,0",
                        operatingSystemVersion: nil,
                        pairingState: .paired,
                        reachability: .reachable
                    ),
                    events: AsyncThrowingStream { _ in },
                    frames: AsyncStream { $0.finish() },
                    command: { _ in await log.record("release") },
                    disconnect: { await log.record("disconnect") }
                )
            },
            stop: stop.stream
        )
        return (String(bytes: result.output, encoding: .utf8) ?? "", result.exitCode)
    }

    private func failure(_ code: AgentErrorCode) -> String {
        String(bytes: AgentReply.failure(AgentError(code)).line, encoding: .utf8) ?? ""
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
        (["serve", "--device", "a"], .badRequest)
    ])
    func aBadCommandLineIsRefusedWithoutTouchingTheSocket(
        arguments: [String],
        code: AgentErrorCode
    ) async {
        let result = await AgentTool.run(
            arguments: arguments,
            location: location,
            connect: { _ in throw DeviceHubError.needsPairing },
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
}
