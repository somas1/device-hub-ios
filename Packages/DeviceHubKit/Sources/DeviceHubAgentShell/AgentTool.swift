import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation

/// What one `dh-agent` command line asks for.
private enum AgentCommand {
    case serve(idleSeconds: Int)
    /// One request line for the daemon.
    case request(Data)

    init(arguments: [String]) throws {
        var rest = arguments[...]
        guard let name = rest.popFirst() else {
            throw AgentError(.badRequest)
        }
        var options: [String: String] = [:]
        while let flag = rest.popFirst() {
            guard
                flag.hasPrefix("--"),
                let value = rest.popFirst(),
                options.updateValue(value, forKey: String(flag.dropFirst(2))) == nil
            else {
                throw AgentError(.badRequest)
            }
        }

        if name == "serve" {
            let idle = options.removeValue(forKey: "idle-seconds") ?? "900"
            guard options.isEmpty, let seconds = Int(idle), seconds > 0 else {
                throw AgentError(.badRequest)
            }
            self = .serve(idleSeconds: seconds)
            return
        }
        guard AgentVerb(rawValue: name) != nil else {
            throw AgentError(.unknownVerb)
        }
        var request: [String: Any] = ["v": AgentRequest.version, "verb": name]
        request["device"] = options.removeValue(forKey: "device")
        guard options.isEmpty else {
            throw AgentError(.badRequest)
        }
        self = try .request(JSONSerialization.data(withJSONObject: request))
    }
}

/// The `dh-agent` command line, without the process around it: the tool's
/// `main` passes in its arguments and signals and prints the result.
public enum AgentTool {
    public struct Result: Equatable, Sendable {
        /// Exactly one line of JSON.
        public let output: Data
        public let exitCode: Int32
    }

    /// Runs one command. `serve` returns when `stop` yields or finishes, or
    /// when no request has arrived for the idle timeout.
    public static func run(
        arguments: [String],
        location: AgentSocketLocation = .standard,
        connect: @escaping @Sendable (DeviceID) async throws -> DeviceSession,
        stop: AsyncStream<Void>
    ) async -> Result {
        do {
            switch try AgentCommand(arguments: arguments) {
            case let .serve(idleSeconds):
                try await serve(
                    idleSeconds: idleSeconds,
                    location: location,
                    connect: connect,
                    stop: stop
                )
                return Result(output: AgentReply.done.line, exitCode: 0)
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
            return Result(output: AgentReply.failure(failure).line, exitCode: 1)
        }
    }

    private static func serve(
        idleSeconds: Int,
        location: AgentSocketLocation,
        connect: @escaping @Sendable (DeviceID) async throws -> DeviceSession,
        stop: AsyncStream<Void>
    ) async throws {
        let daemon = AgentDaemon(connect: connect)
        let server = try AgentSocketServer(location: location) {
            await daemon.reply(to: $0).line
        }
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
