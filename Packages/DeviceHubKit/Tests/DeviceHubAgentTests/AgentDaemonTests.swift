import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation
import Testing

/// Fake image store: remembers what it was given, or refuses.
final class SavedImages: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    private var images: [String: Data] = [:]

    var all: [String: Data] {
        lock.withLock { images }
    }

    func failSaves() {
        lock.withLock { failing = true }
    }

    func save(_ device: DeviceID, _ png: Data) throws -> String {
        try lock.withLock {
            if failing {
                throw CocoaError(.fileWriteNoPermission)
            }
            images[device.rawValue] = png
            return "/synthetic/\(device.rawValue).png"
        }
    }
}

/// Fake transport for several devices: records what was asked, in order.
actor FakeDevices {
    private(set) var entries: [String] = []
    let commands = SessionLog()
    private var connectFailure = false
    private var storeFailure = false
    private(set) var storeHeld = false
    private var storeReaders: [CheckedContinuation<Void, Never>] = []
    private var watchers: [AsyncStream<[DeviceSummary]>.Continuation] = []
    /// What the next availability snapshots say; `nil` sends none.
    private var reachable: Set<String>? = ["a", "b"]
    private var gate: AsyncStream<Void>?
    private var streams: [AsyncThrowingStream<SessionUpdate, Error>.Continuation] = []
    /// The frame every new session shows, if any.
    private var frame: RemoteDisplayFrame?

    func show(frame: RemoteDisplayFrame) {
        self.frame = frame
    }

    static let sessionID = UUID()

    func record(_ entry: String) {
        entries.append(entry)
    }

    func clearEntries() {
        entries = []
    }

    /// Tells every open session that it and its input are ready.
    func makeReady() {
        let generation = SessionGeneration(rawValue: Self.sessionID)
        for stream in streams {
            stream.yield(SessionUpdate(generation: generation, event: .phaseChanged(.ready)))
            stream.yield(SessionUpdate(generation: generation, event: .hidReadinessChanged(.ready)))
        }
    }

    func failConnects() {
        connectFailure = true
    }

    func failStore() {
        storeFailure = true
    }

    /// Changes which paired devices the network shows, and tells watchers.
    func show(_ devices: Set<String>?) {
        reachable = devices
        if let snapshot {
            for watcher in watchers {
                watcher.yield(snapshot)
            }
        }
    }

    /// Ends every running browse, as a transport failure would.
    func endBrowse() {
        for watcher in watchers {
            watcher.finish()
        }
        watchers = []
    }

    func holdStore() {
        storeHeld = true
    }

    func releaseStore() {
        storeHeld = false
        storeReaders.forEach { $0.resume() }
        storeReaders.removeAll()
    }

    func pairedDevices() async throws -> [DeviceSummary] {
        entries.append("read store")
        if storeHeld {
            await withCheckedContinuation { storeReaders.append($0) }
        }
        if storeFailure {
            throw DeviceHubError.corruptPairingRecord
        }
        return ["a", "b"].map { summary($0, reachable: false) }
    }

    func watch(_ watcher: AsyncStream<[DeviceSummary]>.Continuation) {
        entries.append("browse")
        watchers.append(watcher)
        if let snapshot {
            watcher.yield(snapshot)
        }
    }

    func stoppedWatching() {
        entries.append("browse stopped")
    }

    private var snapshot: [DeviceSummary]? {
        reachable.map { reachable in
            ["a", "b"].map { summary($0, reachable: reachable.contains($0)) }
        }
    }

    private nonisolated func summary(_ id: String, reachable: Bool) -> DeviceSummary {
        DeviceSummary(
            id: DeviceID(rawValue: id),
            name: "Synthetic iPad \(id)",
            productType: "iPad0,0",
            operatingSystemVersion: nil,
            pairingState: .paired,
            reachability: reachable ? .reachable : .unavailable
        )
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
            id: DeviceSessionID(rawValue: Self.sessionID),
            device: DeviceSummary(
                id: deviceID,
                name: "Synthetic iPad",
                productType: "iPad0,0",
                operatingSystemVersion: nil,
                pairingState: .paired,
                reachability: .reachable
            ),
            events: events.stream,
            frames: AsyncStream { [frame] in
                if let frame {
                    $0.yield(frame)
                }
            },
            command: { [self] command in
                let name = command == .releaseAllInput ? "release" : "input"
                await record("\(name) \(deviceID.rawValue)")
                try await commands.record(.command(command))
            },
            disconnect: { [self] in
                await record("disconnect \(deviceID.rawValue)")
            }
        )
    }
}

struct AgentDaemonTests {
    let devices = FakeDevices()
    let saved = SavedImages()

    func makeDaemon(
        discoveryWait: Duration = .seconds(5),
        storeWait: Duration = .seconds(15),
        canSend: @escaping @Sendable (DeviceKey, KeyModifiers) -> Bool = { _, _ in true },
        recordAction: @escaping @Sendable (AgentAction) throws -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> AgentDaemon {
        AgentDaemon(
            client: makeClient(),
            discoveryWait: discoveryWait,
            storeWait: storeWait,
            saveImage: { [saved] in try saved.save($0, $1) },
            canSend: canSend,
            allowsDevice: { _ in true },
            recordAction: recordAction,
            now: now
        )
    }

    func makeClient() -> DeviceHubClient {
        var client = DeviceHubClient()
        client.connect = { [devices] in try await devices.connect($0) }
        client.pairedDevices = { [devices] in try await devices.pairedDevices() }
        client.availability = { [devices] in
            let (stream, watcher) = AsyncStream<[DeviceSummary]>.makeStream()
            watcher.onTermination = { reason in
                if case .cancelled = reason {
                    Task { await devices.stoppedWatching() }
                }
            }
            Task { await devices.watch(watcher) }
            return stream
        }
        return client
    }

    /// What the transport was asked, without the store reads and the browse.
    func sessionEntries() async -> [String] {
        await devices.entries.filter {
            !["read store", "browse", "browse stopped"].contains($0)
        }
    }

    private func failure(
        _ code: AgentErrorCode,
        reason: DeviceHubError
    ) -> String {
        let line = AgentReply.failure(AgentError(code, reason: reason)).line
        return String(bytes: line.dropLast(), encoding: .utf8) ?? ""
    }

    func ask(_ daemon: AgentDaemon, _ json: String) async -> String {
        let line = await daemon.reply(to: Data(json.utf8)).line
        return String(bytes: line.dropLast(), encoding: .utf8) ?? ""
    }

    func failure(_ code: AgentErrorCode) -> String {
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
        #expect(await sessionEntries() == ["connect a"])
    }

    @Test
    func aFailedConnectIsReportedAndLeavesTheDeviceDisconnected() async {
        let daemon = makeDaemon()
        await devices.failConnects()

        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
                == failure(.connectionFailed, reason: .deviceOffline)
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
            await sessionEntries()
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
        while await sessionEntries().isEmpty {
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

        let entries = await sessionEntries()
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
        #expect(await sessionEntries() == entries)
    }

    @Test
    func nothingIsBrowsedOrReadUntilARequestNeedsIt() async {
        let daemon = makeDaemon()

        _ = await ask(daemon, #"{"v":1,"verb":"status","device":"a"}"#)
        _ = await ask(daemon, #"{"v":1,"verb":"release","device":"a"}"#)

        #expect(await devices.entries.isEmpty)
    }

    @Test
    func devicesListsEveryPairedDeviceAndWhetherTheNetworkShowsIt() async throws {
        let daemon = makeDaemon()
        await devices.show(["b"])
        let request = #"{"v":1,"verb":"devices"}"#
        let listed =
            #"{"devices":[{"allowed":true,"id":"a","name":"Synthetic iPad a","product_type":"iPad0,0","reachable":false},"#
                + #"{"allowed":true,"id":"b","name":"Synthetic iPad b","product_type":"iPad0,0","reachable":true}],"ok":true}"#

        // The first answer may come from the store, before the browse has
        // reported; the browse then fills in what the network shows.
        _ = await ask(daemon, request)
        var answer = ""
        var attempts = 0
        while answer != listed, attempts < 2000 {
            attempts += 1
            answer = await ask(daemon, request)
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(answer == listed)
        #expect(await devices.entries.count(where: { $0 == "browse" }) == 1)
        #expect(
            await ask(daemon, #"{"v":1,"verb":"devices","device":"a"}"#)
                == failure(.badRequest)
        )
    }

    @Test
    func devicesAnswersFromTheStoreBeforeTheBrowseReports() async {
        let daemon = makeDaemon()
        await devices.show(nil)

        #expect(
            await ask(daemon, #"{"v":1,"verb":"devices"}"#)
                == #"{"devices":[{"allowed":true,"id":"a","name":"Synthetic iPad a","product_type":"iPad0,0","reachable":false},"#
                + #"{"allowed":true,"id":"b","name":"Synthetic iPad b","product_type":"iPad0,0","reachable":false}],"ok":true}"#
        )
    }

    @Test
    func anUnreadableStoreIsReported() async {
        let daemon = makeDaemon()
        await devices.show(nil)
        await devices.failStore()

        #expect(
            await ask(daemon, #"{"v":1,"verb":"devices"}"#)
                == failure(.storeUnavailable, reason: .corruptPairingRecord)
        )
        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
                == failure(.storeUnavailable, reason: .corruptPairingRecord)
        )
    }

    @Test
    func connectToADeviceThatIsNotPairedFailsAtOnce() async {
        let daemon = makeDaemon(discoveryWait: .seconds(600))

        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect","device":"stranger"}"#)
                == failure(.connectionFailed, reason: .needsPairing)
        )
        #expect(await sessionEntries().isEmpty)
    }

    @Test
    func connectWaitsForTheNetworkToShowTheDevice() async throws {
        let daemon = makeDaemon()
        await devices.show(["b"])

        async let connected = ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await sessionEntries().isEmpty)
        await devices.show(["a", "b"])

        #expect(await connected == #"{"ok":true}"#)
        #expect(await sessionEntries() == ["connect a"])
    }

    @Test
    func connectGivesUpWhenTheDeviceNeverAppears() async {
        let daemon = makeDaemon(discoveryWait: .milliseconds(100))
        await devices.show(["b"])

        #expect(
            await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
                == failure(.connectionFailed, reason: .deviceOffline)
        )
        #expect(await sessionEntries().isEmpty)
    }

    @Test
    func stopDoesNotWaitForAConnectThatIsStillLookingForItsDevice() async {
        let daemon = makeDaemon(discoveryWait: .seconds(4))
        await devices.show(["b"])
        async let connected = ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        while await !devices.entries.contains("browse") {
            await Task.yield()
        }

        let started = ContinuousClock.now
        await daemon.stop()

        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(await connected == failure(.daemonUnavailable))
        #expect(await sessionEntries().isEmpty)
    }

    @Test
    func aBrowseThatEndedIsStartedAgainByTheNextRequest() async throws {
        let daemon = makeDaemon()
        _ = await ask(daemon, #"{"v":1,"verb":"devices"}"#)
        while await !devices.entries.contains("browse") {
            await Task.yield()
        }

        await devices.endBrowse()
        try await Task.sleep(for: .milliseconds(50))

        #expect(await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#) == #"{"ok":true}"#)
        #expect(await devices.entries.count(where: { $0 == "browse" }) == 2)
    }

    @Test
    func stopEndsTheBrowse() async throws {
        let daemon = makeDaemon()
        _ = await ask(daemon, #"{"v":1,"verb":"devices"}"#)
        while await !devices.entries.contains("browse") {
            await Task.yield()
        }

        await daemon.stop()

        var attempts = 0
        while await !devices.entries.contains("browse stopped"), attempts < 2000 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await devices.entries.contains("browse stopped"))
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

    @Test
    func aScreenshotIsSavedAndDescribed() async throws {
        try await devices.show(
            frame: syntheticFrame(
                width: 40, height: 20, turn: .clockwise,
                orientation: .portrait,
                generation: SessionGeneration(rawValue: FakeDevices.sessionID),
                receivedAt: Date(timeIntervalSince1970: 100)
            )
        )
        let daemon = makeDaemon(now: { Date(timeIntervalSince1970: 101) })
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)

        var reply = ""
        for _ in 0 ..< 2000 where !reply.contains("path") {
            reply = await ask(daemon, #"{"v":1,"verb":"screenshot","max_width":10}"#)
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(
            reply
                == #"{"frame_age_ms":1000,"height":20,"ok":true,"orientation":"portrait","path":"/synthetic/a.png","width":10}"#
        )
        #expect(saved.all["a"]?.isEmpty == false)
    }

    @Test
    func aScreenshotNeedsASessionAndAFrame() async {
        let daemon = makeDaemon()

        #expect(
            await ask(daemon, #"{"v":1,"verb":"screenshot","device":"a"}"#)
                == failure(.notConnected)
        )
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)
        #expect(
            await ask(daemon, #"{"v":1,"verb":"screenshot"}"#)
                == failure(.noFrame)
        )
        #expect(saved.all.isEmpty)
    }

    @Test
    func aScreenshotThatCannotBeSavedIsReportedAsFailed() async throws {
        try await devices.show(
            frame: syntheticFrame(
                width: 4, height: 2,
                generation: SessionGeneration(rawValue: FakeDevices.sessionID)
            )
        )
        saved.failSaves()
        let daemon = makeDaemon()
        _ = await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#)

        var reply = failure(.noFrame)
        for _ in 0 ..< 2000 where reply == failure(.noFrame) {
            reply = await ask(daemon, #"{"v":1,"verb":"screenshot"}"#)
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(reply == failure(.screenshotFailed))
        let touch = await ask(daemon, #"{"v":1,"verb":"tap","x":1,"y":1}"#)
        #expect(touch == failure(.noScreenshot))
    }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 9000)

    var now: Date {
        lock.withLock { time }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { time += seconds }
    }
}
