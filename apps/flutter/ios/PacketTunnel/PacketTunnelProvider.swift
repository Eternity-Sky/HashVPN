import Foundation
import Libbox
import NetworkExtension
import os.log

private let logger = Logger(subsystem: "dev.hashvpn.hashvpn", category: "PacketTunnel")

/// NEPacketTunnelProvider hosting the sing-box engine (libbox).
///
/// Minimal port of sing-box-for-apple's ExtensionProvider: the app hands
/// the generated sing-box config over `providerConfiguration["configContent"]`
/// (or `handleAppMessage` for live reloads), we run LibboxSetup +
/// CommandServer + startOrReloadService, and NEPacketTunnelNetworkSettings
/// are applied by HashVpnPlatformInterface.openTun.
class PacketTunnelProvider: NEPacketTunnelProvider {
    static let appGroupID = "group.dev.hashvpn.hashvpn"

    private let serviceQueue = DispatchQueue(label: "dev.hashvpn.hashvpn.service")
    private var commandServer: LibboxCommandServer?
    private var platformInterface: HashVpnPlatformInterface!
    private var tunnelOptions: [String: NSObject] = [:]
    private var serviceStopped = false
    /// Set while re-applying tunnel network settings so libbox does not
    /// treat the reassert as a route change. (`reasserting` is already a
    /// member of NEPacketTunnelProvider, hence the different name.)
    var settingsReasserting = false

    override init() {
        super.init()
    }

    /// Shared container — MUST match VpnPlugin.sharedRoot in Runner.
    /// Falls back to a per-process temp dir when the App Group entitlement
    /// is unavailable (unsigned sideload): the tunnel still works because
    /// the config arrives via providerConfiguration, but the app can no
    /// longer reach command.sock so stats/log export degrade.
    static func sharedRoot() -> URL {
        if let url = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return url.appendingPathComponent("hashvpn", isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("hashvpn", isDirectory: true)
    }

    // MARK: - NEPacketTunnelProvider

    override func startTunnel(options startOptions: [String: NSObject]?) async throws {
        guard let config = startOptions?["configContent"] as? String, !config.isEmpty else {
            throw NSError(domain: "PacketTunnelProvider", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "missing configContent in tunnel options",
            ])
        }
        tunnelOptions = startOptions ?? [:]

        let root = Self.sharedRoot()
        let basePath = root.path
        let workingPath = root.appendingPathComponent("working", isDirectory: true).path
        let tempPath = root.appendingPathComponent("tmp", isDirectory: true).path
        try? FileManager.default.createDirectory(atPath: workingPath, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: tempPath, withIntermediateDirectories: true)

        let options = LibboxSetupOptions()
        options.basePath = basePath
        options.workingPath = workingPath
        options.tempPath = tempPath
        options.logMaxLines = 3000
        options.debug = false

        var setupError: NSError?
        LibboxSetup(options, &setupError)
        if let setupError {
            throw NSError(domain: "PacketTunnelProvider", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "setup service: \(setupError.localizedDescription)",
            ])
        }

        platformInterface = HashVpnPlatformInterface(provider: self)
        var error: NSError?
        guard let server = LibboxNewCommandServer(platformInterface, platformInterface, &error) else {
            throw NSError(domain: "PacketTunnelProvider", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "create command server: \(error?.localizedDescription ?? "unknown")",
            ])
        }
        commandServer = server
        try server.start()

        try await runOnServiceQueue { [self] in
            try commandServer?.startOrReloadService(config, options: LibboxOverrideOptions())
        }
        writeMessage("(packet-tunnel): Here I stand")
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        writeMessage("(packet-tunnel) stopping, reason: \(reason)")
        _ = try? await runOnServiceQueue { [self] in
            serviceStopped = true
            try? commandServer?.closeService()
            platformInterface?.reset()
        }
        if let server = commandServer {
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            server.close()
            commandServer = nil
        }
    }

    /// Node/rule-mode switch while connected: the app sends a JSON
    /// {"configContent": "..."} payload instead of restarting the tunnel.
    override func handleAppMessage(_ messageData: Data) async -> Data? {
        do {
            guard let object = try JSONSerialization.jsonObject(with: messageData) as? [String: Any],
                  let config = object["configContent"] as? String else {
                return "missing configContent".data(using: .utf8)
            }
            try await runOnServiceQueue { [self] in
                guard !serviceStopped else { throw CancellationError() }
                tunnelOptions["configContent"] = NSString(string: config)
                try commandServer?.startOrReloadService(config, options: LibboxOverrideOptions())
            }
            return nil
        } catch {
            return error.localizedDescription.data(using: .utf8)
        }
    }

    override func sleep() async {
        commandServer?.pause()
    }

    override func wake() {
        commandServer?.wake()
    }

    // MARK: - libbox command-server callbacks

    /// sing-box asked to stop the service (CommandServerHandler.serviceStop).
    func stopServiceForLibbox() {
        do {
            try commandServer?.closeService()
        } catch {
            writeMessage("(packet-tunnel) stop service: \(error.localizedDescription)")
        }
        platformInterface?.reset()
    }

    /// sing-box asked to reload (CommandServerHandler.serviceReload) —
    /// reuses the config stored at startTunnel/handleAppMessage time.
    func reloadServiceForLibbox() async throws {
        try await runOnServiceQueue { [self] in
            guard !serviceStopped,
                  let config = tunnelOptions["configContent"] as? String else {
                throw NSError(domain: "PacketTunnelProvider", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "missing configContent",
                ])
            }
            settingsReasserting = true
            defer { settingsReasserting = false }
            try commandServer?.startOrReloadService(config, options: LibboxOverrideOptions())
        }
    }

    // MARK: - helpers

    func writeMessage(_ message: String) {
        commandServer?.writeMessage(2, message: message) // libbox error level
        logger.log("\(message, privacy: .public)")
    }

    private func runOnServiceQueue<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            serviceQueue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}

/// Bridges the synchronous libbox PlatformInterface callbacks into the
/// async NEPacketTunnelProvider APIs (ported from sing-box-for-apple).
func runBlocking<T>(_ block: @escaping () async -> T) -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached(priority: .userInitiated) {
        box.value = await block()
        semaphore.signal()
    }
    semaphore.wait()
    return box.value!
}

func runBlocking<T>(_ block: @escaping () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached(priority: .userInitiated) {
        do {
            box.result = .success(try await block())
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.result!.get()
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
    var result: Result<T, Error>?
}
