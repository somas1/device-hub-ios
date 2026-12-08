@testable import DeviceHubAgentShell
import DeviceHubCore
import Foundation
import Testing

struct AgentImageStoreTests {
    private let location = makeSocketLocation()

    private func mode(_ path: String) throws -> Int? {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue
    }

    @Test
    func anImageIsWrittenOwnerOnlyAndReplacedByTheNextForThatDevice() throws {
        let store = AgentImageStore(location: location)
        let device = DeviceID(rawValue: "a")

        let first = try store.save(device, Data("one".utf8))
        let second = try store.save(device, Data("two".utf8))
        let other = try store.save(DeviceID(rawValue: "b"), Data("three".utf8))

        #expect(first == second)
        #expect(other != first)
        #expect(try Data(contentsOf: URL(filePath: first)) == Data("two".utf8))
        #expect(try mode(first) == 0o600)
        #expect(
            try mode(URL(filePath: first).deletingLastPathComponent().path(percentEncoded: false))
                == 0o700
        )
    }

    @Test
    func aDeviceNameCannotMoveTheFileOutOfTheDirectory() throws {
        let store = AgentImageStore(location: location)

        let path = try store.save(DeviceID(rawValue: "../../escape/x"), Data("x".utf8))

        let file = URL(filePath: path)
        #expect(
            file.deletingLastPathComponent().standardizedFileURL
                == store.directory.standardizedFileURL
        )
        #expect(!file.lastPathComponent.contains(".."))
    }

    @Test
    func clearingRemovesEveryImage() throws {
        let store = AgentImageStore(location: location)
        let path = try store.save(DeviceID(rawValue: "a"), Data("one".utf8))

        store.clear()

        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
