import Flutter
import Libbox
import NetworkExtension
import UIKit

/// App-side bridge for the iOS VPN backend.
///
/// Mirrors the Kotlin `hashvpn/vpn` MethodChannel + `hashvpn/vpn_events`
/// EventChannel contract used by AndroidVpnService:
///   methods : prepare / connect(config) / disconnect / isRunning /
///             deviceId / readLogs
///   events  : {"type":"state","state":connected|disconnected|...},
///             {"type":"stats", up_bps, down_bps, up_total, down_total},
///             {"type":"error","message":...}
///
/// The tunnel itself runs in the PacketTunnel extension; this class only
/// manages NETunnelProviderManager and talks to the extension's libbox
/// CommandServer over the shared App Group unix socket for stats/logs.
final class VpnPlugin: NSObject {
    static let appGroupID = "group.dev.hashvpn.hashvpn"
    static let methodChannel = "hashvpn/vpn"
    static let eventChannel = "hashvpn/vpn_events"

    /// Shared container root — MUST match PacketTunnelProvider.
    static var sharedRoot: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("hashvpn", isDirectory: true)
    }

    static var logURL: URL? {
        sharedRoot?.appendingPathComponent("singbox.log")
    }

    private var eventSink: FlutterEventSink?
    var tunnelManager: NETunnelProviderManager?
    var commandClient: LibboxCommandClient?
    private var commandClientConnecting = false
    private var libboxReady = false
    private var statusObserver: NSObjectProtocol?

    static func register(with messenger: FlutterBinaryMessenger) {
        let plugin = VpnPlugin()
        FlutterMethodChannel(name: methodChannel, binaryMessenger: messenger)
            .setMethodCallHandler { call, result in
                plugin.handle(call, result: result)
            }
        FlutterEventChannel(name: eventChannel, binaryMessenger: messenger)
            .setStreamHandler(plugin)
    }

    // MARK: - libbox (command client only; engine runs in the extension)

    private func ensureLibboxSetup() {
        guard !libboxReady, let root = VpnPlugin.sharedRoot else { return }
        libboxReady = true
        let working = root.appendingPathComponent("working", isDirectory: true)
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let options = LibboxSetupOptions()
        options.basePath = root.path
        options.workingPath = working.path
        options.tempPath = temp.path
        options.logMaxLines = 3000
        options.debug = false
        var error: NSError?
        LibboxSetup(options, &error)
        if let error {
            NSLog("HashVPN: LibboxSetup failed: \(error.localizedDescription)")
        }
    }

    func connectCommandClient() {
        guard commandClient == nil, !commandClientConnecting else { return }
        guard VpnPlugin.sharedRoot != nil else { return }
        commandClientConnecting = true
        ensureLibboxSetup()

        let options = LibboxCommandClientOptions()
        options.addCommand(LibboxCommandStatus)
        options.addCommand(LibboxCommandLog)
        options.statusInterval = 1_000_000_000 // 1s, ns
        let client = LibboxNewCommandClient(CommandClientHandler(plugin: self), options)
        commandClient = client
        commandClientConnecting = false

        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                try client?.connect()
            } catch {
                NSLog("HashVPN: command client connect failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.commandClient = nil
                    // The extension may not be listening yet — retry while
                    // the tunnel is still up.
                    if self?.tunnelManager?.connection.status == .connected {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            self?.connectCommandClient()
                        }
                    }
                }
            }
        }
    }

    private func disconnectCommandClient() {
        let client = commandClient
        commandClient = nil
        DispatchQueue.global(qos: .utility).async {
            try? client?.disconnect()
        }
    }

    // MARK: - events toward Dart

    func emitState(_ state: String) {
        eventSink?(["type": "state", "state": state])
    }

    func emitStats(_ event: [String: Any]) {
        eventSink?(event)
    }

    func emitError(_ message: String) {
        eventSink?(["type": "error", "message": message])
    }

    func appendLog(_ line: String) {
        guard let url = VpnPlugin.logURL else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        // Rotate like Android: keep the tail once the file passes 512KB.
        if let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
           size.intValue > 512 * 1024,
           let data = try? Data(contentsOf: url),
           data.count > 256 * 1024 {
            try? data.suffix(256 * 1024).write(to: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            if let data = (line + "\n").data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
        }
    }

    // MARK: - NEVPNStatusDidChange → Dart events

    private func observeTunnelStatus() {
        guard statusObserver == nil else { return }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let conn = note.object as? NEVPNConnection else { return }
            guard conn === self?.tunnelManager?.connection else { return }
            self?.handleStatus(conn.status)
        }
    }

    private func handleStatus(_ status: NEVPNStatus) {
        switch status {
        case .connected:
            emitState("connected")
            connectCommandClient()
        case .connecting, .reasserting:
            emitState("connecting")
        case .disconnecting:
            break // wait for .disconnected
        case .disconnected, .invalid:
            emitState("disconnected")
            disconnectCommandClient()
        @unknown default:
            break
        }
    }

    // MARK: - MethodChannel

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "prepare":
            // iOS has no runtime VPN permission — the system consent
            // prompt appears on the first startVPNTunnel(). Always ready.
            result(true)
        case "connect":
            guard let args = call.arguments as? [String: Any],
                  let config = args["config"] as? String else {
                result(FlutterError(code: "bad_args", message: "missing config", details: nil))
                return
            }
            connect(config: config, result: result)
        case "disconnect":
            disconnectTunnel(result: result)
        case "isRunning":
            let s = tunnelManager?.connection.status
            result(s == .connected || s == .connecting || s == .reasserting)
        case "deviceId":
            result(UIDevice.current.identifierForVendor?.uuidString)
        case "readLogs":
            result(readLogFile())
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func readLogFile() -> String? {
        guard let url = VpnPlugin.logURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Tunnel lifecycle

    /// Loads the persisted manager (or creates one), saves the new
    /// providerConfiguration and starts the tunnel.
    private func connect(config: String, result: @escaping FlutterResult) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            guard let self else { return }
            if let error {
                result(FlutterError(code: "ne_load", message: error.localizedDescription, details: nil))
                return
            }
            let manager = managers?.first ?? NETunnelProviderManager()
            // Already connected: hot-swap the config via handleAppMessage
            // instead of bouncing the tunnel.
            if manager.connection.status == .connected,
               let session = manager.connection as? NETunnelProviderSession {
                let payload = try? JSONSerialization.data(
                    withJSONObject: ["configContent": config])
                session.sendProviderMessage(payload ?? Data()) { _ in }
                result(true)
                return
            }
            if manager.providerBundleIdentifier == nil {
                manager.localizedDescription = "HashVPN"
                manager.providerBundleIdentifier =
                    Bundle.main.bundleIdentifier! + ".PacketTunnel"
            }
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = manager.providerBundleIdentifier
            proto.serverAddress = "127.0.0.1"
            proto.providerConfiguration = ["configContent": config]
            manager.protocolConfiguration = proto
            manager.isEnabled = true
            manager.saveToPreferences { saveError in
                if let saveError {
                    result(FlutterError(code: "ne_save", message: saveError.localizedDescription, details: nil))
                    return
                }
                manager.loadFromPreferences { loadError in
                    if let loadError {
                        result(FlutterError(code: "ne_load2", message: loadError.localizedDescription, details: nil))
                        return
                    }
                    self.tunnelManager = manager
                    self.observeTunnelStatus()
                    do {
                        try manager.connection.startVPNTunnel()
                        result(true)
                    } catch {
                        result(FlutterError(code: "ne_start", message: error.localizedDescription, details: nil))
                    }
                }
            }
        }
    }

    private func disconnectTunnel(result: @escaping FlutterResult) {
        guard let manager = tunnelManager else {
            result(true)
            return
        }
        manager.connection.stopVPNTunnel()
        result(true)
    }

    /// Adopt an already-running tunnel (e.g. app relaunched while the
    /// extension is still up) so status/stats keep flowing.
    private func adoptExistingManager() {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let self, self.tunnelManager == nil,
                  let manager = managers?.first else { return }
            self.tunnelManager = manager
            self.observeTunnelStatus()
            self.handleStatus(manager.connection.status)
        }
    }
}

// MARK: - FlutterStreamHandler

extension VpnPlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        observeTunnelStatus()
        if tunnelManager == nil {
            adoptExistingManager()
        } else if let status = tunnelManager?.connection.status {
            handleStatus(status)
        }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }
}

// MARK: - LibboxCommandClientHandlerProtocol

private final class CommandClientHandler: NSObject, LibboxCommandClientHandlerProtocol {
    private weak var plugin: VpnPlugin?

    init(plugin: VpnPlugin) {
        self.plugin = plugin
    }

    func connected() {
        DispatchQueue.main.async { [weak self] in
            guard let plugin = self?.plugin, plugin.commandClient != nil else { return }
            plugin.emitState("connected")
        }
    }

    func disconnected(_ message: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let plugin = self?.plugin else { return }
            plugin.commandClient = nil
            if let message {
                plugin.emitError(message)
            }
            // Retry while the tunnel stays up — the extension's
            // command.sock may not have been ready on first attempt.
            if plugin.tunnelManager?.connection.status == .connected {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    plugin.connectCommandClient()
                }
            }
        }
    }

    func setDefaultLogLevel(_ level: Int32) {}

    func clearLogs() {}

    func writeLogs(_ messageList: (any LibboxLogIteratorProtocol)?) {
        guard let messageList else { return }
        var lines: [String] = []
        while messageList.hasNext() {
            let entry = messageList.next()
            lines.append("[sing-box L\(entry?.level ?? 0)] \(entry?.message ?? "")")
        }
        guard !lines.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let plugin = self?.plugin else { return }
            for line in lines {
                NSLog("HashVPN: %@", line)
                plugin.appendLog(line)
            }
        }
    }

    func writeStatus(_ message: LibboxStatusMessage?) {
        guard let message else { return }
        let event: [String: Any] = [
            "type": "stats",
            "up_bps": message.uplink,
            "down_bps": message.downlink,
            "up_total": message.uplinkTotal,
            "down_total": message.downlinkTotal,
        ]
        DispatchQueue.main.async { [weak self] in
            self?.plugin?.emitStats(event)
        }
    }

    func writeGroups(_ groups: (any LibboxOutboundGroupIteratorProtocol)?) {}
    func writeOutbounds(_ message: (any LibboxOutboundGroupItemIteratorProtocol)?) {}
    func write(_ events: LibboxConnectionEvents?) {}
    func initializeClashMode(_ modeList: (any LibboxStringIteratorProtocol)?, currentMode: String?) {}
    func updateClashMode(_ newMode: String?) {}
}
