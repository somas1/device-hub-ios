import DeviceHubAgent
import DeviceHubAgentShell
import Foundation
import Testing

/// A fresh, short socket directory path under the temporary directory. The
/// path must stay short: a Unix socket path is limited to 103 bytes.
func makeSocketLocation() -> AgentSocketLocation {
    AgentSocketLocation(
        directory: FileManager.default.temporaryDirectory
            .appending(path: "dh-\(UUID().uuidString.prefix(8))")
    )
}

private func permissions(_ url: URL) throws -> Int? {
    let attributes = try FileManager.default.attributesOfItem(
        atPath: url.path(percentEncoded: false)
    )
    return (attributes[.posixPermissions] as? NSNumber)?.intValue
}

/// Remembers whether the server handed any request to its handler.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var called = false

    var wasCalled: Bool {
        lock.withLock { called }
    }

    func add() {
        lock.withLock { called = true }
    }
}

struct AgentSocketTests {
    private let location = makeSocketLocation()

    private func echoServer(
        allowedUser: uid_t = getuid(),
        calls: Calls = Calls()
    ) throws -> AgentSocketServer {
        try AgentSocketServer(location: location, allowedUser: allowedUser) {
            calls.add()
            return Data("reply to ".utf8) + $0 + Data("\n".utf8)
        }
    }

    @Test
    func aRequestLineIsAnsweredWithOneReplyLine() async throws {
        let server = try echoServer()
        defer { server.stop() }

        let reply = try await AgentSocketClient.send(
            Data("hello".utf8),
            to: location
        )

        #expect(String(bytes: reply, encoding: .utf8) == "reply to hello")
    }

    @Test
    func onlyTheOwnerCanEnterTheDirectoryOrUseTheSocket() throws {
        let server = try echoServer()
        defer { server.stop() }

        #expect(try permissions(location.directory) == 0o700)
        #expect(
            try permissions(location.directory.appending(path: "agent.sock"))
                == 0o600
        )
    }

    @Test
    func aDirectoryOthersCanEnterIsRefused() throws {
        try FileManager.default.createDirectory(
            at: location.directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755]
        )

        #expect(throws: AgentError(.socketUnavailable)) {
            try echoServer()
        }
    }

    @Test
    func aSecondDaemonRefusesToStartAndTheFirstKeepsWorking() async throws {
        let server = try echoServer()
        defer { server.stop() }

        #expect(throws: AgentError(.daemonRunning)) {
            try echoServer()
        }
        let reply = try await AgentSocketClient.send(Data("x".utf8), to: location)
        #expect(String(bytes: reply, encoding: .utf8) == "reply to x")
    }

    @Test
    func aStoppedDaemonRemovesItsSocketAndAnotherCanStart() async throws {
        try echoServer().stop()

        #expect(
            !FileManager.default.fileExists(
                atPath: location.directory.appending(path: "agent.sock")
                    .path(percentEncoded: false)
            )
        )
        await #expect(throws: AgentError(.daemonUnavailable)) {
            try await AgentSocketClient.send(Data("x".utf8), to: location)
        }
        try echoServer().stop()
    }

    @Test
    func aSocketFileLeftByADeadDaemonIsReplaced() async throws {
        try FileManager.default.createDirectory(
            at: location.directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try Data().write(to: location.directory.appending(path: "agent.sock"))

        let server = try echoServer()
        defer { server.stop() }
        let reply = try await AgentSocketClient.send(Data("x".utf8), to: location)

        #expect(String(bytes: reply, encoding: .utf8) == "reply to x")
    }

    @Test
    func aConnectionFromAnotherUserIsClosedUnanswered() async throws {
        let calls = Calls()
        let server = try echoServer(allowedUser: getuid() + 1, calls: calls)
        defer { server.stop() }

        await #expect(throws: AgentError(.daemonUnavailable)) {
            try await AgentSocketClient.send(Data("x".utf8), to: location)
        }
        #expect(!calls.wasCalled)
    }

    @Test
    func anOversizedRequestIsClosedUnanswered() async throws {
        let calls = Calls()
        let server = try echoServer(calls: calls)
        defer { server.stop() }

        await #expect(throws: AgentError(.daemonUnavailable)) {
            try await AgentSocketClient.send(
                Data(repeating: 0x61, count: 200_000),
                to: location
            )
        }
        #expect(!calls.wasCalled)
    }

    @Test
    func aSocketPathThatIsTooLongIsRefused() {
        let long = AgentSocketLocation(
            directory: FileManager.default.temporaryDirectory
                .appending(path: String(repeating: "d", count: 120))
        )

        #expect(throws: AgentError(.socketUnavailable)) {
            try AgentSocketServer(location: long) { $0 }
        }
    }
}
