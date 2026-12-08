import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation
import Testing

/// Fake transport for several devices: records what was asked, in order.
private actor FakeDevices {
    private(set) var entries: [String] = []
    private var connectFailure = false
    private var gate: AsyncStream<Void>?
    private var streams: [AsyncThrowingStream<SessionUpdate, Error>.Continuation] = []

    func record(_ entry: String) {
        entries.append(entry)
    }

    func failConnects() {
        connectFailure = true
    }

    /// Makes the next connect wait until the returned continuation finishes.
    func holdConnects() -> AsyncStream<Void>.Continuation {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        gate = stream
        return continuation
    }

    func connect(_ deviceID: DeviceID) async throws -> DeviceSession {
        entries.append("connect \(deviceID.rawValue)")
        if let gate {
            for await _ in gate {}
        }
        if connectFailure {
            throw DeviceHubError.deviceOffline
        }
        let events = AsyncThrowingStream<SessionUpdate, Error>.makeStream()
        streams.append(events.continuation)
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
            events: events.stream,
            frames: AsyncStream { $0.finish() },
            command: { [self] command in
                let name = command == .releaseAllInput ? "release" : "input"
                await record("\(name) \(deviceID.rawValue)")
            },
            disconnect: { [self] in
                await record("disconnect \(deviceID.rawValue)")
            }
        )
    }
}

struct AgentDaemonTests {
    private let devices = FakeDevices()

    private func makeDaemon(
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> AgentDaemon {
        AgentDaemon(connect: { [devices] in try await devices.connect($0) }, now: now)
    }

    private func ask(_ daemon: AgentDaemon, _ json: String) async -> String {
        let line = await daemon.reply(to: Data(json.utf8)).line
        return String(bytes: line.dropLast(), encoding: .utf8) ?? ""
    }

    private func failure(_ code: AgentErrorCode) -> String {
        let line = AgentReply.failure(AgentError(code)).line
        return String(bytes: line.dropLast(), encoding: .utf8) ?? ""
    }

    @Test
    func aMalformedRequestIsAnsweredWithItsErrorAndOpensNothing() async {
        let daemon = makeDaemon()

        #expect(await ask(daemon, "nonsense") == failure(.badRequest))
        #expect(
            await ask(daemon, #"{"v":2,"verb":"status"}"#)
                == failure(.unsupportedVersion)
        )
        #expect(await devices.entries.isEmpty)
    }

    @Test
    func connectNeedsANamedDevice() async {
        let daemon = makeDaemon()

        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect"}"#)
                == failure(.deviceRequired)
        )
        #expect(await devices.entries.isEmpty)
    }

    @Test
    func connectOpensOneSessionAndASecondConnectIsRefused() async {
        let daemon = makeDaemon()
        let connect = #"{"v":1,"verb":"connect","device":"a"}"#

        #expect(await ask(daemon, connect) == #"{"ok":true}"#)
        #expect(await ask(daemon, connect) == failure(.alreadyConnected))
        #expect(await devices.entries == ["connect a"])
    }

    @Test
    func aFailedConnectIsReportedAndLeavesTheDeviceDisconnected() async {
        let daemon = makeDaemon()
        await devices.failConnects()

        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
                == failure(.connectionFailed)
        )
        #expect(
            await ask(daemon, #"{"v":1,"verb":"status","device":"a"}"#)
                == #"{"input_enabled":false,"ok":true,"phase":"disconnected"}"#
        )
    }

    @Test
    func aNamedDeviceWithNoSessionReportsDisconnected() async {
        let daemon = makeDaemon()

        #expect(
            await ask(daemon, #"{"v":1,"verb":"status","device":"a"}"#)
                == #"{"input_enabled":false,"ok":true,"phase":"disconnected"}"#
        )
        #expect(
            await ask(daemon, #"{"v":1,"verb":"release","device":"a"}"#)
                == failure(.notConnected)
        )
        #expect(
            await ask(daemon, #"{"v":1,"verb":"disconnect","device":"a"}"#)
                == failure(.notConnected)
        )
    }

    @Test
    func theDeviceMayBeOmittedOnlyWhenExactlyOneSessionIsOpen() async {
        let daemon = makeDaemon()
        let status = #"{"v":1,"verb":"status"}"#

        #expect(await ask(daemon, status) == failure(.deviceRequired))

        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        #expect(
            await ask(daemon, status)
                == #"{"input_enabled":false,"ok":true,"phase":"connecting"}"#
        )
        #expect(await ask(daemon, #"{"v":1,"verb":"release"}"#) == #"{"ok":true}"#)

        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"b"}"#)
        #expect(await ask(daemon, status) == failure(.deviceRequired))
    }

    @Test
    func disconnectReleasesThenDisconnectsAndTheDeviceCanReconnect() async {
        let daemon = makeDaemon()
        let connect = #"{"v":1,"verb":"connect","device":"a"}"#

        _ = await ask(daemon, connect)
        #expect(
            await ask(daemon, #"{"v":1,"verb":"disconnect"}"#) == #"{"ok":true}"#
        )
        #expect(await ask(daemon, connect) == #"{"ok":true}"#)
        #expect(
            await devices.entries
                == ["connect a", "release a", "disconnect a", "connect a"]
        )
    }

    @Test
    func requestsRunStrictlyOneAfterAnother() async {
        let daemon = makeDaemon()
        let gate = await devices.holdConnects()

        async let connected = ask(
            daemon,
            #"{"v":1,"verb":"connect","device":"a"}"#
        )
        while await devices.entries.isEmpty {
            await Task.yield()
        }
        // The connect is still waiting on the transport. A status sent now
        // must be answered after it, so it sees the opened session.
        async let status = ask(daemon, #"{"v":1,"verb":"status","device":"a"}"#)
        try? await Task.sleep(for: .milliseconds(20))
        gate.finish()

        #expect(await connected == #"{"ok":true}"#)
        #expect(
            await status
                == #"{"input_enabled":false,"ok":true,"phase":"connecting"}"#
        )
    }

    @Test
    func stopReleasesAndDisconnectsEverySessionAndRefusesLaterRequests() async {
        let daemon = makeDaemon()
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"b"}"#)

        await daemon.stop()

        let entries = await devices.entries
        for device in ["a", "b"] {
            let release = entries.firstIndex(of: "release \(device)")
            let disconnect = entries.firstIndex(of: "disconnect \(device)")
            #expect(release != nil)
            #expect(disconnect != nil)
            if let release, let disconnect {
                #expect(release < disconnect)
            }
        }
        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
                == failure(.daemonUnavailable)
        )
        #expect(await devices.entries == entries)
    }

    @Test
    func idleTimeCountsFromTheLastRequest() async {
        let clock = Clock()
        let daemon = makeDaemon(now: { clock.now })

        clock.advance(by: 40)
        #expect(await daemon.idleTime() == 40)

        _ = await ask(daemon, #"{"v":1,"verb":"status","device":"a"}"#)
        clock.advance(by: 5)
        #expect(await daemon.idleTime() == 5)
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 9000)

    var now: Date {
        lock.withLock { time }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { time += seconds }
    }
}
