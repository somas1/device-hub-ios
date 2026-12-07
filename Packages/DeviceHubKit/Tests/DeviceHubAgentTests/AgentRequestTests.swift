import DeviceHubAgent
import DeviceHubCore
import Foundation
import Testing

struct AgentRequestTests {
    private func text(_ line: Data) -> String? {
        String(bytes: line, encoding: .utf8)
    }

    @Test
    func aStatusRequestNamesItsVerbAndDevice() throws {
        let request = try AgentRequest(
            line: Data(#"{"v":1,"verb":"status","device":"device-a"}"#.utf8)
        )

        #expect(request.verb == .status)
        #expect(request.device == DeviceID(rawValue: "device-a"))
    }

    @Test
    func theDeviceIsOptional() throws {
        let request = try AgentRequest(
            line: Data(#"{"v":1,"verb":"release"}"#.utf8)
        )

        #expect(request.verb == .release)
        #expect(request.device == nil)
    }

    @Test(arguments: [
        ("not json", AgentErrorCode.badRequest),
        ("[1]", .badRequest),
        (#"{"verb":"status"}"#, .badRequest),
        (#"{"v":true,"verb":"status"}"#, .badRequest),
        (#"{"v":"1","verb":"status"}"#, .badRequest),
        (#"{"v":2,"verb":"status"}"#, .unsupportedVersion),
        (#"{"v":1}"#, .badRequest),
        (#"{"v":1,"verb":7}"#, .badRequest),
        (#"{"v":1,"verb":"reboot"}"#, .unknownVerb),
        (#"{"v":1,"verb":"status","device":""}"#, .badRequest),
        (#"{"v":1,"verb":"status","device":5}"#, .badRequest),
        (#"{"v":1,"verb":"status","extra":1}"#, .badRequest)
    ])
    func aMalformedOrUnknownRequestIsRefused(
        line: String,
        code: AgentErrorCode
    ) {
        #expect(throws: AgentError(code)) {
            try AgentRequest(line: Data(line.utf8))
        }
    }

    @Test
    func repliesAreOneLineOfJSONWithSortedKeys() {
        #expect(
            text(AgentReply.done.line)
                == "{\"ok\":true}\n"
        )
        #expect(
            text(
                AgentReply.status(
                    AgentDeviceStatus(
                        phase: .connected,
                        inputEnabled: true,
                        frameAgeMilliseconds: 40
                    )
                ).line
            )
                == "{\"frame_age_ms\":40,\"input_enabled\":true,\"ok\":true,\"phase\":\"connected\"}\n"
        )
        #expect(
            text(
                AgentReply.status(
                    AgentDeviceStatus(
                        phase: .disconnected,
                        inputEnabled: false,
                        frameAgeMilliseconds: nil
                    )
                ).line
            )
                == "{\"input_enabled\":false,\"ok\":true,\"phase\":\"disconnected\"}\n"
        )
    }

    @Test
    func anErrorReplyCarriesAFixedCodeAndMessage() {
        #expect(
            text(
                AgentReply.failure(AgentError(.notReady)).line
            )
                == "{\"error\":{\"code\":\"not_ready\",\"message\":\"The device is not ready for input.\"},\"ok\":false}\n"
        )
    }

    @Test
    func everyErrorCodeHasItsOwnMessage() {
        let messages = Set(AgentErrorCode.allCases.map { AgentError($0).message })

        #expect(messages.count == AgentErrorCode.allCases.count)
    }
}
