import DeviceHubClient
import DeviceHubCore
import Foundation

/// Owns at most one session for one device and decides what may be sent.
///
/// The rules are the app's: input is sent only while `RemoteSessionState`
/// accepts it for the current connection generation. A refused request is
/// never queued, so nothing is replayed after a reconnect. Every way a
/// session closes sends the release-all barrier first and then disconnects.
public actor AgentDeviceSession {
    private struct Open {
        /// The newest frame of this connection. Screen contents: it leaves
        /// only as a screenshot and is dropped when the session closes.
        var frame: RemoteDisplayFrame?
        let frameObserver: Task<Void, Never>
        let observer: Task<Void, Never>
        let session: DeviceSession
        var state: RemoteSessionState
    }

    /// Any ordinary input command; `acceptsInput` depends on the session
    /// state, not on which input it is asked about.
    private static let probe = DeviceCommand.tap(TargetPixelPoint(x: 0, y: 0))

    private let connect: @Sendable (DeviceID) async throws -> DeviceSession
    private let deviceID: DeviceID
    private let now: @Sendable () -> Date

    private var closing: Task<Void, Never>?
    private var isStarting = false
    private var open: Open?

    public init(
        deviceID: DeviceID,
        connect: @escaping @Sendable (DeviceID) async throws -> DeviceSession,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connect = connect
        self.deviceID = deviceID
        self.now = now
    }

    /// Opens the session. Refused while one is open or opening.
    public func start() async throws {
        guard open == nil, !isStarting else {
            throw AgentError(.alreadyConnected)
        }
        isStarting = true
        defer { isStarting = false }
        // An earlier session finishes its teardown before a new one opens.
        await closing?.value

        let session: DeviceSession
        do {
            session = try await connect(deviceID)
        } catch {
            throw AgentError(.connectionFailed, reason: error as? DeviceHubError)
        }
        let observer = Task { [weak self] in
            do {
                for try await update in session.events {
                    await self?.apply(update, from: session.id)
                }
            } catch {
                // A failed stream is an ended session; the cause stays in
                // the transport's own diagnostics.
            }
            await self?.close(session.id)
        }
        // The transport reports a decoded frame only on the frame stream,
        // never as a session event, so the input gate learns of it here.
        let frameObserver = Task { [weak self] in
            for await frame in session.frames {
                await self?.apply(frame, from: session.id)
            }
        }
        open = Open(
            frameObserver: frameObserver,
            observer: observer,
            session: session,
            state: RemoteSessionState(
                deviceID: deviceID,
                generation: SessionGeneration(rawValue: session.id.rawValue)
            )
        )
    }

    public func status() -> AgentDeviceStatus {
        guard let state = open?.state else {
            return AgentDeviceStatus(
                phase: .disconnected,
                inputEnabled: false,
                frameAgeMilliseconds: nil
            )
        }
        let time = now()
        var frameAge: Int?
        if case let .videoFrame(frame) = state.latestScreen {
            frameAge = max(
                0,
                Int((time.timeIntervalSince(frame.receivedAt) * 1000).rounded())
            )
        }
        return AgentDeviceStatus(
            phase: state.connection == .connected ? .connected : .connecting,
            inputEnabled: Self.acceptsInput(Self.probe, state: state, at: time),
            frameAgeMilliseconds: frameAge
        )
    }

    /// Sends one input command, or refuses it. Never waits for readiness.
    public func send(_ command: DeviceCommand) async throws {
        guard let open else {
            throw AgentError(.notConnected)
        }
        guard Self.acceptsInput(command, state: open.state, at: now()) else {
            throw AgentError(.notReady)
        }
        do {
            try await open.session.command(command)
        } catch {
            throw AgentError(.sendFailed)
        }
    }

    /// The newest frame of the open session as an upright PNG.
    public func screenshot(maxWidth: Int?) throws -> AgentScreenshot {
        guard let open else {
            throw AgentError(.notConnected)
        }
        // A frame kept from before a reconnect is not the current screen.
        guard
            let frame = open.frame,
            frame.metadata.generation == open.state.generation
        else {
            throw AgentError(.noFrame)
        }
        let image = try AgentImage.png(of: frame, maxWidth: maxWidth)
        let age = now().timeIntervalSince(frame.metadata.receivedAt)
        return AgentScreenshot(
            png: image.data,
            size: image.size,
            orientation: frame.metadata.orientation,
            frameAgeMilliseconds: max(0, Int((age * 1000).rounded()))
        )
    }

    /// Releases everything this session may be holding. Allowed whenever a
    /// session is open, including while ordinary input is refused.
    public func release() async throws {
        guard let open else {
            throw AgentError(.notConnected)
        }
        do {
            try await open.session.command(.releaseAllInput)
        } catch {
            throw AgentError(.releaseFailed)
        }
    }

    /// Releases input, then disconnects. Safe to call more than once.
    public func stop() async {
        await close(open?.session.id)
    }

    private static func acceptsInput(
        _ command: DeviceCommand,
        state: RemoteSessionState,
        at time: Date
    ) -> Bool {
        state.acceptsInput(
            SessionCommand(generation: state.generation, command: command),
            at: time
        )
    }

    private func apply(_ frame: RemoteDisplayFrame, from id: DeviceSessionID) {
        guard open?.session.id == id else {
            return
        }
        let screen = frame.metadata
        if screen.generation == open?.state.generation {
            open?.frame = frame
        }
        let event: DeviceSessionEvent = switch screen {
        case let .screenshot(metadata): .screenshot(metadata)
        case let .videoFrame(metadata): .videoFrame(metadata)
        }
        // The state ignores a frame from any connection but the current one.
        open?.state.apply(SessionUpdate(generation: screen.generation, event: event))
    }

    private func apply(_ update: SessionUpdate, from id: DeviceSessionID) async {
        guard open?.session.id == id else {
            return
        }
        open?.state.apply(update)
        if case .ended = open?.state.connection {
            await close(id)
        }
    }

    private func close(_ id: DeviceSessionID?) async {
        if let current = open, current.session.id == id {
            open = nil
            current.observer.cancel()
            current.frameObserver.cancel()
            closing = Task { [previous = closing] in
                await previous?.value
                // Best effort: an ended transport refuses the barrier, and
                // disconnecting is still required.
                try? await current.session.command(.releaseAllInput)
                try? await current.session.disconnect()
            }
        }
        await closing?.value
    }
}
