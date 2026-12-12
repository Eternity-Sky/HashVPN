import Foundation
import Libbox
import Network
import NetworkExtension
import os

/// libbox PlatformInterface + CommandServerHandler for the iOS
/// NEPacketTunnelProvider. Ported from sing-box-for-apple's
/// ExtensionPlatformInterface, stripped of macOS/jailbreak/notification
/// extras that HashVPN's sing-box config never uses.
final class HashVpnPlatformInterface: NSObject,
    LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {

    private static let logger = Logger(subsystem: "dev.hashvpn.hashvpn", category: "PlatformInterface")

    private weak var provider: PacketTunnelProvider?
    private var networkSettings: NEPacketTunnelNetworkSettings?

    init(provider: PacketTunnelProvider) {
        self.provider = provider
    }

    // MARK: - tun

    func openTun(_ options: (any LibboxTunOptionsProtocol)?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        try runBlocking { [self] in
            try await openTun0(options, ret0_)
        }
    }

    private func openTun0(_ options: (any LibboxTunOptionsProtocol)?, _ ret0_: UnsafeMutablePointer<Int32>?) async throws {
        guard let options else {
            throw NSError(domain: "HashVpnPlatformInterface", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "nil tun options",
            ])
        }
        guard let ret0_ else {
            throw NSError(domain: "HashVpnPlatformInterface", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "nil return pointer",
            ])
        }
        guard let provider else {
            throw NSError(domain: "HashVpnPlatformInterface", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "provider gone",
            ])
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        if options.getAutoRoute() {
            settings.mtu = NSNumber(value: options.getMTU())

            var dnsSettings: NEDNSSettings?
            if let dnsMode = options.getDNSMode(), dnsMode.value != LibboxDNSModeDisabled {
                var dnsServers: [String] = []
                if let dnsServerIterator = try options.getDNSServerAddress() {
                    while dnsServerIterator.hasNext() {
                        if let server = dnsServerIterator.next() {
                            dnsServers.append(server)
                        }
                    }
                }
                if !dnsServers.isEmpty {
                    dnsSettings = NEDNSSettings(servers: dnsServers)
                }
            }

            var ipv4Address: [String] = []
            var ipv4Mask: [String] = []
            if let ipv4AddressIterator = options.getInet4Address() {
                while ipv4AddressIterator.hasNext() {
                    guard let prefix = ipv4AddressIterator.next() else { continue }
                    ipv4Address.append(prefix.address())
                    ipv4Mask.append(prefix.mask())
                }
            }

            let ipv4Settings = NEIPv4Settings(addresses: ipv4Address, subnetMasks: ipv4Mask)
            var ipv4Routes: [NEIPv4Route] = []
            var ipv4ExcludeRoutes: [NEIPv4Route] = []

            if let inet4RouteAddressIterator = options.getInet4RouteAddress() {
                while inet4RouteAddressIterator.hasNext() {
                    guard let routePrefix = inet4RouteAddressIterator.next() else { continue }
                    ipv4Routes.append(NEIPv4Route(
                        destinationAddress: routePrefix.address(),
                        subnetMask: routePrefix.mask()))
                }
            }
            if ipv4Routes.isEmpty {
                ipv4Routes.append(.default())
            }

            if let inet4RouteExcludeAddressIterator = options.getInet4RouteExcludeAddress() {
                while inet4RouteExcludeAddressIterator.hasNext() {
                    guard let routePrefix = inet4RouteExcludeAddressIterator.next() else { continue }
                    ipv4ExcludeRoutes.append(NEIPv4Route(
                        destinationAddress: routePrefix.address(),
                        subnetMask: routePrefix.mask()))
                }
            }

            ipv4Settings.includedRoutes = ipv4Routes
            ipv4Settings.excludedRoutes = ipv4ExcludeRoutes
            settings.ipv4Settings = ipv4Settings

            var ipv6Address: [String] = []
            var ipv6Prefixes: [NSNumber] = []
            if let ipv6AddressIterator = options.getInet6Address() {
                while ipv6AddressIterator.hasNext() {
                    guard let prefix = ipv6AddressIterator.next() else { continue }
                    ipv6Address.append(prefix.address())
                    ipv6Prefixes.append(NSNumber(value: prefix.prefix()))
                }
            }

            let ipv6Settings = NEIPv6Settings(addresses: ipv6Address, networkPrefixLengths: ipv6Prefixes)
            var ipv6Routes: [NEIPv6Route] = []
            var ipv6ExcludeRoutes: [NEIPv6Route] = []

            if let inet6RouteAddressIterator = options.getInet6RouteAddress() {
                while inet6RouteAddressIterator.hasNext() {
                    guard let routePrefix = inet6RouteAddressIterator.next() else { continue }
                    ipv6Routes.append(NEIPv6Route(
                        destinationAddress: routePrefix.address(),
                        networkPrefixLength: NSNumber(value: routePrefix.prefix())))
                }
            }
            if ipv6Routes.isEmpty {
                ipv6Routes.append(.default())
            }

            if let inet6RouteExcludeAddressIterator = options.getInet6RouteExcludeAddress() {
                while inet6RouteExcludeAddressIterator.hasNext() {
                    guard let routePrefix = inet6RouteExcludeAddressIterator.next() else { continue }
                    ipv6ExcludeRoutes.append(NEIPv6Route(
                        destinationAddress: routePrefix.address(),
                        networkPrefixLength: NSNumber(value: routePrefix.prefix())))
                }
            }

            ipv6Settings.includedRoutes = ipv6Routes
            ipv6Settings.excludedRoutes = ipv6ExcludeRoutes
            settings.ipv6Settings = ipv6Settings

            let hasDefaultRoute = ipv4Routes.contains {
                $0.destinationAddress == "0.0.0.0" && $0.destinationSubnetMask == "0.0.0.0"
            }
            if !hasDefaultRoute {
                dnsSettings?.matchDomains = [""]
                if #available(iOS 16.0, *) {
                    dnsSettings?.matchDomainsNoSearch = true
                }
            }
            settings.dnsSettings = dnsSettings
        }

        if options.isHTTPProxyEnabled() {
            let proxySettings = NEProxySettings()
            let proxyServer = NEProxyServer(
                address: options.getHTTPProxyServer(),
                port: Int(options.getHTTPProxyServerPort()))
            proxySettings.httpServer = proxyServer
            proxySettings.httpsServer = proxyServer
            proxySettings.httpEnabled = true
            proxySettings.httpsEnabled = true
            var bypassDomains: [String] = []
            if let bypassIterator = options.getHTTPProxyBypassDomain() {
                while bypassIterator.hasNext() {
                    if let domain = bypassIterator.next() {
                        bypassDomains.append(domain)
                    }
                }
            }
            if !bypassDomains.isEmpty {
                proxySettings.exceptionList = bypassDomains
            }
            var matchDomains: [String] = []
            if let matchIterator = options.getHTTPProxyMatchDomain() {
                while matchIterator.hasNext() {
                    if let domain = matchIterator.next() {
                        matchDomains.append(domain)
                    }
                }
            }
            if !matchDomains.isEmpty {
                proxySettings.matchDomains = matchDomains
            }
            settings.proxySettings = proxySettings
        }

        networkSettings = settings
        try await provider.setTunnelNetworkSettings(settings)

        // Find the utun file descriptor owned by this extension (approach of
        // wireguard-apple); the private `packetFlow.socket` key is only a
        // fallback and only when it exists.
        let fileDescriptor = LibboxGetTunnelFileDescriptor()
        if fileDescriptor != -1 {
            ret0_.pointee = fileDescriptor
            return
        }
        let packetFlow = provider.packetFlow as NSObject
        if packetFlow.responds(to: NSSelectorFromString("socket")),
           let socket = packetFlow.value(forKey: "socket") as? NSObject,
           socket.responds(to: NSSelectorFromString("fileDescriptor")),
           let tunFd = socket.value(forKey: "fileDescriptor") as? Int32 {
            ret0_.pointee = tunFd
            return
        }
        if let tunFd = provider.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32 {
            ret0_.pointee = tunFd
            return
        }
        throw NSError(domain: "HashVpnPlatformInterface", code: 0, userInfo: [
            NSLocalizedDescriptionKey: "missing tun file descriptor",
        ])
    }

    func usePlatformAutoDetectControl() -> Bool { false }
    func autoDetectControl(_ fd: Int32) throws {}

    func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32, destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner {
        throw NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "findConnectionOwner not supported",
        ])
    }

    func writeLog(_ message: String?) {
        guard let message else { return }
        provider?.writeMessage(message)
    }

    // MARK: - default interface monitor

    private var nwMonitor: NWPathMonitor?
    private var lastNetworkPath: String?

    func startDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        guard let listener else { return }
        let monitor = NWPathMonitor()
        nwMonitor = monitor
        let semaphore = DispatchSemaphore(value: 0)
        var signaled = false
        monitor.pathUpdateHandler = { [weak self] path in
            self?.onUpdateDefaultInterface(listener, path)
            if !signaled {
                signaled = true
                semaphore.signal()
            }
        }
        monitor.start(queue: DispatchQueue.global())
        _ = semaphore.wait(timeout: .now() + 5)
    }

    private func onUpdateDefaultInterface(_ listener: any LibboxInterfaceUpdateListenerProtocol, _ path: Network.NWPath) {
        listener.updateNetworkPath(describeNetworkPath(path))
        let networkPath = describeNetworkPath(path)
        if networkPath == lastNetworkPath { return }
        lastNetworkPath = networkPath
        guard path.status != .unsatisfied,
              let defaultInterface = path.availableInterfaces.first else {
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            return
        }
        listener.updateDefaultInterface(
            defaultInterface.name,
            interfaceIndex: Int32(defaultInterface.index),
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained)
    }

    private func describeNetworkPath(_ path: Network.NWPath) -> String {
        var components: [String] = []
        switch path.status {
        case .satisfied: components.append("satisfied")
        case .unsatisfied: components.append("unsatisfied(\(path.unsatisfiedReason))")
        case .requiresConnection: components.append("requiresConnection")
        @unknown default: components.append("unknown")
        }
        if !path.availableInterfaces.isEmpty {
            components.append("interfaces=" + path.availableInterfaces
                .map { "\($0.name)#\($0.index)/\($0.type)" }.joined(separator: ","))
        }
        if path.supportsIPv4 { components.append("ipv4") }
        if path.supportsIPv6 { components.append("ipv6") }
        if path.supportsDNS { components.append("dns") }
        if path.isExpensive { components.append("expensive") }
        if path.isConstrained { components.append("constrained") }
        return components.joined(separator: " ")
    }

    func closeDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        nwMonitor?.cancel()
        nwMonitor = nil
        lastNetworkPath = nil
    }

    func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        guard let nwMonitor else {
            throw NSError(domain: "HashVpnPlatformInterface", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "NWMonitor not started",
            ])
        }
        let path = nwMonitor.currentPath
        if path.status == .unsatisfied {
            return NetworkInterfaceArray([])
        }
        var interfaces: [LibboxNetworkInterface] = []
        for it in path.availableInterfaces {
            let interface = LibboxNetworkInterface()
            interface.name = it.name
            interface.index = Int32(it.index)
            switch it.type {
            case .wifi: interface.type = LibboxInterfaceTypeWIFI
            case .cellular: interface.type = LibboxInterfaceTypeCellular
            case .wiredEthernet: interface.type = LibboxInterfaceTypeEthernet
            default: interface.type = LibboxInterfaceTypeOther
            }
            interfaces.append(interface)
        }
        return NetworkInterfaceArray(interfaces)
    }

    private final class NetworkInterfaceArray: NSObject, LibboxNetworkInterfaceIteratorProtocol {
        private var iterator: IndexingIterator<[LibboxNetworkInterface]>

        init(_ array: [LibboxNetworkInterface]) {
            iterator = array.makeIterator()
        }

        private var nextValue: LibboxNetworkInterface?

        func hasNext() -> Bool {
            nextValue = iterator.next()
            return nextValue != nil
        }

        func next() -> LibboxNetworkInterface? {
            nextValue
        }
    }

    // MARK: - capability flags

    func underNetworkExtension() -> Bool { true }
    func underAppStore() -> Bool { true }
    func includeAllNetworks() -> Bool { false }
    func usePlatformShell() -> Bool { false }
    func usePlatformBridge() -> Bool { false }
    func usePlatformAutoRedirect() -> Bool { false }

    func clearDNSCache() {
        guard let networkSettings, let provider else { return }
        runBlocking { [self] in
            provider.reasserting = true
            defer { provider.reasserting = false }
            try? await provider.setTunnelNetworkSettings(nil)
            try? await provider.setTunnelNetworkSettings(networkSettings)
        }
    }

    func readWIFIState() -> LibboxWIFIState? { nil }
    func readWIFISSID() -> String? { nil }

    // MARK: - CommandServerHandler

    func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws {
        throw NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "SSH agent forwarding is not supported",
        ])
    }

    func serviceStop() throws {
        provider?.stopServiceForLibbox()
    }

    func serviceReload() throws {
        guard let provider else { return }
        try runBlocking {
            try await provider.reloadServiceForLibbox()
        }
    }

    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        guard let proxySettings = networkSettings?.proxySettings,
              proxySettings.httpServer != nil else {
            return status
        }
        status.available = true
        status.enabled = proxySettings.httpEnabled
        return status
    }

    func setSystemProxyEnabled(_ isEnabled: Bool) throws {
        guard let networkSettings,
              let proxySettings = networkSettings.proxySettings,
              proxySettings.httpServer != nil,
              proxySettings.httpEnabled != isEnabled else { return }
        proxySettings.httpEnabled = isEnabled
        proxySettings.httpsEnabled = isEnabled
        networkSettings.proxySettings = proxySettings
        self.networkSettings = networkSettings
        try runBlocking { [self] in
            try await self.provider?.setTunnelNetworkSettings(networkSettings)
        }
    }

    func triggerNativeCrash() throws {}

    func writeDebugMessage(_ message: String?) {
        guard let message else { return }
        Self.logger.debug("\(message, privacy: .public)")
    }

    func reset() {
        networkSettings = nil
        nwMonitor?.cancel()
        nwMonitor = nil
        lastNetworkPath = nil
    }

    // MARK: - notifications / neighbors / shell / bridge (unsupported)

    func send(_ notification: LibboxNotification?) throws {}
    func cancelNotification(_ identifier: String?, typeID: Int32) throws {}

    func startNeighborMonitor(_ listener: (any LibboxNeighborUpdateListenerProtocol)?) throws {}
    func closeNeighborMonitor(_ listener: (any LibboxNeighborUpdateListenerProtocol)?) throws {}
    func registerMyInterface(_ name: String?) {}

    func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? { nil }
    func systemCertificates() -> (any LibboxStringIteratorProtocol)? { nil }

    func checkPlatformShell() throws {
        throw NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "SSH server is not supported",
        ])
    }

    func openShellSession(_ user: LibboxPlatformUser?, command: String?, environ: (any LibboxStringIteratorProtocol)?, term: String?, rows: Int32, cols: Int32) throws -> any LibboxShellSessionProtocol {
        throw NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "SSH server is not supported",
        ])
    }

    func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        error?.pointee = NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "not supported on iOS",
        ])
        return ""
    }

    func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        error?.pointee = NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "not supported on iOS",
        ])
        return ""
    }

    func tailscaleHostname() -> String { "" }

    func createBridge(_ options: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol {
        throw NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "bridge is not supported on iOS",
        ])
    }

    func lookupUser(_ username: String?) throws -> LibboxPlatformUser {
        throw NSError(domain: "HashVpnPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "SSH server is not supported",
        ])
    }
}
