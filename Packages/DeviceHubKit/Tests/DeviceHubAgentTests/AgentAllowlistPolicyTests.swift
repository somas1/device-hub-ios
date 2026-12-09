import DeviceHubAgent
import Testing

struct AgentAllowlistPolicyTests {
    private let harness = AgentDaemonTests()

    @Test(arguments: [
        #"{"v":1,"verb":"connect","device":"a"}"#,
        #"{"v":1,"verb":"status","device":"a"}"#,
        #"{"v":1,"verb":"release","device":"a"}"#,
        #"{"v":1,"verb":"disconnect","device":"a"}"#,
        #"{"v":1,"verb":"screenshot","device":"a"}"#,
        #"{"v":1,"verb":"tap","device":"a","x":0,"y":0}"#,
        #"{"v":1,"verb":"swipe","device":"a","x1":0,"y1":0,"x2":1,"y2":1}"#,
        #"{"v":1,"verb":"drag","device":"a","x1":0,"y1":0,"x2":1,"y2":1}"#,
        #"{"v":1,"verb":"type","device":"a","text":"z"}"#,
        #"{"v":1,"verb":"key","device":"a","key":"tab"}"#,
        #"{"v":1,"verb":"button","device":"a","name":"home"}"#
    ])
    func withoutAnAllowCheckDeviceRequestsFailBeforeTouchingTheTransport(request: String) async {
        let daemon = AgentDaemon(client: harness.makeClient())

        #expect(await harness.ask(daemon, request).contains(#""code":"not_allowed""#))
        #expect(await harness.devices.entries.isEmpty)
        await daemon.stop()
    }

    @Test
    func socketClientsCannotEditTheAllowlist() async {
        let daemon = harness.makeDaemon()
        for verb in ["allow", "deny"] {
            let request = #"{"v":1,"verb":"\#(verb)","device":"a"}"#
            #expect(await harness.ask(daemon, request) == harness.failure(.unknownVerb))
        }
        #expect(await harness.devices.entries.isEmpty)
    }
}
