import Darwin
import DeviceHubCore
import Foundation

/// Where the daemon writes screenshots: one owner-only file per device,
/// inside the daemon's owner-only directory.
///
/// The files are screen contents. Each is replaced by the next screenshot
/// of the same device, and all are removed when the daemon starts and stops.
struct AgentImageStore: Sendable {
    let directory: URL

    init(location: AgentSocketLocation) {
        directory = location.directory.appending(path: "screenshots")
    }

    /// Writes one device's image and returns the file's path.
    func save(_ device: DeviceID, _ png: Data) throws -> String {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Letters and digits only, so a device name cannot leave the directory.
        let name = device.rawValue
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "device"
        let file = directory.appending(path: name + ".png")
        let path = file.path(percentEncoded: false)
        // Written beside the target and renamed, so a reader never sees a
        // partial image and the file is never group or world readable.
        let partial = path + ".partial"
        guard
            FileManager.default.createFile(
                atPath: partial,
                contents: png,
                attributes: [.posixPermissions: 0o600]
            ),
            rename(partial, path) == 0
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        return path
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }
}
