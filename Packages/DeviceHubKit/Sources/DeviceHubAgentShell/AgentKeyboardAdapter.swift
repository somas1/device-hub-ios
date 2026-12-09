import DeviceHubCore
import DeviceHubTransport

enum AgentKeyboardAdapter {
    /// The same translation the native encoder uses for a key tap.
    static func canSend(_ key: DeviceKey, modifiers: KeyModifiers) -> Bool {
        (try? NativeKeyboardMap.translate(KeyCommand(key: key, phase: .press, modifiers: modifiers))) != nil
    }
}
