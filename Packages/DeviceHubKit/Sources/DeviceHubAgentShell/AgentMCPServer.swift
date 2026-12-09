import CoreFoundation
import DeviceHubAgent
import Foundation

/// Translates one MCP message at a time. Only tool calls reach the daemon.
enum AgentMCPServer {
    private static let newestVersion = "2025-06-18"
    private static let supportedVersions = [newestVersion, "2025-03-26", "2024-11-05"]
    private static let screenshotWidth = 1024

    /// The returned data includes its newline. Notifications return nothing.
    static func reply(
        to line: String,
        send: (Data) async throws -> Data,
        readFile: (String) throws -> Data
    ) async -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) else {
            return error(-32700, "Parse error")
        }
        guard
            let request = message as? [String: Any],
            request["jsonrpc"] as? String == "2.0",
            let method = request["method"] as? String
        else {
            return error(-32600, "Invalid request")
        }
        // An absent id marks a notification. In particular, initialized
        // needs no acknowledgement and cannot trigger a daemon request.
        guard let id = request["id"] else { return nil }
        guard validID(id) else { return error(-32600, "Invalid request") }

        guard let params = (request["params"] ?? [:]) as? [String: Any] else {
            return error(-32602, "Invalid params", id: id)
        }
        let result: [String: Any]
        switch method {
        case "initialize":
            let version = params["protocolVersion"] as? String ?? newestVersion
            result = [
                "protocolVersion": supportedVersions.contains(version) ? version : newestVersion,
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "dh-agent", "version": "0.1.0"]
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": AgentVerb.allCases.map { Tool($0).definition }]
        case "tools/call":
            guard
                let name = params["name"] as? String,
                let verb = AgentVerb(rawValue: name),
                let arguments = (params["arguments"] ?? [:]) as? [String: Any],
                let daemonLine = Tool(verb).request(arguments)
            else {
                return error(-32602, "Invalid params", id: id)
            }
            result = await call(verb, daemonLine, send: send, readFile: readFile)
        default:
            return error(-32601, "Method not found", id: id)
        }
        return encode(["id": id, "result": result])
    }

    private static func validID(_ id: Any) -> Bool {
        if id is String {
            return true
        }
        guard let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return false
        }
        return number.doubleValue.rounded() == number.doubleValue
    }

    private static func error(_ code: Int, _ message: String, id: Any = NSNull()) -> Data? {
        encode(["id": id, "error": ["code": code, "message": message]])
    }

    private static func encode(_ response: [String: Any]) -> Data? {
        var object = response
        object["jsonrpc"] = "2.0"
        return (try? JSONSerialization.data(withJSONObject: object)).map { $0 + Data("\n".utf8) }
    }

    private static func call(
        _ verb: AgentVerb,
        _ line: Data,
        send: (Data) async throws -> Data,
        readFile: (String) throws -> Data
    ) async -> [String: Any] {
        do {
            let response = try await send(line)
            guard let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
                return failure(.daemonUnavailable)
            }
            guard reply["ok"] as? Bool == true else {
                let error = reply["error"] as? [String: Any]
                let code = (error?["code"] as? String).flatMap(AgentErrorCode.init(rawValue:))
                return failure(code ?? .daemonUnavailable)
            }
            switch verb {
            case .screenshot:
                return screenshot(reply, readFile: readFile)
            case .devices, .status:
                let compact = try JSONSerialization.data(withJSONObject: reply)
                guard let json = String(bytes: compact, encoding: .utf8) else {
                    return failure(.daemonUnavailable)
                }
                return result([text(json)])
            default:
                return result([text("ok")])
            }
        } catch {
            return failure((error as? AgentError)?.code ?? .daemonUnavailable)
        }
    }

    private static func screenshot(
        _ reply: [String: Any],
        readFile: (String) throws -> Data
    ) -> [String: Any] {
        // The daemon's path and image stay local to this call. Only the image
        // content and selected metadata cross the MCP boundary.
        guard
            let path = reply["path"] as? String,
            let width = reply["width"] as? Int,
            let height = reply["height"] as? Int,
            let orientation = reply["orientation"] as? String,
            let age = reply["frame_age_ms"] as? Int,
            let png = try? readFile(path)
        else {
            return failure(.screenshotFailed)
        }
        return result([
            ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"],
            text("\(width) × \(height) pixels, \(orientation), frame age \(age) ms")
        ])
    }

    private static func text(_ text: String) -> [String: String] {
        ["type": "text", "text": text]
    }

    private static func failure(_ code: AgentErrorCode) -> [String: Any] {
        // Reuse fixed controller messages; never interpolate an error's details.
        result([text("\(code.rawValue): \(AgentError(code).message)")], isError: true)
    }

    private static func result(_ content: [[String: String]], isError: Bool = false) -> [String: Any] {
        ["content": content, "isError": isError]
    }

    private struct Tool {
        let verb: AgentVerb
        let properties: [String: [String: Any]]
        let required: [String]

        init(_ verb: AgentVerb) {
            self.verb = verb
            let numbers = verb.numbers
            var properties: [String: [String: Any]] = [:]
            for number in numbers.required.union(numbers.optional) {
                properties[number.rawValue] = ["type": "integer"]
            }
            if verb != .devices {
                properties["device"] = ["type": "string"]
            }
            var required = numbers.required.map(\.rawValue)
            switch verb {
            case .type:
                properties["text"] = ["type": "string"]
                required.append("text")
            case .key:
                properties["key"] = ["type": "string"]
                properties["mods"] = ["type": "array", "items": ["type": "string"]]
                required.append("key")
            case .button:
                properties["name"] = ["type": "string"]
                required.append("name")
            default:
                break
            }
            self.properties = properties
            self.required = required.sorted()
        }

        var definition: [String: Any] {
            [
                "name": verb.rawValue,
                "description": description,
                "inputSchema": [
                    "type": "object",
                    "properties": properties,
                    "required": required,
                    "additionalProperties": false
                ]
            ]
        }

        func request(_ arguments: [String: Any]) -> Data? {
            guard
                arguments.keys.allSatisfy({ properties[$0] != nil }),
                required.allSatisfy({ arguments[$0] != nil })
            else {
                return nil
            }
            // The daemon checks the values. This schema owns the field names
            // clients can send, so arguments cannot override the wire envelope.
            var request = arguments
            request["v"] = AgentRequest.version
            request["verb"] = verb.rawValue
            if verb == .screenshot, request["max_width"] == nil {
                request["max_width"] = screenshotWidth
            }
            return try? JSONSerialization.data(withJSONObject: request)
        }

        private var description: String {
            let coordinates = "Take a screenshot first. Coordinates are pixels of the last screenshot. "
                + "After stale_screenshot, take a new one."
            return switch verb {
            case .devices: "List paired devices with reachability and whether each is allowed. Use an allowed ID with connect."
            case .connect: "Open a session for the paired device identified by device."
            case .disconnect: "Release input and close the device's session."
            case .status: "Report the session phase, whether the device is ready for input, and the last close reason when available."
            case .release: "Release all held touches, keys, and buttons."
            case .screenshot: "Get an upright PNG for choosing touch coordinates. max_width defaults to \(screenshotWidth) pixels."
            case .tap: "Tap at (x, y). " + coordinates
            case .swipe: "Swipe from (x1, y1) to (x2, y2). " + coordinates
            case .drag: "Hold at (x1, y1), then drag to (x2, y2). " + coordinates
            case .type: "Type 1 to 2000 characters using the US keyboard layout only."
            case .key: "Tap a named key or single character with optional mods: cmd, ctrl, opt, shift."
            case .button: "Press home, lock, siri, volume-up, volume-down, or mute."
            }
        }
    }
}
