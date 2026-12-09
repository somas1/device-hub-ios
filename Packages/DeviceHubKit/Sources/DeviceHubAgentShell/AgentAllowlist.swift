import Darwin
import DeviceHubAgent
import DeviceHubCore
import Foundation

/// Local policy, shared by the daemon's reads and the CLI's edits.
struct AgentAllowlist: Sendable {
    let location: AgentSocketLocation

    private var path: String {
        location.directory.appending(path: "allowlist").path(percentEncoded: false)
    }

    func allows(_ device: DeviceID) -> Bool {
        do {
            return try read()?.contains(device.rawValue) ?? false
        } catch {
            return false
        }
    }

    private func read() throws -> Set<String>? {
        // Inspect the descriptor we read. In particular, do not follow a
        // symlink or block while opening a FIFO before its type is checked.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT {
            return nil
        }
        guard descriptor >= 0 else { throw AgentError(.storeUnavailable) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard
            fstat(descriptor, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(),
            info.st_mode & 0o077 == 0,
            let data = try? (file.readToEnd() ?? Data()),
            let contents = String(bytes: data, encoding: .utf8)
        else {
            throw AgentError(.storeUnavailable)
        }
        return Set(contents.split(whereSeparator: \.isNewline).map(String.init))
    }

    func edit(_ device: String, allow: Bool) throws {
        try location.prepareDirectory()
        // Serialize read/modify/write edits without taking the daemon's lock.
        let directory = open(location.directory.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AgentError(.storeUnavailable) }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else { throw AgentError(.storeUnavailable) }

        var devices = try read() ?? []
        if allow {
            devices.insert(device)
        } else {
            devices.remove(device)
        }

        var template = (path + ".XXXXXX").utf8CString
        try template.withUnsafeMutableBufferPointer { buffer in
            guard let partial = buffer.baseAddress else { throw AgentError(.storeUnavailable) }
            let descriptor = mkstemp(partial)
            guard descriptor >= 0 else { throw AgentError(.storeUnavailable) }
            defer { unlink(partial) }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard fchmod(descriptor, 0o600) == 0 else { throw AgentError(.storeUnavailable) }
            let contents = devices.sorted().map { $0 + "\n" }.joined()
            do {
                try file.write(contentsOf: Data(contents.utf8))
                try file.close()
            } catch {
                throw AgentError(.storeUnavailable)
            }
            guard rename(partial, path) == 0 else { throw AgentError(.storeUnavailable) }
        }
    }
}
