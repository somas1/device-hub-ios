@testable import DeviceHubAgentShell
import DeviceHubCore
import Testing

struct AgentKeyboardAdapterTests {
    @Test(arguments: ["a", "A", "7", "!", "?"] as [Character])
    func theAdapterAcceptsUSLayoutCharacters(character: Character) {
        #expect(AgentKeyboardAdapter.canSend(.character(character), modifiers: []))
    }

    @Test(arguments: ["é", "🧪"] as [Character])
    func theAdapterRejectsCharactersOutsideTheUSLayout(character: Character) {
        #expect(!AgentKeyboardAdapter.canSend(.character(character), modifiers: []))
    }

    @Test
    func theAdapterAcceptsANamedKeyWithModifiers() {
        #expect(AgentKeyboardAdapter.canSend(.tab, modifiers: [.command, .shift]))
    }
}
