import Darwin
import DeviceHubAgent
import Foundation

/// Longest request or reply line either side will read.
private let maximumLineLength = 65536

/// The directory that holds the daemon's socket and its lock file.
public struct AgentSocketLocation: Sendable {
    public let directory: URL

    /// `~/Library/Application Support/dh-agent`.
    public static var standard: Self {
        Self(directory: URL.applicationSupportDirectory.appending(path: "dh-agent"))
    }

    var lockPath: String {
        directory.appending(path: "agent.lock").path(percentEncoded: false)
    }

    var socketPath: String {
        directory.appending(path: "agent.sock").path(percentEncoded: false)
    }

    public init(directory: URL) {
        self.directory = directory
    }

    /// Creates and verifies the daemon’s owner-only directory.
    func prepareDirectory() throws {
        let path = directory.path(percentEncoded: false)
        mkdir(path, 0o700)
        var info = stat()
        guard
            lstat(path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == getuid(),
            info.st_mode & 0o077 == 0
        else {
            throw AgentError(.socketUnavailable)
        }
    }

    /// Creates the owner-only directory if needed and takes its lock.
    ///
    /// The lock is held until the returned descriptor is closed, and the
    /// system frees it if the process dies. The daemon and a pairing attempt
    /// both take it, so the two never run together.
    func takeLock() throws -> Int32 {
        try prepareDirectory()
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            throw AgentError(.socketUnavailable)
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw AgentError(.daemonRunning)
        }
        return lock
    }

    /// Calls `connect` or `bind` with this location's socket address.
    func withAddress(
        _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw AgentError(.socketUnavailable)
        }
        withUnsafeMutableBytes(of: &address.sun_path) {
            $0.copyBytes(from: path)
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

/// Listens on the owner-only Unix socket and hands each request line to a
/// handler. One connection carries one request and one reply.
///
/// Three things keep other users out: the directory is mode `0700`, the
/// socket is mode `0600`, and every connection's user ID is checked. A lock
/// file held for the daemon's lifetime makes a second daemon refuse to start.
public final class AgentSocketServer: Sendable {
    private let source: any DispatchSourceRead
    private let stopped = DispatchGroup()

    public init(
        location: AgentSocketLocation,
        allowedUser: uid_t = getuid(),
        handler: @escaping @Sendable (Data) async -> Data
    ) throws {
        // Fails if the path is too long, before anything is created.
        _ = try location.withAddress { _, _ in 0 }
        let lock = try location.takeLock()

        // Holding the lock proves no daemon is using an existing socket file.
        let socketPath = location.socketPath
        unlink(socketPath)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard
            listener >= 0,
            try location.withAddress({ bind(listener, $0, $1) }) == 0,
            chmod(socketPath, 0o600) == 0,
            listen(listener, 16) == 0,
            fcntl(listener, F_SETFL, O_NONBLOCK) == 0
        else {
            close(listener)
            unlink(socketPath)
            close(lock)
            throw AgentError(.socketUnavailable)
        }

        source = DispatchSource.makeReadSource(
            fileDescriptor: listener,
            queue: DispatchQueue(label: "dh-agent.accept")
        )
        source.setEventHandler {
            while case let client = accept(listener, nil, nil), client >= 0 {
                DispatchQueue.global().async {
                    Self.serve(client, allowedUser: allowedUser, handler: handler)
                }
            }
        }
        stopped.enter()
        source.setCancelHandler { [stopped] in
            close(listener)
            unlink(socketPath)
            close(lock)
            stopped.leave()
        }
        source.resume()
    }

    /// Stops accepting, removes the socket, and frees the lock. Requests
    /// already handed to the handler still get their reply.
    public func stop() {
        source.cancel()
        stopped.wait()
    }

    private static func serve(
        _ client: Int32,
        allowedUser: uid_t,
        handler: @escaping @Sendable (Data) async -> Data
    ) {
        var user: uid_t = 0
        var group: gid_t = 0
        // An accepted socket inherits the listener's non-blocking mode.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard
            getpeereid(client, &user, &group) == 0,
            user == allowedUser,
            fcntl(client, F_SETFL, 0) == 0,
            setsockopt(
                client,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            ) == 0,
            let line = readLine(client)
        else {
            close(client)
            return
        }
        Task {
            await writeAll(client, handler(line))
            close(client)
        }
    }
}

/// Sends one request line to the daemon and returns its reply line.
public enum AgentSocketClient {
    public static func send(
        _ line: Data,
        to location: AgentSocketLocation
    ) async throws -> Data {
        // Blocking socket calls stay off the cooperative thread pool.
        let result: Result<Data, AgentError> = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: exchange(line, with: location))
            }
        }
        return try result.get()
    }

    private static func exchange(
        _ line: Data,
        with location: AgentSocketLocation
    ) -> Result<Data, AgentError> {
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(client) }
        do {
            guard
                try location.withAddress({ connect(client, $0, $1) }) == 0,
                writeAll(client, line + Data("\n".utf8)),
                let reply = readLine(client)
            else {
                return .failure(AgentError(.daemonUnavailable))
            }
            return .success(reply)
        } catch {
            return .failure(AgentError(.socketUnavailable))
        }
    }
}

/// Reads up to the first newline. Returns nil if the peer closes, times out,
/// or sends more than the line limit first.
private func readLine(_ descriptor: Int32) -> Data? {
    var line = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while line.count <= maximumLineLength {
        let count = read(descriptor, &buffer, buffer.count)
        guard count > 0 else {
            return nil
        }
        line.append(contentsOf: buffer[..<count])
        if let end = line.firstIndex(of: 0x0A) {
            return line[..<end]
        }
    }
    return nil
}

@discardableResult
private func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
    var enabled: Int32 = 1
    // A peer that has gone away must produce an error, not SIGPIPE.
    setsockopt(
        descriptor,
        SOL_SOCKET,
        SO_NOSIGPIPE,
        &enabled,
        socklen_t(MemoryLayout<Int32>.size)
    )
    var sent = 0
    while sent < data.count {
        let count = data.withUnsafeBytes {
            write(descriptor, $0.baseAddress! + sent, data.count - sent)
        }
        guard count > 0 else {
            return false
        }
        sent += count
    }
    return true
}
