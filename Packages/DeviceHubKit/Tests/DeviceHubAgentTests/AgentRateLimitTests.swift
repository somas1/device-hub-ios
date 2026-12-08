import DeviceHubAgent
import DeviceHubCore
import Testing

struct AgentRateLimitTests {
    private let harness = AgentDaemonTests()
    private let clock = Clock()
    private let done = #"{"ok":true}"#
    private let limited = #""code":"rate_limited""#
    private let button = #"{"v":1,"verb":"button","name":"home","device":"a"}"#

    private func connect(_ daemon: AgentDaemon, _ device: String) async {
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"connect","device":"\#(device)"}"#) == done)
    }

    private func showFrame() async throws {
        try await harness.devices.show(frame: syntheticFrame(
            width: 4, height: 2,
            generation: SessionGeneration(rawValue: FakeDevices.sessionID),
            receivedAt: clock.now
        ))
    }

    private func ready(_ daemon: AgentDaemon, _ device: String = "a") async {
        await harness.devices.makeReady()
        let status = #"{"v":1,"verb":"status","device":"\#(device)"}"#
        for _ in 0 ..< 2000 {
            if await harness.ask(daemon, status).contains(#""input_enabled":true"#) {
                return
            }
            await Task.yield()
        }
        Issue.record("the session never became ready")
    }

    private func fillWindow(_ daemon: AgentDaemon, count: Int = 10) async {
        for _ in 0 ..< count {
            #expect(await harness.ask(daemon, button) == done)
        }
    }

    @Test
    func withoutAnActionLoggerInputFailsClosed() async throws {
        let daemon = AgentDaemon(client: harness.makeClient(), allowsDevice: { _ in true }, now: { clock.now })
        try await showFrame()
        await connect(daemon, "a")
        await ready(daemon)

        #expect(await harness.ask(daemon, button).contains(#""code":"log_failed""#))
        #expect(await harness.devices.commands.entries.isEmpty)
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"release"}"#) == done)
        await daemon.stop()
    }

    @Test
    func theWindowSlidesAtTheExactSecondAndExcludesOverLimitRequests() async throws {
        let daemon = harness.makeDaemon(now: { clock.now })
        try await showFrame()
        await connect(daemon, "a")
        await ready(daemon)

        await fillWindow(daemon, count: 1)
        clock.advance(by: 0.5)
        await fillWindow(daemon, count: 9)
        clock.advance(by: 0.499)
        #expect(await harness.ask(daemon, button).contains(limited))
        clock.advance(by: 0.001)
        #expect(await harness.ask(daemon, button) == done)
        #expect(await harness.ask(daemon, button).contains(limited))
        clock.advance(by: 0.499)
        #expect(await harness.ask(daemon, button).contains(limited))
        clock.advance(by: 0.001)
        await fillWindow(daemon, count: 9)
        #expect(await harness.ask(daemon, button).contains(limited))
        #expect(await harness.devices.commands.entries.count == 20)
        await daemon.stop()
    }

    @Test
    func theLimitIsPerDeviceAndNeverPreventsReleaseOrDisconnect() async throws {
        let daemon = harness.makeDaemon(now: { clock.now })
        try await showFrame()
        await connect(daemon, "a")
        await ready(daemon)
        await fillWindow(daemon)
        #expect(await harness.ask(daemon, button).contains(limited))

        #expect(await harness.ask(daemon, #"{"v":1,"verb":"release","device":"a"}"#) == done)
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"screenshot","device":"a"}"#).contains(#""ok":true"#))
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"devices"}"#).contains(#""ok":true"#))
        await connect(daemon, "b")
        await ready(daemon, "b")
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"button","name":"home","device":"b"}"#) == done)

        #expect(await harness.ask(daemon, #"{"v":1,"verb":"disconnect","device":"a"}"#) == done)
        await connect(daemon, "a")
        await ready(daemon)
        #expect(await harness.ask(daemon, button).contains(limited))
        #expect(await harness.sessionEntries().count(where: { $0 == "release a" }) == 2)
        await daemon.stop()
    }

    @Test
    func requestsRefusedBeforeSendingLeaveTheEntireWindowAvailable() async throws {
        let daemon = harness.makeDaemon(canSend: { $0 != .character("🧪") && $1.isEmpty }, now: { clock.now })
        try await showFrame()
        await connect(daemon, "a")
        #expect(await harness.ask(daemon, button) == harness.failure(.notReady))
        await ready(daemon)
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"type","text":"🧪"}"#) == harness.failure(.untypableText))
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"screenshot"}"#).contains(#""ok":true"#))
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"tap","x":100,"y":0}"#) == harness.failure(.outOfBounds))
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"disconnect"}"#) == done)
        await connect(daemon, "a")
        await ready(daemon)
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"tap","x":0,"y":0}"#) == harness.failure(.staleScreenshot))

        await fillWindow(daemon)
        #expect(await harness.ask(daemon, button).contains(limited))
        #expect(await harness.sessionEntries().count(where: { $0 == "input a" }) == 10)
        await daemon.stop()
    }

    @Test(arguments: [
        #"{"v":1,"verb":"tap","x":0,"y":0}"#,
        #"{"v":1,"verb":"swipe","x1":0,"y1":0,"x2":1,"y2":1,"duration_ms":0}"#,
        #"{"v":1,"verb":"drag","x1":0,"y1":0,"x2":1,"y2":1,"duration_ms":0,"hold_ms":0}"#,
        #"{"v":1,"verb":"type","text":"ab"}"#,
        #"{"v":1,"verb":"key","key":"return"}"#,
        #"{"v":1,"verb":"button","name":"home"}"#
    ])
    func allInputVerbsShareTheSameBudget(request: String) async throws {
        let daemon = harness.makeDaemon(now: { clock.now })
        try await showFrame()
        await connect(daemon, "a")
        await ready(daemon)
        #expect(await harness.ask(daemon, #"{"v":1,"verb":"screenshot"}"#).contains(#""ok":true"#))

        await fillWindow(daemon, count: 9)
        #expect(await harness.ask(daemon, request) == done)
        let sent = await harness.devices.commands.entries
        #expect(await harness.ask(daemon, request).contains(limited))
        #expect(await harness.ask(daemon, button).contains(limited))
        #expect(await harness.devices.commands.entries == sent)
        await daemon.stop()
    }
}
