import CoreGraphics
import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation
import Testing

/// Records what the fake transport was asked to do, in order.
private actor TransportLog {
    enum Entry: Equatable {
        case command(DeviceCommand)
        case connect
        case disconnect
    }

    private(set) var entries: [Entry] = []
    var commandFailure: DeviceHubError?

    func record(_ entry: Entry) throws {
        entries.append(entry)
        if case .command = entry, let commandFailure {
            throw commandFailure
        }
    }

    func failCommands(with error: DeviceHubError?) {
        commandFailure = error
    }
}

private struct Harness {
    static let deviceID = DeviceID(rawValue: "synthetic-device")
    static let time = Date(timeIntervalSince1970: 9000)
    static let tap = DeviceCommand.tap(TargetPixelPoint(x: 10, y: 20))

    static func uuid(_ last: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last))
    }

    let events = AsyncThrowingStream<SessionUpdate, Error>.makeStream()
    let frames = AsyncStream<RemoteDisplayFrame>.makeStream()
    let generation = SessionGeneration(rawValue: Self.uuid(1))
    let log = TransportLog()
    let session: AgentDeviceSession

    init(connectFailure: DeviceHubError? = nil) {
        let events = events
        let frames = frames
        let generation = generation
        let log = log
        session = AgentDeviceSession(
            deviceID: Self.deviceID,
            connect: { deviceID in
                try await log.record(.connect)
                if let connectFailure {
                    throw connectFailure
                }
                return DeviceSession(
                    id: DeviceSessionID(rawValue: generation.rawValue),
                    device: DeviceSummary(
                        id: deviceID,
                        name: "Synthetic iPad",
                        productType: "iPad0,0",
                        operatingSystemVersion: nil,
                        pairingState: .paired,
                        reachability: .reachable
                    ),
                    events: events.stream,
                    frames: frames.stream,
                    command: { try await log.record(.command($0)) },
                    disconnect: { try await log.record(.disconnect) }
                )
            },
            now: { Self.time }
        )
    }

    func send(
        _ event: DeviceSessionEvent,
        generation: SessionGeneration? = nil
    ) {
        events.continuation.yield(
            SessionUpdate(
                generation: generation ?? self.generation,
                event: event
            )
        )
    }

    /// Shows one decoded frame on the frame stream. The transport reports
    /// frames only there, never as session events.
    func show(
        frame sequenceNumber: UInt64,
        generation: SessionGeneration? = nil
    ) throws {
        let context = try #require(CGContext(
            data: nil, width: 2, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        try frames.continuation.yield(RemoteDisplayFrame(
            metadata: .videoFrame(FrameMetadata(
                generation: generation ?? self.generation,
                sequenceNumber: sequenceNumber,
                receivedAt: Self.time.addingTimeInterval(-0.25),
                pixelSize: PixelSize(width: 2, height: 4),
                orientation: .portrait
            )),
            image: #require(context.makeImage()),
            displayTurn: .upright
        ))
    }

    /// Sends the three signals the input gate needs, for one generation.
    func makeReady(generation: SessionGeneration? = nil) throws {
        send(.phaseChanged(.ready), generation: generation)
        send(.hidReadinessChanged(.ready), generation: generation)
        try show(frame: 1, generation: generation)
    }

    /// Waits until the session has applied the events sent so far.
    func waitForStatus(
        _ matches: @Sendable (AgentDeviceStatus) -> Bool
    ) async throws {
        for _ in 0 ..< 2000 {
            if await matches(session.status()) {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the session never reached the expected status")
    }
}

struct AgentDeviceSessionTests {
    @Test
    func nothingIsOpenBeforeStart() async {
        let harness = Harness()

        #expect(
            await harness.session.status()
                == AgentDeviceStatus(
                    phase: .disconnected,
                    inputEnabled: false,
                    frameAgeMilliseconds: nil
                )
        )
        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.send(Harness.tap)
        }
        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.release()
        }
        #expect(await harness.log.entries.isEmpty)
    }

    @Test
    func inputIsRefusedUntilSessionFrameAndInputAreAllReady() async throws {
        let harness = Harness()
        try await harness.session.start()

        await #expect(throws: AgentError(.notReady)) {
            try await harness.session.send(Harness.tap)
        }
        harness.send(.phaseChanged(.ready))
        harness.send(.hidReadinessChanged(.ready))
        try await harness.waitForStatus { $0.phase == .connected }
        await #expect(throws: AgentError(.notReady)) {
            try await harness.session.send(Harness.tap)
        }

        try harness.show(frame: 1)
        try await harness.waitForStatus(\.inputEnabled)
        try await harness.session.send(Harness.tap)

        #expect(
            await harness.session.status()
                == AgentDeviceStatus(
                    phase: .connected,
                    inputEnabled: true,
                    frameAgeMilliseconds: 250
                )
        )
        #expect(
            await harness.log.entries == [.connect, .command(Harness.tap)]
        )
    }

    @Test
    func aReconnectClosesTheGateAndReplaysNothing() async throws {
        let harness = Harness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)
        let next = SessionGeneration(rawValue: Harness.uuid(2))

        harness.send(.reconnected(next))
        try await harness.waitForStatus { $0.phase == .connecting }
        await #expect(throws: AgentError(.notReady)) {
            try await harness.session.send(Harness.tap)
        }
        // A late event from the old connection must not reopen the gate.
        try harness.show(frame: 2)
        try harness.makeReady(generation: next)
        try await harness.waitForStatus(\.inputEnabled)

        #expect(await harness.log.entries == [.connect])
    }

    @Test
    func aSecondStartIsRefusedWhileASessionIsOpen() async throws {
        let harness = Harness()
        try await harness.session.start()

        await #expect(throws: AgentError(.alreadyConnected)) {
            try await harness.session.start()
        }
        #expect(await harness.log.entries == [.connect])
    }

    @Test
    func aFailedConnectionLeavesNothingOpenAndCanBeRetried() async throws {
        let harness = Harness(connectFailure: .deviceOffline)

        // The failure names the transport's reason.
        let failure = AgentError(.connectionFailed, reason: .deviceOffline)
        await #expect(throws: failure) {
            try await harness.session.start()
        }
        await #expect(throws: failure) {
            try await harness.session.start()
        }
        #expect(await harness.session.status().phase == .disconnected)
        #expect(await harness.log.entries == [.connect, .connect])
    }

    @Test
    func releaseIsSentEvenWhenTheInputGateIsClosed() async throws {
        let harness = Harness()
        try await harness.session.start()

        try await harness.session.release()

        #expect(
            await harness.log.entries == [.connect, .command(.releaseAllInput)]
        )
    }

    @Test
    func aFailedReleaseIsReported() async throws {
        let harness = Harness()
        try await harness.session.start()
        await harness.log.failCommands(with: .connectionLost)

        await #expect(throws: AgentError(.releaseFailed)) {
            try await harness.session.release()
        }
    }

    @Test
    func aTransportFailureWhileSendingIsReportedWithoutDetail() async throws {
        let harness = Harness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)
        await harness.log.failCommands(with: .connectionLost)

        await #expect(throws: AgentError(.sendFailed)) {
            try await harness.session.send(Harness.tap)
        }
    }

    @Test
    func stopReleasesInputThenDisconnectsExactlyOnce() async throws {
        let harness = Harness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)

        await harness.session.stop()
        await harness.session.stop()

        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
        #expect(await harness.session.status().phase == .disconnected)
        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.send(Harness.tap)
        }
    }

    @Test
    func stopStillDisconnectsWhenReleaseFails() async throws {
        let harness = Harness()
        try await harness.session.start()
        await harness.log.failCommands(with: .connectionLost)

        await harness.session.stop()

        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
    }

    @Test
    func aSessionThatEndsIsReleasedTornDownAndCanBeStartedAgain() async throws {
        let harness = Harness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)

        harness.send(.ended(.connectionLost))
        try await harness.waitForStatus { $0.phase == .disconnected }
        // The phase changes as soon as the session is dropped; `stop`
        // returns once its release and disconnect have finished.
        await harness.session.stop()

        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.send(Harness.tap)
        }
        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
    }

    @Test
    func aFinishedEventStreamCountsAsAnEndedSession() async throws {
        let harness = Harness()
        try await harness.session.start()

        harness.events.continuation.finish()
        try await harness.waitForStatus { $0.phase == .disconnected }
        // The phase changes as soon as the session is dropped; `stop`
        // returns once its release and disconnect have finished.
        await harness.session.stop()

        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
    }
}
