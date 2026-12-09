import DeviceHubAgent
import Foundation
import Testing

extension AgentToolTests {
    @Test(arguments: [
        ["serve", "--log-coordinates"],
        ["serve", "--log-coordinates", "--idle-seconds", "600", "--max-actions-per-second", "50"],
        ["serve", "--max-actions-per-second", "50", "--idle-seconds", "600", "--log-coordinates"]
    ])
    func serveAcceptsLogCoordinatesAsAFlag(arguments: [String]) async {
        defer { try? FileManager.default.removeItem(at: location.directory) }
        stop.continuation.finish()
        #expect(await run(arguments) == ("{\"ok\":true}\n", 0))
    }

    @Test(arguments: [
        ["serve", "--log-coordinates", "--log-coordinates"],
        ["serve", "--log-coordinates", "true"],
        ["status", "--log-coordinates"],
        ["status", "--device", "--log-coordinates"],
        ["allow", "--log-coordinates"],
        ["deny", "--log-coordinates"],
        ["pair", "--log-coordinates"],
        ["mcp", "--log-coordinates"]
    ])
    func rejectsMisplacedOrRepeatedLogCoordinates(arguments: [String]) async {
        defer { try? FileManager.default.removeItem(at: location.directory) }
        stop.continuation.finish()
        #expect(await run(arguments) == (failure(.badRequest), 1))
        #expect(!FileManager.default.fileExists(atPath: location.directory.path))
    }
}
