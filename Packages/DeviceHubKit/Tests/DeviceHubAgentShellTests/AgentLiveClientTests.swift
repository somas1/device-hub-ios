import DeviceHubAgentShell
import DeviceHubDiagnostics
import DeviceHubPersistence
import Foundation
import Testing

struct AgentLiveClientTests {
    @Test
    func theControllerKeepsItsPairingInItsOwnDeviceOnlyKeychainItem() {
        let item = AgentLiveClient.pairingVault

        #expect(item.service == "DeviceHub.AgentControl.PairingVault")
        #expect(item.service != KeychainItemDescriptor.pairingVault.service)
        #expect(item.accessibility == KeychainAccessibility.afterFirstUnlockThisDeviceOnly)
        #expect(!item.synchronizesWithCloud)
        #expect(item.accessGroup == nil)
    }

    @Test
    func diagnosticsStayInMemoryAndAreNeverUploaded() async throws {
        _ = try AgentLiveClient.makeDiagnostics()

        await #expect(throws: DiagnosticUploadFailure.invalidConfiguration) {
            try await AgentLiveClient.refusingUploader.upload(Data())
        }
    }
}
