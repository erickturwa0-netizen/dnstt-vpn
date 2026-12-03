package com.dnstt.vpn
import android.app.Activity
import android.app.DownloadManager
import android.net.Uri
import android.os.Environment
import android.content.Intent
import android.net.VpnService
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import mobile.Mobile
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val METHOD_CHANNEL = "com.dnstt.vpn/engine"
        private const val EVENT_CHANNEL = "vpn_status"
        private const val VPN_REQUEST_CODE = 1001
        @Volatile var eventSink: EventChannel.EventSink? = null
        @Volatile private var dnsttClient: mobile.DnsttClient? = null
        @Volatile private var sshClient: SshTunnelClient? = null
        private val engineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        private val startInProgress = AtomicBoolean(false)
        private const val DNS_CACHE_TTL_MS = 10 * 60 * 1000L
        private data class DnsTransportCacheEntry(val kind: String, val endpoint: String, val savedAt: Long)
        private val dnsTransportCache = mutableMapOf<String, DnsTransportCacheEntry>()
    }
    private var pendingPermissionResult: MethodChannel.Result? = null
    @Volatile private var activeConnectionArgs: Map<String, Any?>? = null
    @Volatile private var manuallyDisconnected = true
    @Volatile private var networkRecoveryPending = false
    @Volatile private var recoveryAttempt = 0
    @Volatile private var recoveryScheduled = false
    private var currentDefaultNetwork: Network? = null
    private var connectivityManager: ConnectivityManager? = null
    private val recoveryHandler = Handler(Looper.getMainLooper())
    private val maxRecoveryAttempts = 5
    @Volatile private var watchdogRunning = false
    @Volatile private var watchdogFailureCount = 0
    private val watchdogIntervalMs = 15_000L
    // Lazy initialization allows the Runnable to reschedule itself safely.
    private val watchdogRunnable: Runnable by lazy { object : Runnable {
        override fun run() {
            if (!watchdogRunning || manuallyDisconnected) return
            engineScope.launch {
                val healthy = try {
                    sshClient?.isConnected() == true &&
                        DnsttVpnService.isRunning.get() &&
                        fetchPublicIpThroughSocks().isNotBlank() &&
                        (testHttpsHostThroughSocks("chatgpt.com") ||
                         testHttpsHostThroughSocks("www.cloudflare.com"))
                } catch (_: Throwable) {
                    false
                }
                withContext(Dispatchers.Main) {
                    if (!watchdogRunning || manuallyDisconnected) return@withContext
                    if (healthy) {
                        if (watchdogFailureCount > 0) postEvent("log:Traffic watchdog: tunnel data path recovered")
                        watchdogFailureCount = 0
                    } else {
                        watchdogFailureCount += 1
                        postEvent("log:Traffic watchdog: end-to-end probe failed ($watchdogFailureCount/3)")
                        if (watchdogFailureCount >= 3) {
                            watchdogFailureCount = 0
                            postEvent("log:Traffic watchdog detected a persistent dead tunnel; starting recovery")
                            scheduleRecovery(1000L)
                        }
                    }
                    if (watchdogRunning && !manuallyDisconnected) {
                        recoveryHandler.postDelayed(watchdogRunnable, watchdogIntervalMs)
                    }
                }
            }
        }
    } }

    private fun startTunnelWatchdog() {
        watchdogRunning = true
        watchdogFailureCount = 0
        recoveryHandler.removeCallbacks(watchdogRunnable)
        recoveryHandler.postDelayed(watchdogRunnable, watchdogIntervalMs)
        postEvent("log:ETUZA Smart Stability Engine enabled; end-to-end SOCKS5 probe every 15 seconds; recovery after 3 consecutive failures")
    }

    private fun stopTunnelWatchdog() {
        watchdogRunning = false
        watchdogFailureCount = 0
        recoveryHandler.removeCallbacks(watchdogRunnable)
    }
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val previous = currentDefaultNetwork
            currentDefaultNetwork = network
            val networkSwitched = previous != null && previous != network
            if ((networkRecoveryPending || networkSwitched) && previous != network) {
                val caps = connectivityManager?.getNetworkCapabilities(network)
                if (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true) {
                    postEvent("log:Internet network is available and validated; starting tunnel recovery")
                    networkRecoveryPending = false
                    scheduleRecovery(1000L)
                } else {
                    postEvent("log:New network detected; waiting for Android internet validation")
                }
            }
        }
        override fun onLost(network: Network) {
            if (currentDefaultNetwork == network) {
                currentDefaultNetwork = null
                if (!manuallyDisconnected && activeConnectionArgs != null) {
                    networkRecoveryPending = true
                    postEvent("log:Active network lost; waiting for a replacement network")
                }
            }
        }
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            if (networkRecoveryPending && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                postEvent("log:Replacement network passed Android validation")
                networkRecoveryPending = false
                scheduleRecovery(500L)
            }
        }
    }
    private var pendingStartResult: MethodChannel.Result? = null
    private var pendingStartArgs: Map<String, Any?>? = null
    @Volatile private var continueStarting = true

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        registerNetworkRecoveryCallback()
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    val state = if (DnsttVpnService.isRunning.get() && sshClient?.isConnected() == true) {
                        "tunnel_started"
                    } else {
                        "disconnected"
                    }
                    events?.success(state)
                }
                override fun onCancel(arguments: Any?) { eventSink = null }
            })
        DnsttVpnService.stateCallback = { state ->
            val event = when {
                state.startsWith("log:") -> state
                state == "connected" -> "tunnel_started"
                state == "error" -> "tunnel_failed"
                state.startsWith("error:") -> "tunnel_failed:${state.removePrefix("error:")}"
                state == "disconnected" -> "disconnected"
                else -> null
            }
            if (event != null) postEvent(event)
            if (state == "connected") startTunnelWatchdog()
            if (state == "disconnecting" || state == "disconnected") stopTunnelWatchdog()

            // If end-to-end verification or tun2socks startup fails, release both
            // upstream clients so a retry does not collide with stale local ports.
            if (state == "error" || state.startsWith("error:")) {
                engineScope.launch {
                    try { sshClient?.disconnect() } catch (_: Exception) {}
                    sshClient = null
                    try { dnsttClient?.stop() } catch (_: Exception) {}
                    dnsttClient = null
                    if (!manuallyDisconnected && activeConnectionArgs != null) {
                        postEvent("log:VPN service reported a tunnel failure; scheduling automatic recovery")
                        val retryDelay = (1000L shl recoveryAttempt.coerceAtMost(4)).coerceAtMost(16000L)
                        scheduleRecovery(retryDelay)
                    }
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "get_hardware_id" -> {
                        result.success(android.provider.Settings.Secure.getString(contentResolver, android.provider.Settings.Secure.ANDROID_ID) ?: "unavailable")
                    }
                    "get_app_version" -> {
                        val info = packageManager.getPackageInfo(packageName, 0)
                        val code = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
                        result.success(mapOf("versionName" to info.versionName, "versionCode" to code))
                    }
                    "download_update" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrBlank() || !url.startsWith("https://")) {
                            result.error("INVALID_UPDATE_URL", "A valid HTTPS APK URL is required", null)
                        } else {
                            try {
                                val request = DownloadManager.Request(Uri.parse(url))
                                    .setTitle("ETUZA TUNNEL PLUS update")
                                    .setDescription("Downloading update. It can continue while the app is closed.")
                                    .setMimeType("application/vnd.android.package-archive")
                                    .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                                    .setAllowedOverMetered(true)
                                    .setAllowedOverRoaming(true)
                                    .setDestinationInExternalFilesDir(this, Environment.DIRECTORY_DOWNLOADS, "etuza-tunnel-plus-update.apk")
                                val manager = getSystemService(DOWNLOAD_SERVICE) as DownloadManager
                                result.success(manager.enqueue(request))
                            } catch (t: Throwable) {
                                result.error("UPDATE_DOWNLOAD_FAILED", t.message, null)
                            }
                        }
                    }
                    "prepare" -> {
                        val permissionIntent = VpnService.prepare(this)
                        if (permissionIntent == null) result.success(true)
                        else { pendingPermissionResult = result; startActivityForResult(permissionIntent, VPN_REQUEST_CODE) }
                    }
                    "start" -> {
                        @Suppress("UNCHECKED_CAST")
                        val args = call.arguments as? Map<String, Any?> ?: emptyMap()
                        val permissionIntent = VpnService.prepare(this)
                        activeConnectionArgs = args.toMap()
                        manuallyDisconnected = false
                        recoveryAttempt = 0
                        networkRecoveryPending = false
                        if (permissionIntent != null) {
                            pendingStartArgs = args
                            pendingStartResult = result
                            startActivityForResult(permissionIntent, VPN_REQUEST_CODE)
                        } else startSshVpn(args, result)
                    }
                    "stop" -> stopSshVpn(result)
                    "get_public_ip" -> {
                        engineScope.launch {
                            try {
                                val ip = fetchPublicIpThroughSocks()
                                withContext(Dispatchers.Main) { result.success(ip) }
                            } catch (t: Throwable) {
                                withContext(Dispatchers.Main) { result.success("") }
                            }
                        }
                    }
                    "get_stats" -> {
                        val stats = DnsttVpnService.trafficStatsProvider?.invoke()
                        if (stats == null || stats.size < 4) {
                            result.success(null)
                        } else {
                            result.success(
                                mapOf(
                                    "tx_packets" to stats[0],
                                    "tx_bytes" to stats[1],
                                    "rx_packets" to stats[2],
                                    "rx_bytes" to stats[3]
                                )
                            )
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }



    private fun readExactBytes(input: java.io.InputStream, size: Int): ByteArray? {
        val buffer = ByteArray(size)
        var offset = 0
        while (offset < size) {
            val count = input.read(buffer, offset, size - offset)
            if (count < 0) return null
            if (count == 0) continue
            offset += count
        }
        return buffer
    }

    private fun fetchPublicIpThroughSocks(): String {
        return java.net.Socket().use { socket ->
            socket.connect(java.net.InetSocketAddress("127.0.0.1", 1080), 5000)
            socket.soTimeout = 7000
            val input = socket.getInputStream()
            val output = socket.getOutputStream()
            output.write(byteArrayOf(0x05, 0x01, 0x00))
            output.flush()
            val greeting = readExactBytes(input, 2)
                ?: throw java.io.IOException("SOCKS5 IP probe greeting truncated")
            if (greeting.size != 2 || greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                throw java.io.IOException("SOCKS5 IP probe greeting failed")
            }
            val host = "api.ipify.org".toByteArray(Charsets.US_ASCII)
            output.write(byteArrayOf(0x05, 0x01, 0x00, 0x03, host.size.toByte()) + host + byteArrayOf(0x00, 0x50))
            output.flush()
            val reply = readExactBytes(input, 4)
                ?: throw java.io.IOException("SOCKS5 IP probe CONNECT reply truncated")
            if (reply.size != 4 || reply[1] != 0x00.toByte()) {
                throw java.io.IOException("SOCKS5 IP probe CONNECT failed")
            }
            val addressLength = when (reply[3].toInt() and 0xFF) {
                0x01 -> 4
                0x04 -> 16
                0x03 -> {
                    val n = input.read()
                    if (n < 0) throw java.io.IOException("SOCKS5 IP probe domain reply missing")
                    n
                }
                else -> throw java.io.IOException("SOCKS5 IP probe address type invalid")
            }
            val skip = addressLength + 2
            var remaining = skip
            while (remaining > 0) {
                val n = input.skip(remaining.toLong()).toInt()
                if (n <= 0) {
                    if (input.read() < 0) throw java.io.IOException("SOCKS5 IP probe reply truncated")
                    remaining--
                } else remaining -= n
            }
            output.write("GET / HTTP/1.1\r\nHost: api.ipify.org\r\nConnection: close\r\n\r\n".toByteArray(Charsets.US_ASCII))
            output.flush()
            val response = input.bufferedReader(Charsets.US_ASCII).readText()
            val body = response.substringAfter("\r\n\r\n", "").trim()
            if (body.matches(Regex("[0-9]{1,3}(\\.[0-9]{1,3}){3}"))) body else ""
        }
    }

    private fun testHttpsHostThroughSocks(host: String): Boolean {
        return try {
            val raw = java.net.Socket()
            raw.connect(java.net.InetSocketAddress("127.0.0.1", 1080), 5000)
            raw.soTimeout = 8000
            val input = raw.getInputStream()
            val output = raw.getOutputStream()
            output.write(byteArrayOf(0x05, 0x01, 0x00))
            output.flush()
            val greeting = readExactBytes(input, 2)
                ?: throw java.io.IOException("HTTPS probe SOCKS greeting missing")
            if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                throw java.io.IOException("HTTPS probe SOCKS greeting rejected")
            }
            val hostBytes = host.toByteArray(Charsets.US_ASCII)
            output.write(byteArrayOf(0x05, 0x01, 0x00, 0x03, hostBytes.size.toByte()) +
                hostBytes + byteArrayOf(0x01, 0xBB.toByte()))
            output.flush()
            val reply = readExactBytes(input, 4)
                ?: throw java.io.IOException("HTTPS probe SOCKS reply missing")
            if (reply[1] != 0x00.toByte()) throw java.io.IOException("SOCKS CONNECT to " + host + " failed")
            val addressLength = when (reply[3].toInt() and 0xFF) {
                0x01 -> 4
                0x04 -> 16
                0x03 -> {
                    val size = input.read()
                    if (size < 0) throw java.io.IOException("SOCKS domain reply missing")
                    size
                }
                else -> throw java.io.IOException("SOCKS address type invalid")
            }
            if (readExactBytes(input, addressLength + 2) == null) {
                throw java.io.IOException("SOCKS address reply truncated")
            }
            val sslFactory = javax.net.ssl.SSLSocketFactory.getDefault() as javax.net.ssl.SSLSocketFactory
            val ssl = sslFactory.createSocket(raw, host, 443, true) as javax.net.ssl.SSLSocket
            ssl.soTimeout = 8000
            ssl.startHandshake()
            ssl.outputStream.write(
                ("HEAD / HTTP/1.1\r\nHost: " + host + "\r\nConnection: close\r\n\r\n")
                    .toByteArray(Charsets.US_ASCII)
            )
            ssl.outputStream.flush()
            val status = ssl.inputStream.bufferedReader(Charsets.US_ASCII).readLine().orEmpty()
            val code = status.split(' ').getOrNull(1)?.toIntOrNull() ?: 0
            ssl.close()
            raw.close()
            val passed = status.startsWith("HTTP/") && code in 200..499
            postEvent("log:HTTPS compatibility probe " + host + ": " + if (passed) "passed (" + code + ")" else "failed")
            passed
        } catch (t: Throwable) {
            postEvent("log:HTTPS compatibility probe " + host + " failed: " + (t.message ?: t.javaClass.simpleName))
            false
        }
    }

    private fun currentNetworkFingerprint(): String {
        val manager = connectivityManager ?: getSystemService(CONNECTIVITY_SERVICE) as? ConnectivityManager
        val network = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) manager?.activeNetwork else null
        val caps = if (network != null) manager?.getNetworkCapabilities(network) else null
        if (caps == null) return "unknown"
        val kind = when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
            else -> "other"
        }
        // Coarse bandwidth buckets avoid retaining exact network details.
        val down = (caps.linkDownstreamBandwidthKbps / 5000).coerceIn(0, 100)
        val up = (caps.linkUpstreamBandwidthKbps / 1000).coerceIn(0, 100)
        val validated = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        return "$kind|down$down|up$up|validated$validated"
    }

    private fun postEvent(event: String) { Handler(Looper.getMainLooper()).post { eventSink?.success(event) } }
    private fun resolverHost(endpoint: String): String {
        val value = endpoint.trim()
        if (value.startsWith("https://", ignoreCase = true)) {
            return value.removePrefix("https://").removePrefix("HTTPS://").substringBefore('/')
        }
        if (value.startsWith("[")) return value.substringAfter("[").substringBefore("]")
        return if (value.count { it == ':' } == 1) value.substringBeforeLast(':') else value
    }

    private fun normalizeDnsEndpoint(endpoint: String, dnsTransport: String = "udp"): String {
        val value = endpoint.trim()
        val securePort = dnsTransport in setOf("dot", "doq", "doq-v2", "dtls")
        val defaultPort = if (securePort) 853 else 53
        if (value.isEmpty()) return when (dnsTransport) {
            "dot" -> "8.8.8.8:853"
            "doh" -> "https://dns.google/dns-query"
            "doh3" -> "https://cloudflare-dns.com/dns-query"
            "doq" -> "dns.adguard-dns.com:853"
            "doq-v2" -> "dns.adguard-dns.com:853"
            "dtls" -> "dns.google:853"
            "tcp-fast-open" -> "8.8.8.8:53"
            "smart" -> "8.8.8.8:53"
            else -> "8.8.8.8:53"
        }
        if ((dnsTransport == "doh" || dnsTransport == "doh3") && value.contains("://")) return value
        if (value.startsWith("[")) {
            val close = value.indexOf(']')
            if (close >= 0 && value.substring(close + 1).startsWith(":")) {
                if (dnsTransport == "doq" && value.substring(close + 2) == "53") {
                    return value.substring(0, close + 1) + ":853"
                }
                return value
            }
            return "$value:$defaultPort"
        }
        return when (value.count { it == ':' }) {
            0 -> "$value:$defaultPort"
            1 -> if (dnsTransport == "doq" && value.substringAfterLast(':') == "53") {
                value.substringBeforeLast(':') + ":853"
            } else value
            else -> "[$value]:$defaultPort"
        }
    }

    private fun parseLocalEndpoint(
        endpoint: String,
        defaultHost: String,
        defaultPort: Int
    ): Pair<String, Int> {
        val value = endpoint.trim()
        val host: String
        val port: Int
        if (value.startsWith("[")) {
            val close = value.indexOf(']')
            if (close <= 1) throw IllegalArgumentException("Invalid local endpoint: $endpoint")
            host = value.substring(1, close)
            val suffix = value.substring(close + 1)
            port = if (suffix.startsWith(":")) suffix.substring(1).toInt() else defaultPort
        } else if (value.count { it == ':' } == 1) {
            host = value.substringBeforeLast(':')
            port = value.substringAfterLast(':').toInt()
        } else {
            host = if (value.isBlank()) defaultHost else value
            port = defaultPort
        }
        if (host.isBlank() || port !in 1..65535) {
            throw IllegalArgumentException("Invalid local endpoint: $endpoint")
        }
        return host to port
    }

    /**
     * Try the selected DNS transport first, then automatically fail over across
     * the transports implemented by the Go engine.
     */
    private fun startDnsttWithRetries(
        primaryEndpoint: String, domain: String, publicKey: String, listenAddress: String,
        authoritativeMode: Boolean, autoTune: Boolean, dnsQuerySize: String, dnsTransport: String,
        resolverFailover: Boolean
    ): Pair<mobile.DnsttClient, String> {
        val selected = dnsTransport.lowercase().ifBlank { "udp" }
        val smartMode = selected == "smart"
        val supported = listOf("udp", "tcp", "tcp-fast-open", "dot", "doh", "doq", "doq-v2", "dtls", "doh3")
        require(smartMode || selected in supported) { "Unsupported DNS transport: $selected" }
        val preferred = if (smartMode) "udp" else selected
        if (smartMode) postEvent("log:Smart DNS: checking available transports and selecting a working route")
        val resolverPool = mapOf(
            "udp" to listOf(
                "8.8.8.8:53", "169.255.187.57:53", "1.1.1.1:53", "1.0.0.1:53",
                "8.8.4.4:53", "9.9.9.9:53", "208.67.222.222:53", "208.67.220.220:53",
                "149.112.112.112:53", "94.140.14.14:53", "94.140.15.15:53",
                "76.76.2.0:53", "76.76.10.0:53", "45.90.28.0:53", "45.90.30.0:53",
                "185.228.168.9:53", "185.228.169.9:53", "64.6.64.6:53",
                "64.6.65.6:53", "77.88.8.8:53"
            ),
            "tcp" to listOf("1.1.1.1:53", "8.8.8.8:53", "9.9.9.9:53", "208.67.222.222:53"),
            "tcp-fast-open" to listOf("1.1.1.1:53", "8.8.8.8:53", "9.9.9.9:53"),
            "dot" to listOf("1.1.1.1:853", "dns.google:853", "dns.quad9.net:853", "dns.adguard-dns.com:853"),
            "doh" to listOf("https://cloudflare-dns.com/dns-query", "https://dns.google/dns-query", "https://dns.quad9.net/dns-query", "https://dns.adguard-dns.com/dns-query"),
            "doq" to listOf("dns.adguard-dns.com:853", "dns.google:853", "dns.quad9.net:853"),
            "doq-v2" to listOf("dns.adguard-dns.com:853", "dns.google:853", "dns.quad9.net:853"),
            "dtls" to listOf("dns.google:853", "dns.adguard-dns.com:853", "dns.quad9.net:853"),
            "doh3" to listOf("https://cloudflare-dns.com/dns-query", "https://dns.google/dns-query")
        )
        val resolverFallbackLimit = 5
        // Keep a separate learned transport for each network class. This avoids
        // reusing a Wi-Fi winner on mobile data (or vice versa), without storing
        // SSIDs, carrier identifiers, or other personally identifying network data.
        val networkClass = currentNetworkFingerprint()
        val cacheKey = "$primaryEndpoint|$domain|$networkClass"
        val remembered = synchronized(dnsTransportCache) {
            dnsTransportCache[cacheKey]?.takeIf { System.currentTimeMillis() - it.savedAt < DNS_CACHE_TTL_MS }
        }
        val order = (listOfNotNull(remembered?.kind, preferred) + supported)
            .distinct().filter { it in supported }
        if (remembered != null) postEvent("log:DNS smart cache: trying recently successful " + remembered.kind.uppercase() + " first")
        var lastError: Throwable? = null
        var attempt = 0
        for (kind in order) {
            if (!continueStarting || !startInProgress.get()) throw java.util.concurrent.CancellationException("Connection cancelled by user")
            val primary = if (kind == preferred) {
                normalizeDnsEndpoint(primaryEndpoint, kind)
            } else {
                resolverPool[kind]?.firstOrNull() ?: normalizeDnsEndpoint(primaryEndpoint, kind)
            }
            val pool = if (resolverFailover) resolverPool[kind].orEmpty() else emptyList()
            val endpoints = (listOfNotNull(if (remembered?.kind == kind) remembered.endpoint else null, primary) + pool)
                .distinct().take(if (resolverFailover) resolverFallbackLimit + 2 else 1)
            for (endpoint in endpoints) {
                if (attempt >= 12) break
                if (!continueStarting || !startInProgress.get()) throw java.util.concurrent.CancellationException("Connection cancelled by user")
                attempt += 1
                var candidate: mobile.DnsttClient? = null
                val startedAt = System.nanoTime()
                try {
                    postEvent("log:Smart DNS failover " + attempt + ": " + kind.uppercase() + " via " + endpoint)
                    val configuredClient = Mobile.newClientWithTransport(endpoint, domain, publicKey, listenAddress, kind)
                    candidate = configuredClient
                    configuredClient.setAuthoritativeMode(authoritativeMode)
                    // Smart Speed Engine uses the Go engine's live resolver-capacity probe; resolver retries are bounded for fast fallback.
                    // and a conservative MTU when the network blocks larger DNS questions.
                    configuredClient.setAutoTune(autoTune)
                    val queryPercent = when (dnsQuerySize.lowercase()) { "100" -> 100; "80" -> 80; "60" -> 60; "50" -> 50; else -> 0 }
                    configuredClient.setQuerySize(queryPercent.toLong())
                    postEvent("log:Smart Speed Engine: autoTune=" + autoTune + ", querySize=" + dnsQuerySize)
                    candidate.start()
                    if (candidate.isRunning != true) throw IllegalStateException("DNSTT client did not enter running state")
                    val handshakeMs = (System.nanoTime() - startedAt) / 1_000_000L
                    synchronized(dnsTransportCache) {
                        dnsTransportCache[cacheKey] = DnsTransportCacheEntry(kind, endpoint, System.currentTimeMillis())
                    }
                    postEvent("log:Smart Speed Engine selected " + kind.uppercase() + " / " + endpoint + " (handshake " + handshakeMs + " ms)")
                    postEvent("log:Smart DNS Resolver Failover: saved last-known-good resolver for 10 minutes")
                    return Pair(candidate, endpoint)
                } catch (t: Throwable) {
                    lastError = t
                    try { candidate?.stop() } catch (_: Throwable) {}
                    postEvent("log:" + kind.uppercase() + " resolver " + endpoint + " failed: " + (t.message ?: t.javaClass.simpleName))
                    if (resolverFailover) Thread.sleep(150)
                }
            }
        }
        postEvent("log:Smart DNS failover stopped after " + attempt + " bounded attempts")
        throw IllegalStateException("Smart DNS failover exhausted supported transports/resolvers: " + (lastError?.message ?: "no response"), lastError)
    }

    private fun startSshVpn(args: Map<String, Any?>, result: MethodChannel.Result) {
        val publicKey = args["pubkey"] as? String ?: ""
        val domain = args["domain"] as? String ?: ""
        val dnsEndpoint = args["nameserver"] as? String ?: "8.8.8.8:53"
        val sshUser = args["ssh_user"] as? String ?: ""
        val sshPass = args["ssh_pass"] as? String ?: ""
        val dnsttLocal = args["dnstt_local"] as? String ?: "127.0.0.1:2222"
        val socksLocal = args["socks_local"] as? String ?: "127.0.0.1:1080"
        val dnsTransport = (args["transport"] as? String ?: "udp").lowercase()
        val authoritativeMode = args["authoritative_mode"] as? Boolean ?: true
        val autoTune = args["auto_tune"] as? Boolean ?: true
        val resolverFailover = args["resolver_failover"] as? Boolean ?: true
        val dnsQuerySize = args["dns_query_size"] as? String ?: "Full"
        if (publicKey.isBlank() || domain.isBlank() || sshUser.isBlank() || sshPass.isBlank()) {
            postEvent("tunnel_failed")
            result.error("INVALID_CONFIG", "DNSTT domain, public key, SSH username and password are required.", null)
            return
        }
        if (sshClient?.isConnected() == true && DnsttVpnService.isRunning.get()) { result.success(true); return }
        if (!startInProgress.compareAndSet(false, true)) {
            postEvent("log:Connect request ignored; another connection is already starting")
            result.error("CONNECTION_IN_PROGRESS", "Connection is already starting", null)
            return
        }
        continueStarting = true
        engineScope.launch {
            var dnsttStarted = false
            try {
                val (dnsttHost, dnsttPort) = parseLocalEndpoint(dnsttLocal, "127.0.0.1", 2222)
                val (socksHost, socksPort) = parseLocalEndpoint(socksLocal, "127.0.0.1", 1080)
                val dnsttListenAddress = "$dnsttHost:$dnsttPort"
                postEvent("dnstt_started")
                val (client, activeDnsEndpoint) = startDnsttWithRetries(
                    dnsEndpoint, domain, publicKey, dnsttListenAddress,
                    authoritativeMode, autoTune, dnsQuerySize, dnsTransport, resolverFailover
                )
                dnsttClient = client
                dnsttStarted = true
                val ssh = SshTunnelClient(dnsttHost, dnsttPort, socksHost, socksPort) { message -> postEvent("log:$message") }
                sshClient = ssh
                if (!ssh.connect(username = sshUser, password = sshPass)) {
                    throw IllegalStateException(ssh.lastError ?: "SSH login failed")
                }
                postEvent("ssh_connected")
                val serviceIntent = Intent(this@MainActivity, DnsttVpnService::class.java).apply {
                    action = DnsttVpnService.ACTION_CONNECT
                    putExtra(DnsttVpnService.EXTRA_PROXY_HOST, socksHost)
                    putExtra(DnsttVpnService.EXTRA_PROXY_PORT, socksPort)
                    putExtra(DnsttVpnService.EXTRA_DNS_SERVER, resolverHost(activeDnsEndpoint))
                    putExtra(DnsttVpnService.EXTRA_TUNNEL_DOMAIN, domain)
                    putExtra(DnsttVpnService.EXTRA_PUBLIC_KEY, publicKey)
                    putExtra(DnsttVpnService.EXTRA_SSH_MODE, true)
                    val network = connectivityManager?.activeNetwork
                    val caps = if (network != null) connectivityManager?.getNetworkCapabilities(network) else null
                    val smartMtu = if (autoTune) {
                        when {
                            caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true -> 1280
                            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true -> 1320
                            caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true -> 1400
                            else -> 1280
                        }
                    } else {
                        ((args["mtu"] as? Number)?.toInt() ?: 1280).coerceIn(576, 1500)
                    }
                    postEvent("log:Smart MTU selected " + smartMtu + " for " + (if (autoTune) "current network" else "manual profile"))
                    putExtra(DnsttVpnService.EXTRA_MTU, smartMtu)
                }
                withContext(Dispatchers.Main) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
                    result.success(true)
                }
            } catch (t: Throwable) {
                try { sshClient?.disconnect() } catch (_: Throwable) {}
                sshClient = null
                try { dnsttClient?.stop() } catch (_: Throwable) {}
                dnsttClient = null
                val failureMessage = t.message ?: t.javaClass.simpleName
                postEvent("log:Connection worker caught ${t.javaClass.simpleName}: $failureMessage")
                postEvent(if (dnsttStarted) "ssh_failed" else "dnstt_failed")
                postEvent("tunnel_failed:$failureMessage")
                withContext(Dispatchers.Main) {
                    result.error("TUNNEL_START_FAILED", failureMessage, null)
                }
            } finally {
                startInProgress.set(false)
            }
        }
    }

    private fun stopSshVpn(result: MethodChannel.Result) {
        manuallyDisconnected = true
        stopTunnelWatchdog()
        activeConnectionArgs = null
        networkRecoveryPending = false
        recoveryAttempt = 0
        recoveryHandler.removeCallbacksAndMessages(null)
        recoveryScheduled = false
        continueStarting = false
        engineScope.launch {
            try {
                withContext(Dispatchers.Main) {
                    val intent = Intent(this@MainActivity, DnsttVpnService::class.java).apply { action = DnsttVpnService.ACTION_DISCONNECT }
                    startService(intent)
                }
            } catch (_: Exception) {}
            try { sshClient?.disconnect() } catch (_: Exception) {}
            sshClient = null
            try { dnsttClient?.stop() } catch (_: Exception) {}
            dnsttClient = null
            postEvent("disconnected")
            withContext(Dispatchers.Main) { result.success(true) }
        }
    }

    private fun registerNetworkRecoveryCallback() {
        try {
            connectivityManager = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
            currentDefaultNetwork = connectivityManager?.activeNetwork
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                connectivityManager?.registerDefaultNetworkCallback(networkCallback)
                postEvent("log:Network recovery monitor registered")
            } else {
                postEvent("log:Automatic network-switch monitoring requires Android 7.0 or newer")
            }
        } catch (t: Throwable) {
            postEvent("log:Could not register network recovery monitor: ${t.message}")
        }
    }

    private fun scheduleRecovery(delayMs: Long) {
        if (manuallyDisconnected || activeConnectionArgs == null || recoveryScheduled) return
        if (recoveryAttempt >= maxRecoveryAttempts) {
            postEvent("log:Automatic recovery stopped after $maxRecoveryAttempts attempts; tap Connect to retry")
            return
        }
        recoveryScheduled = true
        recoveryHandler.postDelayed({
            recoveryScheduled = false
            if (manuallyDisconnected) return@postDelayed
            val args = activeConnectionArgs ?: return@postDelayed
            val cm = connectivityManager
            val network = cm?.activeNetwork
            val caps = if (network != null) cm.getNetworkCapabilities(network) else null
            if (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) != true) {
                networkRecoveryPending = true
                postEvent("log:Recovery paused: Android has not validated an internet connection")
                return@postDelayed
            }
            recoveryAttempt += 1
            val attempt = recoveryAttempt
            postEvent("log:Connection recovery attempt $attempt/$maxRecoveryAttempts")
            engineScope.launch {
                try {
                    continueStarting = false
                    try { sshClient?.disconnect() } catch (_: Throwable) {}
                    sshClient = null
                    try { dnsttClient?.stop() } catch (_: Throwable) {}
                    dnsttClient = null
                    withContext(Dispatchers.Main) {
                        val stopIntent = Intent(this@MainActivity, DnsttVpnService::class.java).apply {
                            action = DnsttVpnService.ACTION_DISCONNECT
                        }
                        startService(stopIntent)
                    }
                    Thread.sleep(700L)
                    if (manuallyDisconnected || activeConnectionArgs == null) return@launch
                    continueStarting = true
                    startSshVpn(args, object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            recoveryAttempt = 0
                            postEvent("log:Connection recovered successfully")
                        }
                        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                            postEvent("log:Recovery attempt $attempt failed: ${errorMessage ?: errorCode}")
                            if (!manuallyDisconnected) {
                                val backoff = (1000L shl (attempt - 1).coerceAtMost(4)).coerceAtMost(16000L)
                                scheduleRecovery(backoff)
                            }
                        }
                        override fun notImplemented() {
                            postEvent("log:Recovery attempt failed: start method is unavailable")
                        }
                    })
                } catch (t: Throwable) {
                    postEvent("log:Recovery attempt $attempt exception: ${t.message}")
                    if (!manuallyDisconnected) {
                        val backoff = (1000L shl (attempt - 1).coerceAtMost(4)).coerceAtMost(16000L)
                        scheduleRecovery(backoff)
                    }
                }
            }
        }, delayMs)
    }

    override fun onDestroy() {
        try { connectivityManager?.unregisterNetworkCallback(networkCallback) } catch (_: Throwable) {}
        stopTunnelWatchdog()
        recoveryHandler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != VPN_REQUEST_CODE) return
        val granted = resultCode == Activity.RESULT_OK
        val args = pendingStartArgs
        val startResult = pendingStartResult
        pendingStartArgs = null
        pendingStartResult = null
        if (args != null) {
            if (granted && startResult != null) startSshVpn(args, startResult)
            else { postEvent("tunnel_failed"); startResult?.success(false) }
        } else {
            pendingPermissionResult?.success(granted)
            pendingPermissionResult = null
        }
    }
}
