package dev.hashvpn.hashvpn

import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import io.nekohasekai.libbox.*

/**
 * Owns the VpnService tunnel and the in-process sing-box (libbox)
 * CommandServer. libbox calls [openTun] when the config contains a
 * `tun` inbound; we translate TunOptions into a VpnService.Builder.
 */
class HashVpnVpnService :
    VpnService(),
    PlatformInterface,
    CommandServerHandler {

    companion object {
        private const val TAG = "HashVpnVpn"
        const val ACTION_CONNECT = "dev.hashvpn.hashvpn.CONNECT"
        const val ACTION_DISCONNECT = "dev.hashvpn.hashvpn.DISCONNECT"
        const val EXTRA_CONFIG = "config"

        /** Set by VpnPlugin; invoked on the main thread. */
        @Volatile
        var eventSink: ((String, Map<String, Any?>) -> Unit)? = null

        @Volatile
        var running = false
            private set

        fun emit(type: String, data: Map<String, Any?> = emptyMap()) {
            eventSink?.invoke(type, data)
        }

        private val configLock = Any()
        private var pendingConfig: String? = null

        fun connect(context: android.content.Context, configJson: String) {
            synchronized(configLock) { pendingConfig = configJson }
            val i = Intent(context, HashVpnVpnService::class.java)
                .setAction(ACTION_CONNECT)
            // Plain startService: we never call startForeground(), so
            // startForegroundService would crash with
            // ForegroundServiceDidNotStartInTimeException.
            context.startService(i)
        }

        fun disconnect(context: android.content.Context) {
            synchronized(configLock) { pendingConfig = null }
            val i = Intent(context, HashVpnVpnService::class.java)
                .setAction(ACTION_DISCONNECT)
            context.startService(i)
        }

        fun takePendingConfig(): String? = synchronized(configLock) {
            pendingConfig.also { pendingConfig = null }
        }

        // Linux IFF_* / ARPHRD_* constants libbox expects.
        private const val IFF_UP = 0x1
        private const val IFF_LOOPBACK = 0x8
        private const val IFF_POINTOPOINT = 0x10
        private const val IFF_RUNNING = 0x40
        private const val IFF_MULTICAST = 0x1000
        private const val ARPHRD_ETHER = 1
        private const val ARPHRD_IEEE80211 = 801
        private const val ARPHRD_LOOPBACK = 772
    }

    private var commandServer: CommandServer? = null
    private var commandClient: CommandClient? = null
    private var tunFd: ParcelFileDescriptor? = null

    // ---------- service lifecycle ----------

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_CONNECT -> startVpn()
            ACTION_DISCONNECT -> stopVpn()
        }
        return START_STICKY
    }

    private fun startVpn() {
        val config = takePendingConfig()
        if (config == null) {
            emit("error", mapOf("message" to "missing config"))
            stopSelf()
            return
        }
        Thread {
            try {
                // Reconnect (node/rule switch) reuses this service —
                // tear down the previous session first or the old tun
                // fd and command server leak and the new one wedges.
                try {
                    commandClient?.disconnect()
                    commandClient = null
                    commandServer?.closeService()
                    commandServer?.close()
                    commandServer = null
                    tunFd?.close()
                    tunFd = null
                } catch (e: Throwable) {
                    Log.w(TAG, "pre-stop error", e)
                }
                Libbox.touch()
                setupLibbox()
                startCommandServer()
                commandServer!!.startOrReloadService(config, OverrideOptions())
                startStatsClient()
                running = true
                emit("state", mapOf("state" to "connected"))
            } catch (e: Throwable) {
                Log.e(TAG, "start failed", e)
                running = false
                emit("error", mapOf("message" to (e.message ?: e.toString())))
                emit("state", mapOf("state" to "error"))
                stopSelf()
            }
        }.start()
    }

    private fun stopVpn() {
        Thread {
            try {
                commandClient?.disconnect()
                commandClient = null
                commandServer?.closeService()
                commandServer?.close()
                commandServer = null
            } catch (e: Throwable) {
                Log.w(TAG, "stop error", e)
            }
            tunFd?.close()
            tunFd = null
            running = false
            emit("state", mapOf("state" to "disconnected"))
            stopSelf()
        }.start()
    }

    override fun onDestroy() {
        stopVpn()
        super.onDestroy()
    }

    override fun onRevoke() {
        stopVpn()
    }

    // ---------- libbox plumbing ----------

    private fun setupLibbox() {
        val opts = SetupOptions()
        opts.basePath = filesDir.path
        opts.workingPath = getExternalFilesDir(null)?.path ?: filesDir.path
        opts.tempPath = cacheDir.path
        opts.logMaxLines = 3000
        opts.debug = true
        Libbox.setup(opts)
    }

    private fun startCommandServer() {
        val server = CommandServer(this, this)
        server.start()
        commandServer = server
    }

    private fun startStatsClient() {
        try {
            val options = CommandClientOptions()
            options.addCommand(Libbox.CommandStatus)
            options.addCommand(Libbox.CommandLog)
            options.statusInterval = 1_000_000_000 // 1s in ns
            val client = CommandClient(StatsHandler(), options)
            client.connect()
            commandClient = client
        } catch (e: Throwable) {
            Log.w(TAG, "stats client failed", e)
        }
    }

    // ---------- CommandServerHandler ----------

    override fun connectSSHAgent(): Int = -1
    override fun getSystemProxyStatus(): SystemProxyStatus? = null
    override fun serviceReload() {}
    override fun serviceStop() { stopVpn() }
    override fun setSystemProxyEnabled(isEnabled: Boolean) {}
    override fun triggerNativeCrash() {}
    override fun writeDebugMessage(message: String?) {
        message?.let { Log.i(TAG, "[libbox] $it") }
    }

    // ---------- PlatformInterface ----------

    override fun openTun(options: TunOptions): Int {
        if (prepare(this) != null) error("android: missing vpn permission")

        val builder = Builder()
            .setSession("HashVPN")
            .setMtu(if (options.mtu > 0) options.mtu else 1500)

        val inet4 = options.inet4Address
        while (inet4.hasNext()) {
            val a = inet4.next()
            builder.addAddress(a.address(), a.prefix())
        }
        val inet6 = options.inet6Address
        while (inet6.hasNext()) {
            val a = inet6.next()
            builder.addAddress(a.address(), a.prefix())
        }

        if (options.autoRoute) {
            if (options.dnsMode.value != Libbox.DNSModeDisabled) {
                val dns = options.dnsServerAddress
                while (dns.hasNext()) builder.addDnsServer(dns.next())
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val r4 = options.inet4RouteAddress
                if (r4.hasNext()) {
                    while (r4.hasNext()) {
                        val r = r4.next()
                        builder.addRoute(r.address(), r.prefix())
                    }
                } else {
                    builder.addRoute("0.0.0.0", 0)
                }
                val r6 = options.inet6RouteAddress
                if (r6.hasNext()) {
                    while (r6.hasNext()) {
                        val r = r6.next()
                        builder.addRoute(r.address(), r.prefix())
                    }
                } else {
                    builder.addRoute("::", 0)
                }
                // No exclude routes in our generated config — skip
                // excludeRoute (IpPrefix API differs across levels).
            } else {
                val r4 = options.inet4RouteRange
                if (r4.hasNext()) {
                    while (r4.hasNext()) {
                        val r = r4.next()
                        builder.addRoute(r.address(), r.prefix())
                    }
                } else {
                    builder.addRoute("0.0.0.0", 0)
                }
                val r6 = options.inet6RouteRange
                if (r6.hasNext()) {
                    while (r6.hasNext()) {
                        val r = r6.next()
                        builder.addRoute(r.address(), r.prefix())
                    }
                } else {
                    builder.addRoute("::", 0)
                }
            }
        }

        val pfd = builder.establish()
            ?: error("android: VPN interface establish failed (permission revoked?)")
        tunFd = pfd
        return pfd.fd
    }

    override fun autoDetectInterfaceControl(fd: Int) {
        protect(fd)
    }

    override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

    override fun usePlatformBridge(): Boolean = false
    override fun usePlatformShell(): Boolean = false
    override fun underNetworkExtension(): Boolean = false
    override fun includeAllNetworks(): Boolean = true

    // libbox's auto_detect_interface needs the REAL interface list —
    // an empty iterator leaves outbound sockets with no route to
    // protect/bind and every connection dies (VPN "connected" but no
    // traffic). Enumerate java.net interfaces and enrich with
    // ConnectivityManager link properties (gateway/dns/metered).
    override fun getInterfaces(): NetworkInterfaceIterator {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE)
            as android.net.ConnectivityManager
        val props = HashMap<String, Pair<android.net.LinkProperties,
            android.net.NetworkCapabilities?>>()
        for (net in cm.allNetworks) {
            val lp = cm.getLinkProperties(net) ?: continue
            val iface = lp.interfaceName ?: continue
            props[iface] = lp to cm.getNetworkCapabilities(net)
        }
        // Exclude our own tun interface — if libbox sees it in the
        // interface list, auto_detect_interface can pick it as the
        // outbound path and loop all traffic back into the tunnel.
        val nifaces = try {
            java.util.Collections.list(
                java.net.NetworkInterface.getNetworkInterfaces())
                .filter { !it.name.startsWith("tun") }
        } catch (e: Throwable) {
            Log.w(TAG, "interface enum failed", e)
            emptyList()
        }
        val list = nifaces.map { nif -> toLibboxInterface(nif, props[nif.name]) }
        return object : NetworkInterfaceIterator {
            private var i = 0
            override fun hasNext() = i < list.size
            override fun next(): NetworkInterface = list[i++]
        }
    }

    private fun toLibboxInterface(
        nif: java.net.NetworkInterface,
        prop: Pair<android.net.LinkProperties,
            android.net.NetworkCapabilities?>?,
    ): NetworkInterface {
        val ni = NetworkInterface()
        ni.name = nif.name
        ni.index = interfaceIndex(nif.name)
        ni.mtu = nif.mtu
        var flags = 0
        if (nif.isUp) flags = flags or IFF_UP or IFF_RUNNING
        if (nif.isLoopback) flags = flags or IFF_LOOPBACK
        if (nif.isPointToPoint) flags = flags or IFF_POINTOPOINT
        if (nif.supportsMulticast()) flags = flags or IFF_MULTICAST
        ni.flags = flags
        ni.type = when {
            nif.isLoopback -> ARPHRD_LOOPBACK
            nif.name.startsWith("wlan") -> ARPHRD_IEEE80211
            else -> ARPHRD_ETHER
        }
        ni.addresses = StringIteratorImpl(
            java.util.Collections.list(nif.inetAddresses)
                .mapNotNull { it.hostAddress })
        val lp = prop?.first
        val gw = lp?.routes
            ?.firstOrNull { it.isDefaultRoute }
            ?.gateway?.hostAddress
        ni.gateway = StringIteratorImpl(listOfNotNull(gw))
        ni.dnsServer = StringIteratorImpl(
            lp?.dnsServers?.mapNotNull { it.hostAddress } ?: emptyList())
        val nc = prop?.second
        ni.metered = nc != null &&
            !nc.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        return ni
    }

    /// Interface index via Os.if_nametoindex, falling back to the
    /// sysfs ifindex file — some Android compatibility layers (e.g.
    /// HarmonyOS) lack android.system.Os and would leave every index
    /// at -1, breaking libbox's interface matching.
    private fun interfaceIndex(name: String): Int {
        try {
            val i = android.system.Os.if_nametoindex(name)
            if (i > 0) return i
        } catch (e: Throwable) { /* fall through to sysfs */ }
        return try {
            java.io.File("/sys/class/net/$name/ifindex")
                .readText().trim().toInt()
        } catch (e: Throwable) { -1 }
    }

    private class StringIteratorImpl(private val items: List<String>) :
        StringIterator {
        private var i = 0
        override fun hasNext() = i < items.size
        override fun len() = items.size - i
        override fun next(): String = items[i++]
    }

    override fun localDNSTransport(): LocalDNSTransport? = null
    override fun readWIFIState(): WIFIState? = null
    override fun tailscaleHostname(): String = ""
    override fun readSystemSSHHostKey(): String = ""
    override fun lookupSFTPServer(): String = ""

    override fun lookupUser(username: String?): PlatformUser =
        PlatformUser().also {
            it.username = ""
            it.uid = android.os.Process.myUid()
            it.gid = android.os.Process.myUid()
        }

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String,
        sourcePort: Int,
        destinationAddress: String,
        destinationPort: Int,
    ): ConnectionOwner = ConnectionOwner().also {
        it.userId = android.os.Process.myUid()
        it.userName = packageName
    }

    override fun createBridge(options: BridgeOptions?): BridgeSession =
        error("bridge unsupported")

    override fun openShellSession(
        user: PlatformUser?,
        command: String?,
        environ: StringIterator?,
        term: String?,
        rows: Int,
        cols: Int,
    ): ShellSession = error("shell unsupported")

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener?) {}
    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener?) {}
    override fun startNeighborMonitor(listener: NeighborUpdateListener?) {}
    override fun closeNeighborMonitor(listener: NeighborUpdateListener?) {}
    override fun registerMyInterface(name: String?) {}
    override fun checkPlatformShell() {}
    override fun clearDNSCache() {}

    override fun sendNotification(notification: Notification?) {}
    override fun cancelNotification(identifier: String?, typeID: Int) {}

    // ---------- stats ----------

    private inner class StatsHandler : CommandClientHandler {
        override fun writeStatus(status: StatusMessage) {
            emit(
                "stats",
                mapOf(
                    "up_bps" to status.uplink,
                    "down_bps" to status.downlink,
                    "up_total" to status.uplinkTotal,
                    "down_total" to status.downlinkTotal,
                ),
            )
        }

        override fun connected() {
            emit("state", mapOf("state" to "connected"))
        }

        override fun disconnected(message: String?) {
            emit("state", mapOf("state" to "disconnected"))
        }

        override fun clearLogs() {}
        override fun writeLogs(messageList: LogIterator?) {
            // sing-box engine logs → logcat (TAG HashVpnVpn) so a dead
            // tunnel can be diagnosed with `adb logcat -s HashVpnVpn`.
            messageList ?: return
            while (messageList.hasNext()) {
                val e = messageList.next()
                Log.i(TAG, "[sing-box] ${e.message}")
            }
        }
        override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) {}
        override fun setDefaultLogLevel(level: Int) {}
        override fun updateClashMode(newMode: String?) {}
        override fun writeConnectionEvents(events: ConnectionEvents?) {}
        override fun writeGroups(message: OutboundGroupIterator?) {}
        override fun writeOutbounds(message: OutboundGroupItemIterator?) {}
    }
}
