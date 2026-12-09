import DeviceHubClient
import DeviceHubCore
import Foundation

/// Answers controller requests and owns every device session.
///
/// Requests are answered strictly one after another, in the order they
/// arrive. After `stop()` every request is refused, so a request that was
/// already on its way cannot open a session behind the shutdown.
///
/// The transport can open a session only for a device its network browse
/// has found. The daemon starts that browse with the first `devices` or
/// `connect` request, never before, and keeps it until `stop()`.
public actor AgentDaemon {
    public static let defaultMaxActionsPerSecond = 10
    package static let actionRateRange = 1 ... 100

    private let maxActionsPerSecond: Int
    private let logCoordinates: Bool
    private let recordAction: @Sendable (AgentAction) throws -> Void
    private let client: DeviceHubClient
    private let discoveryWait: Duration
    private let storeWait: Duration
    private let now: @Sendable () -> Date
    private let saveImage: @Sendable (DeviceID, Data) throws -> String
    private let allowsDevice: @Sendable (DeviceID) -> Bool
    private let canSend: @Sendable (DeviceKey, KeyModifiers) -> Bool

    private var browse: Task<Void, Never>?
    /// The newest availability snapshot: every paired device, and whether
    /// the network shows it. `nil` until the browse first reports.
    private var seen: [DeviceSummary]?
    /// The Keychain read can outlive the request waiting for it.
    private var storeReadPending = false
    private var storeWaiter: CheckedContinuation<[DeviceSummary], any Error>?

    private var isStopped = false
    /// Set as soon as `stop()` is called, before its turn in the queue.
    private var isStopping = false
    private var lastRequest: Date
    private var sessions: [DeviceID: AgentDeviceSession] = [:]
    // ponytail: one queue for all devices, so a slow connect delays requests
    // for other devices too. Use one queue per device if that matters.
    private var tail: Task<Void, Never>?

    /// `discoveryWait` is how long `connect` waits for the network to show
    /// a paired device before it gives up. `storeWait` bounds the daemon's
    /// first pairing roster read. `saveImage` writes one device's
    /// screenshot and returns its path; without one, screenshots fail.
    /// `canSend` checks whether the transport can translate a key and its
    /// modifiers. Without it, keyboard requests fail closed.
    /// `allowsDevice` checks the current allowlist. Its default denies all devices.
    /// `logCoordinates` includes the requested screenshot pixels in touch action records when enabled.
    /// `recordAction` must write a redacted record before any input can be sent.
    /// Its default refuses all input requests.
    public init(
        client: DeviceHubClient,
        discoveryWait: Duration = .seconds(10),
        storeWait: Duration = .seconds(15),
        saveImage: @escaping @Sendable (DeviceID, Data) throws -> String = { _, _ in
            throw AgentError(.screenshotFailed)
        },
        canSend: @escaping @Sendable (DeviceKey, KeyModifiers) -> Bool = { _, _ in false },
        allowsDevice: @escaping @Sendable (DeviceID) -> Bool = { _ in false },
        maxActionsPerSecond: Int = AgentDaemon.defaultMaxActionsPerSecond,
        logCoordinates: Bool = false,
        recordAction: @escaping @Sendable (AgentAction) throws -> Void = { _ in
            throw AgentError(.logFailed)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.maxActionsPerSecond = maxActionsPerSecond
        self.logCoordinates = logCoordinates
        self.recordAction = recordAction
        self.discoveryWait = discoveryWait
        self.storeWait = storeWait
        self.now = now
        self.saveImage = saveImage
        self.canSend = canSend
        self.allowsDevice = allowsDevice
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
        // End waits for the roster or for a device before joining the queue.
        isStopping = true
        finishStoreWait(.failure(AgentError(.daemonUnavailable)))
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

    private func startBrowse() {
        guard browse == nil else {
            return
        }
        browse = Task { [weak self, availability = client.availability] in
            for await snapshot in availability() {
                await self?.browseReported(snapshot)
            }
            // The transport ended the browse. The next request starts one.
            if !Task.isCancelled {
                await self?.browseReported(nil)
            }
        }
    }

    private func browseReported(_ snapshot: [DeviceSummary]?) {
        seen = snapshot
        if snapshot == nil {
            browse = nil
        }
    }

    private func pairedDevices() async throws -> [DeviceSummary] {
        guard !isStopping else {
            throw AgentError(.daemonUnavailable)
        }
        guard !storeReadPending else {
            throw AgentError.storeTimeout
        }

        storeReadPending = true
        let deadline = ContinuousClock.now + storeWait
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            finishStoreWait(.failure(AgentError.storeTimeout))
        }
        defer { timer.cancel() }

        let roster = try await withCheckedThrowingContinuation { waiter in
            storeWaiter = waiter
            // The request can time out or stop while the store still owns
            // its read. Only completion makes another read eligible.
            Task { [weak self, read = client.pairedDevices] in
                let result: Result<[DeviceSummary], any Error>
                do {
                    result = try await .success(read())
                } catch {
                    result = .failure(AgentError(.storeUnavailable, reason: error as? DeviceHubError))
                }
                await self?.storeReadFinished(result)
            }
        }
        guard !isStopping else {
            throw AgentError(.daemonUnavailable)
        }
        return roster
    }

    private func storeReadFinished(_ result: Result<[DeviceSummary], any Error>) {
        storeReadPending = false
        finishStoreWait(result)
    }

    private func finishStoreWait(_ result: Result<[DeviceSummary], any Error>) {
        let waiter = storeWaiter
        storeWaiter = nil
        waiter?.resume(with: result)
    }

    /// Returns once the browse shows a paired device as reachable.
    private func waitUntilReachable(_ device: DeviceID) async throws {
        guard try await pairedDevices().contains(where: { $0.id == device })
        else {
            throw AgentError(.connectionFailed, reason: .needsPairing)
        }
        let deadline = ContinuousClock.now + discoveryWait
        // ponytail: polls the newest snapshot. Wake on each snapshot
        // instead if the wait granularity ever matters.
        while seen?.contains(where: {
            $0.id == device && $0.reachability == .reachable
        }) != true {
            guard !isStopping else {
                throw AgentError(.daemonUnavailable)
            }
            guard ContinuousClock.now < deadline else {
                throw AgentError(.connectionFailed, reason: .deviceOffline)
            }
            startBrowse()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func stopSessions() async {
        isStopped = true
        browse?.cancel()
        for session in sessions.values {
            await session.stop()
        }
        sessions = [:]
    }

    private func handle(_ request: AgentRequest) async throws -> AgentReply {
        guard !isStopped else {
            throw AgentError(.daemonUnavailable)
        }
        // Resolve implicit targets against the sessions that were open when
        // the request arrived. Revocation cannot redirect input to another device.
        var open: [DeviceID] = []
        var revoked: Set<DeviceID> = []
        for (device, session) in sessions where await session.isOpen {
            open.append(device)
            if !allowsDevice(device) {
                revoked.insert(device)
                await session.stop()
            }
        }

        if request.verb == .devices {
            guard request.device == nil else {
                throw AgentError(.badRequest)
            }
            let devices: [DeviceSummary] = if let seen {
                seen
            } else {
                try await pairedDevices()
            }
            startBrowse()
            let allowed = devices.map(\.id).filter(allowsDevice)
            return .devices(devices, allowed: Set(allowed))
        }

        let implicitDevice = request.verb != .connect && open.count == 1 ? open.first : nil
        guard let device = request.device ?? implicitDevice else {
            throw AgentError(.deviceRequired)
        }
        if revoked.contains(device), request.verb == .release || request.verb == .disconnect {
            return .done
        }
        guard !revoked.contains(device), open.contains(device) || allowsDevice(device) else {
            throw AgentError(.notAllowed)
        }
        return try await handle(request, for: device)
    }

    private func handle(_ request: AgentRequest, for device: DeviceID) async throws -> AgentReply {
        let coordinates: [AgentNumber: Int]?
        switch request.verb {
        case .tap, .swipe, .drag:
            let required = request.verb.numbers.required
            coordinates = logCoordinates ? request.numbers.filter { required.contains($0.key) } : nil
        default:
            coordinates = nil
        }
        let admission = AgentInputAdmission(
            verb: request.verb, coordinates: coordinates, rateLimit: maxActionsPerSecond, record: recordAction
        )
        switch request.verb {
        case .devices:
            throw AgentError(.badRequest)
        case .connect:
            let session = sessions[device] ?? AgentDeviceSession(
                deviceID: device,
                connect: client.connect,
                now: now
            )
            guard await session.status().phase == .disconnected else {
                throw AgentError(.alreadyConnected)
            }
            try await waitUntilReachable(device)
            // A local edit could revoke permission during the discovery wait.
            guard allowsDevice(device) else {
                throw AgentError(.notAllowed)
            }
            sessions[device] = session
            try await session.start()
            return .done
        case .disconnect:
            try await session(for: device).stop()
            return .done
        case .status:
            if sessions[device] == nil {
                return .status(
                    AgentDeviceStatus(
                        phase: .disconnected,
                        inputEnabled: false,
                        frameAgeMilliseconds: nil
                    )
                )
            }
            return try await .status(session(for: device).status())
        case .release:
            try await session(for: device).release()
            return .done
        case .tap:
            try await session(for: device)
                .tap(pixel(request, .x, .y), admission: admission)
            return .done
        case .swipe, .drag:
            // A drag holds before it moves; a swipe does not.
            let isDrag = request.verb == .drag
            try await session(for: device).drag(
                from: pixel(request, .x1, .y1),
                to: pixel(request, .x2, .y2),
                duration: .milliseconds(request.numbers[.durationMs] ?? (isDrag ? 600 : 300)),
                hold: .milliseconds(isDrag ? request.numbers[.holdMs] ?? 500 : 0),
                admission: admission
            )
            return .done
        case .type, .key:
            guard let keyboard = request.keyboard else {
                throw AgentError(.badRequest)
            }
            try await sendKeyboard(keyboard, to: session(for: device), admission: admission)
            return .done
        case .button:
            guard let button = request.button else {
                throw AgentError(.badRequest)
            }
            try await session(for: device).send(.buttonTap(button), admission: admission)
            return .done
        case .screenshot:
            let session = try session(for: device)
            return try await session.screenshot(maxWidth: request.maxWidth) { [saveImage] screenshot in
                guard let path = try? saveImage(device, screenshot.png) else {
                    throw AgentError(.screenshotFailed)
                }
                return .screenshot(
                    path: path,
                    size: screenshot.size,
                    orientation: screenshot.orientation,
                    frameAgeMilliseconds: screenshot.frameAgeMilliseconds
                )
            }
        }
    }

    private func sendKeyboard(
        _ keyboard: AgentKeyboard, to session: AgentDeviceSession, admission: AgentInputAdmission
    ) async throws {
        switch keyboard {
        case let .text(keys):
            guard keys.allSatisfy({ canSend($0, []) }) else {
                throw AgentError(.untypableText)
            }
            try await session.type(keys, admission: admission)
        case let .key(key, modifiers):
            guard canSend(key, modifiers) else {
                throw AgentError(.untypableText)
            }
            try await session.send(.keyTap(key, modifiers: modifiers), admission: admission)
        }
    }

    private func pixel(
        _ request: AgentRequest,
        _ x: AgentNumber,
        _ y: AgentNumber
    ) throws -> AgentPixel {
        guard let x = request.numbers[x], let y = request.numbers[y] else {
            throw AgentError(.badRequest)
        }
        return AgentPixel(x: x, y: y)
    }

    private func session(for device: DeviceID) throws -> AgentDeviceSession {
        guard let session = sessions[device] else {
            throw AgentError(.notConnected)
        }
        return session
    }
}
