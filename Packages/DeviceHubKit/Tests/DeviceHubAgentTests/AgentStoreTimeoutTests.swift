import DeviceHubAgent
import Foundation
import Testing

struct AgentStoreTimeoutTests {
    private let fixture = AgentDaemonTests()
    private let connect = #"{"v":1,"verb":"connect","device":"a"}"#
    private let list = #"{"v":1,"verb":"devices"}"#
    private let status = #"{"v":1,"verb":"status","device":"a"}"#
    private let disconnected = #"{"input_enabled":false,"ok":true,"phase":"disconnected"}"#

    @Test
    func connectTimesOutWithoutDiscoveryInputOrASession() async {
        await withHeldStore { daemon in
            await expectStoreTimeout(fixture.ask(daemon, connect))
            #expect(await fixture.devices.storeHeld)
            #expect(await fixture.ask(daemon, status) == disconnected)
            #expect(await fixture.devices.entries == ["read store"])
            #expect(await fixture.devices.commands.entries.isEmpty)
        }
    }

    @Test
    func devicesTimesOutWithoutStartingDiscovery() async {
        await withHeldStore { daemon in
            await expectStoreTimeout(fixture.ask(daemon, list))
            #expect(await fixture.devices.storeHeld)
            #expect(await fixture.devices.entries == ["read store"])
        }
    }

    @Test
    func requestsFailFastWithoutStartingASecondRead() async {
        await withHeldStore { daemon in
            await expectStoreTimeout(fixture.ask(daemon, connect))

            let started = ContinuousClock.now
            await expectStoreTimeout(fixture.ask(daemon, connect))
            await expectStoreTimeout(fixture.ask(daemon, list))
            #expect(ContinuousClock.now - started < .milliseconds(180))
            #expect(await fixture.devices.storeHeld)
            #expect(await fixture.devices.entries == ["read store"])
        }
    }

    @Test
    func statusIsAnsweredWhileTheStoreReadIsPending() async {
        await withHeldStore { daemon in
            async let first = fixture.ask(daemon, connect)
            while await fixture.devices.storeHeld, await !fixture.devices.entries.contains("read store") {
                await Task.yield()
            }

            #expect(await fixture.ask(daemon, status) == disconnected)
            #expect(await fixture.devices.storeHeld)
            await expectStoreTimeout(first)
        }
    }

    @Test
    func connectCanRetryAfterTheReadSucceeds() async {
        await withHeldStore { daemon in
            await expectStoreTimeout(fixture.ask(daemon, connect))
            #expect(await fixture.devices.storeHeld)
            await fixture.devices.releaseStore()

            #expect(await retryConnect(daemon) == #"{"ok":true}"#)
            #expect(await fixture.devices.entries == ["read store", "read store", "browse", "connect a"])
        }
    }

    @Test
    func aReadAfterDenialReportsTheOrdinaryStoreError() async {
        await withHeldStore { daemon in
            await expectStoreTimeout(fixture.ask(daemon, connect))
            #expect(await fixture.devices.storeHeld)
            await fixture.devices.failStore()
            await fixture.devices.releaseStore()

            let reply = await retryConnect(daemon)
            #expect(reply.contains(#""reason":"corrupt_pairing_record""#))
            #expect(reply.contains(#""code":"store_unavailable""#))
            #expect(await fixture.devices.entries == ["read store", "read store"])
        }
    }

    private func expectStoreTimeout(_ reply: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(reply.contains(#""ok":false"#), sourceLocation: sourceLocation)
        #expect(reply.contains(#""code":"store_unavailable""#), sourceLocation: sourceLocation)
        #expect(reply.contains(#""reason":"store_timeout""#), sourceLocation: sourceLocation)
        #expect(reply.contains("The pairing store did not answer."), sourceLocation: sourceLocation)
        #expect(reply.contains("Keychain permission prompt on this Mac's screen"), sourceLocation: sourceLocation)
        #expect(reply.contains("Always Allow") && reply.contains("try again"), sourceLocation: sourceLocation)
    }

    private func retryConnect(_ daemon: AgentDaemon) async -> String {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            let reply = await fixture.ask(daemon, connect)
            if !reply.contains(#""reason":"store_timeout""#) || ContinuousClock.now >= deadline {
                return reply
            }
            await Task.yield()
        }
    }

    private func withHeldStore(_ exercise: (AgentDaemon) async -> Void) async {
        let daemon = fixture.makeDaemon(storeWait: .milliseconds(200))
        await fixture.devices.holdStore()
        // Let failed tests unwind even if the daemon never times out.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(2))
            await fixture.devices.releaseStore()
        }
        await exercise(daemon)
        watchdog.cancel()
        _ = await watchdog.result
        await fixture.devices.releaseStore()
        await daemon.stop()
    }
}
