import CoreGraphics
import DeviceHubAgent
@testable import DeviceHubAgentShell
import DeviceHubClient
import DeviceHubCore
import Foundation
import Testing

struct AgentActionLogTests {
    private let location = makeSocketLocation()
    private let device = DeviceID(rawValue: "synthetic-log-device")
    private let observations = Observations()

    private var logURL: URL {
        location.directory.appending(path: "actions.jsonl")
    }

    private actor Observations {
        private(set) var atSend: [Data?] = []

        func record(_ data: Data?) {
            atSend.append(data)
        }
    }

    private func readyClient() -> DeviceHubClient {
        let summary = DeviceSummary(
            id: device, name: "Synthetic target", productType: "iPad0,0", operatingSystemVersion: nil,
            pairingState: .paired, reachability: .reachable
        )
        var client = DeviceHubClient()
        client.pairedDevices = { [summary] }
        client.availability = { AsyncStream { $0.yield([summary]) } }
        client.connect = { [observations, logURL] _ in
            let id = UUID()
            let generation = SessionGeneration(rawValue: id)
            let context = try #require(CGContext(
                data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let frame = try RemoteDisplayFrame(
                metadata: .videoFrame(FrameMetadata(
                    generation: generation, sequenceNumber: 1, receivedAt: Date(),
                    pixelSize: PixelSize(width: 400, height: 400), orientation: .portrait
                )),
                image: #require(context.makeImage()),
                displayTurn: .upright
            )
            return DeviceSession(
                id: DeviceSessionID(rawValue: id),
                device: summary,
                events: AsyncThrowingStream { events in
                    events.yield(SessionUpdate(generation: generation, event: .phaseChanged(.ready)))
                    events.yield(SessionUpdate(generation: generation, event: .hidReadinessChanged(.ready)))
                },
                frames: AsyncStream { $0.yield(frame) },
                command: { command in
                    if command != .releaseAllInput {
                        await observations.record(try? Data(contentsOf: logURL))
                    }
                },
                disconnect: {}
            )
        }
        return client
    }

    private func issue(_ arguments: String...) async -> AgentTool.Result {
        await AgentTool.run(
            arguments: arguments, location: location, client: { readyClient() },
            stop: AsyncStream { $0.finish() }
        )
    }

    private func withReadyDaemon(arguments: [String] = [], _ test: () async throws -> Void) async throws {
        let files = FileManager.default
        try files.createDirectory(at: location.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: location.directory) }
        let allowlist = location.directory.appending(path: "allowlist")
        try Data(device.rawValue.utf8).write(to: allowlist)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: allowlist.path)
        let stop = AsyncStream<Void>.makeStream()
        let serving = Task {
            await AgentTool.run(arguments: ["serve"] + arguments, location: location, client: { readyClient() }, stop: stop.stream)
        }
        do {
            var status = await issue("status", "--device", device.rawValue)
            for _ in 0 ..< 2000 where status.exitCode != 0 {
                await Task.yield()
                status = await issue("status", "--device", device.rawValue)
            }
            try #require(status.exitCode == 0)
            try #require(await issue("connect", "--device", device.rawValue).exitCode == 0)
            for _ in 0 ..< 2000 {
                status = await issue("status")
                if String(bytes: status.output, encoding: .utf8)?.contains(#""input_enabled":true"#) == true {
                    break
                }
                await Task.yield()
            }
            try #require(String(bytes: status.output, encoding: .utf8)?.contains(#""input_enabled":true"#) == true)
            try await test()
        } catch {
            stop.continuation.finish()
            _ = await serving.value
            throw error
        }
        stop.continuation.finish()
        #expect(await serving.value.exitCode == 0)
    }

    @Test
    func onlyTimeAndVerbReachTheLogBeforeTheFirstSend() async throws {
        try await withReadyDaemon {
            try #require(await issue("screenshot").exitCode == 0)
            #expect(await issue("tap", "271", "319").exitCode == 0)
            #expect(await issue("swipe", "0", "0", "1", "1", "--ms", "0").exitCode == 0)
            #expect(await issue("drag", "0", "0", "1", "1", "--ms", "0", "--hold-ms", "0").exitCode == 0)
            #expect(await issue("type", "synthetic-log-placeholder").exitCode == 0)
            #expect(await issue("key", "escape", "--mods", "cmd").exitCode == 0)
            #expect(await issue("button", "volume-down").exitCode == 0)
            #expect(await issue("release").exitCode == 0)

            let data = try Data(contentsOf: logURL)
            for value in ["271", "319", "synthetic-log-placeholder", "escape", "cmd", "volume-down", device.rawValue] {
                #expect(data.range(of: Data(value.utf8)) == nil)
            }
            let rows = try entries(in: data)
            #expect(rows.compactMap { $0["verb"] } == ["tap", "swipe", "drag", "type", "key", "button"])
            for row in rows {
                #expect(Set(row.keys) == ["time", "verb"])
                let time = try #require(row["time"])
                #expect(time.hasSuffix("Z"))
                #expect((try? Date.ISO8601FormatStyle().parse(time)) != nil)
            }
            let snapshots = await observations.atSend
            let lastLoggedVerbs = try snapshots.map { snapshot in
                try entries(in: #require(snapshot)).last?["verb"]
            }
            #expect(lastLoggedVerbs == ["tap"]
                + Array(repeating: "swipe", count: 3)
                + Array(repeating: "drag", count: 3)
                + Array(repeating: "type", count: "synthetic-log-placeholder".count)
                + ["key", "button"])
            #expect(try permissions(logURL) == 0o600)
        }
    }

    @Test(arguments: ["directory", "symlink", "group-writable"])
    func aLogThatCannotBeWrittenRefusesInputWithoutSending(kind: String) async throws {
        try await withReadyDaemon {
            let files = FileManager.default
            switch kind {
            case "directory":
                try files.createDirectory(at: logURL, withIntermediateDirectories: false)
            case "symlink":
                let target = location.directory.appending(path: "fixture")
                try Data().write(to: target)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                try files.createSymbolicLink(at: logURL, withDestinationURL: target)
            default:
                try Data().write(to: logURL)
                try files.setAttributes([.posixPermissions: 0o620], ofItemAtPath: logURL.path)
            }

            let result = await issue("button", "home")
            #expect(result.exitCode == 1)
            #expect(String(bytes: result.output, encoding: .utf8)?.contains(#""code":"log_failed""#) == true)
            #expect(await observations.atSend.isEmpty)
            #expect(await issue("release").exitCode == 0)
        }
    }

    @Test
    func optedInTouchesLogRequestPixelsBeforeSending() async throws {
        try await withReadyDaemon(arguments: ["--log-coordinates"]) {
            try #require(await issue("screenshot", "--max-width", "200").exitCode == 0)
            try #require(await issue("tap", "171", "119").exitCode == 0)
            try #require(await issue("swipe", "11", "23", "32", "46", "--ms", "1").exitCode == 0)
            try #require(await issue("drag", "51", "62", "73", "84", "--ms", "1", "--hold-ms", "1").exitCode == 0)

            let snapshots = await observations.atSend
            let firstSend = snapshots.first ?? nil
            let data = try Data(contentsOf: logURL)
            #expect(data.last == 0x0A)
            let lines = data.split(separator: 0x0A)
            try #require(lines.count == 3)
            #expect(firstSend == Data(lines[0]) + Data([0x0A]))
            let expected = [
                ["x": 171, "y": 119],
                ["x1": 11, "y1": 23, "x2": 32, "y2": 46],
                ["x1": 51, "y1": 62, "x2": 73, "y2": 84]
            ]
            for (index, verb) in ["tap", "swipe", "drag"].enumerated() {
                let row = try #require(JSONSerialization.jsonObject(with: Data(lines[index])) as? [String: Any])
                #expect(Set(row.keys) == Set(expected[index].keys).union(["time", "verb"]))
                #expect(row["verb"] as? String == verb)
                #expect(row["time"] is String)
                for (key, value) in expected[index] {
                    #expect(row[key] as? Int == value)
                }
            }
            #expect(try permissions(logURL) == 0o600)
        }
    }

    @Test
    func optedInKeyboardAndButtonActionsStillLogOnlyTimeAndVerb() async throws {
        try await withReadyDaemon(arguments: ["--log-coordinates"]) {
            try #require(await issue("type", "ab").exitCode == 0)
            try #require(await issue("key", "escape", "--mods", "cmd").exitCode == 0)
            try #require(await issue("button", "volume-down").exitCode == 0)

            let rows = try Data(contentsOf: logURL).split(separator: 0x0A).map {
                try #require(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            }
            #expect(rows.compactMap { $0["verb"] as? String } == ["type", "key", "button"])
            for row in rows {
                #expect(Set(row.keys) == ["time", "verb"])
            }
        }
    }

    @Test
    func optedInRefusedTouchesWriteNothingAndSendNothing() async throws {
        try await withReadyDaemon(arguments: ["--log-coordinates"]) {
            let missing = await issue("tap", "1", "2")
            #expect(missing.exitCode == 1)
            #expect(String(bytes: missing.output, encoding: .utf8)?.contains(#""code":"no_screenshot""#) == true)
            try #require(await issue("screenshot").exitCode == 0)
            let outside = await issue("tap", "400", "2")
            #expect(outside.exitCode == 1)
            #expect(String(bytes: outside.output, encoding: .utf8)?.contains(#""code":"out_of_bounds""#) == true)
            #expect(!FileManager.default.fileExists(atPath: logURL.path))
            #expect(await observations.atSend.isEmpty)
        }
    }

    @Test
    func optedInLogFailureRefusesATapWithoutSending() async throws {
        try await withReadyDaemon(arguments: ["--log-coordinates"]) {
            try #require(await issue("screenshot").exitCode == 0)
            try FileManager.default.createDirectory(at: logURL, withIntermediateDirectories: false)
            let result = await issue("tap", "1", "2")
            #expect(result.exitCode == 1)
            #expect(String(bytes: result.output, encoding: .utf8)?.contains(#""code":"log_failed""#) == true)
            #expect(await observations.atSend.isEmpty)
        }
    }

    @Test
    func rotationKeepsOnlyTheCurrentAndPreviousPrivateLogs() throws {
        let files = FileManager.default
        try files.createDirectory(at: location.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: location.directory) }

        let log = AgentActionLog(location: location, maximumBytes: 64)
        let time = Date(timeIntervalSince1970: 0)
        let previous = location.directory.appending(path: "actions.jsonl.1")
        try log.append(AgentAction(time: time, verb: .tap))
        #expect(!files.fileExists(atPath: previous.path))
        try log.append(AgentAction(time: time, verb: .key))
        #expect(try entries(in: Data(contentsOf: previous)) == [["time": "1970-01-01T00:00:00Z", "verb": "tap"]])
        try log.append(AgentAction(time: time, verb: .button))

        #expect(try entries(in: Data(contentsOf: previous)).compactMap { $0["verb"] } == ["key"])
        #expect(try entries(in: Data(contentsOf: logURL)).compactMap { $0["verb"] } == ["button"])
        #expect(try permissions(previous) == 0o600)
        #expect(try permissions(logURL) == 0o600)
        #expect(try Set(files.contentsOfDirectory(atPath: location.directory.path)) == ["actions.jsonl", "actions.jsonl.1"])
    }

    @Test
    func aFailedRotationPreservesTheCurrentLog() throws {
        let files = FileManager.default
        try files.createDirectory(at: location.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: location.directory) }

        let log = AgentActionLog(location: location, maximumBytes: 64)
        let time = Date(timeIntervalSince1970: 0)
        try log.append(AgentAction(time: time, verb: .tap))
        let previous = location.directory.appending(path: "actions.jsonl.1")
        try files.createDirectory(at: previous, withIntermediateDirectories: false)
        let original = try Data(contentsOf: logURL)

        #expect(throws: (any Error).self) { try log.append(AgentAction(time: time, verb: .button)) }
        #expect(try Data(contentsOf: logURL) == original)
    }

    private func entries(in data: Data) throws -> [[String: String]] {
        #expect(data.last == 0x0A)
        return try data.split(separator: 0x0A).map {
            try JSONDecoder().decode([String: String].self, from: Data($0))
        }
    }

    private func permissions(_ url: URL) throws -> Int? {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue
    }
}
