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
    private let sleep: @Sendable (Duration) async -> Void

    private var closing: Task<Void, Never>?
    // The daemon keeps this actor for the device across reconnects.
    private var acceptedActions: [Date] = []
    private var isStarting = false
    private var open: Open?
    private var closeReason: AgentDeviceStatus.CloseReason?
    /// Geometry only. Retain it across connections so old coordinates are stale.
    private var basis: AgentScreenshotBasis?
    private var basisIsStale = false

    public init(
        deviceID: DeviceID,
        connect: @escaping @Sendable (DeviceID) async throws -> DeviceSession,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async -> Void = {
            try? await Task.sleep(for: $0)
        }
    ) {
        self.sleep = sleep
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
            let error: DeviceHubError?
            do {
                for try await update in session.events {
                    await self?.apply(update, from: session.id)
                }
                error = nil
            } catch let streamError {
                error = streamError as? DeviceHubError
            }
            guard !Task.isCancelled else { return }
            await self?.close(session.id, reason: .transport(error))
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
        closeReason = nil
        basisIsStale = basis != nil
    }

    var isOpen: Bool {
        open != nil
    }

    public func status() -> AgentDeviceStatus {
        guard let state = open?.state else {
            return AgentDeviceStatus(
                phase: .disconnected,
                inputEnabled: false,
                frameAgeMilliseconds: nil,
                closeReason: closeReason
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
        try await send(command, admission: nil)
    }

    func send(_ command: DeviceCommand, admission: AgentInputAdmission?) async throws {
        let session = try inputSession(for: command)
        try admitInput(admission)
        try await Self.send(command, to: session)
    }

    /// Sends prevalidated keys on the current connection. A tap may have
    /// reached the target even if its send failed.
    func type(_ keys: [DeviceKey], admission: AgentInputAdmission?) async throws {
        guard let first = keys.first else { throw AgentError(.badRequest) }
        let command = DeviceCommand.keyTap(first, modifiers: [])
        let session = try inputSession(for: command)
        try admitInput(admission)
        do {
            try await Self.send(command, to: session)
            for key in keys.dropFirst() {
                guard open?.session.id == session.id else {
                    throw AgentError(.notConnected)
                }
                try await send(.keyTap(key, modifiers: []))
            }
        } catch {
            await releaseAfterFailedInput(on: session.id)
            throw error
        }
    }

    /// Checks the rate, writes the log, then charges the request immediately
    /// before its first send. Lower-level session commands use no request budget.
    private func admitInput(_ admission: AgentInputAdmission?) throws {
        guard let admission else { return }
        let time = now()
        acceptedActions.removeAll { time.timeIntervalSince($0) >= 1 }
        guard AgentDaemon.actionRateRange.contains(admission.rateLimit), acceptedActions.count < admission.rateLimit else {
            throw AgentError(.rateLimited)
        }
        do {
            try admission.record(AgentAction(time: time, verb: admission.verb, coordinates: admission.coordinates))
        } catch {
            throw AgentError(.logFailed)
        }
        acceptedActions.append(time)
    }

    private func inputSession(for command: DeviceCommand) throws -> DeviceSession {
        guard let open else {
            throw AgentError(.notConnected)
        }
        guard Self.acceptsInput(command, state: open.state, at: now()) else {
            throw AgentError(.notReady)
        }
        return open.session
    }

    private static func send(_ command: DeviceCommand, to session: DeviceSession) async throws {
        do {
            try await session.command(command)
        } catch {
            throw AgentError(.sendFailed)
        }
    }

    /// The newest frame of the open session as an upright PNG.
    ///
    /// Later touches are mapped against this image until the next one.
    public func screenshot(maxWidth: Int?) throws -> AgentScreenshot {
        try screenshot(maxWidth: maxWidth) { $0 }
    }

    /// Records the basis only after the caller has accepted the image.
    func screenshot<Result: Sendable>(
        maxWidth: Int?,
        deliver: @Sendable (AgentScreenshot) throws -> Result
    ) throws -> Result {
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
        let basis = AgentScreenshotBasis(
            generation: frame.metadata.generation,
            imageSize: image.size,
            nativeSize: frame.metadata.pixelSize,
            orientation: frame.metadata.orientation
        )
        let result = try deliver(AgentScreenshot(
            png: image.data,
            size: image.size,
            orientation: frame.metadata.orientation,
            frameAgeMilliseconds: max(0, Int((age * 1000).rounded())),
            basis: basis
        ))
        self.basis = basis
        basisIsStale = false
        return result
    }

    /// Touches down and up at one pixel of the last screenshot.
    public func tap(_ pixel: AgentPixel) async throws {
        try await tap(pixel, admission: nil)
    }

    func tap(_ pixel: AgentPixel, admission: AgentInputAdmission?) async throws {
        try await send(.tap(currentBasis().target(pixel)), admission: admission)
    }

    /// Touches down at `start`, waits for `hold`, moves along a straight
    /// line to `end` over `duration`, and lifts. A swipe is a drag with no
    /// hold.
    ///
    /// Both ends are checked before anything is sent. If a step fails, the
    /// touch is released before the failure is reported.
    public func drag(
        from start: AgentPixel,
        to end: AgentPixel,
        duration: Duration,
        hold: Duration
    ) async throws {
        try await drag(from: start, to: end, duration: duration, hold: hold, admission: nil)
    }

    func drag(
        from start: AgentPixel,
        to end: AgentPixel,
        duration: Duration,
        hold: Duration,
        admission: AgentInputAdmission?
    ) async throws {
        let basis = try currentBasis()
        let first = try basis.target(start)
        let last = try basis.target(end)
        // One move about every 16 milliseconds.
        let steps = max(1, Int(duration / .milliseconds(16)))
        let began = DeviceCommand.touch(TouchCommand(contactID: 0, point: first, phase: .began))
        try Task.checkCancellation()
        let session = try inputSession(for: began)
        try admitInput(admission)

        do {
            try await Self.send(began, to: session)
            if hold > .zero {
                await sleep(hold)
            }
            for step in 1 ... steps {
                if duration > .zero {
                    await sleep(duration / steps)
                }
                let point = try basis.target(
                    from: start,
                    to: end,
                    fraction: Double(step) / Double(steps)
                )
                try await continueGesture(at: point, phase: .moved, basis: basis)
            }
            try await continueGesture(at: last, phase: .ended, basis: basis)
        } catch {
            // Even a failed touch-down may have reached the target.
            await releaseAfterFailedInput(on: session.id)
            throw error
        }
    }

    private func releaseAfterFailedInput(on id: DeviceSessionID) async {
        if open?.session.id == id {
            try? await release()
        } else {
            await closing?.value
        }
    }

    private func continueGesture(
        at point: TargetPixelPoint,
        phase: TouchPhase,
        basis: AgentScreenshotBasis
    ) async throws {
        try Task.checkCancellation()
        guard try currentBasis() == basis else {
            throw AgentError(.staleScreenshot)
        }
        try await send(.touch(TouchCommand(contactID: 0, point: point, phase: phase)))
    }

    /// The last screenshot's geometry, if the screen still has that shape.
    private func currentBasis() throws -> AgentScreenshotBasis {
        guard let open else {
            throw AgentError(.notConnected)
        }
        guard let basis else {
            throw AgentError(.noScreenshot)
        }
        guard
            !basisIsStale,
            let screen = open.frame?.metadata,
            basis.generation == open.state.generation,
            screen.generation == basis.generation,
            screen.orientation == basis.orientation,
            screen.pixelSize == basis.nativeSize
        else {
            throw AgentError(.staleScreenshot)
        }
        return basis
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
        await close(open?.session.id, reason: .requested)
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
        let event: DeviceSessionEvent = switch screen {
        case let .screenshot(metadata): .screenshot(metadata)
        case let .videoFrame(metadata): .videoFrame(metadata)
        }
        guard open?.state.apply(SessionUpdate(generation: screen.generation, event: event)) == .accepted else {
            return
        }
        open?.frame = frame
        // A second turn must not make the old image current again.
        if basis != nil, !basisIsStale, (try? currentBasis()) == nil {
            basisIsStale = true
        }
    }

    private func apply(_ update: SessionUpdate, from id: DeviceSessionID) async {
        guard open?.session.id == id else {
            return
        }
        open?.state.apply(update)
        if case let .ended(error) = open?.state.connection {
            await close(id, reason: .transport(error))
        }
    }

    private func close(_ id: DeviceSessionID?, reason: AgentDeviceStatus.CloseReason) async {
        if let current = open, current.session.id == id {
            closeReason = reason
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
