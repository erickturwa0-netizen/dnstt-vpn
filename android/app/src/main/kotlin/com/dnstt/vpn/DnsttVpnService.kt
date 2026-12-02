package com.dnstt.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import java.io.FileInputStream
import java.io.PrintWriter
import java.io.StringWriter
import java.io.FileOutputStream
import java.net.InetAddress
import java.nio.ByteBuffer
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.net.Socket
import mobile.Mobile

class DnsttVpnService : VpnService() {

    companion object {
        const val TAG = "DnsttVpnService"
        const val NOTIFICATION_CHANNEL_ID = "dnstt_vpn_channel_v2"
        const val NOTIFICATION_ID = 1

        const val ACTION_CONNECT = "xyz.dnstt.app.CONNECT"
        const val ACTION_DISCONNECT = "xyz.dnstt.app.DISCONNECT"

        const val EXTRA_PROXY_HOST = "proxy_host"
        const val EXTRA_PROXY_PORT = "proxy_port"
        const val EXTRA_DNS_SERVER = "dns_server"
        const val EXTRA_TUNNEL_DOMAIN = "tunnel_domain"
        const val EXTRA_PUBLIC_KEY = "public_key"
        const val EXTRA_SSH_MODE = "ssh_mode"
        const val EXTRA_SOCKS_USERNAME = "socks_username"
        const val EXTRA_SOCKS_PASSWORD = "socks_password"
        const val EXTRA_TRANSPORT_TYPE = "transport_type"
        const val EXTRA_CONGESTION_CONTROL = "congestion_control"
        const val EXTRA_KEEP_ALIVE_INTERVAL = "keep_alive_interval"
        const val EXTRA_GSO = "gso"
        const val EXTRA_MTU = "mtu"
        const val EXTRA_VLESS_MODE = "vless_mode"
        const val EXTRA_VLESS_CONFIG = "vless_config"

        var isRunning = AtomicBoolean(false)
        var stateCallback: ((String) -> Unit)? = null
        @Volatile var trafficStatsProvider: (() -> LongArray?)? = null
    }

    private var vpnInterface: ParcelFileDescriptor? = null
    private var proxyHost: String = "127.0.0.1"
    private var proxyPort: Int = 1080
    private var dnsServer: String = "8.8.8.8"
    private var tunnelDomain: String = ""
    private var publicKey: String = ""
    private var isSshMode: Boolean = false
    private var isVlessMode: Boolean = false
    private var vlessConfigJson: String = ""
    @Volatile private var xrayProcess: Process? = null
    private var socksUsername: String? = null
    private var socksPassword: String? = null
    private var transportType: String = "dnstt"
    private var congestionControl: String = "dcubic"
    private var keepAliveInterval: Int = 400
    private var gso: Boolean = false
    private var vpnMtu: Int = 1500

    // Slipstream bridge for VPN mode
    private var slipstreamBridge: SlipstreamBridge? = null

    private var runningThread: Thread? = null
    private val shouldRun = AtomicBoolean(false)
    private val connectionInProgress = AtomicBoolean(false)
    private val tunTxPackets = AtomicLong(0)
    private val tunTxBytes = AtomicLong(0)
    private val tunRxPackets = AtomicLong(0)
    private val tunRxBytes = AtomicLong(0)

    // Wake lock to prevent CPU from sleeping
    private var wakeLock: PowerManager.WakeLock? = null

    private val tcpConnections = ConcurrentHashMap<String, TcpConnection>()
    private val udpConnections = ConcurrentHashMap<String, UdpConnection>()
    private val pendingUdpConnections: MutableSet<String> = Collections.synchronizedSet(HashSet())
    private val pendingUdpPackets = ConcurrentHashMap<String, ConcurrentLinkedQueue<ByteArray>>()

    // Track SYN packets being processed asynchronously to avoid duplicate handling
    private val pendingConnections: MutableSet<String> = Collections.synchronizedSet(HashSet())

    // Thread pool for async SYN processing (slipstream SOCKS5 handshake goes through tunnel)
    private var synExecutor = Executors.newFixedThreadPool(2)
    // Keep UDP association setup off the TCP SYN/CONNECT worker pool.
    private var udpExecutor = Executors.newFixedThreadPool(4)

    // Semaphore to limit concurrent SOCKS5 handshakes through the tunnel
    // DNS tunnels have very limited bandwidth - too many concurrent handshakes will stall the tunnel
    private val handshakeSemaphore = Semaphore(2)

    // Go-based dnstt client from gomobile library
    private var dnsttClient: mobile.DnsttClient? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return when (intent?.action) {
            ACTION_CONNECT -> {
                proxyHost = intent.getStringExtra(EXTRA_PROXY_HOST) ?: "127.0.0.1"
                proxyPort = intent.getIntExtra(EXTRA_PROXY_PORT, 1080)
                dnsServer = intent.getStringExtra(EXTRA_DNS_SERVER) ?: "8.8.8.8"
                tunnelDomain = intent.getStringExtra(EXTRA_TUNNEL_DOMAIN) ?: ""
                publicKey = intent.getStringExtra(EXTRA_PUBLIC_KEY) ?: ""
                isSshMode = intent.getBooleanExtra(EXTRA_SSH_MODE, false)
                isVlessMode = intent.getBooleanExtra(EXTRA_VLESS_MODE, false)
                vlessConfigJson = intent.getStringExtra(EXTRA_VLESS_CONFIG) ?: ""
                socksUsername = intent.getStringExtra(EXTRA_SOCKS_USERNAME)
                socksPassword = intent.getStringExtra(EXTRA_SOCKS_PASSWORD)
                transportType = intent.getStringExtra(EXTRA_TRANSPORT_TYPE) ?: "dnstt"
                congestionControl = intent.getStringExtra(EXTRA_CONGESTION_CONTROL) ?: "dcubic"
                keepAliveInterval = intent.getIntExtra(EXTRA_KEEP_ALIVE_INTERVAL, 400)
                gso = intent.getBooleanExtra(EXTRA_GSO, false)
                vpnMtu = intent.getIntExtra(EXTRA_MTU, 1500).coerceIn(576, 1500)
                // Ignore duplicate connect intents while a connection is already starting.
                if (isRunning.get() || !connectionInProgress.compareAndSet(false, true)) {
                    Log.w(TAG, "Duplicate CONNECT ignored; connection already active/in progress")
                    return START_NOT_STICKY
                }
                try {
                    Thread({ connect() }, "DnsttVpn-Connect").start()
                } catch (t: Throwable) {
                    connectionInProgress.set(false)
                    recordCrash("Unable to start VPN connection worker", t)
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                }
                START_NOT_STICKY
            }
            ACTION_DISCONNECT -> {
                disconnect()
                START_NOT_STICKY
            }
            else -> START_NOT_STICKY
        }
    }

    private fun startDnsttClient(): Boolean {
        if (tunnelDomain.isEmpty() || publicKey.isEmpty()) {
            Log.e(TAG, "Tunnel domain or public key not provided")
            return false
        }

        try {
            // Clean up any previous client
            stopDnsttClient()

            // Wait for port to be available
            if (isPortInUse(proxyPort)) {
                Log.w(TAG, "Port $proxyPort still in use, waiting...")
                waitForPortRelease(proxyPort)
                if (isPortInUse(proxyPort)) {
                    Log.e(TAG, "Port $proxyPort still in use after waiting")
                    return false
                }
            }

            Log.d(TAG, "Starting Go-based DNSTT client")
            Log.d(TAG, "DNS Server: $dnsServer, Domain: $tunnelDomain")
            Log.d(TAG, "Listen address: $proxyHost:$proxyPort")

            // Create the Go dnstt client
            val listenAddr = "$proxyHost:$proxyPort"
            dnsttClient = Mobile.newClient(dnsServer, tunnelDomain, publicKey, listenAddr)

            // Start the client (this may block while establishing connection)
            dnsttClient?.start()

            Log.d(TAG, "DNSTT client started successfully")

            // Small delay to ensure socket is fully listening
            Thread.sleep(100)

            // Verify it's running
            val running = dnsttClient?.isRunning ?: false
            Log.d(TAG, "DNSTT client running: $running")

            if (running) {
                // Try to verify SOCKS5 proxy is actually listening
                if (verifySocks5Listening()) {
                    Log.d(TAG, "SOCKS5 proxy verified listening on $proxyHost:$proxyPort")
                    return true
                } else {
                    Log.w(TAG, "SOCKS5 proxy not responding, but client reports running")
                    return true // Still return true, let connections try
                }
            }

            return running

        } catch (e: Exception) {
            Log.e(TAG, "Failed to start dnstt client", e)
            return false
        }
    }

    private fun verifySocks5Listening(): Boolean {
        return try {
            val socket = java.net.Socket()
            socket.connect(java.net.InetSocketAddress(proxyHost, proxyPort), 2000)
            socket.close()
            true
        } catch (e: Exception) {
            Log.w(TAG, "SOCKS5 verify failed: ${e.message}")
            false
        }
    }

    /**
     * Verifies the real upstream path, not merely that the local SOCKS5 port accepts TCP.
     * The app is excluded from VPN routing, so this test reaches the local proxy directly.
     */
    private fun verifyTunnelConnection(timeoutMs: Int = 30000): Boolean {
        return try {
            Log.d(TAG, "Checking SOCKS5 CONNECT to 1.1.1.1:80")
            java.net.Socket().use { socket ->
                socket.soTimeout = timeoutMs
                socket.tcpNoDelay = true
                socket.connect(java.net.InetSocketAddress(proxyHost, proxyPort), 10000)
                val input = socket.getInputStream()
                val output = socket.getOutputStream()

                output.write(byteArrayOf(0x05, 0x01, 0x00))
                output.flush()
                val greeting = readExactBytes(input, 2)
                    ?: throw java.io.IOException("SOCKS5 greeting response timed out")
                if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                    throw java.io.IOException("SOCKS5 no-auth method rejected")
                }

                // Use a literal IPv4 destination so this probe does not depend
                // on the SSH server's IPv6 resolver preference.
                val request = byteArrayOf(
                    0x05, 0x01, 0x00, 0x01,
                    1, 1, 1, 1, // Cloudflare HTTP endpoint
                    0x00, 0x50
                )
                output.write(request)
                output.flush()

                val reply = readExactBytes(input, 4)
                    ?: throw java.io.IOException("SOCKS5 CONNECT response missing")
                if (reply[0] != 0x05.toByte() || reply[1] != 0x00.toByte()) {
                    throw java.io.IOException("SOCKS5 CONNECT failed, reply=${reply[1].toInt() and 0xFF}")
                }
                when (reply[3].toInt() and 0xFF) {
                    0x01 -> if (readExactBytes(input, 6) == null) throw java.io.IOException("Short IPv4 SOCKS5 reply")
                    0x03 -> {
                        val length = input.read()
                        if (length < 0 || readExactBytes(input, length + 2) == null) {
                            throw java.io.IOException("Short domain SOCKS5 reply")
                        }
                    }
                    0x04 -> if (readExactBytes(input, 18) == null) throw java.io.IOException("Short IPv6 SOCKS5 reply")
                    else -> throw java.io.IOException("Unknown SOCKS5 reply address type")
                }

                output.write(
                    "GET /cdn-cgi/trace HTTP/1.1\r\nHost: one.one.one.one\r\nConnection: close\r\n\r\n"
                        .toByteArray(Charsets.US_ASCII)
                )
                output.flush()

                val response = ByteArray(1024)
                val count = input.read(response)
                if (count <= 0) throw java.io.IOException("No HTTP response through SOCKS5")
                val statusLine = String(response, 0, count, Charsets.US_ASCII)
                    .lineSequence().firstOrNull().orEmpty()
                val statusCode = statusLine.split(' ').getOrNull(1)?.toIntOrNull() ?: 0
                val passed = statusLine.startsWith("HTTP/") && statusCode in 200..399
                if (passed) {
                    Log.i(TAG, "End-to-end HTTP test passed: $statusLine")
                } else {
                    Log.e(TAG, "Unexpected HTTP response through SOCKS5: $statusLine")
                }
                passed
            }
        } catch (e: Exception) {
            Log.e(TAG, "End-to-end tunnel verification failed: ${e.message}", e)
            false
        }
    }

    private fun readExactBytes(input: java.io.InputStream, size: Int): ByteArray? {
        val bytes = ByteArray(size)
        var offset = 0
        while (offset < size) {
            val count = input.read(bytes, offset, size - offset)
            if (count < 0) return null
            if (count == 0) continue
            offset += count
        }
        return bytes
    }

    private fun stopDnsttClient() {
        dnsttClient?.let { client ->
            try {
                client.stop()
                Log.d(TAG, "DNSTT client stopped")
                // Wait for port to be released
                Thread.sleep(500)
            } catch (e: Exception) {
                Log.e(TAG, "Error stopping dnstt client", e)
            }
        }
        dnsttClient = null
    }

    private fun startSlipstreamClient(): Boolean {
        if (tunnelDomain.isEmpty()) {
            Log.e(TAG, "Tunnel domain not provided for slipstream")
            return false
        }

        if (!SlipstreamBridge.isAvailable()) {
            Log.e(TAG, "Slipstream library not available")
            return false
        }

        try {
            stopSlipstreamClient()

            if (isPortInUse(proxyPort)) {
                Log.w(TAG, "Port $proxyPort still in use, waiting...")
                waitForPortRelease(proxyPort)
                if (isPortInUse(proxyPort)) {
                    Log.e(TAG, "Port $proxyPort still in use after waiting")
                    return false
                }
            }

            Log.d(TAG, "Starting Slipstream client")
            Log.d(TAG, "DNS Server (resolver): $dnsServer, Domain: $tunnelDomain")
            Log.d(TAG, "Listen address: $proxyHost:$proxyPort")

            slipstreamBridge = SlipstreamBridge()
            val started = slipstreamBridge!!.startClient(
                domain = tunnelDomain,
                dnsServer = dnsServer,
                congestionControl = congestionControl,
                keepAliveInterval = keepAliveInterval,
                port = proxyPort,
                host = proxyHost,
                gso = gso
            )

            if (!started) {
                Log.e(TAG, "Slipstream client failed to start: ${slipstreamBridge?.lastError}")
                slipstreamBridge = null
                return false
            }

            Thread.sleep(100)

            if (verifySocks5Listening()) {
                Log.d(TAG, "Slipstream SOCKS5 proxy verified on $proxyHost:$proxyPort")
                return true
            } else {
                Log.w(TAG, "Slipstream SOCKS5 not responding, but bridge reports started")
                return true
            }

        } catch (e: Exception) {
            Log.e(TAG, "Failed to start slipstream client", e)
            return false
        }
    }

    private fun stopSlipstreamClient() {
        slipstreamBridge?.let { bridge ->
            try {
                bridge.stopClient()
                Log.d(TAG, "Slipstream client stopped")
                Thread.sleep(500)
            } catch (e: Exception) {
                Log.e(TAG, "Error stopping slipstream client", e)
            }
        }
        slipstreamBridge = null
    }

    private fun isPortInUse(port: Int): Boolean {
        return try {
            val socket = java.net.ServerSocket(port)
            socket.close()
            false
        } catch (e: Exception) {
            true
        }
    }

    private fun waitForPortRelease(port: Int, maxWaitMs: Int = 3000) {
        val startTime = System.currentTimeMillis()
        while (isPortInUse(port) && (System.currentTimeMillis() - startTime) < maxWaitMs) {
            Log.d(TAG, "Waiting for port $port to be released...")
            Thread.sleep(200)
        }
    }

    /**
     * Release any stale native forwarder and Android TUN descriptor before
     * rebuilding the interface on a reconnect attempt.
     */
    private fun closePreviousTunInterface() {
        shouldRun.set(false)
        trafficStatsProvider = null
        try {
            Mobile.stopTun2Socks()
        } catch (e: Throwable) {
            Log.w(TAG, "Could not stop previous gVisor TUN engine: ${e.message}")
        }
        runningThread?.interrupt()
        runningThread = null

        udpConnections.values.forEach { it.close() }
        udpConnections.clear()
        pendingUdpConnections.clear()
        pendingUdpPackets.clear()
        udpExecutor.shutdownNow()
        udpExecutor = Executors.newFixedThreadPool(4)

        val previousInterface = vpnInterface
        vpnInterface = null
        try {
            previousInterface?.close()
            if (previousInterface != null) {
                Log.i(TAG, "Previous TUN file descriptor closed before re-establish")
            }
        } catch (e: Exception) {
            Log.w(TAG, "Could not close previous TUN descriptor: ${e.message}")
        }
    }


    private fun startXrayCore(): Boolean {
        stopXrayCore()
        if (vlessConfigJson.isBlank()) throw IllegalStateException("Xray VLESS config is empty")
        val binary = java.io.File(applicationInfo.nativeLibraryDir, "libxray.so")
        if (!binary.exists()) {
            throw IllegalStateException("Xray ARM64 core is missing from the APK (libxray.so)")
        }
        if (!binary.canExecute()) binary.setExecutable(true, true)
        if (!binary.canExecute()) throw IllegalStateException("Xray core binary is not executable")
        val configFile = java.io.File(filesDir, "xray-vless-config.json")
        configFile.writeText(vlessConfigJson, Charsets.UTF_8)
        Log.i(TAG, "Starting Xray-core VLESS WS + TLS on local SOCKS5 127.0.0.1:1080")
        val process = ProcessBuilder(binary.absolutePath, "run", "-c", configFile.absolutePath)
            .redirectErrorStream(true)
            .start()
        xrayProcess = process
        Thread({
            try {
                process.inputStream.bufferedReader(Charsets.UTF_8).useLines { lines ->
                    lines.forEach { line -> Log.i(TAG, "Xray: $line") }
                }
            } catch (t: Throwable) {
                Log.w(TAG, "Xray log reader ended: ${t.message}")
            }
        }, "Xray-Log").apply { isDaemon = true; start() }

        val deadline = System.currentTimeMillis() + 15000
        while (System.currentTimeMillis() < deadline) {
            if (!process.isAlive) {
                throw IllegalStateException("Xray core exited during startup (code=${process.exitValue()})")
            }
            if (verifySocks5Listening()) {
                Log.i(TAG, "Xray SOCKS5 inbound is ready at 127.0.0.1:1080")
                stateCallback?.invoke("log:Xray core started; local SOCKS5 inbound ready")
                return true
            }
            Thread.sleep(250)
        }
        throw IllegalStateException("Xray core did not open SOCKS5 port 1080 within 15 seconds")
    }

    private fun stopXrayCore() {
        val process = xrayProcess
        xrayProcess = null
        if (process != null) {
            try { process.destroy() } catch (_: Throwable) {}
            try {
                if (!process.waitFor(1500, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                    process.destroyForcibly()
                }
            } catch (_: Throwable) {
                try { process.destroyForcibly() } catch (_: Throwable) {}
            }
            Log.i(TAG, "Xray core process stopped")
        }
    }

    private fun connect() {
        if (isRunning.get()) {
            Log.d(TAG, "VPN already running")
            connectionInProgress.set(false)
            return
        }

        try {
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                stateCallback?.invoke("connecting")
            }

            createNotificationChannel()
            startForeground(NOTIFICATION_ID, createNotification("connecting"))

            // Acquire wake lock to prevent CPU from sleeping
            acquireWakeLock()

            // Remove stale TUN state before assigning the fixed IPv4 address.
            closePreviousTunInterface()

            // Configure Android's IPv4 TUN interface for the Kotlin packet forwarder.
            Log.i(TAG, "TUN address inayotumika: 10.8.0.2/24")
            Log.i(TAG, "TUN default route: 0.0.0.0/0; MTU=$vpnMtu")
            val builder = Builder()
                .setSession(if (isVlessMode) "ETUZA VLESS VPN" else "ETUZA DNSTT VPN")
                .addAddress("10.8.0.2", 24)
                .addRoute("0.0.0.0", 0)
                .addDnsServer("8.8.8.8")
                .addDnsServer("1.1.1.1")
                .apply {
                    // Preserve a user-selected resolver when it differs from the defaults.
                    if (dnsServer != "8.8.8.8" && dnsServer != "1.1.1.1") {
                        try {
                            addDnsServer(dnsServer)
                        } catch (e: Exception) {
                            Log.w(TAG, "Skipping invalid custom DNS server '$dnsServer': ${e.message}")
                        }
                    }
                }
                .setMtu(vpnMtu)
                .setBlocking(true)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                builder.addDisallowedApplication(packageName)
            }

            Log.i(TAG, "Establishing Android VPN TUN interface...")
            vpnInterface = try {
                builder.establish()
            } catch (e: Exception) {
                Log.e(TAG, "Android VPN Builder could not establish TUN at 10.8.0.2/24: ${e.message}", e)
                throw e
            }

            if (vpnInterface == null) {
                Log.e(TAG, "Failed to establish VPN interface")
                android.os.Handler(android.os.Looper.getMainLooper()).post {
                    stateCallback?.invoke("error:VPN interface establishment failed")
                }
                releaseWakeLock()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return
            }
            Log.d(TAG, "VPN interface established, app is excluded from routing")

            // Wait for VPN routing to be fully active
            Thread.sleep(500)
            Log.d(TAG, "VPN routing settled")

            // Each profile type owns a separate upstream engine. VLESS starts Xray only;
            // DNSTT starts the existing DNSTT client; SSH profiles reuse their SSH SOCKS proxy.
            if (isVlessMode) {
                if (!startXrayCore()) throw IllegalStateException("Xray VLESS engine failed to start")
            } else if (!isSshMode) {
                if (transportType == "slipstream") {
                    Log.d(TAG, "Starting slipstream client")
                    if (!startSlipstreamClient()) {
                        Log.e(TAG, "Failed to start slipstream tunnel")
                        android.os.Handler(android.os.Looper.getMainLooper()).post {
                            stateCallback?.invoke("error:Slipstream client failed to start")
                        }
                        vpnInterface?.close()
                        vpnInterface = null
                        releaseWakeLock()
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopSelf()
                        return
                    }
                    Log.d(TAG, "slipstream tunnel started successfully")
                } else {
                    Log.d(TAG, "Starting dnstt client")
                    if (!startDnsttClient()) {
                        Log.e(TAG, "Failed to start dnstt-client tunnel")
                        android.os.Handler(android.os.Looper.getMainLooper()).post {
                            stateCallback?.invoke("error:DNSTT client failed to start")
                        }
                        vpnInterface?.close()
                        vpnInterface = null
                        releaseWakeLock()
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopSelf()
                        return
                    }
                    Log.d(TAG, "dnstt-client tunnel started successfully")
                }
            } else {
                Log.d(TAG, "SSH mode - using existing SOCKS5 proxy on port $proxyPort")
                if (!verifySocks5Listening()) {
                    throw IllegalStateException("SSH SOCKS5 proxy is not listening on $proxyHost:$proxyPort")
                }
                Log.d(TAG, "SSH SOCKS5 proxy verified on $proxyHost:$proxyPort")
            }

            // A listening SOCKS5 port is not proof of internet access. Test a real
            // outbound TCP/HTTP request before reporting the VPN as connected.
            Log.d(TAG, "Verifying end-to-end SOCKS5 internet connectivity...")
            val verifyTimeout = if (transportType == "slipstream") 30000 else 45000
            if (!verifyTunnelConnection(verifyTimeout)) {
                throw IllegalStateException("SOCKS5 is listening, but an outbound HTTP request through the tunnel failed")
            }
            Log.d(TAG, "End-to-end TCP proxy test passed")

            // Pure Kotlin TUN forwarding: TCP uses SOCKS5 CONNECT and all IPv4
            // UDP flows use RFC 1928 UDP ASSOCIATE through the SSH-backed proxy.
            val tun = vpnInterface ?: throw IllegalStateException("VPN TUN interface is not established")
            Log.i(TAG, "TUN established: 10.8.0.2 (Android VpnService)")
            try { stateCallback?.invoke("log:TUN established: 10.8.0.2 (Android VpnService)") } catch (_: Throwable) {}

            tunTxPackets.set(0)
            tunTxBytes.set(0)
            tunRxPackets.set(0)
            tunRxBytes.set(0)
            shouldRun.set(true)
            val tunFd = vpnInterface?.fd
                ?: throw IllegalStateException("Android TUN file descriptor is unavailable")
            val socksAddress = if (proxyHost.contains(":") && !proxyHost.startsWith("[")) {
                "[$proxyHost]:$proxyPort"
            } else {
                "$proxyHost:$proxyPort"
            }
            val nativeStarted = try {
                Mobile.startTun2Socks(
                    tunFd.toLong(),
                    vpnMtu.toLong(),
                    socksAddress,
                    socksUsername ?: "",
                    socksPassword ?: ""
                )
            } catch (e: Throwable) {
                Log.e(TAG, "gVisor TUN engine call failed", e)
                false
            }
            if (!nativeStarted) {
                val reason = try { Mobile.lastTun2SocksError() } catch (_: Throwable) { "unknown native error" }
                throw IllegalStateException("Native gVisor TUN engine failed: $reason")
            }

            isRunning.set(true)
            trafficStatsProvider = {
                longArrayOf(
                    0L, Mobile.tun2SocksTxBytes(),
                    0L, Mobile.tun2SocksRxBytes()
                )
            }
            runningThread = null

            updateNotification("connected")
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                stateCallback?.invoke("connected")
            }
            Log.i(TAG, "VPN connected using Android VpnService + native gVisor tun2socks (TCP/UDP via SOCKS5)")

        } catch (t: Throwable) {
            val errorDetail = t.message ?: t.javaClass.simpleName
            recordCrash("TUN/VPN connect failed", t)
            Log.e(TAG, "TUN failed: $errorDetail", t)
            shouldRun.set(false)
            isRunning.set(false)
            try { Mobile.stopTun2Socks() } catch (stopError: Throwable) {
                recordCrash("Native gVisor TUN engine stop failed", stopError)
            }
            if (isVlessMode) stopXrayCore()
            trafficStatsProvider = null
            try { vpnInterface?.close() } catch (cleanup: Throwable) {
                recordCrash("TUN descriptor close failed", cleanup)
            }
            vpnInterface = null
            releaseWakeLock()
            try { stopForeground(STOP_FOREGROUND_REMOVE) } catch (_: Throwable) {}
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                try { stateCallback?.invoke("error:TUN failed: $errorDetail") } catch (_: Throwable) {}
            }
            // Stop only this foreground service. Do not terminate the Flutter activity/process.
            stopSelf()
        } finally {
            connectionInProgress.set(false)
        }
    }

    private fun recordCrash(context: String, error: Throwable) {
        val trace = StringWriter()
        error.printStackTrace(PrintWriter(trace))
        val entry = "\n[${System.currentTimeMillis()}] $context: ${error.message}\n$trace\n"
        try {
            openFileOutput("dnstt-crash.log", Context.MODE_APPEND).bufferedWriter().use { it.write(entry) }
        } catch (writeError: Throwable) {
            Log.e(TAG, "Could not write crash log file", writeError)
        }
        try { stateCallback?.invoke("log:$context: ${error.javaClass.simpleName}: ${error.message}") } catch (_: Throwable) {}
    }

    private fun runVpnLoop() {
        var inputStream: FileInputStream? = null
        var outputStream: FileOutputStream? = null
        try {
            val vpnFd = vpnInterface?.fileDescriptor
                ?: throw IllegalStateException("TUN file descriptor is unavailable")
            inputStream = FileInputStream(vpnFd)
            outputStream = FileOutputStream(vpnFd)
            val input = inputStream ?: throw IllegalStateException("TUN input stream unavailable")
            val output = outputStream ?: throw IllegalStateException("TUN output stream unavailable")
            val packet = ByteBuffer.allocate(32767)
            var lastCleanup = System.currentTimeMillis()

            Log.i(TAG, "Kotlin TUN packet loop started")
            while (shouldRun.get()) {
                packet.clear()
                val length = input.channel.read(packet)
                if (length < 0) {
                    if (shouldRun.get()) throw java.io.IOException("TUN input reached end of stream")
                    break
                }
                if (length > 0) {
                    tunTxPackets.incrementAndGet()
                    tunTxBytes.addAndGet(length.toLong())
                    packet.flip()
                    val packetBytes = ByteArray(length)
                    packet.get(packetBytes)

                    val ipHeader = IPv4Header.parse(packetBytes)
                    if (ipHeader != null) {
                        when (ipHeader.protocol) {
                            6.toByte() -> processTcpPacket(ipHeader, output)
                            17.toByte() -> processUdpPacket(ipHeader, output)
                            1.toByte() -> Log.v(TAG, "ICMP packet ignored by SOCKS5 transport")
                        }
                    }
                } else {
                    Thread.sleep(1)
                }

                val now = System.currentTimeMillis()
                if (now - lastCleanup > 10000) {
                    lastCleanup = now
                    val closedKeys = tcpConnections.entries
                        .filter { it.value.state == TcpConnection.State.CLOSED }
                        .map { it.key }
                    for (key in closedKeys) tcpConnections.remove(key)
                    if (closedKeys.isNotEmpty()) {
                        Log.d(TAG, "Cleaned up ${closedKeys.size} closed TCP connections")
                    }

                    val now = System.currentTimeMillis()
                    val expiredUdp = udpConnections.entries
                        .filter { it.value.isExpired(now) }
                    for (entry in expiredUdp) {
                        if (udpConnections.remove(entry.key, entry.value)) {
                            entry.value.close()
                        }
                    }
                    if (expiredUdp.isNotEmpty()) {
                        Log.d(TAG, "Expired ${expiredUdp.size} idle UDP sessions after 90 seconds")
                    }
                }
            }
            Log.i(TAG, "Kotlin TUN packet loop stopped")
        } catch (t: Throwable) {
            if (shouldRun.get()) {
                val detail = t.message ?: t.javaClass.simpleName
                recordCrash("TUN packet loop failed", t)
                Log.e(TAG, "TUN failed: $detail", t)
                shouldRun.set(false)
                isRunning.set(false)
                trafficStatsProvider = null
                try { vpnInterface?.close() } catch (closeError: Throwable) {
                    recordCrash("TUN descriptor close after packet-loop failure", closeError)
                }
                vpnInterface = null
                releaseWakeLock()
                android.os.Handler(android.os.Looper.getMainLooper()).post {
                    try {
                        stateCallback?.invoke("error:TUN failed: $detail")
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopSelf()
                    } catch (_: Throwable) {}
                }
            }
        } finally {
            try { inputStream?.close() } catch (e: Exception) {
                Log.w(TAG, "TUN input stream close failed: ${e.message}")
            }
            try { outputStream?.close() } catch (e: Exception) {
                Log.w(TAG, "TUN output stream close failed: ${e.message}")
            }
        }
    }

    private fun processTcpPacket(ipHeader: IPv4Header, vpnOutput: FileOutputStream) {
        val tcpHeader = TCPHeader.parse(ipHeader.payload) ?: return
        val connectionId = "${ipHeader.sourceIp}:${tcpHeader.sourcePort}-${ipHeader.destinationIp}:${tcpHeader.destinationPort}"

        if (tcpHeader.isSYN && !tcpHeader.isACK) {
            // Skip if already being processed or already connected
            if (tcpConnections.containsKey(connectionId) || !pendingConnections.add(connectionId)) {
                return
            }

            val destHostAddress = ipHeader.destinationIp.hostAddress ?: run {
                pendingConnections.remove(connectionId)
                return
            }
            val clientSeqNum = tcpHeader.sequenceNumber

            // Capture connection parameters for async processing
            val srcIp = ipHeader.sourceIp
            val srcPort = tcpHeader.sourcePort
            val dstIp = ipHeader.destinationIp
            val dstPort = tcpHeader.destinationPort

            // Process SYN asynchronously to avoid blocking the VPN loop
            // Uses semaphore to limit concurrent SOCKS5 handshakes through the tunnel
            synExecutor.submit {
                try {
                    // Limit concurrent handshakes to avoid overwhelming the DNS tunnel
                    if (!handshakeSemaphore.tryAcquire(10, java.util.concurrent.TimeUnit.SECONDS)) {
                        Log.w(TAG, "Handshake queue full, dropping: $connectionId")
                        return@submit
                    }

                    try {
                        val socks5Client = Socks5Client(
                            proxyHost,
                            proxyPort,
                            destHostAddress,
                            dstPort,
                            socksUsername,
                            socksPassword
                        )

                        val tcpConnection = TcpConnection(
                            sourceIp = srcIp,
                            sourcePort = srcPort,
                            destIp = dstIp,
                            destPort = dstPort,
                            vpnOutput = vpnOutput,
                            socks5Client = socks5Client,
                            onPacketSent = { bytes ->
                                tunRxPackets.incrementAndGet()
                                tunRxBytes.addAndGet(bytes.toLong())
                            }
                        )

                        if (tcpConnection.handleSyn(clientSeqNum)) {
                            tcpConnections[connectionId] = tcpConnection
                            Log.d(TAG, "New TCP connection: $connectionId")
                        } else {
                            Log.e(TAG, "Failed to establish connection: $connectionId")
                        }
                    } finally {
                        handshakeSemaphore.release()
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "Error processing SYN for $connectionId", e)
                } finally {
                    pendingConnections.remove(connectionId)
                }
            }
        } else if (tcpHeader.isFIN) {
            tcpConnections[connectionId]?.handleFin(tcpHeader.sequenceNumber)
            tcpConnections.remove(connectionId)
        } else if (tcpHeader.isRST) {
            tcpConnections[connectionId]?.close()
            tcpConnections.remove(connectionId)
        } else if (tcpHeader.isACK) {
            // ACK packet (possibly with data)
            tcpConnections[connectionId]?.handleAck(
                tcpHeader.sequenceNumber,
                tcpHeader.acknowledgmentNumber,
                tcpHeader.payload
            )
        }
    }


    private fun processUdpPacket(ipHeader: IPv4Header, vpnOutput: FileOutputStream) {
        val udpHeader = UDPHeader.parse(ipHeader.payload) ?: return

        // This reader currently does not reassemble fragmented IPv4 datagrams.
        if (ipHeader.fragmentOffset != 0 || (ipHeader.flags and 0x01) != 0) {
            Log.w(TAG, "Fragmented IPv4 UDP packet cannot be forwarded without reassembly")
            return
        }

        val connectionId =
            "${ipHeader.sourceIp.hostAddress}:${udpHeader.sourcePort}-" +
                "${ipHeader.destinationIp.hostAddress}:${udpHeader.destinationPort}"

        val active = udpConnections[connectionId]
        if (active != null) {
            try {
                active.send(udpHeader.payload)
            } catch (e: Exception) {
                Log.w(TAG, "UDP flow send failed for $connectionId: ${e.message}")
                udpConnections.remove(connectionId, active)
                active.close()
            }
            return
        }

        // Queue early datagrams while the SOCKS5 UDP ASSOCIATE and remote SSH
        // UDP socket are being created, so the first burst is not silently lost.
        val queue = pendingUdpPackets.computeIfAbsent(connectionId) {
            ConcurrentLinkedQueue<ByteArray>()
        }
        if (queue.size >= 64) {
            queue.poll()
            Log.w(TAG, "UDP startup queue full for $connectionId; oldest datagram discarded")
        }
        queue.offer(udpHeader.payload.copyOf())

        if (!pendingUdpConnections.add(connectionId)) return

        try {
            udpExecutor.submit {
                var connection: UdpConnection? = null
                try {
                    val createdConnection = UdpConnection(
                        sourceIp = ipHeader.sourceIp,
                        sourcePort = udpHeader.sourcePort,
                        destinationIp = ipHeader.destinationIp,
                        destinationPort = udpHeader.destinationPort,
                        vpnOutput = vpnOutput,
                        proxyHost = proxyHost,
                        proxyPort = proxyPort,
                        onPacketSent = { bytes ->
                            tunRxPackets.incrementAndGet()
                            tunRxBytes.addAndGet(bytes.toLong())
                        },
                        onLog = { message ->
                            try { stateCallback?.invoke("log:$message") } catch (_: Throwable) {}
                        }
                    )
                    connection = createdConnection

                    if (!createdConnection.connect()) {
                        Log.e(TAG, "SOCKS5 UDP ASSOCIATE failed for $connectionId")
                        try {
                            stateCallback?.invoke("log:UDP ASSOCIATE failed for $connectionId")
                        } catch (_: Throwable) {}
                        createdConnection.close()
                    } else {
                        val previous = udpConnections.putIfAbsent(connectionId, createdConnection)
                        if (previous != null) {
                            createdConnection.close()
                        } else {
                            Log.i(TAG, "UDP session established: $connectionId (idle timeout 90s)")
                            while (shouldRun.get()) {
                                val queued = queue.poll() ?: break
                                createdConnection.send(queued)
                            }
                        }
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "UDP forwarding setup failed for $connectionId: ${e.message}", e)
                    try { stateCallback?.invoke("log:UDP forwarding failed: ${e.message}") } catch (_: Throwable) {}
                    connection?.let {
                        udpConnections.remove(connectionId, it)
                        it.close()
                    }
                } finally {
                    pendingUdpPackets.remove(connectionId)
                    pendingUdpConnections.remove(connectionId)
                }
            }
        } catch (e: Exception) {
            pendingUdpPackets.remove(connectionId)
            pendingUdpConnections.remove(connectionId)
            Log.e(TAG, "Could not schedule UDP forwarding for $connectionId: ${e.message}", e)
        }
    }

    private fun disconnect() {
        Log.d(TAG, "Disconnecting VPN")
        LanHttpProxy.stop()

        shouldRun.set(false)
        try {
            Mobile.stopTun2Socks()
        } catch (e: Throwable) {
            Log.w(TAG, "Native gVisor TUN engine stop failed: ${e.message}")
        }

        stateCallback?.invoke("disconnecting")

        runningThread?.interrupt()
        runningThread = null

        trafficStatsProvider = null

        // Cancel pending SYN processing
        pendingConnections.clear()
        synExecutor.shutdownNow()
        synExecutor = Executors.newFixedThreadPool(2)
        udpExecutor.shutdownNow()
        udpExecutor = Executors.newFixedThreadPool(4)

        tcpConnections.values.forEach { it.close() }
        tcpConnections.clear()

        udpConnections.values.forEach { it.close() }
        udpConnections.clear()
        pendingUdpConnections.clear()
        pendingUdpPackets.clear()

        try {
            vpnInterface?.close()
        } catch (e: Exception) {
            Log.e(TAG, "Error closing VPN interface", e)
        }
        vpnInterface = null

        // Stop exactly the selected upstream engine.
        if (isVlessMode) {
            stopXrayCore()
        } else if (!isSshMode) {
            if (transportType == "slipstream") {
                stopSlipstreamClient()
            } else {
                stopDnsttClient()
            }
        }

        // Release wake lock
        releaseWakeLock()

        isRunning.set(false)
        isSshMode = false
        isVlessMode = false
        vlessConfigJson = ""
        stateCallback?.invoke("disconnected")

        // Remove notification and stop service
        stopForeground(STOP_FOREGROUND_REMOVE)

        // Also explicitly cancel the notification
        val notificationManager = getSystemService(NotificationManager::class.java)
        notificationManager?.cancel(NOTIFICATION_ID)

        stopSelf()
        Log.d(TAG, "VPN disconnected and service stopped")
    }

    override fun onDestroy() {
        disconnect()
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                "DNSTT VPN Connection",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Shows when VPN is connected"
                setShowBadge(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                enableVibration(false)
                setSound(null, null)
            }

            val notificationManager = getSystemService(NotificationManager::class.java)
            notificationManager.createNotificationChannel(channel)
        }
    }

    private fun createNotification(state: String = "connecting"): Notification {
        // Intent to open the app when notification is clicked
        val openAppIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // Intent to disconnect VPN
        val disconnectIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, DnsttVpnService::class.java).apply {
                action = ACTION_DISCONNECT
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // Use correct protocol name based on transport type
        val protocolName = when { isVlessMode -> "VLESS / Xray"; transportType == "slipstream" -> "Slipstream"; else -> "DNSTT" }

        val (title, text, icon) = when (state) {
            "connecting" -> Triple(
                "$protocolName VPN Connecting...",
                "Preparing secure tunnel",
                android.R.drawable.ic_popup_sync
            )
            "connected" -> Triple(
                "$protocolName VPN Connected",
                "Secure tunnel is active",
                android.R.drawable.ic_lock_lock
            )
            "disconnecting" -> Triple(
                "$protocolName VPN Disconnecting...",
                "Closing tunnel",
                android.R.drawable.ic_popup_sync
            )
            else -> Triple(
                "$protocolName VPN",
                "Status: $state",
                android.R.drawable.ic_lock_lock
            )
        }

        val builder = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(icon)
            .setContentIntent(openAppIntent)
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setShowWhen(false)
            .setOnlyAlertOnce(true)
            .setAutoCancel(false)
            .setSilent(true)

        // Add disconnect action only when connected
        if (state == "connected") {
            builder.addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Disconnect",
                disconnectIntent
            )
        }

        return builder.build()
    }

    private fun updateNotification(state: String) {
        val notificationManager = getSystemService(NotificationManager::class.java)
        notificationManager.notify(NOTIFICATION_ID, createNotification(state))
    }

    private fun acquireWakeLock() {
        if (wakeLock == null) {
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "DnsttVpnService::WakeLock"
            )
        }
        wakeLock?.let {
            if (!it.isHeld) {
                it.acquire()
                Log.d(TAG, "Wake lock acquired")
            }
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let {
            if (it.isHeld) {
                it.release()
                Log.d(TAG, "Wake lock released")
            }
        }
        wakeLock = null
    }

    override fun onRevoke() {
        disconnect()
        super.onRevoke()
    }
}

data class IPv4Header(
    val version: Int,
    val ihl: Int,
    val totalLength: Int,
    val identification: Int,
    val flags: Int,
    val fragmentOffset: Int,
    val ttl: Int,
    val protocol: Byte,
    var headerChecksum: Int,
    val sourceIp: InetAddress,
    val destinationIp: InetAddress,
    val payload: ByteArray
) {
    companion object {
        fun parse(data: ByteArray): IPv4Header? {
            if (data.size < 20) return null
            val buffer = ByteBuffer.wrap(data)
            
            val versionAndIhl = buffer.get().toInt()
            val version = versionAndIhl shr 4
            val ihl = versionAndIhl and 0x0F
            if (ihl < 5) return null

            buffer.get() // DSCP & ECN
            val totalLength = buffer.short.toInt() and 0xFFFF
            val identification = buffer.short.toInt() and 0xFFFF
            val flagsAndFragment = buffer.short.toInt() and 0xFFFF
            val flags = flagsAndFragment shr 13
            val fragmentOffset = flagsAndFragment and 0x1FFF
            val ttl = buffer.get().toInt() and 0xFF
            val protocol = buffer.get()
            val headerChecksum = buffer.short.toInt() and 0xFFFF

            val sourceIpBytes = ByteArray(4)
            buffer.get(sourceIpBytes)
            val sourceIp = InetAddress.getByAddress(sourceIpBytes)

            val destIpBytes = ByteArray(4)
            buffer.get(destIpBytes)
            val destinationIp = InetAddress.getByAddress(destIpBytes)
            
            val payload = data.copyOfRange(ihl * 4, totalLength)

            return IPv4Header(
                version, ihl, totalLength, identification, flags,
                fragmentOffset, ttl, protocol, headerChecksum, sourceIp, destinationIp, payload
            )
        }
    }
    
    fun buildPacket(tcpHeader: TCPHeader): ByteArray {
         val ipHeaderBytes = toByteArray()
         val tcpHeaderBytes = tcpHeader.toByteArray(sourceIp, destinationIp)
         return ipHeaderBytes + tcpHeaderBytes
    }

    fun toByteArrayForUdp(): ByteArray {
        val ipHeaderSize = ihl * 4
        val buffer = ByteBuffer.allocate(ipHeaderSize)
        buffer.put(((version shl 4) or ihl).toByte())
        buffer.put(0) // DSCP & ECN
        buffer.putShort(totalLength.toShort())
        buffer.putShort(identification.toShort())
        buffer.putShort(((flags shl 13) or fragmentOffset).toShort())
        buffer.put(ttl.toByte())
        buffer.put(protocol)
        buffer.putShort(0) // Checksum placeholder
        buffer.put(sourceIp.address)
        buffer.put(destinationIp.address)

        // Calculate IP header checksum
        val array = buffer.array()
        val checksum = calculateChecksum(array, 0, ipHeaderSize)
        buffer.putShort(10, checksum.toShort())

        return array + payload
    }

    private fun toByteArray(): ByteArray {
        val buffer = ByteBuffer.allocate(ihl * 4)
        buffer.put(((version shl 4) or ihl).toByte())
        buffer.put(0) // DSCP & ECN
        buffer.putShort(totalLength.toShort())
        buffer.putShort(identification.toShort())
        buffer.putShort(((flags shl 13) or fragmentOffset).toShort())
        buffer.put(ttl.toByte())
        buffer.put(protocol)
        buffer.putShort(0) // Checksum placeholder

        buffer.put(sourceIp.address)
        buffer.put(destinationIp.address)

        // Calculate checksum
        val array = buffer.array()
        val checksum = calculateChecksum(array, 0, buffer.position())
        buffer.putShort(10, checksum.toShort())

        return array
    }
}

data class TCPHeader(
    val sourcePort: Int,
    val destinationPort: Int,
    val sequenceNumber: Long,
    val acknowledgmentNumber: Long,
    val dataOffset: Int,
    val flags: Int,
    val windowSize: Int,
    var checksum: Int,
    val urgentPointer: Int,
    val payload: ByteArray
) {
    companion object {
        const val FLAG_FIN = 1
        const val FLAG_SYN = 2
        const val FLAG_RST = 4
        const val FLAG_PSH = 8
        const val FLAG_ACK = 16
        const val FLAG_URG = 32

        fun parse(data: ByteArray): TCPHeader? {
            if (data.size < 20) return null
            val buffer = ByteBuffer.wrap(data)

            val sourcePort = buffer.short.toInt() and 0xFFFF
            val destinationPort = buffer.short.toInt() and 0xFFFF
            val sequenceNumber = buffer.int.toLong() and 0xFFFFFFFF
            val acknowledgmentNumber = buffer.int.toLong() and 0xFFFFFFFF
            val dataOffsetAndFlags = buffer.short.toInt() and 0xFFFF
            val dataOffset = (dataOffsetAndFlags shr 12) and 0xF
            val flags = dataOffsetAndFlags and 0x1FF
            val windowSize = buffer.short.toInt() and 0xFFFF
            val checksum = buffer.short.toInt() and 0xFFFF
            val urgentPointer = buffer.short.toInt() and 0xFFFF

            val payload = data.copyOfRange(dataOffset * 4, data.size)

            return TCPHeader(
                sourcePort, destinationPort, sequenceNumber, acknowledgmentNumber,
                dataOffset, flags, windowSize, checksum, urgentPointer, payload
            )
        }
    }
    
    val isFIN: Boolean get() = (flags and FLAG_FIN) != 0
    val isSYN: Boolean get() = (flags and FLAG_SYN) != 0
    val isRST: Boolean get() = (flags and FLAG_RST) != 0
    val isACK: Boolean get() = (flags and FLAG_ACK) != 0

    fun toByteArray(sourceIp: InetAddress, destIp: InetAddress): ByteArray {
        val tcpLength = (dataOffset * 4) + payload.size
        val buffer = ByteBuffer.allocate(tcpLength)

        buffer.putShort(sourcePort.toShort())
        buffer.putShort(destinationPort.toShort())
        buffer.putInt(sequenceNumber.toInt())
        buffer.putInt(acknowledgmentNumber.toInt())
        buffer.putShort(((dataOffset shl 12) or flags).toShort())
        buffer.putShort(windowSize.toShort())
        buffer.putShort(0) // Checksum placeholder
        buffer.putShort(urgentPointer.toShort())
        buffer.put(payload)

        // Calculate checksum
        val array = buffer.array()
        val pseudoHeader = createPseudoHeader(sourceIp, destIp, tcpLength)
        val checksum = calculateChecksum(pseudoHeader + array, 0, pseudoHeader.size + array.size)
        buffer.putShort(16, checksum.toShort())

        return array
    }
    
     private fun createPseudoHeader(sourceIp: InetAddress, destIp: InetAddress, tcpLength: Int): ByteArray {
        val buffer = ByteBuffer.allocate(12)
        buffer.put(sourceIp.address)
        buffer.put(destIp.address)
        buffer.put(0.toByte())
        buffer.put(6.toByte()) // Protocol TCP
        buffer.putShort(tcpLength.toShort())
        return buffer.array()
    }
}

fun calculateChecksum(data: ByteArray, offset: Int, length: Int): Int {
    var sum = 0
    var i = offset
    while (i < length - 1) {
        val word = ((data[i].toInt() and 0xFF) shl 8) or (data[i + 1].toInt() and 0xFF)
        sum += word
        i += 2
    }
    if (length % 2 != 0) {
        sum += (data[length - 1].toInt() and 0xFF) shl 8
    }
    while (sum shr 16 > 0) {
        sum = (sum and 0xFFFF) + (sum shr 16)
    }
    return sum.inv() and 0xFFFF
}

data class UDPHeader(
    val sourcePort: Int,
    val destinationPort: Int,
    val length: Int,
    var checksum: Int,
    val payload: ByteArray
) {
    companion object {
        fun parse(data: ByteArray): UDPHeader? {
            if (data.size < 8) return null
            val buffer = ByteBuffer.wrap(data)

            val sourcePort = buffer.short.toInt() and 0xFFFF
            val destinationPort = buffer.short.toInt() and 0xFFFF
            val length = buffer.short.toInt() and 0xFFFF
            val checksum = buffer.short.toInt() and 0xFFFF

            val payload = if (data.size > 8) data.copyOfRange(8, minOf(length, data.size)) else ByteArray(0)

            return UDPHeader(sourcePort, destinationPort, length, checksum, payload)
        }
    }

    fun toByteArray(sourceIp: InetAddress, destIp: InetAddress): ByteArray {
        val buffer = ByteBuffer.allocate(8 + payload.size)
        buffer.putShort(sourcePort.toShort())
        buffer.putShort(destinationPort.toShort())
        buffer.putShort((8 + payload.size).toShort())
        buffer.putShort(0) // Checksum placeholder
        buffer.put(payload)

        // Calculate UDP checksum with pseudo-header
        val array = buffer.array()
        val pseudoHeader = createUdpPseudoHeader(sourceIp, destIp, 8 + payload.size)
        val checksum = calculateChecksum(pseudoHeader + array, 0, pseudoHeader.size + array.size)
        buffer.putShort(6, checksum.toShort())

        return array
    }

    private fun createUdpPseudoHeader(sourceIp: InetAddress, destIp: InetAddress, udpLength: Int): ByteArray {
        val buffer = ByteBuffer.allocate(12)
        buffer.put(sourceIp.address)
        buffer.put(destIp.address)
        buffer.put(0.toByte())
        buffer.put(17.toByte()) // Protocol UDP
        buffer.putShort(udpLength.toShort())
        return buffer.array()
    }
}