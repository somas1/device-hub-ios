import DeviceHubCore

/// Keyboard input decoded from a request. Transport validation happens before
/// the daemon sends any of these keys.
enum AgentKeyboard: Equatable, Sendable {
    case text([DeviceKey])
    case key(DeviceKey, KeyModifiers)

    init(text: String) throws {
        // Bound the number of sends while this request holds the daemon queue.
        guard !text.isEmpty, text.count <= 2000 else {
            throw AgentError(.badRequest)
        }
        self = .text(text.map(Self.characterKey))
    }

    init(name: String, modifiers: [String]) throws {
        let key: DeviceKey
        switch name {
        case "return": key = .return
        case "escape": key = .escape
        case "tab": key = .tab
        case "delete": key = .delete
        case "space": key = .space
        case "up": key = .upArrow
        case "down": key = .downArrow
        case "left": key = .leftArrow
        case "right": key = .rightArrow
        default:
            guard let character = name.first, name.dropFirst().isEmpty else {
                throw AgentError(.badRequest)
            }
            key = Self.characterKey(character)
        }

        var flags: KeyModifiers = []
        for modifier in modifiers {
            switch modifier {
            case "cmd": flags.insert(.command)
            case "ctrl": flags.insert(.control)
            case "opt": flags.insert(.option)
            case "shift": flags.insert(.shift)
            default: throw AgentError(.badRequest)
            }
        }
        self = .key(key, flags)
    }

    private static func characterKey(_ character: Character) -> DeviceKey {
        switch character {
        case "\n", "\r": .return
        case " ": .space
        case "\t": .tab
        default: .character(character)
        }
    }
}
