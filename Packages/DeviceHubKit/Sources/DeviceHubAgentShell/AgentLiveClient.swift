import DeviceHubClient
import DeviceHubDiagnostics
import DeviceHubPersistence
import DeviceHubTransport
import Foundation

/// The parts of the controller's live transport that differ from the app's.
public enum AgentLiveClient {
    /// The controller's own Keychain item. The controller is its own
    /// controller: it shares no identity and no pairing with an app install.
    public static let pairingVault = KeychainItemDescriptor.pairingVault(
        service: "DeviceHub.AgentControl.PairingVault"
    )

    /// The controller has no upload destination, so every upload is refused.
    public static let refusingUploader = DiagnosticUploadClient(
        upload: { _ throws(DiagnosticUploadFailure) in
            throw .invalidConfiguration
        }
    )

    /// Builds the transport around the controller's own pairing store.
    ///
    /// Building it reads no pairing, starts no discovery, and contacts no
    /// device. The caller supplies the two values that come from the native
    /// boundary, which a Swift package cannot link.
    @MainActor
    public static func make(
        nativeSessions: NativeSessionClient,
        configuration: DeviceHubTransportConfiguration
    ) throws -> DeviceHubClient {
        try DeviceHubClient.live(
            nativeSessions: nativeSessions,
            configuration: configuration,
            diagnostics: makeDiagnostics(),
            pairingPersistence: .live(descriptor: pairingVault)
        )
    }

    /// The transport requires a diagnostics recorder. The controller's keeps
    /// a bounded buffer in memory and writes it nowhere.
    public static func makeDiagnostics() throws -> DiagnosticRecorder {
        try DiagnosticRecorder(
            context: DiagnosticWireContext(
                installationID: UUID(),
                sessionID: UUID(),
                appVersion: "0.0",
                buildNumber: "0"
            ),
            policy: DiagnosticRetentionPolicy(
                maximumEventCount: 500,
                maximumEncodedByteCount: 512 * 1024
            ),
            persistence: DiagnosticPersistenceClient(
                load: { () throws(DiagnosticPersistenceFailure) in nil },
                save: { _ throws(DiagnosticPersistenceFailure) in },
                clear: { () throws(DiagnosticPersistenceFailure) in }
            ),
            uploader: refusingUploader,
            now: Date.init
        )
    }
}
