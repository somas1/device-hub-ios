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
        (#"{"v":1,"verb":"status","extra":1}"#, .badRequest),
        (#"{"v":1,"verb":"status","max_width":400}"#, .badRequest),
        (#"{"v":1,"verb":"screenshot","max_width":0}"#, .badRequest),
        (#"{"v":1,"verb":"screenshot","max_width":-4}"#, .badRequest),
        (#"{"v":1,"verb":"screenshot","max_width":1.5}"#, .badRequest),
        (#"{"v":1,"verb":"screenshot","max_width":"400"}"#, .badRequest),
        (#"{"v":1,"verb":"tap","x":1}"#, .badRequest),
        (#"{"v":1,"verb":"tap","x":1,"y":2,"x2":3}"#, .badRequest),
        (#"{"v":1,"verb":"tap","x":1.5,"y":2}"#, .badRequest),
        (#"{"v":1,"verb":"status","x":1,"y":2}"#, .badRequest),
        (#"{"v":1,"verb":"swipe","x1":1,"y1":2,"x2":3}"#, .badRequest),
        (#"{"v":1,"verb":"swipe","x1":1,"y1":2,"x2":3,"y2":4,"hold_ms":5}"#, .badRequest),
        (#"{"v":1,"verb":"swipe","x1":1,"y1":2,"x2":3,"y2":4,"duration_ms":-1}"#, .badRequest),
        (#"{"v":1,"verb":"drag","x1":1,"y1":2,"x2":3,"y2":4,"hold_ms":10001}"#, .badRequest)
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

    @Test
    func aFailureMayNameTheTransportReasonInTheSameFixedVocabulary() {
        #expect(
            text(
                AgentReply.failure(
                    AgentError(.pairingFailed, reason: .incorrectPairingCode)
                ).line
            )
                == "{\"error\":{\"code\":\"pairing_failed\",\"message\":\"Pairing did not complete.\",\"reason\":\"incorrect_pairing_code\"},\"ok\":false}\n"
        )
    }

    @Test
    func aDeviceListNamesEachDeviceAndWhetherItIsReachable() {
        let device = DeviceSummary(
            id: DeviceID(rawValue: "device-a"),
            name: "Synthetic iPad",
            productType: "iPad0,0",
            operatingSystemVersion: nil,
            pairingState: .paired,
            reachability: .unavailable
        )

        #expect(text(AgentReply.devices([], allowed: []).line) == "{\"devices\":[],\"ok\":true}\n")
        #expect(
            text(AgentReply.devices([device], allowed: [device.id]).line)
                == #"{"devices":[{"allowed":true,"id":"device-a","name":"Synthetic iPad","product_type":"iPad0,0","reachable":false}],"ok":true}"#
                + "\n"
        )
    }

    @Test
    func pairingStepsAreEventLinesAndThePairedDeviceIsTheResult() throws {
        let code = try #require(PairingCode("654321"))

        #expect(text(AgentReply.pairing(.advertising).line) == "{\"event\":\"advertising\"}\n")
        #expect(
            text(AgentReply.pairing(.waitingForCodeEntry(code: code)).line)
                == "{\"code\":\"654321\",\"event\":\"code\"}\n"
        )
        #expect(text(AgentReply.pairing(.saving).line) == "{\"event\":\"saving\"}\n")
        #expect(
            text(
                AgentReply.pairing(
                    .paired(
                        DeviceSummary(
                            id: DeviceID(rawValue: "device-a"),
                            name: "Synthetic iPad",
                            productType: "iPad0,0",
                            operatingSystemVersion: nil,
                            pairingState: .paired,
                            reachability: .reachable
                        )
                    )
                ).line
            )
                == #"{"device":"device-a","name":"Synthetic iPad","ok":true,"product_type":"iPad0,0"}"#
                + "\n"
        )
    }

    @Test
    func aScreenshotRequestMayLimitTheWidth() throws {
        let limited = try AgentRequest(
            line: Data(#"{"v":1,"verb":"screenshot","max_width":400}"#.utf8)
        )
        let whole = try AgentRequest(line: Data(#"{"v":1,"verb":"screenshot"}"#.utf8))

        #expect(limited.verb == .screenshot)
        #expect(limited.maxWidth == 400)
        #expect(whole.maxWidth == nil)
    }

    @Test
    func aScreenshotReplyNamesTheFileAndDescribesTheImage() {
        let reply = AgentReply.screenshot(
            path: "/synthetic/shot.png",
            size: PixelSize(width: 20, height: 40),
            orientation: .portraitUpsideDown,
            frameAgeMilliseconds: 250
        )

        #expect(
            text(reply.line)
                == #"{"frame_age_ms":250,"height":40,"ok":true,"orientation":"portrait_upside_down","path":"/synthetic/shot.png","width":20}"#
                + "\n"
        )
    }

    @Test
    func touchRequestsCarryTheirNumbers() throws {
        let tap = try AgentRequest(line: Data(#"{"v":1,"verb":"tap","x":5,"y":-2}"#.utf8))
        let drag = try AgentRequest(
            line: Data(
                #"{"v":1,"verb":"drag","x1":1,"y1":2,"x2":3,"y2":4,"duration_ms":0,"hold_ms":10000}"#.utf8
            )
        )

        #expect(tap.verb == .tap)
        #expect(tap.numbers == [.x: 5, .y: -2])
        #expect(
            drag.numbers
                == [.x1: 1, .y1: 2, .x2: 3, .y2: 4, .durationMs: 0, .holdMs: 10000]
        )
    }

    @Test(arguments: [
        #"{"v":1,"verb":"type","text":"7 🧪"}"#,
        #"{"v":1,"verb":"key","key":"escape","mods":["cmd","shift"]}"#,
        #"{"v":1,"verb":"key","key":"left","mods":[]}"#
    ])
    func keyboardRequestsDecodeWithoutExposingTheirPayload(line: String) throws {
        let request = try AgentRequest(line: Data(line.utf8))
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let payload = try #require((object["text"] ?? object["key"]) as? String)
        // Typing is stored as individual keys, so look for a character that
        // would leak even if the whole string never appeared in one place.
        let marker = request.verb == .type ? "🧪" : payload
        var reflected = ""
        dump(request, to: &reflected)

        #expect(request.verb.rawValue == object["verb"] as? String)
        #expect(!String(describing: request).contains(marker))
        #expect(!String(reflecting: request).contains(marker))
        #expect(!reflected.contains(marker))
    }

    @Test(arguments: [
        #"{"v":1,"verb":"type"}"#,
        #"{"v":1,"verb":"type","text":""}"#,
        #"{"v":1,"verb":"type","text":null}"#,
        #"{"v":1,"verb":"type","text":7}"#,
        #"{"v":1,"verb":"type","text":"a","key":null}"#,
        #"{"v":1,"verb":"type","text":"a","mods":[]}"#,
        #"{"v":1,"verb":"type","text":"a","x":1}"#,
        #"{"v":1,"verb":"key"}"#,
        #"{"v":1,"verb":"key","key":""}"#,
        #"{"v":1,"verb":"key","key":4}"#,
        #"{"v":1,"verb":"key","key":"synthetic_unknown_key"}"#,
        #"{"v":1,"verb":"key","key":"tab","mods":["synthetic_unknown_modifier"]}"#,
        #"{"v":1,"verb":"key","key":"tab","mods":"cmd,shift"}"#,
        #"{"v":1,"verb":"key","key":"tab","mods":[7]}"#,
        #"{"v":1,"verb":"key","key":"tab","mods":null}"#,
        #"{"v":1,"verb":"key","key":"tab","text":"a"}"#,
        #"{"v":1,"verb":"key","key":"tab","max_width":5}"#,
        #"{"v":1,"verb":"status","text":null}"#,
        #"{"v":1,"verb":"tap","x":1,"y":2,"key":"tab"}"#,
        #"{"v":1,"verb":"release","mods":[]}"#
    ])
    func keyboardRequestsRejectMalformedOrUnexpectedFields(line: String) {
        #expect(throws: AgentError(.badRequest)) {
            try AgentRequest(line: Data(line.utf8))
        }
    }

    @Test(arguments: [
        #"{"v":1,"verb":"button"}"#,
        #"{"v":1,"verb":"button","name":"synthetic_unknown_button"}"#,
        #"{"v":1,"verb":"button","name":""}"#,
        #"{"v":1,"verb":"button","name":null}"#,
        #"{"v":1,"verb":"button","name":1}"#,
        #"{"v":1,"verb":"button","name":"home","key":"tab"}"#,
        #"{"v":1,"verb":"button","name":"home","text":"7"}"#,
        #"{"v":1,"verb":"button","name":"home","mods":[]}"#
    ])
    func buttonRequestsRejectMalformedOrUnexpectedFields(line: String) {
        #expect(throws: AgentError(.badRequest)) {
            try AgentRequest(line: Data(line.utf8))
        }
    }

    @Test
    func onlyButtonAcceptsANameField() throws {
        let button = #"{"v":1,"verb":"button","name":"home"}"#
        #expect(throws: AgentError(.badRequest)) {
            try AgentRequest(line: Data(#"{"v":1,"verb":"status","name":"home"}"#.utf8))
        }
        #expect(throws: AgentError(.badRequest)) {
            try AgentRequest(line: Data(#"{"v":1,"verb":"key","key":"tab","name":null}"#.utf8))
        }
        #expect(try AgentRequest(line: Data(button.utf8)).verb.rawValue == "button")
    }

    @Test
    func typingIsLimitedToTwoThousandCharacters() throws {
        func request(_ count: Int) throws -> AgentRequest {
            let text = String(repeating: "a", count: count)
            return try AgentRequest(line: Data(#"{"v":1,"verb":"type","text":"\#(text)"}"#.utf8))
        }

        #expect(try request(2000).verb.rawValue == "type")
        #expect(throws: AgentError(.badRequest)) {
            try request(2001)
        }
    }
}
