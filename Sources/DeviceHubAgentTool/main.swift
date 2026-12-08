import DeviceHubAgentShell
import DeviceHubLive
import DeviceHubTransport
import Foundation

// The process around `AgentTool`: signals or stdin in, JSON lines out.

let (stop, stopSignal) = AsyncStream<Void>.makeStream()
let arguments = Array(CommandLine.arguments.dropFirst())
// MCP exits on EOF and uses the default signal actions.
let signalNumbers = arguments.first == "mcp" ? [] : [SIGINT, SIGTERM]
let signalSources = signalNumbers.map { number in
    // The default action would end the process before input is released.
    signal(number, SIG_IGN)
    // Top-level code is main-actor code, so its handler must run on the
    // main queue; on any other queue the Swift runtime stops the process.
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { stopSignal.yield() }
    source.resume()
    return source
}

/// Tests of the real process point the daemon at a private directory.
let location = ProcessInfo.processInfo.environment["DH_AGENT_SOCKET_DIRECTORY"]
    .map { AgentSocketLocation(directory: URL(filePath: $0)) } ?? .standard

let result = await AgentTool.run(
    arguments: arguments,
    location: location,
    client: { @MainActor in
        try AgentLiveClient.make(
            nativeSessions: .deviceHubLive(),
            // The target lists this controller under the Mac's name.
            configuration: DeviceHubProductionComposition
                .makeTransportConfiguration(
                    controllerDeviceName: Host.current().localizedName ?? "Mac"
                )
        )
    },
    stop: stop,
    readInput: { Swift.readLine() },
    progress: { FileHandle.standardOutput.write($0) }
)
FileHandle.standardOutput.write(result.output)
withExtendedLifetime(signalSources) {}
exit(result.exitCode)
