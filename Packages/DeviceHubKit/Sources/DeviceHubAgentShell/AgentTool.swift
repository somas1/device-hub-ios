import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation

/// What one `dh-agent` command line asks for.
private enum AgentCommand: CustomDebugStringConvertible, CustomReflectable, CustomStringConvertible {
    case serve(idleSeconds: Int, maxActionsPerSecond: Int, logCoordinates: Bool)
    case pair
    case editAllowlist(String, allow: Bool)
    case mcp
    /// One request line for the daemon.
    case request(Data)

    init(arguments: [String]) throws {
        var rest = arguments[...]
        guard let name = rest.popFirst() else {
            throw AgentError(.badRequest)
        }
        let coordinateFlag = "--log-coordinates"
        if name == "allow" || name == "deny" {
            guard
                let device = rest.first, rest.count == 1,
                device != coordinateFlag, !device.isEmpty, !device.contains(where: \.isNewline)
            else {
                throw AgentError(.badRequest)
            }
            self = .editAllowlist(device, allow: name == "allow")
            return
        }
        let positional = rest.prefix { !$0.hasPrefix("--") }
        rest = rest.dropFirst(positional.count)
        var request = try Self.positionalFields(positional, for: name)
        var options: [String: String] = [:]
        var logCoordinates = false
        while let flag = rest.popFirst() {
            if flag == coordinateFlag {
                guard name == "serve", !logCoordinates else {
                    throw AgentError(.badRequest)
                }
                logCoordinates = true
                continue
            }
            guard
                flag.hasPrefix("--"),
                let value = rest.popFirst(), value != coordinateFlag,
                options.updateValue(value, forKey: String(flag.dropFirst(2))) == nil
            else {
                throw AgentError(.badRequest)
            }
        }

        if name == "serve" {
            let idle = options.removeValue(forKey: "idle-seconds") ?? "900"
            let maximum = options.removeValue(forKey: "max-actions-per-second") ?? String(AgentDaemon.defaultMaxActionsPerSecond)
            guard
                options.isEmpty, let seconds = Int(idle), seconds > 0,
                let rate = Int(maximum), AgentDaemon.actionRateRange.contains(rate)
            else {
                throw AgentError(.badRequest)
            }
            self = .serve(idleSeconds: seconds, maxActionsPerSecond: rate, logCoordinates: logCoordinates)
            return
        }
        if name == "pair" || name == "mcp" {
            guard options.isEmpty else {
                throw AgentError(.badRequest)
            }
            self = name == "pair" ? .pair : .mcp
            return
        }
        guard AgentVerb(rawValue: name) != nil else {
            throw AgentError(.unknownVerb)
        }
        request["v"] = AgentRequest.version
        request["verb"] = name
        request["device"] = options.removeValue(forKey: "device")
        guard name != "button" || options.isEmpty else {
            throw AgentError(.badRequest)
        }
        if name == "key", let modifiers = options.removeValue(forKey: "mods") {
            request["mods"] = modifiers.components(separatedBy: ",")
        }
        // The daemon decides which verbs may carry which number.
        for (option, field) in [
            ("max-width", "max_width"), ("ms", "duration_ms"), ("hold-ms", "hold_ms")
        ] {
            if let text = options.removeValue(forKey: option) {
                guard let number = Int(text) else {
                    throw AgentError(.badRequest)
                }
                request[field] = number
            }
        }
        guard options.isEmpty else {
            throw AgentError(.badRequest)
        }
        self = try .request(JSONSerialization.data(withJSONObject: request))
    }

    private static func positionalFields(
        _ values: ArraySlice<String>,
        for name: String
    ) throws -> [String: Any] {
        if name == "button" {
            guard let value = values.first, values.count == 1, AgentButtonName(rawValue: value) != nil else {
                throw AgentError(.badRequest)
            }
            return ["name": value]
        }
        if name == "type" || name == "key" {
            guard let value = values.first, values.count == 1 else {
                throw AgentError(.badRequest)
            }
            return [name == "type" ? "text" : "key": value]
        }

        let pointNames: [String] = switch name {
        case "tap": ["x", "y"]
        case "swipe", "drag": ["x1", "y1", "x2", "y2"]
        default: []
        }
        guard values.count == pointNames.count else {
            throw AgentError(.badRequest)
        }
        var fields: [String: Any] = [:]
        for (field, value) in zip(pointNames, values) {
            guard let number = Int(value) else {
                throw AgentError(.badRequest)
            }
            fields[field] = number
        }
        return fields
    }

    /// Encoded request lines can contain keyboard input.
    var description: String {
        "AgentCommand(<redacted>)"
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        Mirror(self, children: ["command": "<redacted>"], displayStyle: .enum)
    }
}

/// The `dh-agent` command line, without the process around it: the tool's
/// `main` passes in its arguments and signals and prints the result.
public enum AgentTool {
    public struct Result: Equatable, Sendable {
        /// The final JSON line. MCP streams its replies through `progress`.
        public let output: Data
        public let exitCode: Int32
    }

    /// Runs one command. `serve` returns when `stop` yields or finishes, or
    /// when no request has arrived for the idle timeout. `pair` returns when
    /// a device is paired, the attempt fails, or `stop` yields.
    ///
    /// `client` builds the transport. Only `serve` and `pair` call it; the
    /// allowlist commands edit a local file and the request commands use the socket. `progress` receives the lines a
    /// command prints before its result. MCP reads with `readInput` until
    /// it returns nil and sends each reply through `progress`.
    public static func run(
        arguments: [String],
        location: AgentSocketLocation = .standard,
        client: @escaping @Sendable () async throws -> DeviceHubClient,
        stop: AsyncStream<Void>,
        readInput: @Sendable () -> String? = { nil },
        progress: @escaping @Sendable (Data) -> Void = { _ in }
    ) async -> Result {
        do {
            switch try AgentCommand(arguments: arguments) {
            case let .serve(idleSeconds, maxActionsPerSecond, logCoordinates):
                try await serve(
                    idleSeconds: idleSeconds,
                    maxActionsPerSecond: maxActionsPerSecond,
                    logCoordinates: logCoordinates,
                    location: location,
                    client: client,
                    stop: stop
                )
                return Result(output: AgentReply.done.line, exitCode: 0)
            case let .editAllowlist(device, allow):
                try AgentAllowlist(location: location).edit(device, allow: allow)
                return Result(output: AgentReply.done.line, exitCode: 0)
            case .pair:
                // Pairing and the daemon write the same pairing store.
                let lock = try location.takeLock()
                defer { close(lock) }
                let device = try await pair(
                    client: client,
                    stop: stop,
                    progress: progress
                )
                return Result(
                    output: AgentReply.pairing(.paired(device)).line,
                    exitCode: 0
                )
            case .mcp:
                while let line = readInput() {
                    let reply = await AgentMCPServer.reply(
                        to: line,
                        send: { try await AgentSocketClient.send($0, to: location) },
                        readFile: { try Data(contentsOf: URL(filePath: $0)) }
                    )
                    if let reply {
                        progress(reply)
                    }
                }
                return Result(output: Data(), exitCode: 0)
            case let .request(line):
                let reply = try await AgentSocketClient.send(line, to: location)
                let object = try? JSONSerialization.jsonObject(with: reply)
                let succeeded = (object as? [String: Any])?["ok"] as? Bool == true
                return Result(
                    output: reply + Data("\n".utf8),
                    exitCode: succeeded ? 0 : 1
                )
            }
        } catch {
            let failure = error as? AgentError ?? AgentError(.badRequest)
            let reported = arguments.first == "button" && failure.code == .badRequest ? .buttonUsage : failure
            return Result(output: AgentReply.failure(reported).line, exitCode: 1)
        }
    }

    /// Runs one pairing attempt and returns the device it paired.
    private static func pair(
        client: @escaping @Sendable () async throws -> DeviceHubClient,
        stop: AsyncStream<Void>,
        progress: @escaping @Sendable (Data) -> Void
    ) async throws -> DeviceSummary {
        guard let deviceHub = try? await client() else {
            throw AgentError(.transportUnavailable)
        }
        let paired: DeviceSummary?
        do {
            paired = try await withThrowingTaskGroup(of: DeviceSummary?.self) { group in
                group.addTask {
                    for try await event in deviceHub.pair(PairingRequest()) {
                        if case let .paired(device) = event {
                            return device
                        }
                        progress(AgentReply.pairing(event).line)
                    }
                    return nil
                }
                group.addTask {
                    for await _ in stop {
                        break
                    }
                    return nil
                }
                // Whichever ends first decides. Cancelling the other one
                // ends the attempt, which stops the advertisement.
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
        } catch {
            throw AgentError(.pairingFailed, reason: error as? DeviceHubError)
        }
        guard let paired else {
            throw AgentError(.pairingFailed)
        }
        return paired
    }

    private static func serve(
        idleSeconds: Int,
        maxActionsPerSecond: Int,
        logCoordinates: Bool,
        location: AgentSocketLocation,
        client: @escaping @Sendable () async throws -> DeviceHubClient,
        stop: AsyncStream<Void>
    ) async throws {
        // Building the transport touches no device and no stored pairing.
        guard let deviceHub = try? await client() else {
            throw AgentError(.transportUnavailable)
        }
        let images = AgentImageStore(location: location)
        let daemon = AgentDaemon(
            client: deviceHub,
            saveImage: images.save,
            canSend: AgentKeyboardAdapter.canSend,
            allowsDevice: AgentAllowlist(location: location).allows,
            maxActionsPerSecond: maxActionsPerSecond,
            logCoordinates: logCoordinates,
            recordAction: AgentActionLog(location: location).append
        )
        let server = try AgentSocketServer(location: location) {
            await daemon.reply(to: $0).line
        }
        // The server holds the lock, so these are a dead daemon's leftovers.
        images.clear()
        defer { images.clear() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in stop {
                    return
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    let remaining = await Double(idleSeconds) - daemon.idleTime()
                    if remaining <= 0 {
                        return
                    }
                    try? await Task.sleep(for: .seconds(remaining))
                }
            }
            await group.next()
            group.cancelAll()
        }
        // Stop accepting first, then release and disconnect every session.
        server.stop()
        await daemon.stop()
    }
}
