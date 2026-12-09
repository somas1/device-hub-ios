import CoreGraphics
import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation
import Testing

/// Records what the fake transport was asked to do, in order.
actor SessionLog {
    enum Entry: Equatable {
        case command(DeviceCommand)
        case connect
        case disconnect
    }

    private(set) var entries: [Entry] = []
    var commandFailure: DeviceHubError?
    private var allowed = 0
    private var laterFailure: DeviceHubError?

    func record(_ entry: Entry) throws {
        entries.append(entry)
        if case .command = entry, let commandFailure {
            throw commandFailure
        }
        if case let .command(command) = entry, command != .releaseAllInput,
           let laterFailure
        {
            allowed -= 1
            if allowed < 0 {
                throw laterFailure
            }
        }
    }

    func failCommands(with error: DeviceHubError?) {
        commandFailure = error
    }

    /// Lets `count` more commands through, then fails every one but the
    /// release-all barrier.
    func failCommands(after count: Int, with error: DeviceHubError) {
        allowed = count
        laterFailure = error
    }
}

final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []

    var all: [Duration] {
        lock.withLock { durations }
    }

    func add(_ duration: Duration) {
        lock.withLock { durations.append(duration) }
    }
}

struct SessionHarness {
    static let deviceID = DeviceID(rawValue: "synthetic-device")
    static let time = Date(timeIntervalSince1970: 9000)
    static let tap = DeviceCommand.tap(TargetPixelPoint(x: 10, y: 20))

    static func uuid(_ last: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last))
    }

    let events = AsyncThrowingStream<SessionUpdate, Error>.makeStream()
    let frames = AsyncStream<RemoteDisplayFrame>.makeStream()
    let generation = SessionGeneration(rawValue: Self.uuid(1))
    let log = SessionLog()
    /// Every pause a gesture asked for, in order. Nothing really waits.
    let sleeps = Sleeps()
    let session: AgentDeviceSession

    init(
        connectFailure: DeviceHubError? = nil,
        duringSleep: @escaping @Sendable () async -> Void = {},
        duringCommand: @escaping @Sendable (DeviceCommand) async -> Void = { _ in }
    ) {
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
                    command: {
                        try await log.record(.command($0))
                        await duringCommand($0)
                    },
                    disconnect: { try await log.record(.disconnect) }
                )
            },
            now: { Self.time },
            sleep: { [sleeps] in
                sleeps.add($0)
                await duringSleep()
            }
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

    /// Waits until the session holds a frame it can turn into an image.
    func waitForScreenshot() async throws -> AgentScreenshot {
        for _ in 0 ..< 2000 {
            if let screenshot = try? await session.screenshot(maxWidth: nil) {
                return screenshot
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw AgentError(.noFrame)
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
        let harness = SessionHarness()

        #expect(
            await harness.session.status()
                == AgentDeviceStatus(
                    phase: .disconnected,
                    inputEnabled: false,
                    frameAgeMilliseconds: nil
                )
        )
        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.send(SessionHarness.tap)
        }
        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.release()
        }
        #expect(await harness.log.entries.isEmpty)
    }

    @Test
    func inputIsRefusedUntilSessionFrameAndInputAreAllReady() async throws {
        let harness = SessionHarness()
        try await harness.session.start()

        await #expect(throws: AgentError(.notReady)) {
            try await harness.session.send(SessionHarness.tap)
        }
        harness.send(.phaseChanged(.ready))
        harness.send(.hidReadinessChanged(.ready))
        try await harness.waitForStatus { $0.phase == .connected }
        await #expect(throws: AgentError(.notReady)) {
            try await harness.session.send(SessionHarness.tap)
        }

        try harness.show(frame: 1)
        try await harness.waitForStatus(\.inputEnabled)
        try await harness.session.send(SessionHarness.tap)

        #expect(
            await harness.session.status()
                == AgentDeviceStatus(
                    phase: .connected,
                    inputEnabled: true,
                    frameAgeMilliseconds: 250
                )
        )
        #expect(
            await harness.log.entries == [.connect, .command(SessionHarness.tap)]
        )
    }

    @Test
    func aReconnectClosesTheGateAndReplaysNothing() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)
        let next = SessionGeneration(rawValue: SessionHarness.uuid(2))

        harness.send(.reconnected(next))
        try await harness.waitForStatus { $0.phase == .connecting }
        await #expect(throws: AgentError(.notReady)) {
            try await harness.session.send(SessionHarness.tap)
        }
        // A late event from the old connection must not reopen the gate.
        try harness.show(frame: 2)
        try harness.makeReady(generation: next)
        try await harness.waitForStatus(\.inputEnabled)

        #expect(await harness.log.entries == [.connect])
    }

    @Test
    func aSecondStartIsRefusedWhileASessionIsOpen() async throws {
        let harness = SessionHarness()
        try await harness.session.start()

        await #expect(throws: AgentError(.alreadyConnected)) {
            try await harness.session.start()
        }
        #expect(await harness.log.entries == [.connect])
    }

    @Test
    func aFailedConnectionLeavesNothingOpenAndCanBeRetried() async throws {
        let harness = SessionHarness(connectFailure: .deviceOffline)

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
        let harness = SessionHarness()
        try await harness.session.start()

        try await harness.session.release()

        #expect(
            await harness.log.entries == [.connect, .command(.releaseAllInput)]
        )
    }

    @Test
    func aFailedReleaseIsReported() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        await harness.log.failCommands(with: .connectionLost)

        await #expect(throws: AgentError(.releaseFailed)) {
            try await harness.session.release()
        }
    }

    @Test
    func aTransportFailureWhileSendingIsReportedWithoutDetail() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)
        await harness.log.failCommands(with: .connectionLost)

        await #expect(throws: AgentError(.sendFailed)) {
            try await harness.session.send(SessionHarness.tap)
        }
    }

    @Test
    func stopReleasesInputThenDisconnectsExactlyOnce() async throws {
        let harness = SessionHarness()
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
            try await harness.session.send(SessionHarness.tap)
        }
    }

    @Test
    func stopStillDisconnectsWhenReleaseFails() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        await harness.log.failCommands(with: .connectionLost)

        await harness.session.stop()

        #expect(await AgentReply.status(harness.session.status()).line == closedLine("requested"))
        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
    }

    @Test
    func aSessionThatEndsIsReleasedTornDownAndCanBeStartedAgain() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.makeReady()
        try await harness.waitForStatus(\.inputEnabled)

        harness.send(.ended(.connectionLost))
        try await harness.waitForStatus { $0.phase == .disconnected }
        // The phase changes as soon as the session is dropped; `stop`
        // returns once its release and disconnect have finished.
        await harness.session.stop()

        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.send(SessionHarness.tap)
        }
        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
    }

    @Test
    func aFinishedEventStreamCountsAsAnEndedSession() async throws {
        let harness = SessionHarness()
        try await harness.session.start()

        harness.events.continuation.finish()
        try await harness.waitForStatus { $0.phase == .disconnected }
        // The phase changes as soon as the session is dropped; `stop`
        // returns once its release and disconnect have finished.
        await harness.session.stop()

        #expect(await AgentReply.status(harness.session.status()).line == closedLine("unknown"))
        #expect(
            await harness.log.entries
                == [.connect, .command(.releaseAllInput), .disconnect]
        )
    }

    @Test(arguments: [
        (DeviceHubError.connectionLost, "connection_lost"),
        (.peerAuthenticationFailed, "peer_authentication_failed")
    ])
    func aTerminalEventReportsTheTransportError(error: DeviceHubError, reason: String) async throws {
        let harness = SessionHarness()
        try await harness.session.start()

        harness.send(.ended(error))
        try await harness.waitForStatus { $0.phase == .disconnected }
        await harness.session.stop()

        #expect(await AgentReply.status(harness.session.status()).line == closedLine(reason))
    }

    @Test
    func aTerminalEventWithoutAnErrorReportsUnknown() async throws {
        let harness = SessionHarness()
        try await harness.session.start()

        harness.send(.ended(nil))
        try await harness.waitForStatus { $0.phase == .disconnected }
        await harness.session.stop()

        #expect(await AgentReply.status(harness.session.status()).line == closedLine("unknown"))
    }

    @Test
    func aStreamThatThrowsReportsTheTransportError() async throws {
        let harness = SessionHarness()
        try await harness.session.start()

        harness.events.continuation.finish(throwing: DeviceHubError.deviceBusy)
        try await harness.waitForStatus { $0.phase == .disconnected }
        await harness.session.stop()

        #expect(await AgentReply.status(harness.session.status()).line == closedLine("device_busy"))
    }

    private func closedLine(_ reason: String) -> Data {
        Data((#"{"close_reason":"\#(reason)","input_enabled":false,"ok":true,"phase":"disconnected"}"# + "\n").utf8)
    }

    @Test
    func aScreenshotNeedsAnOpenSessionAndAFrame() async throws {
        let harness = SessionHarness()
        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.screenshot(maxWidth: nil)
        }

        try await harness.session.start()

        await #expect(throws: AgentError(.noFrame)) {
            try await harness.session.screenshot(maxWidth: nil)
        }
    }

    @Test
    func aScreenshotIsTheNewestFrameWithItsSizeOrientationAndAge() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.frames.continuation.yield(
            syntheticFrame(
                width: 40, height: 20, turn: .clockwise,
                generation: harness.generation,
                receivedAt: SessionHarness.time.addingTimeInterval(-0.25)
            )
        )

        let screenshot = try await harness.waitForScreenshot()

        #expect(screenshot.size == PixelSize(width: 20, height: 40))
        #expect(screenshot.orientation == .portrait)
        #expect(screenshot.frameAgeMilliseconds == 250)
        #expect(!screenshot.png.isEmpty)
        #expect(
            try await harness.session.screenshot(maxWidth: 10).size
                == PixelSize(width: 10, height: 20)
        )
    }

    @Test
    func aFrameFromAnotherConnectionIsNeverShown() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.frames.continuation.yield(
            syntheticFrame(
                width: 4, height: 2,
                generation: SessionGeneration(rawValue: SessionHarness.uuid(2))
            )
        )
        // Long enough for the session to have looked at the frame.
        try await Task.sleep(for: .milliseconds(50))

        await #expect(throws: AgentError(.noFrame)) {
            try await harness.session.screenshot(maxWidth: nil)
        }
    }

    @Test
    func aClosedSessionKeepsNoFrame() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.frames.continuation.yield(
            syntheticFrame(width: 4, height: 2, generation: harness.generation)
        )
        _ = try await harness.waitForScreenshot()

        await harness.session.stop()

        await #expect(throws: AgentError(.notConnected)) {
            try await harness.session.screenshot(maxWidth: nil)
        }
    }

    @Test
    func aReconnectLeavesNoScreenshotUntilANewFrameArrives() async throws {
        let harness = SessionHarness()
        try await harness.session.start()
        try harness.show(frame: 1)
        _ = try await harness.waitForScreenshot()
        let next = SessionGeneration(rawValue: SessionHarness.uuid(2))

        harness.send(.reconnected(next))
        try await harness.waitForStatus { $0.frameAgeMilliseconds == nil }

        await #expect(throws: AgentError(.noFrame)) {
            try await harness.session.screenshot(maxWidth: nil)
        }
        try harness.show(frame: 1, generation: next)
        _ = try await harness.waitForScreenshot()
    }
}
