package dev.hashvpn.hashvpn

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
            context.startForegroundService(i)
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
        opts.debug = false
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
    override fun writeDebugMessage(message: String?) {}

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
                val e4 = options.inet4RouteExcludeAddress
                while (e4.hasNext()) {
                    val r = e4.next()
                    builder.excludeRoute(r.address(), r.prefix())
                }
                val e6 = options.inet6RouteExcludeAddress
                while (e6.hasNext()) {
                    val r = e6.next()
                    builder.excludeRoute(r.address(), r.prefix())
                }
            } else {
                val r4 = options.inet4RouteRange
                while (r4.hasNext()) {
                    val r = r4.next()
                    builder.addRoute(r.address(), r.prefix())
                }
                val r6 = options.inet6RouteRange
                while (r6.hasNext()) {
                    val r = r6.next()
                    builder.addRoute(r.address(), r.prefix())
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

    override fun getInterfaces(): NetworkInterfaceIterator =
        object : NetworkInterfaceIterator {
            override fun hasNext() = false
            override fun next(): NetworkInterface = error("empty")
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
        override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) {}
        override fun setDefaultLogLevel(level: Int) {}
        override fun updateClashMode(newMode: String?) {}
        override fun writeConnectionEvents(events: ConnectionEvents?) {}
        override fun writeGroups(message: OutboundGroupIterator?) {}
        override fun writeLogs(messageList: LogIterator?) {}
        override fun writeOutbounds(message: OutboundGroupItemIterator?) {}
    }
}
