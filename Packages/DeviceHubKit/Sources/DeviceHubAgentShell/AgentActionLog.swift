import Darwin
import DeviceHubAgent
import Foundation

/// The daemon serializes appends. Rotating keeps at most one previous log.
struct AgentActionLog: Sendable {
    let location: AgentSocketLocation
    var maximumBytes = 1024 * 1024

    private var path: String {
        location.directory.appending(path: "actions.jsonl").path(percentEncoded: false)
    }

    func append(_ action: AgentAction) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(action)
        line.append(0x0A)

        guard line.count <= maximumBytes else { throw AgentError(.logFailed) }
        if try !write(line) {
            guard rename(path, path + ".1") == 0, try write(line) else {
                throw AgentError(.logFailed)
            }
        }
    }

    /// Returns false when appending would exceed the rotation threshold.
    private func write(_ line: Data) throws -> Bool {
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AgentError(.logFailed) }
        defer { close(descriptor) }
        var info = stat()
        guard
            fstat(descriptor, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(),
            info.st_mode & 0o777 == 0o600
        else {
            throw AgentError(.logFailed)
        }
        guard info.st_size <= maximumBytes - line.count else { return false }

        let count = line.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard count == line.count else {
            // If a short write left only part of a line, undo that append.
            if count > 0 {
                _ = ftruncate(descriptor, info.st_size)
            }
            throw AgentError(.logFailed)
        }
        return true
    }
}
