@testable import DeviceHubAgent
import DeviceHubCore
import Foundation
import Testing

struct AgentKeyboardTests {
    private let harness = AgentDaemonTests()
    private let connect = #"{"v":1,"verb":"connect","device":"a"}"#
    private let status = #"{"v":1,"verb":"status","device":"a"}"#
    private let untypable = #"{"error":{"code":"untypable_text","message":"The keyboard input cannot be translated."},"ok":false}"#

    private func showFrame() async throws {
        try await harness.devices.show(frame: syntheticFrame(
            width: 4, height: 2,
            generation: SessionGeneration(rawValue: FakeDevices.sessionID)
        ))
    }

    private func makeReady(_ daemon: AgentDaemon) async throws {
        try await showFrame()
        #expect(await harness.ask(daemon, connect) == #"{"ok":true}"#)
        try await enableInput(daemon)
    }

    private func enableInput(_ daemon: AgentDaemon) async throws {
        await harness.devices.makeReady()
        for _ in 0 ..< 2000 {
            if await harness.ask(daemon, status).contains(#""input_enabled":true"#) {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the session never became ready")
    }

    @Test
    func typingSendsOneTapPerCharacterWithoutAScreenshot() async throws {
        let daemon = harness.makeDaemon(canSend: { _, modifiers in modifiers.isEmpty })
        try await makeReady(daemon)

        let reply = await harness.ask(daemon, #"{"v":1,"verb":"type","text":"aB1!? \n\r\t"}"#)

        #expect(reply == #"{"ok":true}"#)
        let keys: [DeviceKey] = [
            .character("a"),
            .character("B"),
            .character("1"),
            .character("!"),
            .character("?"),
            .space,
            .return,
            .return,
            .tab
        ]
        #expect(await harness.devices.commands.entries == keys.map { .command(.keyTap($0, modifiers: [])) })
        await daemon.stop()
    }

    @Test
    func oneUntypableCharacterPreventsEveryTap() async throws {
        let daemon = harness.makeDaemon(canSend: { key, _ in key != .character("🧪") })
        try await makeReady(daemon)

        #expect(await harness.ask(daemon, #"{"v":1,"verb":"type","text":"7a🧪B"}"#) == untypable)
        #expect(await harness.devices.commands.entries.isEmpty)
        await daemon.stop()
    }

    @Test
    func keyboardInputFailsClosedWithoutAnAdapter() async throws {
        let daemon = AgentDaemon(client: harness.makeClient(), allowsDevice: { _ in true })
        try await makeReady(daemon)

        #expect(await harness.ask(daemon, #"{"v":1,"verb":"type","text":"7a"}"#) == untypable)
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"key","key":"escape"}"#) == untypable)
        #expect(await harness.devices.commands.entries.isEmpty)
        await daemon.stop()
    }

    @Test(arguments: [
        ("return", DeviceKey.return), ("escape", .escape), ("tab", .tab), ("delete", .delete),
        ("space", .space), ("up", .upArrow), ("down", .downArrow), ("left", .leftArrow),
        ("right", .rightArrow), ("a", .character("a"))
    ])
    func keySendsExactlyOneTapWithItsModifiers(name: String, key: DeviceKey) async throws {
        let modifiers: KeyModifiers = [.command, .control, .option, .shift]
        let daemon = harness.makeDaemon(canSend: { $0 == key && $1 == modifiers })
        try await makeReady(daemon)

        let request = #"{"v":1,"verb":"key","key":"\#(name)","mods":["cmd","ctrl","opt","shift"]}"#
        #expect(await harness.ask(daemon, request) == #"{"ok":true}"#)
        #expect(await harness.devices.commands.entries == [.command(.keyTap(key, modifiers: modifiers))])
        await daemon.stop()
    }

    @Test(arguments: [
        #"{"v":1,"verb":"key","key":"0"}"#,
        #"{"v":1,"verb":"key","key":"0","mods":[]}"#
    ])
    func keyDefaultsToAnUnmodifiedTap(request: String) async throws {
        let daemon = harness.makeDaemon(canSend: { _, modifiers in modifiers.isEmpty })
        try await makeReady(daemon)

        #expect(await harness.ask(daemon, request) == #"{"ok":true}"#)
        #expect(await harness.devices.commands.entries == [.command(.keyTap(.character("0"), modifiers: []))])
        await daemon.stop()
    }

    @Test
    func keyReportsAnUntranslatableCharacterWithoutEchoingIt() async throws {
        let daemon = harness.makeDaemon(canSend: { key, _ in key != .character("🧪") })
        try await makeReady(daemon)

        #expect(await harness.ask(daemon, #"{"v":1,"verb":"key","key":"🧪"}"#) == untypable)
        #expect(await harness.devices.commands.entries.isEmpty)
        await daemon.stop()
    }

    @Test(arguments: [
        #"{"v":1,"verb":"type","device":"a","text":"7a"}"#,
        #"{"v":1,"verb":"key","device":"a","key":"tab"}"#
    ])
    func keyboardInputIsRefusedWithoutAReadySession(request: String) async throws {
        let daemon = harness.makeDaemon()
        try await showFrame()

        #expect(await harness.ask(daemon, request) == harness.failure(.notConnected))
        #expect(await harness.ask(daemon, connect) == #"{"ok":true}"#)
        #expect(await harness.ask(daemon, request) == harness.failure(.notReady))
        try await enableInput(daemon)
        #expect(await harness.devices.commands.entries.isEmpty)
        await daemon.stop()
    }

    @Test
    func typingStopsAtAFailedSendAndReleasesInput() async throws {
        let daemon = harness.makeDaemon()
        try await makeReady(daemon)
        await harness.devices.commands.failCommands(after: 1, with: .deviceOffline)

        #expect(await harness.ask(daemon, #"{"v":1,"verb":"type","text":"abc"}"#) == harness.failure(.sendFailed))
        #expect(await harness.devices.commands.entries == [
            .command(.keyTap(.character("a"), modifiers: [])),
            .command(.keyTap(.character("b"), modifiers: [])),
            .command(.releaseAllInput)
        ])
        await daemon.stop()
    }

    @Test
    func typingStopsAndReleasesInputIfReadinessIsLost() async throws {
        let resume = AsyncStream<Void>.makeStream()
        let sessionHarness = SessionHarness(duringCommand: { command in
            if case .keyTap = command {
                for await _ in resume.stream {}
            }
        })
        let first = SessionLog.Entry.command(.keyTap(.character("a"), modifiers: []))
        try await sessionHarness.session.start()
        try sessionHarness.makeReady()
        try await sessionHarness.waitForStatus(\.inputEnabled)

        let typing = Task {
            try await sessionHarness.session.type([.character("a"), .character("b")], rateLimit: nil)
        }
        defer { resume.continuation.finish() }
        for _ in 0 ..< 2000 {
            if await sessionHarness.log.entries.contains(first) {
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        sessionHarness.send(.hidReadinessChanged(.unavailable))
        try await sessionHarness.waitForStatus { !$0.inputEnabled }
        resume.continuation.finish()

        await #expect(throws: AgentError(.notReady)) { try await typing.value }
        #expect(await sessionHarness.log.entries == [.connect, first, .command(.releaseAllInput)])
        await sessionHarness.session.stop()
    }
}
