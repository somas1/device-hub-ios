import DeviceHubCore
import Foundation

/// Closed list of reasons a controller request can fail.
///
/// The raw value is the wire code. Messages are fixed text: they never carry
/// request contents, typed text, screen contents, or addresses.
public enum AgentErrorCode: String, CaseIterable, Sendable {
    case badRequest = "bad_request"
    case unsupportedVersion = "unsupported_version"
    case unknownVerb = "unknown_verb"
    case logFailed = "log_failed"
    case rateLimited = "rate_limited"
    case notAllowed = "not_allowed"
    case notConnected = "not_connected"
    case notReady = "not_ready"
    case alreadyConnected = "already_connected"
    case connectionFailed = "connection_failed"
    case sendFailed = "send_failed"
    case releaseFailed = "release_failed"
    case deviceRequired = "device_required"
    case daemonUnavailable = "daemon_unavailable"
    case daemonRunning = "daemon_running"
    case socketUnavailable = "socket_unavailable"
    case pairingFailed = "pairing_failed"
    case transportUnavailable = "transport_unavailable"
    case storeUnavailable = "store_unavailable"
    case noFrame = "no_frame"
    case screenshotFailed = "screenshot_failed"
    case noScreenshot = "no_screenshot"
    case staleScreenshot = "stale_screenshot"
    case outOfBounds = "out_of_bounds"
    case untypableText = "untypable_text"

    var message: String {
        switch self {
        case .badRequest:
            "The request is not a valid controller request."
        case .unsupportedVersion:
            "The request uses a protocol version this controller does not support."
        case .unknownVerb:
            "The request names a verb this controller does not have."
        case .logFailed:
            "The input action could not be logged."
        case .rateLimited:
            "The device has reached its input rate limit."
        case .notAllowed:
            "The device is outside the controller's allowlist."
        case .notConnected:
            "No session is open for the device."
        case .notReady:
            "The device is not ready for input."
        case .alreadyConnected:
            "A session for the device is already open or opening."
        case .connectionFailed:
            "The session could not be opened."
        case .sendFailed:
            "The input could not be sent."
        case .releaseFailed:
            "Held input could not be released."
        case .deviceRequired:
            "Name a device: none, or more than one, has an open session."
        case .daemonUnavailable:
            "The controller daemon is not running or is shutting down."
        case .daemonRunning:
            "A controller daemon is already running for this user."
        case .socketUnavailable:
            "The controller's socket directory is unsafe or cannot be used."
        case .pairingFailed:
            "Pairing did not complete."
        case .transportUnavailable:
            "The controller's transport could not be built."
        case .storeUnavailable:
            "The controller's local store could not be accessed."
        case .noFrame:
            "No picture of the device's screen has arrived yet."
        case .screenshotFailed:
            "The screenshot could not be made or saved."
        case .noScreenshot:
            "Take a screenshot first. Touch coordinates use the last screenshot."
        case .staleScreenshot:
            "The screen or connection has changed since the last screenshot. Take a new one."
        case .outOfBounds:
            "The point is outside the last screenshot."
        case .untypableText:
            "The keyboard input cannot be translated."
        }
    }
}

/// One refused or failed controller request.
public struct AgentError: Error, Equatable, Sendable {
    public let code: AgentErrorCode
    /// Why the transport failed, when it said. A closed list like the code.
    public let reason: DeviceHubError?
    private var usage: String?
    private var isStoreTimeout = false

    public var message: String {
        if isStoreTimeout {
            return "The pairing store did not answer. macOS may be showing a Keychain permission prompt on this Mac's screen. "
                + "Choose Always Allow and try again."
        }
        return usage ?? code.message
    }

    public init(_ code: AgentErrorCode, reason: DeviceHubError? = nil) {
        self.code = code
        self.reason = reason
    }

    static var storeTimeout: Self {
        var error = Self(.storeUnavailable)
        error.isStoreTimeout = true
        return error
    }

    var wireReason: String? {
        if isStoreTimeout {
            return "store_timeout"
        }
        return reason?.wireReason
    }

    package static var buttonUsage: Self {
        let names = AgentButtonName.allCases.map(\.rawValue).joined(separator: ", ")
        var error = Self(.badRequest)
        error.usage = "Usage: dh-agent button NAME [--device ID]. NAME is one of \(names)."
        return error
    }
}

private extension DeviceHubError {
    var wireReason: String {
        // `incorrectPairingCode` is written `incorrect_pairing_code`.
        String(describing: self).reduce(into: "") {
            $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1)
        }
    }
}

/// Verbs the controller understands.
public enum AgentVerb: String, CaseIterable, Encodable, Sendable {
    case devices
    case connect
    case disconnect
    case status
    case release
    case screenshot
    case tap
    case swipe
    case drag
    case type
    case key
    case button
}

/// Shared names for button arguments on the command line and socket.
package enum AgentButtonName: String, CaseIterable, Decodable {
    case home
    case lock
    case siri
    case volumeUp = "volume-up"
    case volumeDown = "volume-down"
    case mute

    var button: DeviceButton {
        switch self {
        case .home: .home
        case .lock: .lock
        case .siri: .siri
        case .volumeUp: .volumeUp
        case .volumeDown: .volumeDown
        case .mute: .mute
        }
    }
}

/// The whole-number fields a request may carry, by wire name.
public enum AgentNumber: String, CaseIterable, Sendable {
    case maxWidth = "max_width"
    case x
    case y
    case x1
    case y1
    case x2
    case y2
    case durationMs = "duration_ms"
    case holdMs = "hold_ms"
}

package extension AgentVerb {
    /// Numbers the verb needs and accepts, shared by socket decoding and MCP schemas.
    var numbers: (required: Set<AgentNumber>, optional: Set<AgentNumber>) {
        switch self {
        case .devices, .connect, .disconnect, .status, .release, .type, .key, .button: ([], [])
        case .screenshot: ([], [.maxWidth])
        case .tap: ([.x, .y], [])
        case .swipe: ([.x1, .y1, .x2, .y2], [.durationMs])
        case .drag: ([.x1, .y1, .x2, .y2], [.durationMs, .holdMs])
        }
    }
}

/// One request line, checked strictly: an unknown version, verb, or field,
/// or a field of the wrong type, refuses the whole request.
public struct AgentRequest: Equatable, Sendable {
    public static let version = 1

    public let verb: AgentVerb
    public let device: DeviceID?
    /// The numbers the verb takes, and no others.
    public let numbers: [AgentNumber: Int]
    let keyboard: AgentKeyboard?
    let button: DeviceButton?

    /// Widest image a `screenshot` may return.
    public var maxWidth: Int? {
        numbers[.maxWidth]
    }

    public init(line: Data) throws {
        do {
            self = try JSONDecoder().decode(Self.self, from: line)
        } catch let error as AgentError {
            throw error
        } catch {
            throw AgentError(.badRequest)
        }
    }
}

/// The keyboard payload may contain private text even after decoding it to keys.
extension AgentRequest: CustomDebugStringConvertible, CustomReflectable, CustomStringConvertible {
    public var description: String {
        "AgentRequest(<redacted>)"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(self, children: ["keyboard": "<redacted>"], displayStyle: .struct)
    }
}

extension AgentRequest: Decodable {
    private enum Field: String, CodingKey, CaseIterable {
        case version = "v"
        case verb
        case device
        case text
        case key
        case mods
        case name
    }

    private struct AnyField: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue _: Int) {
            nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let present = try decoder.container(keyedBy: AnyField.self).allKeys
        guard
            present.allSatisfy({
                Field(rawValue: $0.stringValue) != nil
                    || AgentNumber(rawValue: $0.stringValue) != nil
            })
        else {
            throw AgentError(.badRequest)
        }

        let fields = try decoder.container(keyedBy: Field.self)
        guard try fields.decode(Int.self, forKey: .version) == Self.version
        else {
            throw AgentError(.unsupportedVersion)
        }
        guard
            let verb = try AgentVerb(
                rawValue: fields.decode(String.self, forKey: .verb)
            )
        else {
            throw AgentError(.unknownVerb)
        }
        let device = try fields.decodeIfPresent(String.self, forKey: .device)
        guard device != "", verb == .button || !fields.contains(.name) else {
            throw AgentError(.badRequest)
        }

        var numbers: [AgentNumber: Int] = [:]
        let values = try decoder.container(keyedBy: AnyField.self)
        for number in AgentNumber.allCases {
            if let key = AnyField(stringValue: number.rawValue), values.contains(key) {
                numbers[number] = try values.decode(Int.self, forKey: key)
            }
        }
        let allowed = verb.numbers
        guard
            allowed.required.isSubset(of: numbers.keys),
            Set(numbers.keys).isSubset(of: allowed.required.union(allowed.optional)),
            numbers[.maxWidth] ?? 1 > 0,
            // Bounded, because a gesture holds the daemon's queue while it runs.
            (0 ... 10000).contains(numbers[.durationMs] ?? 0),
            (0 ... 10000).contains(numbers[.holdMs] ?? 0)
        else {
            throw AgentError(.badRequest)
        }

        self.numbers = numbers
        self.verb = verb
        self.device = device.map(DeviceID.init(rawValue:))
        keyboard = try Self.decodeKeyboard(fields, for: verb)
        button = verb == .button ? try fields.decode(AgentButtonName.self, forKey: .name).button : nil
    }

    private static func decodeKeyboard(
        _ fields: KeyedDecodingContainer<Field>,
        for verb: AgentVerb
    ) throws -> AgentKeyboard? {
        guard
            verb == .type || !fields.contains(.text),
            verb == .key || (!fields.contains(.key) && !fields.contains(.mods))
        else {
            throw AgentError(.badRequest)
        }

        switch verb {
        case .type:
            return try AgentKeyboard(text: fields.decode(String.self, forKey: .text))
        case .key:
            let modifiers = fields.contains(.mods) ? try fields.decode([String].self, forKey: .mods) : []
            return try AgentKeyboard(name: fields.decode(String.self, forKey: .key), modifiers: modifiers)
        default:
            return nil
        }
    }
}

/// What a caller is told about one device's session.
public struct AgentDeviceStatus: Equatable, Sendable {
    public enum Phase: String, Sendable {
        case disconnected
        case connecting
        case connected
    }

    public enum CloseReason: Equatable, Sendable {
        case requested
        /// `nil` means the transport gave no error.
        case transport(DeviceHubError?)

        fileprivate var wireValue: String {
            switch self {
            case .requested: "requested"
            case let .transport(error): error?.wireReason ?? "unknown"
            }
        }
    }

    public let phase: Phase
    /// True only while the session, a live frame, and input readiness all
    /// belong to the current connection.
    public let inputEnabled: Bool
    /// Age of the newest live frame. A still screen sends no new frames, so
    /// a large age alone does not mean the session is unhealthy.
    public let frameAgeMilliseconds: Int?
    /// The most recent session's close reason, available only while disconnected.
    public let closeReason: CloseReason?

    public init(
        phase: Phase,
        inputEnabled: Bool,
        frameAgeMilliseconds: Int?,
        closeReason: CloseReason? = nil
    ) {
        self.phase = phase
        self.inputEnabled = inputEnabled
        self.frameAgeMilliseconds = frameAgeMilliseconds
        self.closeReason = closeReason
    }
}

/// One reply, written as a single line of JSON.
public enum AgentReply: Equatable, Sendable {
    case done
    case status(AgentDeviceStatus)
    /// Every paired device, with its reachability and allowlist membership.
    case devices([DeviceSummary], allowed: Set<DeviceID>)
    /// One step of a pairing attempt. Every step but the last is an event
    /// line; `paired` is the command's result.
    case pairing(PairingEvent)
    /// Where the image was written, and what it shows. Never the pixels.
    case screenshot(
        path: String,
        size: PixelSize,
        orientation: ScreenOrientation,
        frameAgeMilliseconds: Int
    )
    case failure(AgentError)

    public var line: Data {
        var object: [String: Any] = ["ok": true]
        switch self {
        case .done:
            break
        case let .status(status):
            object["phase"] = status.phase.rawValue
            object["input_enabled"] = status.inputEnabled
            object["frame_age_ms"] = status.frameAgeMilliseconds
            object["close_reason"] = status.closeReason?.wireValue
        case let .devices(devices, allowed):
            object["devices"] = devices.map {
                [
                    "id": $0.id.rawValue,
                    "name": $0.name,
                    "product_type": $0.productType,
                    "reachable": $0.reachability == .reachable,
                    "allowed": allowed.contains($0.id)
                ] as [String: Any]
            }
        case .pairing(.advertising):
            object = ["event": "advertising"]
        case let .pairing(.waitingForCodeEntry(code)):
            // The only place the code is written. It is never logged.
            object = ["event": "code", "code": code.displayValue]
        case .pairing(.saving):
            object = ["event": "saving"]
        case let .pairing(.paired(device)):
            object["device"] = device.id.rawValue
            object["name"] = device.name
            object["product_type"] = device.productType
        case let .screenshot(path, size, orientation, frameAge):
            object["path"] = path
            object["width"] = size.width
            object["height"] = size.height
            object["frame_age_ms"] = frameAge
            object["orientation"] = switch orientation {
            case .portrait: "portrait"
            case .portraitUpsideDown: "portrait_upside_down"
            case .landscapeLeft: "landscape_left"
            case .landscapeRight: "landscape_right"
            }
        case let .failure(error):
            var failure = ["code": error.code.rawValue, "message": error.message]
            failure["reason"] = error.wireReason
            object["ok"] = false
            object["error"] = failure
        }
        // Every value above is a string, number, or boolean, so
        // serialization cannot fail; the fallback keeps this non-throwing.
        let json = (
            try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
        ) ?? Data(#"{"ok":false}"#.utf8)
        return json + Data("\n".utf8)
    }
}
