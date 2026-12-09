import DeviceHubAgent
import DeviceHubCore
import Foundation
import Synchronization
import Testing

struct AgentTouchMapTests {
    private static let native = PixelSize(width: 100, height: 200)

    private func basis(
        _ orientation: ScreenOrientation,
        scale: Int = 1
    ) -> AgentScreenshotBasis {
        let oriented = orientation.orientedSize(for: Self.native)
        return AgentScreenshotBasis(
            generation: SessionGeneration(rawValue: UUID()),
            imageSize: PixelSize(width: oriented.width / scale, height: oriented.height / scale),
            nativeSize: Self.native,
            orientation: orientation
        )
    }

    /// Where the image's top-left pixel is on the target's own portrait
    /// panel, for each way the target can be held.
    @Test(arguments: [
        (ScreenOrientation.portrait, 0.0, 0.0),
        (.portraitUpsideDown, 99.0, 199.0),
        (.landscapeLeft, 99.0, 0.0),
        (.landscapeRight, 0.0, 199.0)
    ])
    func theTopLeftPixelLandsOnTheMatchingPanelCorner(
        orientation: ScreenOrientation, x: Double, y: Double
    ) throws {
        let point = try basis(orientation).target(AgentPixel(x: 0, y: 0))

        #expect(abs(point.x - x) < 1)
        #expect(abs(point.y - y) < 1)
    }

    @Test(arguments: ScreenOrientation.allCases)
    func theMappingIsTheOneTheAppUsesForAFinger(orientation: ScreenOrientation) throws {
        let basis = basis(orientation)
        let size = basis.imageSize

        let point = try basis.target(AgentPixel(x: 30, y: 70))

        let expected = try #require(RemoteCoordinateMapper.mapInitialTouch(
            Point2D(x: 30.5, y: 70.5),
            in: Viewport(
                origin: Point2D(x: 0, y: 0),
                size: Size2D(width: Double(size.width), height: Double(size.height))
            ),
            targetPixels: Self.native,
            orientation: orientation
        ))
        #expect(point == expected)
    }

    @Test
    func aScaledScreenshotStillReachesTheWholePanel() throws {
        let basis = basis(.portrait, scale: 2)

        let first = try basis.target(AgentPixel(x: 0, y: 0))
        let last = try basis.target(AgentPixel(x: 49, y: 99))

        #expect(first.x < 2 && first.y < 2)
        #expect(last.x > 97 && last.y > 197)
    }

    @Test(arguments: [
        AgentPixel(x: -1, y: 0), AgentPixel(x: 0, y: -1),
        AgentPixel(x: 100, y: 0), AgentPixel(x: 0, y: 200)
    ])
    func aPointOutsideTheImageIsRefusedNotMovedToTheEdge(pixel: AgentPixel) {
        #expect(throws: AgentError(.outOfBounds)) {
            try basis(.portrait).target(pixel)
        }
    }
}

struct AgentTouchTests {
    private static let nativeSize = PixelSize(width: 100, height: 200)
    private let harness: SessionHarness

    init() {
        harness = SessionHarness()
    }

    private init(harness: SessionHarness) {
        self.harness = harness
    }

    /// Opens a ready session showing a 100 by 200 portrait screen.
    private func open(
        orientation: ScreenOrientation = .portrait
    ) async throws {
        try await harness.session.start()
        harness.send(.phaseChanged(.ready))
        harness.send(.hidReadinessChanged(.ready))
        try show(orientation)
        try await harness.waitForStatus(\.inputEnabled)
    }

    private func show(
        _ orientation: ScreenOrientation,
        native: PixelSize = Self.nativeSize,
        generation: SessionGeneration? = nil,
        sequence: UInt64 = 1
    ) throws {
        let size = orientation.orientedSize(for: native)
        try harness.frames.continuation.yield(
            syntheticFrame(
                width: size.width, height: size.height,
                orientation: orientation,
                native: native,
                generation: generation ?? harness.generation,
                receivedAt: SessionHarness.time.addingTimeInterval(Double(sequence) / 1000 - 1),
                sequenceNumber: sequence
            )
        )
    }

    private func waitForFrame(_ sequence: UInt64) async throws {
        try await harness.waitForStatus { $0.frameAgeMilliseconds == 1000 - Int(sequence) }
    }

    private func commands() async -> [DeviceCommand] {
        await harness.log.entries.compactMap {
            if case let .command(command) = $0 {
                return command
            }
            return nil
        }
    }

    @Test
    func aTouchIsRefusedBeforeAnyScreenshot() async throws {
        try await open()

        await #expect(throws: AgentError(.noScreenshot)) {
            try await harness.session.tap(AgentPixel(x: 5, y: 5))
        }
        #expect(await commands().isEmpty)
    }

    @Test
    func aTapIsSentAtThePointTheScreenshotShows() async throws {
        try await open()
        let basis = try await harness.session.screenshot(maxWidth: 50).basis

        try await harness.session.tap(AgentPixel(x: 10, y: 20))

        #expect(basis.imageSize == PixelSize(width: 50, height: 100))
        #expect(try await commands() == [.tap(basis.target(AgentPixel(x: 10, y: 20)))])
    }

    @Test
    func aTouchOutsideTheScreenshotSendsNothing() async throws {
        try await open()
        _ = try await harness.session.screenshot(maxWidth: nil)

        await #expect(throws: AgentError(.outOfBounds)) {
            try await harness.session.tap(AgentPixel(x: 100, y: 5))
        }
        await #expect(throws: AgentError(.outOfBounds)) {
            try await harness.session.drag(
                from: AgentPixel(x: -1, y: 5), to: AgentPixel(x: 5, y: 5),
                duration: .milliseconds(100), hold: .zero
            )
        }
        await #expect(throws: AgentError(.outOfBounds)) {
            try await harness.session.drag(
                from: AgentPixel(x: 5, y: 5), to: AgentPixel(x: 5, y: 200),
                duration: .milliseconds(100), hold: .zero
            )
        }
        #expect(await commands().isEmpty)
    }

    @Test
    func aTouchIsRefusedOnceTheScreenHasTurnedSinceTheScreenshot() async throws {
        try await open()
        _ = try await harness.session.screenshot(maxWidth: nil)

        try show(.landscapeLeft, sequence: 2)
        try await waitForFrame(2)

        await #expect(throws: AgentError(.staleScreenshot)) {
            try await harness.session.tap(AgentPixel(x: 5, y: 5))
        }
        #expect(await commands().isEmpty)
    }

    @Test
    func turningBackDoesNotMakeAnOldScreenshotCurrentAgain() async throws {
        try await open()
        _ = try await harness.session.screenshot(maxWidth: nil)
        try show(.landscapeLeft, sequence: 2)
        try await waitForFrame(2)
        try show(.portrait, sequence: 3)
        try await waitForFrame(3)

        await #expect(throws: AgentError(.staleScreenshot)) {
            try await harness.session.tap(AgentPixel(x: 5, y: 5))
        }
        #expect(await commands().isEmpty)
    }

    @Test
    func aNativeSizeChangeRefusesTouchUntilANewScreenshot() async throws {
        try await open()
        _ = try await harness.session.screenshot(maxWidth: nil)
        try show(.portrait, native: PixelSize(width: 200, height: 400), sequence: 2)
        try await waitForFrame(2)

        await #expect(throws: AgentError(.staleScreenshot)) {
            try await harness.session.tap(AgentPixel(x: 5, y: 5))
        }
        #expect(await commands().isEmpty)
        _ = try await harness.session.screenshot(maxWidth: nil)
        try await harness.session.tap(AgentPixel(x: 5, y: 5))
        #expect(await commands().count == 1)
    }

    @Test
    func aSwipeGoesDownAlongTheLineAndUpAndTakesItsDuration() async throws {
        try await open()
        let basis = try await harness.session.screenshot(maxWidth: nil).basis

        try await harness.session.drag(
            from: AgentPixel(x: 10, y: 20), to: AgentPixel(x: 10, y: 180),
            duration: .milliseconds(160), hold: .zero
        )

        let touches = await commands().compactMap {
            if case let .touch(touch) = $0 {
                return touch
            }
            return nil
        }
        #expect(touches.count == 12)
        #expect(touches.first?.phase == .began)
        #expect(try touches.first?.point == basis.target(AgentPixel(x: 10, y: 20)))
        #expect(touches.dropFirst().dropLast().allSatisfy { $0.phase == .moved })
        #expect(touches.last?.phase == .ended)
        #expect(try touches.last?.point == basis.target(AgentPixel(x: 10, y: 180)))
        #expect(Set(touches.map(\.contactID)).count == 1)
        // The line is walked in order: every step is further down the panel.
        #expect(zip(touches, touches.dropFirst().dropLast()).allSatisfy { $0.point.y < $1.point.y })
        #expect(harness.sleeps.all.reduce(.zero, +) == .milliseconds(160))
    }

    @Test
    func aDragHoldsBeforeItMoves() async throws {
        try await open()
        _ = try await harness.session.screenshot(maxWidth: nil)

        try await harness.session.drag(
            from: AgentPixel(x: 10, y: 20), to: AgentPixel(x: 90, y: 20),
            duration: .milliseconds(32), hold: .milliseconds(500)
        )

        #expect(harness.sleeps.all.first == .milliseconds(500))
        #expect(harness.sleeps.all.reduce(.zero, +) == .milliseconds(532))
    }

    @Test(arguments: [0, 2])
    func aGestureThatFailsDuringASendReleasesTheTouch(allowedCommands: Int) async throws {
        try await open()
        _ = try await harness.session.screenshot(maxWidth: nil)
        await harness.log.failCommands(after: allowedCommands, with: .deviceOffline)

        await #expect(throws: AgentError(.sendFailed)) {
            try await harness.session.drag(
                from: AgentPixel(x: 10, y: 20), to: AgentPixel(x: 90, y: 20),
                duration: .milliseconds(160), hold: .zero
            )
        }

        let sent = await commands()
        #expect(sent.count == allowedCommands + 2)
        #expect(sent.last == .releaseAllInput)
    }

    enum Interruption: CaseIterable {
        case turn, reconnect, cancelled
    }

    @Test(arguments: Interruption.allCases)
    func aGestureInterruptedDuringTheHoldReleasesWithoutMoving(interruption: Interruption) async throws {
        let holding = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let harness = SessionHarness {
            holding.continuation.yield()
            for await _ in resume.stream {}
        }
        let fixture = Self(harness: harness)
        try await fixture.open()
        _ = try await harness.session.screenshot(maxWidth: nil)

        let gesture = Task {
            try await harness.session.drag(
                from: AgentPixel(x: 10, y: 20), to: AgentPixel(x: 90, y: 20),
                duration: .zero, hold: .milliseconds(500)
            )
        }
        defer {
            gesture.cancel()
            resume.continuation.finish()
        }
        var started = holding.stream.makeAsyncIterator()
        await started.next()

        switch interruption {
        case .turn:
            try fixture.show(.landscapeLeft, sequence: 2)
            try await fixture.waitForFrame(2)
        case .reconnect:
            let next = SessionGeneration(rawValue: SessionHarness.uuid(2))
            harness.send(.reconnected(next))
            try await harness.waitForStatus { $0.phase == .connecting }
            harness.send(.phaseChanged(.ready), generation: next)
            harness.send(.hidReadinessChanged(.ready), generation: next)
            try fixture.show(.portrait, generation: next)
            try await harness.waitForStatus(\.inputEnabled)
        case .cancelled:
            gesture.cancel()
        }
        resume.continuation.finish()

        if interruption == .cancelled {
            await #expect(throws: CancellationError.self) { try await gesture.value }
        } else {
            await #expect(throws: AgentError(.staleScreenshot)) { try await gesture.value }
        }
        let sent = await fixture.commands()
        #expect(sent.count == 2)
        #expect(sent.last == .releaseAllInput)
    }
}

extension AgentDaemonTests {
    @Test
    func aDefaultDaemonRecordsOnlyTheTimeAndVerbOfATap() async throws {
        let records = Mutex<[Data]>([])
        let daemon = makeDaemon(recordAction: { action in
            let encoded = try JSONEncoder().encode(action)
            records.withLock { $0.append(encoded) }
        })
        try await connectReadyWithScreenshot(daemon)
        let reply = await ask(daemon, #"{"v":1,"verb":"tap","x":1,"y":2}"#)
        await daemon.stop()

        #expect(reply == #"{"ok":true}"#)
        let lines = records.withLock { $0 }
        try #require(lines.count == 1)
        let row = try #require(JSONSerialization.jsonObject(with: lines[0]) as? [String: Any])
        #expect(Set(row.keys) == ["time", "verb"])
        #expect(row["verb"] as? String == "tap")
    }

    @Test
    func aFailedReplacementScreenshotKeepsTheLastDeliveredBasis() async throws {
        let daemon = makeDaemon()
        try await connectReadyWithScreenshot(daemon)
        saved.failSaves()

        let screenshot = await ask(daemon, #"{"v":1,"verb":"screenshot","max_width":50}"#)
        let touch = await ask(daemon, #"{"v":1,"verb":"tap","x":75,"y":5}"#)

        #expect(screenshot == failure(.screenshotFailed))
        #expect(touch == #"{"ok":true}"#)
        #expect(await sessionEntries() == ["connect a", "input a"])
    }

    /// Connects device `a` showing a 100 by 200 portrait screen, makes it
    /// ready for input, and takes the screenshot touches are mapped against.
    private func connectReadyWithScreenshot(_ daemon: AgentDaemon) async throws {
        try await devices.show(
            frame: syntheticFrame(
                width: 100, height: 200,
                generation: SessionGeneration(rawValue: FakeDevices.sessionID),
                receivedAt: Date()
            )
        )
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        await devices.makeReady()
        var status = ""
        for _ in 0 ..< 2000 where !status.contains(#""input_enabled":true"#) {
            status = await ask(daemon, #"{"v":1,"verb":"status"}"#)
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await ask(daemon, #"{"v":1,"verb":"screenshot"}"#).contains("path"))
    }

    @Test
    func aTapNeedsAScreenshotFirstAndThenSendsOneInput() async throws {
        let daemon = makeDaemon()
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        #expect(
            await ask(daemon, #"{"v":1,"verb":"tap","x":5,"y":5}"#)
                == failure(.noScreenshot)
        )
        _ = await ask(daemon, #"{"v":1,"verb":"disconnect"}"#)
        await devices.clearEntries()

        try await connectReadyWithScreenshot(daemon)
        #expect(await ask(daemon, #"{"v":1,"verb":"tap","x":5,"y":5}"#) == #"{"ok":true}"#)
        #expect(
            await ask(daemon, #"{"v":1,"verb":"tap","x":100,"y":5}"#)
                == failure(.outOfBounds)
        )

        #expect(await sessionEntries() == ["connect a", "input a"])
    }

    @Test
    func anExplicitReconnectInvalidatesTheDeliveredScreenshot() async throws {
        let daemon = makeDaemon()
        try await connectReadyWithScreenshot(daemon)
        _ = await ask(daemon, #"{"v":1,"verb":"disconnect"}"#)
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)

        let touch = await ask(daemon, #"{"v":1,"verb":"tap","x":5,"y":5}"#)

        #expect(touch == failure(.staleScreenshot))
        #expect(await sessionEntries() == ["connect a", "release a", "disconnect a", "connect a"])
    }

    @Test
    func swipeAndDragSendATouchDownMovesAndUp() async throws {
        let daemon = makeDaemon()
        try await connectReadyWithScreenshot(daemon)

        #expect(
            await ask(
                daemon,
                #"{"v":1,"verb":"swipe","x1":10,"y1":20,"x2":10,"y2":180,"duration_ms":0}"#
            ) == #"{"ok":true}"#
        )
        #expect(
            await ask(
                daemon,
                #"{"v":1,"verb":"drag","x1":10,"y1":20,"x2":90,"y2":20,"duration_ms":0,"hold_ms":0}"#
            ) == #"{"ok":true}"#
        )

        // Each gesture is a touch down, one move, and a touch up.
        #expect(await sessionEntries() == ["connect a"] + Array(repeating: "input a", count: 6))
    }
}
