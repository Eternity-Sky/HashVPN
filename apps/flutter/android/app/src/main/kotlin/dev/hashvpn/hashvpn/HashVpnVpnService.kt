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
        private const val CHANNEL_ID = "hashvpn-vpn"
        private const val NOTIF_ID = 0x4856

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

        // Android 8+ kills background services; the VPN tunnel must
        // run as a foreground service with a persistent notification.
        // startForegroundService() requires startForeground() within
        // ~5s, so the companion launcher uses plain startService and
        // we promote ourselves here once the tunnel is requested.
        fun connect(context: android.content.Context, configJson: String) {
            synchronized(configLock) { pendingConfig = configJson }
            val i = Intent(context, HashVpnVpnService::class.java)
                .setAction(ACTION_CONNECT)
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

        // sing-box engine log sink — appended to filesDir/singbox.log
        // (rotated) so "export logs" can ship it without logcat.
        @Volatile
        var logFile: java.io.File? = null

        @Synchronized
        fun appendLog(line: String) {
            val f = logFile ?: return
            try {
                if (f.length() > 512 * 1024) {
                    // Keep the tail — a fresh file beats an unbounded one.
                    val bytes = f.readBytes()
                    f.writeBytes(bytes.copyOfRange(
                        bytes.size - 256 * 1024, bytes.size))
                }
                f.appendText(line + "\n")
            } catch (e: Throwable) {
                Log.w(TAG, "log write failed", e)
            }
        }

        // Linux IFF_* flags libbox expects.
        private const val IFF_UP = 0x1
        private const val IFF_LOOPBACK = 0x8
        private const val IFF_POINTOPOINT = 0x10
        private const val IFF_RUNNING = 0x40
        private const val IFF_MULTICAST = 0x1000
        private const val DNS_RC_NXDOMAIN = 3
        private const val DNS_TIMEOUT_SECONDS = 10L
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
                goForeground()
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
                startPhysicalNetworkMonitor()
                setupLibbox()
                logFile = java.io.File(filesDir, "singbox.log")
                startCommandServer()
                commandServer!!.startOrReloadService(config, OverrideOptions())
                startStatsClient()
                running = true
                emit("state", mapOf("state" to "connected"))
            } catch (e: Throwable) {
                Log.e(TAG, "start failed", e)
                running = false
                stopForegroundCompat()
                emit("error", mapOf("message" to (e.message ?: e.toString())))
                emit("state", mapOf("state" to "error"))
                stopSelf()
            }
        }.start()
    }

    // ---------- foreground service ----------

    private fun goForeground() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE)
            as android.app.NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                android.app.NotificationChannel(
                    CHANNEL_ID, "HashVPN", android.app.NotificationManager
                        .IMPORTANCE_LOW))
        }
        val notif = android.app.Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("HashVPN")
            .setContentText("VPN 已连接")
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, notif,
                android.content.pm.ServiceInfo
                    .FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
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
            stopPhysicalNetworkMonitor()
            running = false
            stopForegroundCompat()
            emit("state", mapOf("state" to "disconnected"))
            stopSelf()
        }.start()
    }

    override fun onDestroy() {
        stopVpn()
        runCatching { dnsExecutor.shutdown() }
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
        message?.let {
            Log.i(TAG, "[libbox] $it")
            appendLog("[libbox] $it")
        }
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
    override fun includeAllNetworks(): Boolean = false

    // Mirrors sing-box-for-android's getInterfaces(): iterate
    // ConnectivityManager networks (the reliable source — java.net
    // enumeration can return empty on restricted/OEM devices), enrich
    // each with the matching java.net interface for MTU/index/
    // addresses. Addresses MUST be CIDR prefixes ("ip/prefix") — libbox
    // parses them with netip.MustParsePrefix; bare IPs break interface
    // detection and every connection dies.
    override fun getInterfaces(): NetworkInterfaceIterator {
        val cm = connectivity()
        val byName = try {
            java.util.Collections.list(
                java.net.NetworkInterface.getNetworkInterfaces())
                .associateBy { it.name }
        } catch (e: Throwable) {
            Log.w(TAG, "interface enum failed", e)
            emptyMap()
        }
        val list = ArrayList<NetworkInterface>()
        for (net in cm.allNetworks) {
            val lp = cm.getLinkProperties(net) ?: continue
            val nc = cm.getNetworkCapabilities(net) ?: continue
            val name = lp.interfaceName ?: continue
            if (name.startsWith("tun")) continue // our own tunnel iface
            val nif = byName[name]
            val ni = NetworkInterface()
            ni.name = name
            ni.index = interfaceIndex(name)
            ni.mtu = nif?.mtu ?: -1
            var flags = 0
            if (nc.hasCapability(
                    android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                flags = flags or IFF_UP or IFF_RUNNING
            }
            if (nif?.isLoopback == true) flags = flags or IFF_LOOPBACK
            if (nif?.isPointToPoint == true) flags = flags or IFF_POINTOPOINT
            if (nif?.supportsMulticast() == true) {
                flags = flags or IFF_MULTICAST
            }
            ni.flags = flags
            ni.type = when {
                nc.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) ->
                    Libbox.InterfaceTypeWIFI
                nc.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) ->
                    Libbox.InterfaceTypeCellular
                nc.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) ->
                    Libbox.InterfaceTypeEthernet
                else -> Libbox.InterfaceTypeOther
            }
            // IPv6 link-local addrs carry a "%scope" suffix that
            // netip.MustParsePrefix rejects — drop them.
            val addrs = nif?.interfaceAddresses?.map {
                "${it.address.hostAddress}/${it.networkPrefixLength}"
            } ?: if (Build.VERSION.SDK_INT >= 29) {
                lp.linkAddresses.map {
                    "${it.address.hostAddress}/${it.prefixLength}"
                }
            } else {
                emptyList()
            }
            ni.addresses = StringIteratorImpl(
                addrs.filterNot { it.contains('%') })
            ni.gateway = StringIteratorImpl(
                lp.routes
                    .filter { it.destination.prefixLength == 0 }
                    .mapNotNull { it.gateway }
                    .filterNot { it.isAnyLocalAddress }
                    .mapNotNull { it.hostAddress })
            ni.dnsServer = StringIteratorImpl(
                lp.dnsServers.mapNotNull { it.hostAddress })
            ni.metered = !nc.hasCapability(
                android.net.NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            list.add(ni)
        }
        return object : NetworkInterfaceIterator {
            private var i = 0
            override fun hasNext() = i < list.size
            override fun next(): NetworkInterface = list[i++]
        }
    }

    private fun connectivity(): android.net.ConnectivityManager =
        getSystemService(Context.CONNECTIVITY_SERVICE)
            as android.net.ConnectivityManager

    // libbox learns the default network through this monitor —
    // without it auto_detect_interface may never pick an outbound.
    private var defaultIfaceListener: InterfaceUpdateListener? = null
    private var defaultNetworkCallback: android.net.ConnectivityManager
        .NetworkCallback? = null

    override fun startDefaultInterfaceMonitor(
        listener: InterfaceUpdateListener?) {
        defaultIfaceListener = listener ?: return
        reportDefaultInterface()
        val cb = object : android.net.ConnectivityManager
            .NetworkCallback() {
            override fun onAvailable(network: android.net.Network) {
                reportDefaultInterface()
            }
            override fun onCapabilitiesChanged(
                network: android.net.Network,
                caps: android.net.NetworkCapabilities) {
                reportDefaultInterface()
            }
            override fun onLost(network: android.net.Network) {
                reportDefaultInterface()
            }
        }
        defaultNetworkCallback = cb
        try {
            connectivity().registerDefaultNetworkCallback(cb)
        } catch (e: Throwable) {
            Log.w(TAG, "registerDefaultNetworkCallback failed", e)
        }
    }

    override fun closeDefaultInterfaceMonitor(
        listener: InterfaceUpdateListener?) {
        defaultIfaceListener = null
        defaultNetworkCallback?.let {
            try {
                connectivity().unregisterNetworkCallback(it)
            } catch (e: Throwable) { /* already gone */ }
        }
        defaultNetworkCallback = null
    }

    private fun reportDefaultInterface() {
        val l = defaultIfaceListener ?: return
        val cm = connectivity()
        val net = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            cm.activeNetwork
        } else null
        val lp = net?.let { cm.getLinkProperties(it) }
        val name = lp?.interfaceName
        if (name.isNullOrEmpty() || name.startsWith("tun")) {
            l.updateDefaultInterface("", -1, false, false)
            return
        }
        l.updateDefaultInterface(name, interfaceIndex(name), false, false)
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

    // ---------- platform DNS transport ----------
    //
    // sing-box's `local` DNS server is wrapped by libbox's
    // platformTransport, which delegates real lookups to
    // LocalDNSTransport. Returning null makes Go fall back to the
    // system resolver, which on Android resolves DNS server "localhost"
    // to [::1]:53 -> connection refused -> every domain query fails.
    // We resolve through the device's real DNS servers instead, the
    // same approach sing-box-for-android uses (LocalResolver.kt).

    private val dnsExecutor = java.util.concurrent.Executors.newCachedThreadPool()
    private val localDnsResolver = LocalDnsResolver()
    private val physicalNetworkLock = Any()
    private var physicalNetwork: android.net.Network? = null
    private var physicalNetworkCallback: android.net.ConnectivityManager.NetworkCallback? = null

    // Tracks the underlying (non-VPN) default network. A plain
    // registerDefaultNetworkCallback returns the tun interface itself
    // on Android P+, so pre-S we use requestNetwork like SFA does.
    private fun startPhysicalNetworkMonitor() {
        synchronized(physicalNetworkLock) {
            if (physicalNetworkCallback != null) return
        }
        val cm = connectivity()
        val request = android.net.NetworkRequest.Builder()
            .addCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(android.net.NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
            .build()
        val cb = object : android.net.ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: android.net.Network) {
                setPhysicalNetwork(network)
            }
            override fun onCapabilitiesChanged(
                network: android.net.Network,
                caps: android.net.NetworkCapabilities) {
                if (caps.hasCapability(
                        android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    caps.hasCapability(
                        android.net.NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)) {
                    setPhysicalNetwork(network)
                }
            }
            override fun onLost(network: android.net.Network) {
                synchronized(physicalNetworkLock) {
                    if (physicalNetwork == network) physicalNetwork = null
                }
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                cm.registerBestMatchingNetworkCallback(request, cb,
                    android.os.Handler(android.os.Looper.getMainLooper()))
            } else {
                cm.requestNetwork(request, cb)
            }
            synchronized(physicalNetworkLock) { physicalNetworkCallback = cb }
        } catch (e: Throwable) {
            Log.w(TAG, "physical network monitor failed", e)
            try {
                val active = cm.activeNetwork
                if (active != null) {
                    val name = cm.getLinkProperties(active)?.interfaceName
                    if (!name.isNullOrEmpty() && !name.startsWith("tun")) {
                        synchronized(physicalNetworkLock) {
                            physicalNetwork = active
                        }
                    }
                }
            } catch (e2: Throwable) {
                Log.w(TAG, "activeNetwork fallback failed", e2)
            }
        }
    }

    private fun setPhysicalNetwork(network: android.net.Network) {
        synchronized(physicalNetworkLock) { physicalNetwork = network }
    }

    private fun stopPhysicalNetworkMonitor() {
        val cb = synchronized(physicalNetworkLock) {
            physicalNetworkCallback.also {
                physicalNetworkCallback = null
                physicalNetwork = null
            }
        } ?: return
        try {
            connectivity().unregisterNetworkCallback(cb)
        } catch (e: Throwable) { /* already gone */ }
    }

    private fun currentPhysicalNetwork(): android.net.Network? {
        synchronized(physicalNetworkLock) {
            physicalNetwork?.let { return it }
        }
        return try {
            val cm = connectivity()
            val active = cm.activeNetwork ?: return null
            val name = cm.getLinkProperties(active)?.interfaceName
            if (name.isNullOrEmpty() || name.startsWith("tun")) null else active
        } catch (e: Throwable) {
            null
        }
    }

    private inner class LocalDnsResolver : LocalDNSTransport {
        override fun raw(): Boolean =
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

        override fun exchange(ctx: ExchangeContext, message: ByteArray) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                throw IllegalStateException("raw DNS exchange requires Android Q+")
            }
            val network = currentPhysicalNetwork()
                ?: throw IllegalStateException("missing default network")
            val signal = android.os.CancellationSignal()
            ctx.onCancel { signal.cancel() }
            val latch = java.util.concurrent.CountDownLatch(1)
            val failure = java.util.concurrent.atomic.AtomicReference<Throwable?>()
            val callback = object : android.net.DnsResolver.Callback<ByteArray> {
                override fun onAnswer(answer: ByteArray, rcode: Int) {
                    if (rcode == 0) {
                        ctx.rawSuccess(answer)
                    } else {
                        ctx.errorCode(rcode)
                    }
                    latch.countDown()
                }

                override fun onError(error: android.net.DnsResolver.DnsException) {
                    val cause = error.cause
                    if (cause is android.system.ErrnoException) {
                        ctx.errnoCode(cause.errno)
                    } else {
                        failure.set(error)
                    }
                    latch.countDown()
                }
            }
            android.net.DnsResolver.getInstance().rawQuery(
                network,
                message,
                android.net.DnsResolver.FLAG_NO_RETRY,
                dnsExecutor,
                signal,
                callback)
            if (!latch.await(DNS_TIMEOUT_SECONDS,
                    java.util.concurrent.TimeUnit.SECONDS)) {
                ctx.errnoCode(android.system.OsConstants.ETIMEDOUT)
                return
            }
            failure.get()?.let { throw it }
        }

        override fun lookup(ctx: ExchangeContext, network: String, domain: String) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                lookupWithDnsResolver(ctx, network, domain)
            } else {
                lookupWithNetworkApi(ctx, network, domain)
            }
        }

        // Android Q+ path (normally unused — raw() returns true there and
        // sing-box prefers exchange()). Kept for completeness.
        private fun lookupWithDnsResolver(
            ctx: ExchangeContext, network: String, domain: String) {
            val net = currentPhysicalNetwork()
                ?: throw IllegalStateException("missing default network")
            val signal = android.os.CancellationSignal()
            ctx.onCancel { signal.cancel() }
            val latch = java.util.concurrent.CountDownLatch(1)
            val failure = java.util.concurrent.atomic.AtomicReference<Throwable?>()
            val callback =
                object : android.net.DnsResolver.Callback<Collection<java.net.InetAddress>> {
                    override fun onAnswer(
                        answer: Collection<java.net.InetAddress>, rcode: Int) {
                        if (rcode == 0) {
                            ctx.success(answer.mapNotNull { it.hostAddress }
                                .joinToString("\n"))
                        } else {
                            ctx.errorCode(rcode)
                        }
                        latch.countDown()
                    }

                    override fun onError(
                        error: android.net.DnsResolver.DnsException) {
                        val cause = error.cause
                        if (cause is android.system.ErrnoException) {
                            ctx.errnoCode(cause.errno)
                        } else {
                            failure.set(error)
                        }
                        latch.countDown()
                    }
                }
            val resolver = android.net.DnsResolver.getInstance()
            val type = when {
                network.endsWith("4") -> android.net.DnsResolver.TYPE_A
                network.endsWith("6") -> android.net.DnsResolver.TYPE_AAAA
                else -> null
            }
            if (type != null) {
                resolver.query(net, domain, type,
                    android.net.DnsResolver.FLAG_NO_RETRY,
                    dnsExecutor, signal, callback)
            } else {
                resolver.query(net, domain,
                    android.net.DnsResolver.FLAG_NO_RETRY,
                    dnsExecutor, signal, callback)
            }
            if (!latch.await(DNS_TIMEOUT_SECONDS,
                    java.util.concurrent.TimeUnit.SECONDS)) {
                ctx.errnoCode(android.system.OsConstants.ETIMEDOUT)
                return
            }
            failure.get()?.let { throw it }
        }

        // Pre-Q path: Network.getAllByName (API 23+) binds the query to
        // the physical network's own DNS servers; below that we fall
        // back to the platform resolver.
        private fun lookupWithNetworkApi(
            ctx: ExchangeContext, network: String, domain: String) {
            val want4 = !network.endsWith("6")
            val want6 = !network.endsWith("4")
            val addresses = try {
                val net = currentPhysicalNetwork()
                val all = if (net != null &&
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    net.getAllByName(domain)
                } else {
                    java.net.InetAddress.getAllByName(domain)
                }
                all.filter { a ->
                    val is4 = a is java.net.Inet4Address
                    (is4 && want4) || (!is4 && want6)
                }
            } catch (e: java.net.UnknownHostException) {
                ctx.errorCode(DNS_RC_NXDOMAIN)
                return
            }
            ctx.success(addresses.joinToString("\n") {
                it.hostAddress ?: ""
            })
        }
    }

    override fun localDNSTransport(): LocalDNSTransport = localDnsResolver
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
            // sing-box engine logs → logcat (TAG HashVpnVpn) + log file
            // so a dead tunnel can be diagnosed without adb.
            messageList ?: return
            while (messageList.hasNext()) {
                val e = messageList.next()
                val line = "[sing-box L${e.level}] ${e.message}"
                Log.i(TAG, line)
                appendLog(line)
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
