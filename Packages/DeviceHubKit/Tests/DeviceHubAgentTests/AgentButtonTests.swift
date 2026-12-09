import DeviceHubAgent
import DeviceHubCore
import Testing

struct AgentButtonTests {
    private let harness = AgentDaemonTests()

    private func connect(_ daemon: AgentDaemon) async throws {
        try await harness.devices.show(frame: syntheticFrame(
            width: 4, height: 2,
            generation: SessionGeneration(rawValue: FakeDevices.sessionID)
        ))
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#) == #"{"ok":true}"#)
    }

    private func makeReady(_ daemon: AgentDaemon) async throws {
        await harness.devices.makeReady()
        for _ in 0 ..< 2000 {
            if await harness.ask(daemon, #"{"v":1,"verb":"status"}"#).contains(#""input_enabled":true"#) {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the session never became ready")
    }

    @Test(arguments: [
        ("home", DeviceButton.home), ("lock", .lock), ("siri", .siri),
        ("volume-up", .volumeUp), ("volume-down", .volumeDown), ("mute", .mute)
    ])
    func buttonSendsExactlyOneSemanticTapWithoutAScreenshot(name: String, button: DeviceButton) async throws {
        let daemon = harness.makeDaemon()
        try await connect(daemon)
        try await makeReady(daemon)

        let request = #"{"v":1,"verb":"button","name":"\#(name)"}"#
        #expect(await harness.ask(daemon, request) == #"{"ok":true}"#)
        #expect(await harness.devices.commands.entries == [.command(.buttonTap(button))])
        #expect(harness.saved.all.isEmpty)
        await daemon.stop()
    }

    @Test
    func buttonIsRefusedUntilReadyAndIsNeverReplayed() async throws {
        let daemon = harness.makeDaemon()
        let request = #"{"v":1,"verb":"button","name":"home","device":"a"}"#

        #expect(await harness.ask(daemon, request) == harness.failure(.notConnected))
        try await connect(daemon)
        #expect(await harness.ask(daemon, request) == harness.failure(.notReady))
        try await makeReady(daemon)
        #expect(await harness.devices.commands.entries.isEmpty)
        await daemon.stop()
    }
}
