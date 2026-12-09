import Foundation
import Testing

extension AgentToolTests {
    @Test(arguments: [false, true])
    func shutdownDoesNotWaitForThePairingStore(useIdleTimeout: Bool) async throws {
        let held = AsyncStream<Void>.makeStream()
        let serving = try await startServing(client: {
            var client = makeClient()
            let read = client.pairedDevices
            client.pairedDevices = {
                await log.record("read store")
                for await _ in held.stream {}
                await log.record("store returned")
                return try await read()
            }
            return client
        }, "--idle-seconds", useIdleTimeout ? "1" : "600")
        defer { try? FileManager.default.removeItem(at: location.directory) }
        async let connecting = run(["connect", "--device", "a"])
        // Unblock a broken daemon only after it has had time to exit.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            held.continuation.finish()
        }
        defer {
            watchdog.cancel()
            held.continuation.finish()
            stop.continuation.finish()
        }
        try await logged("read store")
        if !useIdleTimeout {
            stop.continuation.yield()
        }

        #expect(await serving.value == ("{\"ok\":true}\n", 0))
        #expect(await connecting == (failure(.daemonUnavailable), 1))
        #expect(await log.entries == ["read store"])

        held.continuation.finish()
        try await logged("store returned")
    }
}
