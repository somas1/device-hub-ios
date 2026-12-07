import DeviceHubClient
import DeviceHubCore
import Foundation

/// Answers controller requests and owns every device session.
///
/// Requests are answered strictly one after another, in the order they
/// arrive. After `stop()` every request is refused, so a request that was
/// already on its way cannot open a session behind the shutdown.
public actor AgentDaemon {
    private let connect: @Sendable (DeviceID) async throws -> DeviceSession
    private let now: @Sendable () -> Date

    private var isStopped = false
    private var lastRequest: Date
    private var sessions: [DeviceID: AgentDeviceSession] = [:]
    // ponytail: one queue for all devices, so a slow connect delays requests
    // for other devices too. Use one queue per device if that matters.
    private var tail: Task<Void, Never>?

    public init(
        connect: @escaping @Sendable (DeviceID) async throws -> DeviceSession,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connect = connect
        self.now = now
        lastRequest = now()
    }

    /// Answers one request line.
    public func reply(to line: Data) async -> AgentReply {
        lastRequest = now()
        return await enqueue {
            do {
                return try await self.handle(AgentRequest(line: line))
            } catch let error as AgentError {
                return .failure(error)
            } catch {
                return .failure(AgentError(.badRequest))
            }
        }
    }

    /// Seconds since the last request arrived.
    public func idleTime() -> TimeInterval {
        now().timeIntervalSince(lastRequest)
    }

    /// Releases input and disconnects every session, after any request that
    /// is already running. Later requests are refused.
    public func stop() async {
        _ = await enqueue {
            await self.stopSessions()
            return .done
        }
    }

    private func enqueue(
        _ work: @escaping @Sendable () async -> AgentReply
    ) async -> AgentReply {
        let task = Task { [previous = tail] in
            await previous?.value
            return await work()
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private func stopSessions() async {
        isStopped = true
        for session in sessions.values {
            await session.stop()
        }
        sessions = [:]
    }

    private func handle(_ request: AgentRequest) async throws -> AgentReply {
        guard !isStopped else {
            throw AgentError(.daemonUnavailable)
        }
        switch request.verb {
        case .connect:
            guard let device = request.device else {
                throw AgentError(.deviceRequired)
            }
            let session = sessions[device] ?? AgentDeviceSession(
                deviceID: device,
                connect: connect,
                now: now
            )
            sessions[device] = session
            try await session.start()
            return .done
        case .disconnect:
            let session = try await openSession(request.device)
            await session.stop()
            return .done
        case .status:
            if let device = request.device, sessions[device] == nil {
                return .status(
                    AgentDeviceStatus(
                        phase: .disconnected,
                        inputEnabled: false,
                        frameAgeMilliseconds: nil
                    )
                )
            }
            return try await .status(openSession(request.device).status())
        case .release:
            try await openSession(request.device).release()
            return .done
        }
    }

    /// The named device's session, or the only open one when none is named.
    private func openSession(
        _ device: DeviceID?
    ) async throws -> AgentDeviceSession {
        if let device {
            guard let session = sessions[device] else {
                throw AgentError(.notConnected)
            }
            return session
        }
        var open: [AgentDeviceSession] = []
        for session in sessions.values
            where await session.status().phase != .disconnected
        {
            open.append(session)
        }
        guard open.count == 1 else {
            throw AgentError(.deviceRequired)
        }
        return open[0]
    }
}
