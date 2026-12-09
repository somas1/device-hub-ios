import DeviceHubAgent
@testable import DeviceHubAgentShell
import Foundation
import Testing

private struct Unavailable: Error {}

struct AgentMCPServerTests {
    private static let screenshotPath = "/synthetic/screen.png"
    private static let screenshotBytes = Data([0x89, 0x50, 0x4E, 0x47])
    private static let screenshotReply = Data(
        #"{"ok":true,"path":"/synthetic/screen.png","width":4,"height":2,"orientation":"landscape_left","frame_age_ms":42}"#.utf8
    )

    private func answer(
        _ line: String,
        send: (Data) async throws -> Data = { _ in
            Issue.record("This message must not reach the daemon")
            throw Unavailable()
        },
        readFile: (String) throws -> Data = { _ in
            Issue.record("This message must not read a file")
            throw Unavailable()
        }
    ) async throws -> [String: Any] {
        let output = await AgentMCPServer.reply(to: line, send: send, readFile: readFile)
        let data = try #require(output)
        #expect(data.last == 0x0A)
        #expect(data.dropLast().allSatisfy { $0 != 0x0A && $0 != 0x0D })
        let reply = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(reply["jsonrpc"] as? String == "2.0")
        return reply
    }

    @Test(arguments: [
        ("2025-06-18", "2025-06-18"), ("2025-03-26", "2025-03-26"),
        ("2024-11-05", "2024-11-05"), ("unsupported", "2025-06-18")
    ])
    func initializeNegotiatesTheVersion(requested: String, expected: String) async throws {
        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"\#(requested)"}}"#
        )

        #expect(reply["id"] as? String == "init")
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == expected)
        let capabilities = try #require(result["capabilities"] as? [String: [String: String]])
        #expect(capabilities == ["tools": [:]])
        let info = try #require(result["serverInfo"] as? [String: String])
        #expect(info["name"] == "dh-agent")
        #expect(info["version"]?.isEmpty == false)
    }

    @Test(arguments: [
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","method":"synthetic_unknown"}"#,
        #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"devices"}}"#
    ])
    func aNotificationGetsNoReplyAndNeverSends(line: String) async {
        let reply = await AgentMCPServer.reply(to: line, send: { _ in
            Issue.record("A notification must not reach the daemon")
            throw Unavailable()
        }, readFile: { _ in throw Unavailable() })

        #expect(reply == nil)
    }

    @Test
    func pingReturnsAnEmptyResult() async throws {
        let reply = try await answer(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#)

        #expect(reply["id"] as? Int == 7)
        #expect((reply["result"] as? [String: String])?.isEmpty == true)
    }

    @Test
    func anUnknownMethodReturnsMethodNotFound() async throws {
        let reply = try await answer(#"{"jsonrpc":"2.0","id":7,"method":"synthetic_unknown"}"#)

        #expect(reply["id"] as? Int == 7)
        #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test
    func aParseErrorDoesNotEchoTheInput() async throws {
        let reply = try await answer(#"{"synthetic_private_payload""#)

        #expect(reply["id"] is NSNull)
        #expect(Set(reply.keys) == ["jsonrpc", "id", "error"])
        let error = try #require(reply["error"] as? [String: Any])
        #expect(error["code"] as? Int == -32700)
        #expect(error["message"] as? String == "Parse error")
        #expect(Set(error.keys) == ["code", "message"])
    }

    @Test(arguments: [
        "42", "[]",
        #"{"jsonrpc":"1.0","id":7,"method":"ping"}"#,
        #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
        #"{"jsonrpc":"2.0","id":null,"method":"tools/call","params":{"name":"devices"}}"#,
        #"{"jsonrpc":"2.0","id":1.5,"method":"tools/call","params":{"name":"devices"}}"#
    ])
    func anInvalidRequestReturnsInvalidRequest(line: String) async throws {
        let reply = try await answer(line)

        #expect(reply["id"] is NSNull)
        #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32600)
    }

    @Test(arguments: ["initialize", "ping", "tools/list"])
    func aRequestWithNonObjectParamsIsRefused(method: String) async throws {
        let reply = try await answer(#"{"jsonrpc":"2.0","id":7,"method":"\#(method)","params":42}"#)

        #expect(reply["id"] as? Int == 7)
        #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test
    func toolsListReturnsEveryToolWithItsSchema() async throws {
        let reply = try await answer(#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        let tools = try #require(result["tools"] as? [[String: Any]])
        let point = ["x", "y"]
        let endpoints = ["x1", "y1", "x2", "y2"]
        let fields: [String: (required: [String], optional: [String])] = [
            "devices": ([], []),
            "connect": ([], ["device"]),
            "disconnect": ([], ["device"]),
            "status": ([], ["device"]),
            "release": ([], ["device"]),
            "screenshot": ([], ["device", "max_width"]),
            "tap": (point, ["device"]),
            "swipe": (endpoints, ["device", "duration_ms"]),
            "drag": (endpoints, ["device", "duration_ms", "hold_ms"]),
            "type": (["text"], ["device"]),
            "key": (["key"], ["device", "mods"]),
            "button": (["name"], ["device"])
        ]

        #expect(Set(tools.compactMap { $0["name"] as? String }) == Set(fields.keys))
        #expect(tools.count == fields.count)
        for tool in tools {
            let name = try #require(tool["name"] as? String)
            let expected = try #require(fields[name])
            let schema = try #require(tool["inputSchema"] as? [String: Any])
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            let required = try #require(schema["required"] as? [String])
            #expect(schema["type"] as? String == "object")
            #expect(schema["additionalProperties"] as? Bool == false)
            #expect(required.sorted() == expected.required.sorted())
            #expect(Set(properties.keys) == Set(expected.required + expected.optional))
            for (field, property) in properties {
                switch field {
                case "device", "text", "key", "name":
                    #expect(property["type"] as? String == "string")
                case "mods":
                    #expect(property["type"] as? String == "array")
                    #expect(property["items"] as? [String: String] == ["type": "string"])
                default:
                    #expect(property["type"] as? String == "integer")
                }
            }
        }
    }

    @Test(arguments: [
        ("devices", #"{}"#),
        ("connect", #"{"device":"synthetic"}"#),
        ("disconnect", #"{}"#),
        ("status", #"{"device":"synthetic"}"#),
        ("release", #"{"device":"synthetic"}"#),
        ("screenshot", #"{"max_width":400}"#),
        ("tap", #"{"x":1,"y":2}"#),
        ("swipe", #"{"x1":1,"y1":2,"x2":3,"y2":4,"duration_ms":15}"#),
        ("drag", #"{"x1":1,"y1":2,"x2":3,"y2":4,"duration_ms":15,"hold_ms":8}"#),
        ("type", #"{"text":"synthetic\ninput"}"#),
        ("key", #"{"key":"tab","mods":["cmd","shift"]}"#),
        ("button", #"{"name":"home"}"#)
    ])
    func eachToolSendsOneDaemonRequest(name: String, arguments: String) async throws {
        var requests: [Data] = []
        let daemonLine: Data = switch name {
        case "devices": Data("{\n  \"ok\": true, \"devices\": []\n}".utf8)
        case "status": Data(#"{"ok":true,"phase":"disconnected","input_enabled":false}"#.utf8)
        case "screenshot": Self.screenshotReply
        default: AgentReply.done.line
        }
        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#,
            send: {
                requests.append($0)
                return daemonLine
            },
            readFile: { _ in Self.screenshotBytes }
        )

        #expect(requests.count == 1)
        let request = try #require(requests.first)
        var expected = try #require(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
        expected["v"] = 1
        expected["verb"] = name
        #expect(try (JSONSerialization.jsonObject(with: request) as? NSDictionary) == expected as NSDictionary)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
        if name != "screenshot" {
            let content = try #require(result["content"] as? [[String: String]])
            if name == "devices" || name == "status" {
                let text = try #require(content.first?["text"])
                let actual = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary
                let expected = try JSONSerialization.jsonObject(with: daemonLine) as? NSDictionary
                #expect(actual == expected)
                #expect(content == [["type": "text", "text": text]])
                #expect(!text.contains("\n"))
            } else {
                #expect(content == [["type": "text", "text": "ok"]])
            }
        }
    }

    @Test
    func statusReturnsTheDaemonsCloseReason() async throws {
        let daemon = AgentDaemon(client: AgentToolTests().makeClient(), allowsDevice: { _ in true })
        let connect = Data(#"{"v":1,"verb":"connect","device":"a"}"#.utf8)
        let disconnect = Data(#"{"v":1,"verb":"disconnect","device":"a"}"#.utf8)
        #expect(await daemon.reply(to: connect) == .done)
        #expect(await daemon.reply(to: disconnect) == .done)

        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"status","arguments":{"device":"a"}}}"#,
            send: { await daemon.reply(to: $0).line }
        )
        await daemon.stop()

        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
        let content = try #require(result["content"] as? [[String: String]])
        let status = try #require(content.first?["text"])
        let fields = try JSONSerialization.jsonObject(with: Data(status.utf8)) as? NSDictionary
        #expect(fields == ["close_reason": "requested", "input_enabled": false, "ok": true, "phase": "disconnected"] as NSDictionary)
    }

    @Test(arguments: [
        #"{"name":"pair"}"#,
        #"{"name":"serve"}"#,
        #"{"name":"tap","arguments":{"x":1}}"#,
        #"{"name":"devices","arguments":{"device":"synthetic"}}"#,
        #"{"name":"type","arguments":{"text":"synthetic","verb":"pair"}}"#,
        #"{"name":"key","arguments":["tab"]}"#
    ])
    func invalidToolArgumentsAreRefusedBeforeSending(params: String) async throws {
        let reply = try await answer(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":\#(params)}"#)

        #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test
    func theDaemonValidatesArgumentValuesAndReportsItsErrorAsAToolResult() async throws {
        let failure = AgentError(.badRequest)
        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"key","arguments":{"key":73}}}"#,
            send: { request in
                #expect(throws: failure) { try AgentRequest(line: request) }
                return AgentReply.failure(failure).line
            }
        )

        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect(result["content"] as? [[String: String]] == [
            ["type": "text", "text": "bad_request: \(failure.message)"]
        ])
    }

    @Test
    func aDaemonThatCannotBeReachedIsAToolError() async throws {
        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"devices"}}"#,
            send: { _ in throw Unavailable() }
        )

        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect(result["content"] as? [[String: String]] == [
            ["type": "text", "text": "daemon_unavailable: \(AgentError(.daemonUnavailable).message)"]
        ])
    }

    @Test
    func screenshotReturnsTheImageAndMetadataWithoutItsPath() async throws {
        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"screenshot"}}"#,
            send: { request in
                let wire = try #require(JSONSerialization.jsonObject(with: request) as? NSDictionary)
                #expect(wire == ["v": 1, "verb": "screenshot", "max_width": 1024] as NSDictionary)
                return Self.screenshotReply
            },
            readFile: { path in
                #expect(path == Self.screenshotPath)
                return Self.screenshotBytes
            }
        )
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
        let content = try #require(result["content"] as? [[String: String]])
        #expect(content == [
            ["type": "image", "data": Self.screenshotBytes.base64EncodedString(), "mimeType": "image/png"],
            ["type": "text", "text": "4 × 2 pixels, landscape_left, frame age 42 ms"]
        ])
        let json = try JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
        let serialized = try #require(String(bytes: json, encoding: .utf8))
        #expect(!serialized.contains(Self.screenshotPath))
        #expect(Set(result.keys) == ["content", "isError"])
    }

    @Test
    func anUnreadableScreenshotReturnsAFixedErrorWithoutThePath() async throws {
        let reply = try await answer(
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"screenshot"}}"#,
            send: { _ in Self.screenshotReply },
            readFile: { _ in throw Unavailable() }
        )

        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect(result["content"] as? [[String: String]] == [
            ["type": "text", "text": "screenshot_failed: \(AgentError(.screenshotFailed).message)"]
        ])
    }
}
