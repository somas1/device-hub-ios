import DeviceHubAgent
import Testing

extension AgentDaemonTests {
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
    func reconnectClearsTheReasonAndDisconnectReportsRequested() async throws {
        let daemon = makeDaemon()
        let connect = #"{"v":1,"verb":"connect","device":"a"}"#
        let status = #"{"v":1,"verb":"status","device":"a"}"#

        #expect(await ask(daemon, connect) == #"{"ok":true}"#)
        await devices.failLatestSession(with: .deviceLocked)
        let closed = try await waitForPhase("disconnected", status: status, on: daemon)
        #expect(closed == #"{"close_reason":"device_locked","input_enabled":false,"ok":true,"phase":"disconnected"}"#)

        #expect(await ask(daemon, connect) == #"{"ok":true}"#)
        #expect(await ask(daemon, status) == #"{"input_enabled":false,"ok":true,"phase":"connecting"}"#)
        await devices.makeReady()
        let connected = try await waitForPhase("connected", status: status, on: daemon)
        #expect(connected == #"{"input_enabled":false,"ok":true,"phase":"connected"}"#)

        #expect(await ask(daemon, #"{"v":1,"verb":"disconnect","device":"a"}"#) == #"{"ok":true}"#)
        #expect(
            await ask(daemon, status)
                == #"{"close_reason":"requested","input_enabled":false,"ok":true,"phase":"disconnected"}"#
        )
        await daemon.stop()
    }

    @Test
    func eachDeviceRemembersItsOwnCloseReason() async throws {
        let daemon = makeDaemon()
        let statusA = #"{"v":1,"verb":"status","device":"a"}"#
        let statusB = #"{"v":1,"verb":"status","device":"b"}"#

        #expect(await ask(daemon, #"{"v":1,"verb":"connect","device":"a"}"#) == #"{"ok":true}"#)
        await devices.failLatestSession(with: .connectionLost)
        _ = try await waitForPhase("disconnected", status: statusA, on: daemon)
        #expect(await ask(daemon, statusB) == #"{"input_enabled":false,"ok":true,"phase":"disconnected"}"#)

        #expect(await ask(daemon, #"{"v":1,"verb":"connect","device":"b"}"#) == #"{"ok":true}"#)
        await devices.failLatestSession(with: .deviceBusy)
        _ = try await waitForPhase("disconnected", status: statusB, on: daemon)

        #expect(
            await ask(daemon, statusA)
                == #"{"close_reason":"connection_lost","input_enabled":false,"ok":true,"phase":"disconnected"}"#
        )
        #expect(
            await ask(daemon, statusB)
                == #"{"close_reason":"device_busy","input_enabled":false,"ok":true,"phase":"disconnected"}"#
        )
        await daemon.stop()
    }

    private func waitForPhase(_ phase: String, status: String, on daemon: AgentDaemon) async throws -> String {
        for _ in 0 ..< 2000 {
            let reply = await ask(daemon, status)
            if reply.contains(#""phase":"\#(phase)""#) {
                return reply
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("The session never reached phase \(phase)")
        return ""
    }
}
