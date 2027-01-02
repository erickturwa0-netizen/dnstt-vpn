package com.dnstt.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import java.net.Inet4Address
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.Executors
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import org.json.JSONObject
import java.net.ServerSocket
import java.net.Socket
import com.jcraft.jsch.ChannelDirectTCPIP
import com.jcraft.jsch.JSch
import com.jcraft.jsch.UserInfo
import com.jcraft.jsch.UIKeyboardInteractive
import java.util.Properties
import java.nio.ByteBuffer

class DnsttVpnService : VpnService() {

    companion object {
        const val TAG = "DnsttVpnService"
        const val NOTIFICATION_CHANNEL_ID = "dnstt_vpn_channel_v2"
        const val NOTIFICATION_ID = 1
        const val ACCESS_CODE_ENTRY_WINDOW_MS = 90_000L
        const val SUPABASE_USAGE_ENDPOINT = "https://vfdiuratrukfsubwldaq.supabase.co/functions/v1/usage-event"
        const val SUPABASE_USAGE_PUBLISHABLE_KEY = "sb_publishable_t_cOZ0Z0Z9QlIRQF-2YaLA_xJvLHxc8"

        const val ACTION_START = "com.dnstt.vpn.START"
        const val ACTION_STOP = "com.dnstt.vpn.STOP"


        var isRunning = AtomicBoolean(false)
        @Volatile var currentState: String = "disconnected"
        @Volatile var activeServerProfileId: String? = null
        @Volatile var currentAccessSessionId: String? = null
        var stateCallback: ((String) -> Unit)? = null
        private val usageExecutor = Executors.newSingleThreadExecutor { task ->
            Thread(task, "EtuzaUsageReporter").apply { isDaemon = true }
        }

        fun getUsageDeviceId(context: Context): String {
            val preferences = context.applicationContext.getSharedPreferences("etuza_usage", Context.MODE_PRIVATE)
            return preferences.getString("device_id", null)?.takeIf { it.length >= 16 } ?: UUID.randomUUID()
                .toString().replace("-", "")
                .also { preferences.edit().putString("device_id", it).apply() }
        }

        fun getAccessDeviceId(context: Context): String {
            val androidId = android.provider.Settings.Secure.getString(
                context.contentResolver,
                android.provider.Settings.Secure.ANDROID_ID
            )?.trim()
            return androidId?.takeIf { it.isNotEmpty() && it != "9774d56d682e549c" }
                ?: getUsageDeviceId(context)
        }
    }

    private var vpnInterface: ParcelFileDescriptor? = null
    private val rustTunEngine = RustTunEngine()
    private var proxyHost: String = "127.0.0.1"
    private var proxyPort: Int = 10880
    private var dnsttPort: Int = 2222
    private var dnsServer: String = "169.255.187.58"
    private var tunnelDomain: String = ""
    private var publicKey: String = ""
    private var serverName: String = "ETUZA server"
    private var sshHost: String = ""
    private var sshPort: Int = 22
    private var sshUsername: String = ""
    private var sshPassword: String = ""
    private var sshAuthMode: String = "password"
    private var mtu: Int = 1280
    private var transportType: String = "udp"
    private var tunnelType: String = "dnstt"
    private var slipstreamAuthoritativeMode: Boolean = false
    private var slipstreamKeepAliveInterval: Int = 5000
    private var slipstreamCongestionControl: String = "auto"
    private var slipstreamGso: Boolean = false
    private var slipstreamConnectionMethod: String = "ssh"
    private var slipstreamSocksUsername: String = ""
    private var slipstreamSocksPassword: String = ""
    private var slipstreamLocalPort: Int = 2223
    private var slipstreamBridge: SlipstreamBridge? = null
    @Volatile private var sshSession: com.jcraft.jsch.Session? = null
    private val slipstreamSshReconnectLock = Any()
    private val slipstreamSessionUseCounts = java.util.concurrent.ConcurrentHashMap<com.jcraft.jsch.Session, AtomicLong>()
    private val retiredSlipstreamSessions = java.util.concurrent.ConcurrentHashMap<com.jcraft.jsch.Session, Boolean>()
    @Volatile private var slipstreamQualityCandidateWins = 0
    @Volatile private var slipstreamLastQualityScanAtMs = 0L
    // Passive media-like downlink guard. This samples TCP bytes already counted by the Rust TUN
    // engine; it does not inspect video payloads or assume which app is playing media.
    private val slipstreamMediaSampleLock = Any()
    private val slipstreamMediaDownloadSamples = java.util.ArrayDeque<Long>()
    @Volatile private var slipstreamMediaActiveUntilMs = 0L
    @Volatile private var slipstreamMediaLastReportedMode: Boolean? = null
    @Volatile private var slipstreamMediaLastReportedAtMs = 0L
    @Volatile private var slipstreamMediaAverageDownBytesPerSec = 0L
    @Volatile private var slipstreamMediaVariationDownBytesPerSec = 0L
    @Volatile private var slipstreamMediaLowRateIntervals = 0
    @Volatile private var slipstreamSshMonitorThread: Thread? = null
    private val slipstreamSshReconnectRequested = AtomicBoolean(false)
    @Volatile private var adaptiveKeepAliveReceiver: BroadcastReceiver? = null
    @Volatile private var dnsttKeepAliveReceiver: BroadcastReceiver? = null
    @Volatile private var dnsttKeepAliveIntervalApplied: Int = -1
    @Volatile private var adaptiveKeepAliveIntervalApplied: Int = -1
    private val slipstreamChannelFailureLock = Any()
    private var slipstreamChannelFailureWindowStartMs = 0L
    private val slipstreamChannelFailureTargets = HashSet<String>()
    private val slipstreamCryptoProviderLock = Any()
    @Volatile private var slipstreamBouncyCastleRegistered = false
    private var socksServer: ServerSocket? = null
    private var socksAcceptThread: Thread? = null
    // Slipstream+SSH admission control: 32 active CHANNEL_OPEN handshakes and
    // at most 64 queued waiters. A fair semaphore provides FIFO admission.
    private val slipstreamMaxConcurrentChannelOpens = 32
    private val slipstreamChannelOpenSemaphore = java.util.concurrent.Semaphore(slipstreamMaxConcurrentChannelOpens, true)
    private val slipstreamChannelOpenQueueDepth = java.util.concurrent.atomic.AtomicInteger(0)
    private val slipstreamMaxQueuedChannelOpens = 64
    // Adaptive cap applies only to concurrent SSH CHANNEL_OPEN handshakes. The
    // semaphore remains the hard ceiling; the target moves between 8 and 32.
    private val slipstreamAdaptiveChannelActive = java.util.concurrent.atomic.AtomicInteger(0)
    private val slipstreamAdaptiveChannelLimit = java.util.concurrent.atomic.AtomicInteger(32)
    private val slipstreamChannelOpenSuccessStreak = java.util.concurrent.atomic.AtomicInteger(0)
    private val slipstreamChannelOpensSucceeded = AtomicLong(0)
    private val slipstreamChannelOpensFailed = AtomicLong(0)
    private val slipstreamHostLimitRejections = AtomicLong(0)
    private val slipstreamHostGateLock = Any()
    private class SlipstreamHostGate {
        // Allow more parallel streams per destination; the global SSH channel-open
        // semaphore still caps concurrent handshakes at 32.
        val semaphore = java.util.concurrent.Semaphore(24, true)
        val users = java.util.concurrent.atomic.AtomicInteger(0)
        @Volatile var lastTouchedAtMs: Long = System.currentTimeMillis()
    }
    private val slipstreamHostGates = HashMap<String, SlipstreamHostGate>()
    @Volatile private var slipstreamLastMetricsAtMs = 0L
    @Volatile private var slipstreamLastHostCleanupAtMs = 0L
    // Keep the opened channel and its streams together for the bidirectional relay.
    private data class OpenedSlipstreamChannel(
        val channel: ChannelDirectTCPIP,
        val input: java.io.InputStream,
        val output: java.io.OutputStream
    )
    // Bound raw QUIC->SOCKS connection handshakes just like SlipNet to avoid flooding one QUIC session.
    private val slipstreamSocksOpenSemaphore = java.util.concurrent.Semaphore(8, true)

    private val shouldRun = AtomicBoolean(false)
    private val connectionGeneration = AtomicLong(0L)
    @Volatile private var connectThread: Thread? = null
    @Volatile private var connectingSshSession: com.jcraft.jsch.Session? = null
    @Volatile private var connectingSlipstreamBridge: SlipstreamBridge? = null
    private val expiryHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var expiryRunnable: Runnable? = null
    private val accessPolicyHandler = android.os.Handler(android.os.Looper.getMainLooper())
    @Volatile private var accessPolicyRunnable: Runnable? = null
    @Volatile private var accessGracePending = false
    @Volatile private var accessGraceRunnable: Runnable? = null
    @Volatile private var hasValidAccessGrant = false
    @Volatile private var lastKnownPolicyEnabled: Boolean? = null
    @Volatile private var accessPolicyFailures: Int = 0
    @Volatile private var lastLoggedGraceBucket: Int = -1
    private var serverProfileId: String? = null
    @Volatile private var accessCodeGateEnabled: Boolean = false
    @Volatile private var usageSessionId: String? = null
    @Volatile private var accessSessionId: String? = null

    private fun scheduleConfigExpiry(expiryMillis: Long): Boolean {
        expiryRunnable?.let { expiryHandler.removeCallbacks(it) }
        expiryRunnable = null
        if (expiryMillis <= 0L) return true

        val delayMillis = expiryMillis - System.currentTimeMillis()
        if (delayMillis <= 0L) {
            emitLog("WARN", "CONFIG EXPIRED: refusing to start this profile")
            emitState("disconnected")
            stopSelf()
            return false
        }

        val task = Runnable {
            emitLog("WARN", "CONFIG EXPIRED: stopping VPN service automatically")
            disconnect()
        }
        expiryRunnable = task
        expiryHandler.postDelayed(task, delayMillis)
        emitLog("INFO", "Profile expiry timer armed for ${java.util.Date(expiryMillis)}")
        return true
    }

    // Wake lock to prevent CPU from sleeping
    private var wakeLock: PowerManager.WakeLock? = null

    private val uploadBytes = java.util.concurrent.atomic.AtomicLong(0)
    private val downloadBytes = java.util.concurrent.atomic.AtomicLong(0)
    private val pendingUsageUpBytes = AtomicLong(0)
    private val pendingUsageDownBytes = AtomicLong(0)
    @Volatile private var trafficStatsThread: Thread? = null

    // Go-based dnstt client from gomobile library
    private var dnsttClient: DnsttEngineBridge? = null
    private var xrayConfigJson: String = ""
    @Volatile private var xrayEngineClient: EngineModuleClient? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                tunnelType = (intent.getStringExtra("tunnel_type") ?: "dnstt").trim().lowercase()
                xrayConfigJson = intent.getStringExtra("xray_config_json") ?: ""
                val resolver = (intent.getStringExtra("nameserver") ?: "169.255.187.58:53").trim()
                val udpResolver = if (resolver.startsWith("udp://", ignoreCase = true)) resolver.substring(6) else resolver
                dnsServer = udpResolver.substringBeforeLast(':').ifBlank { "169.255.187.58" }
                tunnelDomain = intent.getStringExtra("domain") ?: ""
                publicKey = intent.getStringExtra("pubkey") ?: ""
                sshUsername = intent.getStringExtra("ssh_user") ?: ""
                sshPassword = intent.getStringExtra("ssh_pass") ?: ""
                sshAuthMode = intent.getStringExtra("ssh_auth_mode")?.lowercase() ?: "password"
                val dnsttLocal = intent.getStringExtra("dnstt_local") ?: "127.0.0.1:2222"
                dnsttPort = dnsttLocal.substringAfterLast(':', "2222").toIntOrNull()?.coerceIn(1024, 65535) ?: 2222
                serverName = intent.getStringExtra("server_name") ?: "ETUZA server"
                serverProfileId = intent.getStringExtra("server_profile_id")
                activeServerProfileId = serverProfileId
                accessCodeGateEnabled = intent.getBooleanExtra("access_code_required", false)
                usageSessionId = UUID.randomUUID().toString()
                accessSessionId = null
                currentAccessSessionId = null
                accessGracePending = false
                hasValidAccessGrant = false
                sshHost = intent.getStringExtra("ssh_host")?.takeIf { it.isNotBlank() } ?: (intent.getStringExtra("domain") ?: "")
                sshPort = intent.getIntExtra("ssh_port", 22).coerceIn(1, 65535)
                mtu = intent.getIntExtra("mtu", 1280).coerceIn(576, 1500)
                proxyPort = intent.getIntExtra("socks_listen_port", 10880).coerceIn(1024, 65535)
                transportType = intent.getStringExtra("transport") ?: "udp"
                slipstreamAuthoritativeMode = intent.getBooleanExtra("authoritative_mode", false)
                // Slipstream uses a fixed 5000 ms baseline; Android changes it
                // live to 400 ms while the display is interactive.
                slipstreamKeepAliveInterval = 5000
                slipstreamCongestionControl = "auto"
                slipstreamGso = intent.getBooleanExtra("slipstream_gso", false)
                slipstreamConnectionMethod = (intent.getStringExtra("slipstream_connection_method") ?: "ssh").lowercase().let { if (it == "socks") "socks" else "ssh" }
                slipstreamSocksUsername = intent.getStringExtra("slipstream_socks_username") ?: ""
                slipstreamSocksPassword = intent.getStringExtra("slipstream_socks_password") ?: ""
                if (!scheduleConfigExpiry(intent.getLongExtra("config_expires_at", 0L))) {
                    return START_NOT_STICKY
                }
                createNotificationChannel()
                startForeground(NOTIFICATION_ID, createNotification("connecting"))
                emitLog("INFO", "Android Foreground Service is ON (ongoing VPN notification; redeliver intent enabled)")
                val generation = connectionGeneration.incrementAndGet()
                currentState = "connecting"
                shouldRun.set(true)
                val worker = Thread { connect(generation) }.apply {
                    name = "EtuzaVpnConnect"
                    isDaemon = true
                }
                connectThread = worker
                worker.start()
                emitLog("INFO", "VPN service will redeliver its start request if Android recreates it")
                return START_REDELIVER_INTENT
            }
            ACTION_STOP -> {
                // Do not run socket/TUN teardown on Android's main service thread.
                Thread({ disconnect() }, "EtuzaVpnDisconnect").apply { isDaemon = true }.start()
                return START_NOT_STICKY
            }
        }
        return START_NOT_STICKY
    }

    private fun emitLog(level: String, message: String) {
        Log.println(if (level == "ERROR") Log.ERROR else if (level == "WARN") Log.WARN else Log.INFO, TAG, message)
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            MainActivity.eventSink?.success("log|$level|$message")
        }
    }

    private fun emitState(event: String) {
        currentState = event
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            stateCallback?.invoke(event)
        }
    }

    private fun beginAccessPolicyMonitoring() {
        // This is invoked only after emitState("tunnel_started"), so the server's
        // ten-second grace timer starts after the VPN tunnel is actually connected.
        if (!accessCodeGateEnabled) {
            emitLog("INFO", "Cached Access Code Gate is OFF; checking the live website policy for recent admin changes")
        }
        // Website-managed UUID profiles are checked against the live per-server policy.
        // Custom/local profiles never enter the website access-code flow.
        val profileId = serverProfileId
        if (profileId.isNullOrBlank() || !profileId.matches(Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))) {
            accessPolicyRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
            accessPolicyRunnable = null
            emitLog("INFO", "Custom/local profile detected; website access-code gate is not applied")
            return
        }
        accessPolicyRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
        accessPolicyRunnable = null
        accessGracePending = false
        hasValidAccessGrant = false
        lastKnownPolicyEnabled = null
        accessPolicyFailures = 0
        val deviceId = getAccessDeviceId(this)
        val sessionId = usageSessionId ?: UUID.randomUUID().toString().also { usageSessionId = it }
        accessSessionId = sessionId
        currentAccessSessionId = sessionId
        Thread({ registerAccessSessionAndBeginPolicy(deviceId, sessionId) }, "EtuzaAccessSession").apply {
            isDaemon = true
            start()
        }
    }

    private fun registerAccessSessionAndBeginPolicy(deviceId: String, sessionId: String) {
        if (!shouldRun.get() || usageSessionId != sessionId) return
        if (registerAccessSession(deviceId, sessionId)) {
            if (!shouldRun.get() || usageSessionId != sessionId) return
            emitLog("INFO", "VPN access session registered; checking the ten-second server grace period")
            evaluateAccessPolicy(deviceId)
        } else {
            emitLog("WARN", "Could not register the active VPN access session yet; keeping the tunnel connected and retrying")
            scheduleAccessSessionRegistrationRetry(deviceId, sessionId, 10_000L)
        }
    }

    private fun scheduleAccessSessionRegistrationRetry(deviceId: String, sessionId: String, delayMillis: Long) {
        accessPolicyRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
        val task = Runnable {
            if (!shouldRun.get() || usageSessionId != sessionId) return@Runnable
            Thread({ registerAccessSessionAndBeginPolicy(deviceId, sessionId) }, "EtuzaAccessSessionRetry").apply {
                isDaemon = true
                start()
            }
        }
        accessPolicyRunnable = task
        accessPolicyHandler.postDelayed(task, delayMillis.coerceAtLeast(1_000L))
    }

    private fun registerAccessSession(deviceId: String, sessionId: String): Boolean {
        val profileId = serverProfileId?.takeIf {
            it.matches(Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))
        } ?: return false
        val sessionUrl = URL("https://etuza-tunnel-plus-web.vercel.app/api/access-policy")
        val payload = JSONObject()
            .put("deviceId", deviceId)
            .put("serverProfileId", profileId)
            .put("sessionId", sessionId)
        val routes = mutableListOf<Pair<String, android.net.Network?>>()
        underlyingInternetNetworks().take(2).forEachIndexed { index, network ->
            routes.add("physical network ${index + 1}" to network)
        }
        if (hasActiveSshSocksTunnel()) routes.add("VPN local SOCKS5 fallback" to null)

        for ((index, route) in routes.withIndex()) {
            val (routeLabel, network) = route
            var connection: HttpURLConnection? = null
            try {
                connection = if (network == null) {
                    openConnectionThroughVpnTunnel(sessionUrl)
                } else {
                    network.openConnection(sessionUrl) as HttpURLConnection
                }
                connection.apply {
                    requestMethod = "POST"
                    connectTimeout = 12_000
                    readTimeout = 12_000
                    doOutput = true
                    useCaches = false
                    setRequestProperty("Content-Type", "application/json")
                    setRequestProperty("Accept", "application/json")
                    setRequestProperty("Cache-Control", "no-store")
                    setRequestProperty("Connection", "close")
                }
                connection.outputStream.use { output ->
                    output.write(payload.toString().toByteArray(Charsets.UTF_8))
                }
                val status = connection.responseCode
                val stream = if (status in 200..299) connection.inputStream else connection.errorStream
                val responseText = stream?.bufferedReader()?.use { it.readText().take(64 * 1024) }.orEmpty()
                val envelope = try { JSONObject(responseText) } catch (_: Exception) { JSONObject() }
                val data = envelope.optJSONObject("json") ?: envelope
                if (status in 200..299 &&
                    data.optBoolean("ok", false) &&
                    data.optString("sessionId") == sessionId) {
                    return true
                }
                emitLog("WARN", "VPN access-session registration via $routeLabel failed (HTTP $status): ${data.optString("error", "invalid session response")}")
            } catch (error: Exception) {
                emitLog("WARN", "VPN access-session registration route ${index + 1} failed: ${error.message}")
            } finally {
                connection?.disconnect()
            }
        }
        return false
    }

    private fun scheduleAccessPolicyCheck(deviceId: String, delayMillis: Long) {
        accessPolicyRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
        val task = Runnable {
            if (!shouldRun.get()) return@Runnable
            Thread({ evaluateAccessPolicy(deviceId) }, "EtuzaAccessPolicy").apply {
                isDaemon = true
                start()
            }
        }
        accessPolicyRunnable = task
        accessPolicyHandler.postDelayed(task, delayMillis.coerceAtLeast(1_000L))
    }

    // Control-plane HTTP calls must bypass the VPN tunnel itself.
    // Prefer a validated physical network, and retry another physical network if available.
    private fun underlyingInternetNetworks(): List<android.net.Network> {
        val manager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        return manager.allNetworks.mapNotNull { network ->
            val caps = manager.getNetworkCapabilities(network) ?: return@mapNotNull null
            if (caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                !caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)) network else null
        }.sortedByDescending { network ->
            manager.getNetworkCapabilities(network)
                ?.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
        }
    }

    // The app package is excluded from Android's VPN routing to prevent the tunnel
    // transport from looping back into its own TUN. Therefore URL.openConnection()
    // would use the carrier route, not the VPN. Send control-plane traffic through
    // the already-established local SSH SOCKS5 proxy instead.
    private fun hasActiveSshSocksTunnel(): Boolean {
        val server = socksServer ?: return false
        if (server.isClosed || !server.isBound) return false
        val sshReady = sshSession?.isConnected == true
        val slipstreamSocksReady =
            tunnelType.equals("slipstream", ignoreCase = true) &&
            slipstreamConnectionMethod == "socks" &&
            slipstreamBridge?.isRunning() == true
        return sshReady || slipstreamSocksReady
    }

    private fun openConnectionThroughVpnTunnel(url: URL): HttpURLConnection {
        if (!hasActiveSshSocksTunnel()) {
            throw java.io.IOException("Local SOCKS5 VPN tunnel is not ready")
        }
        val proxy = java.net.Proxy(
            java.net.Proxy.Type.SOCKS,
            java.net.InetSocketAddress("127.0.0.1", proxyPort)
        )
        return url.openConnection(proxy) as HttpURLConnection
    }

    private fun fetchAccessPolicy(deviceId: String): JSONObject? {
        val profileId = serverProfileId?.takeIf {
            it.matches(Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))
        } ?: throw IllegalStateException("Server profile ID is missing or invalid")
        val sessionId = accessSessionId?.takeIf {
            it.matches(Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))
        } ?: throw IllegalStateException("Active VPN access session is missing")
        val encodedId = java.net.URLEncoder.encode(deviceId, "UTF-8")
        val encodedProfileId = java.net.URLEncoder.encode(profileId, "UTF-8")
        val encodedSessionId = java.net.URLEncoder.encode(sessionId, "UTF-8")
        val policyUrl = URL("https://etuza-tunnel-plus-web.vercel.app/api/access-policy?deviceId=$encodedId&serverProfileId=$encodedProfileId&sessionId=$encodedSessionId")
        // This is a control-plane request, not user traffic. Prefer the physical
        // mobile/Wi-Fi network so an unhealthy SSH session cannot block its own
        // recovery or access-policy validation. The active local proxy is fallback only.
        val routes = mutableListOf<Pair<String, android.net.Network?>>()
        underlyingInternetNetworks().take(2).forEachIndexed { index, network ->
            routes.add("physical network ${index + 1}" to network)
        }
        if (hasActiveSshSocksTunnel()) {
            routes.add("VPN local SOCKS5 fallback" to null)
        }

        var lastError: String? = null
        for ((index, route) in routes.withIndex()) {
            val (routeLabel, network) = route
            var connection: HttpURLConnection? = null
            try {
                connection = if (network == null) {
                    openConnectionThroughVpnTunnel(policyUrl)
                } else {
                    network.openConnection(policyUrl) as HttpURLConnection
                }
                connection.apply {
                    requestMethod = "GET"
                    connectTimeout = 20_000
                    readTimeout = 30_000
                    instanceFollowRedirects = true
                    useCaches = false
                    setRequestProperty("Accept", "application/json")
                    setRequestProperty("Cache-Control", "no-cache")
                    setRequestProperty("Pragma", "no-cache")
                    setRequestProperty("Connection", "close")
                }
                val status = connection.responseCode
                if (status !in 200..299) {
                    throw java.io.IOException("HTTP $status from access policy API")
                }
                val body = connection.inputStream.bufferedReader().use { it.readText() }
                val envelope = JSONObject(body)
                val policy = envelope.optJSONObject("json") ?: envelope

                // An API/backend error is not proof that the administrator enabled the gate.
                if (policy.has("error") || !policy.has("enabled") || !policy.has("allowed") || !policy.has("sessionValid")) {
                    throw java.io.IOException(
                        policy.optString("error", "Incomplete access policy response")
                    )
                }
                return policy
            } catch (error: Exception) {
                lastError = error.message ?: error.javaClass.simpleName
                emitLog("WARN", "Access policy $routeLabel attempt ${index + 1} failed: $lastError")
            } finally {
                connection?.disconnect()
            }
        }
        emitLog("WARN", "Access policy request failed: ${lastError ?: "No usable network route"}")
        return null
    }

    private fun evaluateAccessPolicy(deviceId: String) {
        if (!shouldRun.get()) return
        val policy = fetchAccessPolicy(deviceId)
        if (policy == null) {
            if (shouldRun.get()) {
                accessPolicyFailures += 1
                emitLog("WARN", "Website access policy has not replied yet (attempt $accessPolicyFailures). Keeping the session while waiting; no access code will be requested until the website confirms the gate is ON.")
                // Mobile data and the website may be slow. Keep waiting and retry
                // until a valid policy response arrives instead of treating delay
                // as an enabled gate or disconnecting after a fixed number of tries.
                scheduleAccessPolicyCheck(deviceId, 10_000L)
            }
            return
        }
        if (!shouldRun.get()) return
        accessPolicyFailures = 0

        if (!policy.optBoolean("sessionValid", false) || policy.optString("sessionId", accessSessionId.orEmpty()) != accessSessionId) {
            emitLog("ERROR", "The website rejected this VPN connection session; disconnecting to prevent reuse of an old access code")
            disconnect()
            return
        }

        val enabled = policy.optBoolean("enabled", false)
        val allowed = policy.optBoolean("allowed", false)
        if (!enabled) {
            val accessPromptWasPending = accessGracePending
            accessGraceRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
            accessGraceRunnable = null
            accessGracePending = false
            hasValidAccessGrant = false
            val shouldLogDisabled = lastKnownPolicyEnabled != false
            lastKnownPolicyEnabled = false
            lastLoggedGraceBucket = -1
            if (shouldLogDisabled) {
                emitLog("INFO", "Website access-code requirement is OFF; no code is needed")
            }
            if (accessPromptWasPending) {
                AccessCodeNotification.showAccepted(this)
                emitState("access_code_accepted")
            }
            // Recheck periodically so an administrator can enable the gate while
            // this VPN session is already connected.
            scheduleAccessPolicyCheck(deviceId, 15_000L)
            return
        }

        lastKnownPolicyEnabled = true
        if (allowed) {
            val accessPromptWasPending = accessGracePending
            lastLoggedGraceBucket = -1
            accessGraceRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
            accessGraceRunnable = null
            hasValidAccessGrant = true
            accessGracePending = false
            if (accessPromptWasPending) {
                AccessCodeNotification.showAccepted(this)
                emitState("access_code_accepted")
            }
            val expiryText = policy.optString("expiresAt", "")
            val expiryMillis = try {
                // Supabase JSONB timestamptz uses ISO-8601 with an explicit UTC
                // offset and may include microseconds. OffsetDateTime handles both
                // "+00:00" and "Z" forms without silently dropping the expiry.
                java.time.OffsetDateTime.parse(expiryText).toInstant().toEpochMilli()
            } catch (_: Exception) {
                try { java.time.Instant.parse(expiryText).toEpochMilli() } catch (_: Exception) { 0L }
            }
            val untilExpiry = if (expiryMillis > 0L) {
                (expiryMillis - System.currentTimeMillis()).coerceAtLeast(5_000L)
            } else {
                60_000L
            }
            // Periodic policy refresh also observes an administrator turning
            // the feature OFF while this device is already connected.
            val nextCheck = minOf(untilExpiry, 60_000L)
            emitLog("INFO", "Device access grant verified; next validation is scheduled")
            scheduleAccessPolicyCheck(deviceId, nextCheck)
            return
        }

        // The website returns the remaining per-server grace period. Keep
        // the VPN online during that period, then request the one-time code.
        // Poll at most every five seconds so a toggle or an existing grant is
        // picked up promptly without relying on the cached server-list flag.
        val remainingGraceSeconds = policy.optInt("graceSeconds", 0).coerceAtLeast(0)
        if (!accessGracePending && remainingGraceSeconds > 0) {
            val graceBucket = (remainingGraceSeconds + 4) / 5
            if (graceBucket != lastLoggedGraceBucket) {
                lastLoggedGraceBucket = graceBucket
                emitLog("INFO", "Access Code Gate is ON; code request begins in about ${remainingGraceSeconds} seconds")
            }
            scheduleAccessPolicyCheck(
                deviceId,
                minOf(remainingGraceSeconds.toLong() * 1_000L, 5_000L)
            )
            return
        }
        lastLoggedGraceBucket = -1
        startAccessCodeGrace(deviceId)
    }

    private fun startAccessCodeGrace(deviceId: String) {
        if (!shouldRun.get()) return
        if (!accessGracePending) {
            accessGracePending = true
            emitLog("WARN", "VPN has completed the ten-second server grace period. A one-time code is now required; you have 90 seconds to enter it for this connection.")
            emitState("access_code_required")
            AccessCodeNotification.showRequired(
                this,
                serverProfileId.orEmpty(),
                accessSessionId.orEmpty(),
                "VPN connected for 10 seconds. Enter the one-time access code within 90 seconds; it applies to this connection only."
            )
            val deadline = Runnable {
                if (!shouldRun.get() || !accessGracePending || hasValidAccessGrant) return@Runnable
                emitLog("WARN", "Access code was not accepted within 90 seconds; disconnecting VPN")
                accessGracePending = false
                accessGraceRunnable = null
                disconnect()
                emitState("access_code_timeout")
            }
            accessGraceRunnable = deadline
            accessPolicyHandler.postDelayed(deadline, ACCESS_CODE_ENTRY_WINDOW_MS)
        }
        // Poll during grace so a redeemed code is detected without restarting VPN.
        scheduleAccessPolicyCheck(deviceId, 5_000L)
    }

    /**
     * DNSTT's Noise public key is exactly 32 bytes, represented as 64 hex chars.
     * Some server feeds/import paths have stored that 64-char hex string encoded
     * as HEX a second time (128 chars). Unwrap only when the decoded inner value
     * is itself a valid 64-char HEX key; never truncate arbitrary 64-byte input.
     */
    private fun normalizeDnsttPublicKey(rawKey: String): String {
        var key = rawKey.trim().replace(Regex("\\s+"), "")
        if (key.startsWith("0x", ignoreCase = true)) key = key.substring(2)

        val isHex: (String) -> Boolean = { value ->
            value.all { it in "0123456789abcdefABCDEF" }
        }

        if (key.length == 128 && isHex(key)) {
            val decoded = ByteArray(64) { index ->
                key.substring(index * 2, index * 2 + 2).toInt(16).toByte()
            }
            val innerHex = String(decoded, Charsets.US_ASCII)
            if (innerHex.length == 64 && isHex(innerHex)) {
                key = innerHex
                emitLog("WARN", "DNSTT public key was double-HEX encoded; normalized to 32-byte Noise key")
            }
        }

        if (key.length != 64 || !isHex(key)) {
            throw IllegalArgumentException(
                "Invalid DNSTT public key: expected 64 hexadecimal characters (32 bytes); received ${key.length} characters"
            )
        }
        return key.lowercase()
    }

    // Use one stable QUIC bootstrap path. The carrier resolver was repeatedly
    // reported unavailable by Slipstream path management in device logs; keep it
    // as the in-tunnel DNS fallback, not as a second competing QUIC path.
    private fun getSlipstreamResolverCandidates(): List<String> {
        val candidates = listOf("8.8.8.8")
        emitLog("INFO", "Slipstream QUIC path: 8.8.8.8:53 only; 169.255.187.57:53 remains the in-tunnel DNS fallback")
        return candidates
    }

    private fun getDnsttResolverCandidates(): List<String> {
        val resolvers = linkedSetOf<String>()

        // Keep the resolver explicitly selected in the server profile as first choice.
        if (dnsServer.isNotBlank() && !dnsServer.equals("auto", ignoreCase = true)) resolvers.add(dnsServer.trim())

        // Mobile carriers and Wi-Fi networks may allow their own DNS servers while
        // blocking public resolvers such as 8.8.8.8. Discover the active network DNS.
        try {
            val connectivity = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val activeNetwork = connectivity.activeNetwork
            val networkDns = activeNetwork
                ?.let { connectivity.getLinkProperties(it)?.dnsServers }
                .orEmpty()
                .filterIsInstance<Inet4Address>()
                .mapNotNull { it.hostAddress?.substringBefore('%') }
                .filter { it.isNotBlank() && it != "0.0.0.0" && it != "127.0.0.1" }

            networkDns.take(2).forEach { resolvers.add(it) }
            if (networkDns.isNotEmpty()) {
                emitLog("INFO", "Android active-network IPv4 DNS: ${networkDns.joinToString(", ")}")
            } else {
                emitLog("WARN", "Android active network did not expose an IPv4 DNS resolver")
            }
        } catch (e: Exception) {
            emitLog("WARN", "Could not read Android active-network DNS: ${e.message}")
        }

        val fallbackResolvers = listOf("169.255.187.58", "1.1.1.1")
        fallbackResolvers.forEach { resolvers.add(it) }
        return resolvers.toList()
    }

    private fun startDnsttClient(resolver: String, attempt: Int, total: Int): Boolean {
        if (tunnelDomain.isBlank() || publicKey.isBlank()) {
            emitLog("ERROR", "DNSTT domain/public key is missing")
            return false
        }

        return try {
            val normalizedPublicKey = normalizeDnsttPublicKey(publicKey)
            stopDnsttClient()
            val requestedPort = dnsttPort
            val availablePort = findAvailableDnsttPort(requestedPort)
            if (availablePort != requestedPort) {
                emitLog(
                    "WARN",
                    "DNSTT preferred local port $requestedPort is occupied; using available loopback port $availablePort"
                )
                dnsttPort = availablePort
            }

            emitLog(
                "INFO",
                "DNSTT attempt $attempt/$total: resolver=$resolver:53 domain=$tunnelDomain local=127.0.0.1:$dnsttPort"
            )
            val bridge = DnsttEngineBridge(this)
            dnsttClient = bridge
            if (!bridge.startClient(
                    "$resolver:53",
                    tunnelDomain,
                    normalizedPublicKey,
                    "127.0.0.1:$dnsttPort"
                )) {
                throw IllegalStateException(bridge.lastError ?: "DNSTT engine module failed to start")
            }
            if (!bridge.isRunning()) {
                throw IllegalStateException("DNSTT engine module did not remain running")
            }

            // Start() completes the DNSTT session setup. A dummy TCP connect here
            // would consume an extra remote stream; SSH handshake below is the
            // meaningful TCP reachability probe through the DNSTT path.
            emitLog(
                "INFO",
                "DNSTT session established via $resolver:53; local stream listener is ready on 127.0.0.1:$dnsttPort"
            )
            emitState("dnstt_started")
            true
        } catch (e: Exception) {
            emitLog(
                "WARN",
                "DNSTT attempt $attempt/$total via $resolver:53 failed: ${e.javaClass.simpleName}: ${e.message}"
            )
            stopDnsttClient()
            false
        }
    }

    private fun isRetryableSshPathFailure(error: Exception): Boolean {
        val messages = mutableListOf<String>()
        var cause: Throwable? = error
        while (cause != null) {
            cause.message?.let { messages.add(it) }
            cause = cause.cause
        }
        val detail = messages.joinToString(" | ")
        return listOf(
            "timed out",
            "timeout",
            "connection reset",
            "broken pipe",
            "end of stream"
        ).any { detail.contains(it, ignoreCase = true) }
    }

    private fun verifyTcpListener(port: Int, label: String): Boolean {
        return try {
            java.net.Socket().use { socket ->
                socket.soTimeout = 3000
                socket.connect(java.net.InetSocketAddress("127.0.0.1", port), 2000)
                socket.getOutputStream().apply {
                    write(byteArrayOf(0x05, 0x01, 0x00))
                    flush()
                }
                val reply = readExact(socket.getInputStream(), 2)
                if (reply[0] != 0x05.toByte() || reply[1] != 0x00.toByte()) {
                    throw java.io.IOException("SOCKS5 no-auth handshake was rejected")
                }
            }
            emitLog("INFO", "$label listener and SOCKS5 handshake verified on port $port")
            true
        } catch (e: Exception) {
            emitLog("WARN", "$label TCP/SOCKS5 check failed on port $port: ${e.message}")
            false
        }
    }

    // SSH login alone does not prove that the SSH server permits direct-tcpip
    // forwarding to the public internet. Probe HTTPS through the local SOCKS5
    // proxy before Android is told that the VPN is connected.
    private fun verifyInternetThroughSocks(proxyLabel: String = "SSH SOCKS5"): String {
        val endpoints = listOf(
            "https://www.google.com/generate_204",
            "https://connectivitycheck.gstatic.com/generate_204",
            "https://www.cloudflare.com/cdn-cgi/trace"
        )
        var lastError = "No endpoint returned a successful response"
        for (endpoint in endpoints) {
            var connection: HttpURLConnection? = null
            try {
                connection = openConnectionThroughVpnTunnel(URL(endpoint))
                connection.apply {
                    requestMethod = "GET"
                    connectTimeout = 9000
                    readTimeout = 9000
                    instanceFollowRedirects = true
                    useCaches = false
                    setRequestProperty("Cache-Control", "no-cache")
                    setRequestProperty("Connection", "close")
                }
                val status = connection.responseCode
                if (status in 200..299) {
                    if (status == 200) {
                        connection.inputStream.bufferedReader().use { it.readText() }
                    }
                    emitLog("INFO", "Internet probe passed through $proxyLabel: $endpoint (HTTP $status)")
                    return endpoint
                }
                lastError = "$endpoint returned HTTP $status"
            } catch (e: Exception) {
                lastError = "$endpoint: ${e.javaClass.simpleName}: ${e.message}"
                emitLog("WARN", "$proxyLabel internet probe failed: $lastError")
            } finally {
                connection?.disconnect()
            }
        }
        throw java.io.IOException("$proxyLabel started, but outbound TCP internet failed. $lastError")
    }

    private fun stopDnsttClient() {
        dnsttClient?.let { bridge ->
            try {
                bridge.stopClient()
                Log.d(TAG, "Modular DNSTT engine stopped")
                Thread.sleep(250)
            } catch (e: Exception) {
                Log.e(TAG, "Error stopping modular DNSTT engine", e)
            }
        }
        dnsttClient = null
    }

    /**
     * Keep 2222 as the normal DNSTT local endpoint, but do not let an unrelated
     * local listener (for example another VPN app) prevent DNSTT from starting.
     * DNSTT accepts an explicit loopback TCP endpoint, so choose an ephemeral
     * loopback port when the preferred one remains occupied after cleanup.
     */
    private fun findAvailableDnsttPort(preferredPort: Int): Int {
        if (!isPortInUse(preferredPort)) return preferredPort

        waitForPortRelease(preferredPort)
        if (!isPortInUse(preferredPort)) return preferredPort

        repeat(5) {
            val candidatePort = java.net.ServerSocket().use { socket ->
                socket.reuseAddress = true
                socket.bind(java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0))
                socket.localPort
            }
            if (!isPortInUse(candidatePort)) return candidatePort
        }

        throw IllegalStateException(
            "DNSTT preferred local port $preferredPort is occupied and no fallback loopback port is available"
        )
    }

    private fun isPortInUse(port: Int): Boolean {
        return try {
            java.net.ServerSocket().use { socket ->
                socket.reuseAddress = true
                socket.bind(java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), port))
            }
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

    private fun startSshSocksProxy(session: com.jcraft.jsch.Session?) {
        socksServer?.close()
        val server = ServerSocket()
        server.reuseAddress = true
        server.bind(java.net.InetSocketAddress("127.0.0.1", proxyPort))
        socksServer = server
        socksAcceptThread = Thread {
            while (!server.isClosed && !Thread.currentThread().isInterrupted) {
                try {
                    val client = server.accept()
                    Thread({
                        val isSlipstreamSsh = tunnelType.equals("slipstream", ignoreCase = true) && slipstreamConnectionMethod == "ssh"
                        handleSocksClient(client, if (isSlipstreamSsh) sshSession else session)
                    }, "EtuzaSocksClient").apply { isDaemon = true; start() }
                } catch (e: Exception) {
                    if (!server.isClosed) emitLog("WARN", "SOCKS accept failed: " + e.message)
                    break
                }
            }
        }.apply { name = "EtuzaSocksAccept"; isDaemon = true; start() }
        emitLog("INFO", "Local SOCKS5 proxy listening on 127.0.0.1:$proxyPort")
    }

    private fun readExact(input: java.io.InputStream, count: Int): ByteArray {
        val data = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val read = input.read(data, offset, count - offset)
            if (read < 0) throw java.io.EOFException("SOCKS client closed during handshake")
            offset += read
        }
        return data
    }

    /**
     * Open a Slipstream SSH forwarding channel using the same request fields as
     * SlipNet. Retry transient channel-open failures while the parent SSH session
     * is still alive. DNSTT continues to use its original channel path below.
     */
    /** Verify the remote SOCKS5 backend through an actual QUIC stream before exposing VPN as connected. */
    private fun verifySlipstreamSocksBackend() {
        val username = slipstreamSocksUsername.toByteArray(Charsets.UTF_8)
        val password = slipstreamSocksPassword.toByteArray(Charsets.UTF_8)
        val credentialsConfigured = username.isNotEmpty() || password.isNotEmpty()
        if (credentialsConfigured && (username.isEmpty() || password.isEmpty() || username.size > 255 || password.size > 255)) {
            throw java.io.IOException("SOCKS5 username and password must both be set and each fit within 255 UTF-8 bytes")
        }

        var lastError: Exception? = null
        for (attempt in 1..3) {
            try {
                Socket().use { upstream ->
                    upstream.tcpNoDelay = true
                    upstream.connect(java.net.InetSocketAddress("127.0.0.1", slipstreamLocalPort), 10000)
                    upstream.soTimeout = 15000
                    val input = upstream.getInputStream()
                    val output = upstream.getOutputStream()

                    output.write(if (credentialsConfigured) byteArrayOf(0x05, 0x02, 0x00, 0x02) else byteArrayOf(0x05, 0x01, 0x00))
                    output.flush()
                    val greeting = readExact(input, 2)
                    if (greeting[0] != 0x05.toByte()) throw java.io.IOException("Remote SOCKS5 returned an invalid greeting")
                    val selectedMethod = greeting[1].toInt() and 0xff
                    when (selectedMethod) {
                        0x00 -> emitLog("INFO", "Remote SOCKS5 probe selected no-authentication")
                        0x02 -> {
                            if (!credentialsConfigured) throw java.io.IOException("Remote SOCKS5 requires username/password credentials")
                            output.write(byteArrayOf(0x01, username.size.toByte()) + username + byteArrayOf(password.size.toByte()) + password)
                            output.flush()
                            val auth = readExact(input, 2)
                            if (auth[0] != 0x01.toByte() || auth[1] != 0x00.toByte()) {
                                throw java.io.IOException("Remote SOCKS5 username/password authentication failed")
                            }
                            emitLog("INFO", "Remote SOCKS5 username/password probe passed")
                        }
                        0xff -> throw java.io.IOException("Remote SOCKS5 rejected all authentication methods")
                        else -> throw java.io.IOException("Remote SOCKS5 selected unsupported authentication method $selectedMethod")
                    }

                    val dnsAddress = InetAddress.getByName(dnsServer).address
                    val addressType = if (dnsAddress.size == 4) 0x01.toByte() else 0x04.toByte()
                    output.write(byteArrayOf(0x05, 0x01, 0x00, addressType) + dnsAddress + byteArrayOf(0x00, 0x35))
                    output.flush()

                    val response = readExact(input, 4)
                    if (response[0] != 0x05.toByte()) throw java.io.IOException("Remote SOCKS5 returned an invalid CONNECT response")
                    val replyCode = response[1].toInt() and 0xff
                    if (replyCode != 0) throw java.io.IOException("Remote SOCKS5 rejected DNS TCP CONNECT to $dnsServer:53 (code=$replyCode)")
                    when (response[3].toInt() and 0xff) {
                        0x01 -> readExact(input, 6)
                        0x03 -> {
                            val length = readExact(input, 1)[0].toInt() and 0xff
                            readExact(input, length + 2)
                        }
                        0x04 -> readExact(input, 18)
                        else -> throw java.io.IOException("Remote SOCKS5 returned an invalid bound-address type")
                    }
                    emitLog("INFO", "REMOTE SOCKS5 TCP PROBE PASSED: $dnsServer:53 through Slipstream QUIC")
                }
                return
            } catch (error: Exception) {
                lastError = error
                emitLog("WARN", "Remote SOCKS5 QUIC probe attempt $attempt/3 failed: ${error.message}")
                if (attempt < 3) Thread.sleep(1000L * attempt)
            }
        }
        throw java.io.IOException("Slipstream SOCKS5 backend probe failed after 3 attempts: \${lastError?.message}", lastError)
    }

    private fun openSlipstreamDirectChannel(
        session: com.jcraft.jsch.Session,
        host: String,
        port: Int
    ): OpenedSlipstreamChannel {
        if (slipstreamSshReconnectRequested.get()) {
            throw java.io.IOException("Slipstream SSH is recovering after repeated channel-open failures")
        }
        if (!session.isConnected) {
            throw java.io.IOException("SSH session disconnected before opening $host:$port")
        }

        // Bounded FIFO admission queue: 32 handshakes can run and up to 64 wait.
        // Count before acquiring so concurrent callers cannot create an unbounded waiter pile.
        val outstanding = slipstreamChannelOpenQueueDepth.incrementAndGet()
        if (outstanding > slipstreamMaxQueuedChannelOpens) {
            slipstreamChannelOpenQueueDepth.decrementAndGet()
            throw java.io.IOException(
                "Slipstream SSH channel queue is full (32 active + 64 waiting); applying backpressure for $host:$port"
            )
        }

        var acquired = false
        var stillCountedInQueue = true
        var adaptiveSlotAcquired = false
        try {
            // Do not add artificial latency while one of the 32 normal slots is
            // available. Apply progressive pacing only to callers beyond the
            // active-channel ceiling; the fair semaphore still provides FIFO admission.
            val queuedAhead = (outstanding - slipstreamMaxConcurrentChannelOpens).coerceAtLeast(0)
            val backpressureDelayMs = (queuedAhead * 4L).coerceAtMost(200L)
            if (backpressureDelayMs > 0L) Thread.sleep(backpressureDelayMs)

            acquired = try {
                slipstreamChannelOpenSemaphore.tryAcquire(30, java.util.concurrent.TimeUnit.SECONDS)
            } catch (interrupted: InterruptedException) {
                Thread.currentThread().interrupt()
                throw java.io.IOException("Interrupted while waiting to open SSH channel to $host:$port", interrupted)
            }
            if (!acquired) {
                throw java.io.IOException("Timed out waiting for a Slipstream SSH channel slot for $host:$port")
            }
            slipstreamChannelOpenQueueDepth.decrementAndGet()
            stillCountedInQueue = false
            adaptiveSlotAcquired = acquireAdaptiveSlipstreamChannelSlot(30_000L)
            if (!adaptiveSlotAcquired) {
                throw java.net.SocketTimeoutException(
                    "Timed out waiting for adaptive Slipstream SSH channel capacity (limit=${slipstreamAdaptiveChannelLimit.get()})"
                )
            }
            var lastError: Exception? = null
            for (attempt in 0..2) {
                if (attempt > 0) Thread.sleep(100L)
                var candidate: ChannelDirectTCPIP? = null
                try {
                    if (slipstreamSshReconnectRequested.get()) {
                        throw java.io.IOException("Slipstream SSH channel circuit is open; reconnect is pending")
                    }
                    if (!session.isConnected) {
                        throw java.io.IOException("SSH session disconnected before opening $host:$port")
                    }
                    val openedChannel = session.openChannel("direct-tcpip") as ChannelDirectTCPIP
                    candidate = openedChannel
                    openedChannel.setHost(host)
                    openedChannel.setPort(port)
                    // Match SlipNet's channel lifecycle: complete CHANNEL_OPEN first,
                    // then obtain the data streams for the established channel.
                    openedChannel.connect(15000)
                    val inputStream = openedChannel.inputStream
                    val outputStream = openedChannel.outputStream
                    recordSlipstreamChannelOpenSuccess()
                    return OpenedSlipstreamChannel(openedChannel, inputStream, outputStream)
                } catch (error: Exception) {
                    try { candidate?.disconnect() } catch (_: Exception) {}
                    lastError = error
                    emitLog(
                        "WARN",
                        "Slipstream direct-tcpip attempt ${attempt + 1}/3 failed for $host:$port: ${error.message}"
                    )
                    if (!session.isConnected || attempt == 2) {
                        recordSlipstreamChannelOpenFailure(host, port, error)
                        throw error
                    }
                }
            }
            val failure = lastError ?: java.io.IOException("Could not open SSH direct-tcpip channel to $host:$port")
            recordSlipstreamChannelOpenFailure(host, port, failure)
            throw failure
        } finally {
            if (adaptiveSlotAcquired) slipstreamAdaptiveChannelActive.decrementAndGet()
            if (acquired) slipstreamChannelOpenSemaphore.release()
            if (stillCountedInQueue) slipstreamChannelOpenQueueDepth.decrementAndGet()
        }
    }

    /**
     * A connected JSch session can still be unusable when repeated direct-tcpip
     * opens are rejected. Track distinct failed destinations in a short window;
     * broad failures request a fresh SSH session instead of leaving TUN attached
     * to a half-dead session that only reports isConnected=true.
     */
    private fun isSlipstreamSessionFailure(error: Throwable): Boolean {
        val fatalFragments = listOf(
            "session is down",
            "session is not connected",
            "session disconnected",
            "session is disconnected",
            "session is closed",
            "socket is closed",
            "connection is closed",
            "eofexception",
            "broken pipe"
        )
        var current: Throwable? = error
        while (current != null) {
            val message = current.message?.lowercase().orEmpty()
            if (fatalFragments.any { message.contains(it) }) return true
            current = current.cause
        }
        return false
    }

    private fun recordSlipstreamChannelOpenFailure(host: String, port: Int, error: Exception) {
        slipstreamChannelOpensFailed.incrementAndGet()
        val message = (error.message ?: "").lowercase()
        val deadSession = isSlipstreamSessionFailure(error)
        val channelOpenFailure = message.contains("channel is not opened")
        if (!deadSession && !channelOpenFailure) {
            maybeEmitSlipstreamMetrics()
            return
        }
        slipstreamChannelOpenSuccessStreak.set(0)
        if (channelOpenFailure) {
            val previousLimit = slipstreamAdaptiveChannelLimit.get()
            val reducedLimit = slipstreamAdaptiveChannelLimit.updateAndGet { current -> (current - 4).coerceAtLeast(8) }
            if (reducedLimit < previousLimit) {
                emitLog("WARN", "Slipstream adaptive channel concurrency reduced from $previousLimit to $reducedLimit after channel-open failures")
            }
        }
        val now = System.currentTimeMillis()
        var shouldRequestRecovery = deadSession
        synchronized(slipstreamChannelFailureLock) {
            if (slipstreamChannelFailureWindowStartMs == 0L ||
                now - slipstreamChannelFailureWindowStartMs > 10_000L
            ) {
                slipstreamChannelFailureWindowStartMs = now
                slipstreamChannelFailureTargets.clear()
            }
            slipstreamChannelFailureTargets.add("$host:$port")
            shouldRequestRecovery = shouldRequestRecovery || slipstreamChannelFailureTargets.size >= 5
        }
        if (shouldRequestRecovery && slipstreamSshReconnectRequested.compareAndSet(false, true)) {
            emitLog(
                "WARN",
                if (deadSession) {
                    "Slipstream SSH session reported a fatal state while opening $host:$port ($message); requesting SSH reconnect without restarting TUN"
                } else {
                    "Slipstream SSH channel circuit opened after direct-tcpip failures to 5 destinations in 10 seconds; reconnecting SSH without restarting TUN"
                }
            )
        }
    }

    private fun recordSlipstreamChannelOpenSuccess(countAsChannelOpen: Boolean = true) {
        if (countAsChannelOpen) slipstreamChannelOpensSucceeded.incrementAndGet()
        if (countAsChannelOpen && slipstreamChannelOpenSuccessStreak.incrementAndGet() >= 8) {
            slipstreamChannelOpenSuccessStreak.set(0)
            val previousLimit = slipstreamAdaptiveChannelLimit.get()
            val increasedLimit = slipstreamAdaptiveChannelLimit.updateAndGet { current -> (current + 1).coerceAtMost(32) }
            if (increasedLimit > previousLimit) {
                emitLog("INFO", "Slipstream adaptive channel concurrency recovered from $previousLimit to $increasedLimit after stable opens")
            }
        }
        synchronized(slipstreamChannelFailureLock) {
            slipstreamChannelFailureWindowStartMs = 0L
            slipstreamChannelFailureTargets.clear()
        }
        maybeEmitSlipstreamMetrics()
    }

    private fun acquireAdaptiveSlipstreamChannelSlot(timeoutMs: Long): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            val current = slipstreamAdaptiveChannelActive.get()
            val limit = slipstreamAdaptiveChannelLimit.get().coerceIn(8, 32)
            if (current < limit &&
                slipstreamAdaptiveChannelActive.compareAndSet(current, current + 1)
            ) {
                return true
            }
            Thread.sleep(10L)
        }
        return false
    }

    private fun acquireSlipstreamHostGate(host: String, port: Int): SlipstreamHostGate {
        // One destination hostname has one shared budget across ports so a host
        // cannot multiply its share by opening connections to :80, :443, etc.
        val key = host.lowercase()
        val gate = synchronized(slipstreamHostGateLock) {
            val item = slipstreamHostGates.getOrPut(key) { SlipstreamHostGate() }
            item.users.incrementAndGet()
            item.lastTouchedAtMs = System.currentTimeMillis()
            item
        }
        val acquired = try {
            gate.semaphore.tryAcquire(15, java.util.concurrent.TimeUnit.SECONDS)
        } catch (interrupted: InterruptedException) {
            Thread.currentThread().interrupt()
            synchronized(slipstreamHostGateLock) { gate.users.decrementAndGet() }
            throw java.io.IOException("Interrupted while waiting for per-host Slipstream limit on $key", interrupted)
        }
        if (!acquired) {
            synchronized(slipstreamHostGateLock) {
                gate.users.decrementAndGet()
                gate.lastTouchedAtMs = System.currentTimeMillis()
            }
            slipstreamHostLimitRejections.incrementAndGet()
            maybeEmitSlipstreamMetrics()
            throw java.net.SocketTimeoutException("Per-host Slipstream limit reached for $key (24 active connections)")
        }
        gate.lastTouchedAtMs = System.currentTimeMillis()
        return gate
    }

    private fun releaseSlipstreamHostGate(gate: SlipstreamHostGate) {
        gate.semaphore.release()
        synchronized(slipstreamHostGateLock) {
            gate.users.decrementAndGet()
            gate.lastTouchedAtMs = System.currentTimeMillis()
        }
    }

    private fun cleanupSlipstreamHostGates() {
        if (!tunnelType.equals("slipstream", ignoreCase = true) || slipstreamConnectionMethod != "ssh") return
        val now = System.currentTimeMillis()
        if (now - slipstreamLastHostCleanupAtMs < 60_000L) return
        slipstreamLastHostCleanupAtMs = now
        var removed = 0
        synchronized(slipstreamHostGateLock) {
            val iterator = slipstreamHostGates.entries.iterator()
            while (iterator.hasNext()) {
                val entry = iterator.next()
                if (entry.value.users.get() == 0 && now - entry.value.lastTouchedAtMs >= 300_000L) {
                    iterator.remove()
                    removed++
                }
            }
        }
        if (removed > 0) emitLog("INFO", "Slipstream auto-cleanup removed $removed idle per-host limit entries")
    }

    private fun maybeEmitSlipstreamMetrics(force: Boolean = false) {
        if (!tunnelType.equals("slipstream", ignoreCase = true) || slipstreamConnectionMethod != "ssh") return
        val now = System.currentTimeMillis()
        if (!force && now - slipstreamLastMetricsAtMs < 60_000L) return
        slipstreamLastMetricsAtMs = now
        val hostGateCount = synchronized(slipstreamHostGateLock) { slipstreamHostGates.size }
        emitLog(
            "INFO",
            "Slipstream metrics: channel_open_ok=${slipstreamChannelOpensSucceeded.get()}, channel_open_failed=${slipstreamChannelOpensFailed.get()}, active_handshakes=${slipstreamAdaptiveChannelActive.get()}, adaptive_limit=${slipstreamAdaptiveChannelLimit.get()}, queued=${slipstreamChannelOpenQueueDepth.get()}, host_gates=$hostGateCount, host_limit_rejections=${slipstreamHostLimitRejections.get()}"
        )
    }

    private fun handleSocksClient(client: Socket, session: com.jcraft.jsch.Session?) {
        var channel: ChannelDirectTCPIP? = null
        var retainedSlipstreamSession: com.jcraft.jsch.Session? = null
        var slipstreamHostGate: SlipstreamHostGate? = null
        var relayStage = "SOCKS greeting"
        var requestedTarget = "not parsed"
        try {
            client.soTimeout = 15000
            // Slipstream + SSH uses the same proven channel lifecycle as SlipNet:
            // keep the local relay socket low-latency and only attach JSch streams
            // after the remote direct-tcpip channel has been accepted.
            val isSlipstreamSsh = tunnelType.equals("slipstream", ignoreCase = true) &&
                slipstreamConnectionMethod == "ssh"
            if (isSlipstreamSsh) {
                client.tcpNoDelay = true
                // Keep a larger local relay buffer so the QUIC/SSH path can absorb
                // short bursts without forcing the app-side TCP sender to stall.
                client.receiveBufferSize = 256 * 1024
                client.sendBufferSize = 256 * 1024
            }
            val input = client.getInputStream()
            val output = client.getOutputStream()

            // A SOCKS5 greeting is VER, NMETHODS, then exactly NMETHODS method bytes.
            val greeting = readExact(input, 2)
            if (greeting[0] != 0x05.toByte()) {
                val preview = ByteArray(16)
                greeting.copyInto(preview, 0, 0, greeting.size)
                var previewLength = greeting.size
                while (previewLength < preview.size && input.available() > 0) {
                    val count = input.read(preview, previewLength, minOf(preview.size - previewLength, input.available()))
                    if (count <= 0) break
                    previewLength += count
                }
                val hex = preview.copyOf(previewLength).joinToString(" ") { "%02X".format(it.toInt() and 0xff) }
                emitLog("WARN", "Rejected non-SOCKS5 client bytes (first ${previewLength} bytes): $hex")
                return
            }

            val methodCount = greeting[1].toInt() and 0xff
            if (methodCount == 0) {
                output.write(byteArrayOf(0x05, 0xff.toByte()))
                output.flush()
                throw java.io.IOException("SOCKS5 greeting contained zero authentication methods")
            }
            val methods = readExact(input, methodCount)
            if (methods.none { it == 0x00.toByte() }) {
                output.write(byteArrayOf(0x05, 0xff.toByte()))
                output.flush()
                throw java.io.IOException("SOCKS5 client did not offer no-authentication")
            }
            output.write(byteArrayOf(0x05, 0x00))
            output.flush()

            relayStage = "SOCKS request"
            val request = readExact(input, 4)
            if (request[0] != 0x05.toByte() || request[2] != 0x00.toByte()) {
                output.write(byteArrayOf(0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                output.flush()
                throw java.io.IOException("Malformed SOCKS5 request header")
            }

            val command = request[1].toInt() and 0xff
            val atyp = request[3].toInt() and 0xff
            val addressBytes = when (atyp) {
                0x01 -> readExact(input, 4)
                0x03 -> {
                    val size = readExact(input, 1)[0].toInt() and 0xff
                    if (size == 0) throw java.io.IOException("SOCKS5 domain address is empty")
                    byteArrayOf(size.toByte()) + readExact(input, size)
                }
                0x04 -> readExact(input, 16)
                else -> {
                    output.write(byteArrayOf(0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                    output.flush()
                    throw java.io.IOException("Unsupported SOCKS5 address type $atyp")
                }
            }
            val host = when (atyp) {
                0x01 -> InetAddress.getByAddress(addressBytes).hostAddress
                0x03 -> String(addressBytes.copyOfRange(1, addressBytes.size), Charsets.US_ASCII)
                0x04 -> InetAddress.getByAddress(addressBytes).hostAddress
                else -> "unknown"
            }
            val portBytes = readExact(input, 2)
            val port = ((portBytes[0].toInt() and 0xff) shl 8) or (portBytes[1].toInt() and 0xff)
            if (command != 0x01) {
                val commandName = when (command) {
                    0x02 -> "BIND"
                    0x03 -> "UDP_ASSOCIATE"
                    else -> "UNKNOWN(0x${command.toString(16)})"
                }
                output.write(byteArrayOf(0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                output.flush()
                emitLog("WARN", "SOCKS5 $commandName is unsupported; the Rust TUN engine uses TCP CONNECT only")
                return
            }
            if (port == 0) throw java.io.IOException("SOCKS5 destination port is zero")
            requestedTarget = "$host:$port"

            if (isSlipstreamSsh) {
                try {
                    slipstreamHostGate = acquireSlipstreamHostGate(host, port)
                } catch (limitError: Exception) {
                    try {
                        output.write(byteArrayOf(0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                        output.flush()
                    } catch (_: Exception) {}
                    emitLog("WARN", "Slipstream per-host backpressure rejected $requestedTarget: ${limitError.message}")
                    return
                }
            }

            if (tunnelType.equals("slipstream", ignoreCase = true) && slipstreamConnectionMethod == "socks") {
                relayThroughSlipstreamSocks(client, input, output, host, port, atyp, addressBytes, portBytes)
                return
            }

            val activeSession = (if (isSlipstreamSsh) acquireSlipstreamSshSession() else session)
                ?: throw java.io.IOException("SSH session is unavailable for the selected connection method")
            if (isSlipstreamSsh) retainedSlipstreamSession = activeSession
            if (!activeSession.isConnected) throw java.io.IOException("SSH session is disconnected")
            relayStage = "opening SSH direct-tcpip channel"
            var openedSlipstreamChannel: OpenedSlipstreamChannel? = null
            val activeChannel = if (isSlipstreamSsh) {
                val opened = openSlipstreamDirectChannel(activeSession, host, port)
                openedSlipstreamChannel = opened
                opened.channel
            } else {
                // Keep the existing DNSTT channel request unchanged.
                (activeSession.openChannel("direct-tcpip") as ChannelDirectTCPIP).apply {
                    setHost(host)
                    setPort(port)
                    setOrgIPAddress(client.inetAddress.hostAddress ?: "127.0.0.1")
                    setOrgPort(client.port)
                }
            }
            channel = activeChannel

            // JSch requires these streams before CHANNEL_OPEN; the Slipstream helper
            // creates them before connect. Preserve the existing DNSTT sequence.
            val remoteInput = openedSlipstreamChannel?.input ?: activeChannel.inputStream
            val remoteOutput = openedSlipstreamChannel?.output ?: activeChannel.outputStream
            if (!isSlipstreamSsh) {
                activeChannel.connect(45000)
            }

            emitLog("INFO", "SSH direct-tcpip channel opened to $requestedTarget")
            output.write(byteArrayOf(0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
            output.flush()

            relayStage = "SOCKS5 bidirectional relay"
            client.soTimeout = 0
            // Tune only Slipstream+SSH. Keep DNSTT relay buffer sizes unchanged.
            val relayCopyBufferSize = if (isSlipstreamSsh) 64 * 1024 else 16 * 1024
            val uplink = Thread({
                var uploaded = 0L
                try {
                    val buffer = ByteArray(relayCopyBufferSize)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        if (count == 0) continue

                        // JSch's channel OutputStream buffers small writes until
                        // flush(). Flush EVERY chunk so TLS ClientHello and short
                        // WhatsApp frames reach the SSH server while the app is still
                        // waiting for the reply; copyTo() only flushed at EOF.
                        remoteOutput.write(buffer, 0, count)
                        remoteOutput.flush()
                        uploaded += count
                    }
                    emitLog("INFO", "SOCKS uplink streamed $uploaded bytes to $requestedTarget in real time")
                } catch (e: Exception) {
                    if (!client.isClosed) emitLog("WARN", "SOCKS uplink failed for $requestedTarget after $uploaded bytes: ${e.message}")
                } finally {
                    // Propagate TCP half-close only after the client has finished
                    // sending. JSch OutputStream.close() sends SSH channel EOF but
                    // leaves the reverse receive direction alive.
                    try { remoteOutput.close() } catch (_: Exception) {}
                }
            }, "EtuzaSocksUp")
            uplink.isDaemon = true
            uplink.start()

            try {
                val downloaded = remoteInput.copyTo(output, relayCopyBufferSize)
                output.flush()
                emitLog("INFO", "SOCKS downlink received $downloaded bytes from $requestedTarget")
            } catch (e: Exception) {
                if (!client.isClosed) emitLog("WARN", "SOCKS downlink failed for $requestedTarget: ${e.message}")
            } finally {
                // The receive side has ended (or the local client has gone).
                try { activeChannel.disconnect() } catch (_: Exception) {}
                try { client.close() } catch (_: Exception) {}
            }
            try { uplink.join(1000) } catch (_: InterruptedException) {}
        } catch (e: Exception) {
            if (e !is java.io.EOFException && !client.isClosed) {
                emitLog("WARN", "SOCKS relay failed at '$relayStage' for $requestedTarget (${e.javaClass.simpleName}): ${e.message}")
            }
        } finally {
            try { channel?.disconnect() } catch (_: Exception) {}
            retainedSlipstreamSession?.let { releaseSlipstreamSshSession(it) }
            slipstreamHostGate?.let { releaseSlipstreamHostGate(it) }
            try { client.close() } catch (_: Exception) {}
        }
    }

    /**
     * Slipstream SOCKS mode: the local raw TCP listener is a QUIC stream, not a SOCKS proxy.
     * Open one stream for each app CONNECT and negotiate the remote SOCKS5 backend inside it.
     * This mirrors SlipNet's SlipstreamSocksBridge and keeps SSH out of this connection path.
     */
    private fun relayThroughSlipstreamSocks(
        client: Socket,
        clientInput: java.io.InputStream,
        clientOutput: java.io.OutputStream,
        host: String,
        port: Int,
        addressType: Int,
        addressBytes: ByteArray,
        portBytes: ByteArray
    ) {
        var remote: Socket? = null
        var slotAcquired = false
        var localConnectReplied = false
        var uplink: Thread? = null
        try {
            slotAcquired = try {
                slipstreamSocksOpenSemaphore.tryAcquire(15, java.util.concurrent.TimeUnit.SECONDS)
            } catch (interrupted: InterruptedException) {
                Thread.currentThread().interrupt()
                throw java.io.IOException("Interrupted while waiting for a Slipstream SOCKS slot", interrupted)
            }
            if (!slotAcquired) throw java.net.SocketTimeoutException("Slipstream SOCKS is busy; no connection slot became available")

            val upstream = Socket()
            remote = upstream
            upstream.tcpNoDelay = true
            upstream.receiveBufferSize = 65536
            upstream.sendBufferSize = 65536
            upstream.connect(java.net.InetSocketAddress("127.0.0.1", slipstreamLocalPort), 10000)
            upstream.soTimeout = 15000
            val remoteInput = upstream.getInputStream()
            val remoteOutput = upstream.getOutputStream()

            val username = slipstreamSocksUsername.toByteArray(Charsets.UTF_8)
            val password = slipstreamSocksPassword.toByteArray(Charsets.UTF_8)
            val credentialsConfigured = username.isNotEmpty() || password.isNotEmpty()
            if (credentialsConfigured && (username.isEmpty() || password.isEmpty() || username.size > 255 || password.size > 255)) {
                throw java.io.IOException("SOCKS5 username and password must both be set and each fit within 255 UTF-8 bytes")
            }

            // Negotiate auth with the SOCKS5 service configured behind Slipstream.
            remoteOutput.write(if (credentialsConfigured) byteArrayOf(0x05, 0x02, 0x00, 0x02) else byteArrayOf(0x05, 0x01, 0x00))
            remoteOutput.flush()
            val greeting = readExact(remoteInput, 2)
            val selectedMethod = greeting[1].toInt() and 0xff
            if (greeting[0] != 0x05.toByte() || selectedMethod == 0xff) {
                throw java.io.IOException("Remote SOCKS5 server rejected authentication methods")
            }
            when (selectedMethod) {
                0x00 -> emitLog("INFO", "Remote SOCKS5 selected no-authentication")
                0x02 -> {
                    if (!credentialsConfigured) throw java.io.IOException("Remote SOCKS5 requires a username and password")
                    val authRequest = byteArrayOf(0x01, username.size.toByte()) + username +
                        byteArrayOf(password.size.toByte()) + password
                    remoteOutput.write(authRequest)
                    remoteOutput.flush()
                    val authResponse = readExact(remoteInput, 2)
                    if (authResponse[0] != 0x01.toByte() || authResponse[1] != 0x00.toByte()) {
                        throw java.io.IOException("Remote SOCKS5 username/password authentication failed")
                    }
                    emitLog("INFO", "Remote SOCKS5 username/password authentication passed through QUIC")
                }
                else -> throw java.io.IOException("Remote SOCKS5 selected unsupported auth method $selectedMethod")
            }

            val connectRequest = byteArrayOf(0x05, 0x01, 0x00, addressType.toByte()) + addressBytes + portBytes
            remoteOutput.write(connectRequest)
            remoteOutput.flush()
            val response = readExact(remoteInput, 4)
            if (response[0] != 0x05.toByte()) throw java.io.IOException("Invalid SOCKS5 CONNECT response from remote proxy")
            val replyCode = response[1].toInt() and 0xff
            if (replyCode != 0) {
                clientOutput.write(byteArrayOf(0x05, replyCode.toByte(), 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                clientOutput.flush()
                localConnectReplied = true
                throw java.io.IOException("Remote SOCKS5 CONNECT to $host:$port was rejected (code=$replyCode)")
            }

            // Consume the SOCKS5 BND.ADDR/BND.PORT portion before relaying payload bytes.
            when (response[3].toInt() and 0xff) {
                0x01 -> readExact(remoteInput, 6)
                0x03 -> {
                    val length = readExact(remoteInput, 1)[0].toInt() and 0xff
                    readExact(remoteInput, length + 2)
                }
                0x04 -> readExact(remoteInput, 18)
                else -> throw java.io.IOException("Remote SOCKS5 returned an unknown bound address type")
            }

            clientOutput.write(byteArrayOf(0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
            clientOutput.flush()
            localConnectReplied = true
            client.soTimeout = 0
            upstream.soTimeout = 0
            emitLog("INFO", "Slipstream SOCKS5 CONNECT established to $host:$port")

            // The slot only protects the QUIC stream + SOCKS handshake; established streams
            // are independently carried by the QUIC client.
            slipstreamSocksOpenSemaphore.release()
            slotAcquired = false

            var uploaded = 0L
            uplink = Thread({
                try {
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val count = clientInput.read(buffer)
                        if (count < 0) break
                        if (count == 0) continue
                        remoteOutput.write(buffer, 0, count)
                        remoteOutput.flush()
                        uploaded += count
                    }
                } catch (error: Exception) {
                    if (!client.isClosed) emitLog("WARN", "Slipstream SOCKS uplink to $host:$port failed: ${error.message}")
                } finally {
                    try { upstream.shutdownOutput() } catch (_: Exception) {}
                }
            }, "EtuzaSlipSocksUp")
            uplink.isDaemon = true
            uplink.start()

            var downloaded = 0L
            try {
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = remoteInput.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    clientOutput.write(buffer, 0, count)
                    clientOutput.flush()
                    downloaded += count
                }
                emitLog("INFO", "Slipstream SOCKS relay closed for $host:$port; uploaded=$uploaded downloaded=$downloaded")
            } catch (error: Exception) {
                if (!client.isClosed) emitLog("WARN", "Slipstream SOCKS downlink to $host:$port failed: ${error.message}")
            }
        } catch (error: Exception) {
            if (!localConnectReplied && !client.isClosed) {
                try {
                    clientOutput.write(byteArrayOf(0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                    clientOutput.flush()
                    localConnectReplied = true
                } catch (_: Exception) {}
            }
            if (!client.isClosed) emitLog("WARN", "Slipstream SOCKS setup for $host:$port failed: ${error.message}")
        } finally {
            if (slotAcquired) slipstreamSocksOpenSemaphore.release()
            try { remote?.close() } catch (_: Exception) {}
            try { uplink?.join(1000) } catch (_: InterruptedException) {}
        }
    }

    private fun stopSshSocksProxy() {
        try { socksServer?.close() } catch (_: Exception) {}
        socksServer = null
        socksAcceptThread?.interrupt()
        socksAcceptThread = null
    }

    /**
     * Recreate only the Slipstream+SSH parent session over the already-running
     * raw Slipstream TCP listener. The local SOCKS listener and Rust TUN remain up.
     * DNSTT continues to use its original one-shot SSH lifecycle.
     */
    private fun registerSlipstreamCryptoProvider() {
        if (slipstreamBouncyCastleRegistered) return
        synchronized(slipstreamCryptoProviderLock) {
            if (slipstreamBouncyCastleRegistered) return
            try {
                val provider = org.bouncycastle.jce.provider.BouncyCastleProvider()
                if (java.security.Security.getProvider(provider.name) == null) {
                    java.security.Security.addProvider(provider)
                }
                slipstreamBouncyCastleRegistered = java.security.Security.getProvider(provider.name) != null
                if (!slipstreamBouncyCastleRegistered) {
                    emitLog("WARN", "BouncyCastle provider was not registered; curve25519 may be unavailable on this Android device")
                }
            } catch (error: Exception) {
                emitLog("WARN", "Could not register BouncyCastle for Slipstream SSH: ${error.message}")
            }
        }
    }

    /**
     * Match SlipNet's modern JSch setup for Slipstream+SSH only. DNSTT's
     * authentication and session configuration remain on their existing path.
     */
    private fun createSlipstreamSshSession(timeoutMs: Int): com.jcraft.jsch.Session {
        registerSlipstreamCryptoProvider()
        val candidate = JSch().getSession(sshUsername, "127.0.0.1", slipstreamLocalPort)
        if (sshAuthMode == "keyboard-interactive") {
            candidate.setUserInfo(SinglePasswordKeyboardInteractive(sshPassword))
        } else {
            candidate.setPassword(sshPassword)
        }
        val config = Properties()
        config.setProperty("StrictHostKeyChecking", "no")
        config.setProperty(
            "PreferredAuthentications",
            if (sshAuthMode == "keyboard-interactive") "keyboard-interactive" else "password"
        )
        config.setProperty("compression.s2c", "none")
        config.setProperty("compression.c2s", "none")
        config.setProperty("max_input_buffer_size", (2 * 1024 * 1024).toString())
        // Per-session cipher/KEX preferences mirror SlipNet without changing the
        // global JSch settings used by the DNSTT path.
        config.setProperty(
            "kex",
            "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group-exchange-sha256,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group14-sha256"
        )
        config.setProperty("CheckKexes", "")
        config.setProperty(
            "cipher.s2c",
            "aes128-gcm@openssh.com,chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-ctr,aes256-ctr"
        )
        config.setProperty(
            "cipher.c2s",
            "aes128-gcm@openssh.com,chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-ctr,aes256-ctr"
        )
        candidate.setConfig(config)
        candidate.setServerAliveInterval(15000)
        candidate.setServerAliveCountMax(3)
        connectingSshSession = candidate
        try {
            candidate.connect(timeoutMs)
            if (!candidate.isConnected) {
                throw java.io.IOException("SSH reconnect did not establish a session")
            }
            return candidate
        } catch (error: Exception) {
            if (connectingSshSession === candidate) connectingSshSession = null
            try { candidate.disconnect() } catch (_: Exception) {}
            throw error
        }
    }

    // Probe a separate SSH parent session over the existing QUIC transport.
    // Separate TCP sessions reduce per-session head-of-line coupling for long flows.
    private fun measureSlipstreamSshPath(session: com.jcraft.jsch.Session): Long {
        if (!session.isConnected) throw java.io.IOException("SSH session is not connected")
        val startedAt = android.os.SystemClock.elapsedRealtime()
        val probe = session.openChannel("direct-tcpip") as ChannelDirectTCPIP
        try {
            probe.setHost("1.1.1.1")
            probe.setPort(443)
            probe.setOrgIPAddress("127.0.0.1")
            probe.setOrgPort(0)
            probe.connect(5000)
            return (android.os.SystemClock.elapsedRealtime() - startedAt).coerceAtLeast(1L)
        } finally {
            try { probe.disconnect() } catch (_: Exception) {}
        }
    }

    private fun acquireSlipstreamSshSession(): com.jcraft.jsch.Session {
        synchronized(slipstreamSshReconnectLock) {
            val active = sshSession ?: throw java.io.IOException("Slipstream SSH session is unavailable")
            if (!active.isConnected) throw java.io.IOException("Slipstream SSH session is disconnected")
            slipstreamSessionUseCounts.computeIfAbsent(active) { AtomicLong(0L) }.incrementAndGet()
            return active
        }
    }

    private fun releaseSlipstreamSshSession(session: com.jcraft.jsch.Session) {
        var closeNow = false
        synchronized(slipstreamSshReconnectLock) {
            val count = slipstreamSessionUseCounts[session]
            if (count != null && count.decrementAndGet() <= 0L) {
                slipstreamSessionUseCounts.remove(session, count)
                closeNow = retiredSlipstreamSessions.remove(session) != null
            }
        }
        if (closeNow) {
            try { session.disconnect() } catch (_: Exception) {}
            emitLog("INFO", "Retired Slipstream SSH session closed after active streams drained")
        }
    }

    private fun retireSlipstreamSshSession(session: com.jcraft.jsch.Session?) {
        if (session == null) return
        var closeNow = false
        var remaining = 0L
        synchronized(slipstreamSshReconnectLock) {
            remaining = slipstreamSessionUseCounts[session]?.get() ?: 0L
            if (remaining <= 0L) {
                slipstreamSessionUseCounts.remove(session)
                closeNow = true
            } else {
                retiredSlipstreamSessions[session] = true
            }
        }
        if (closeNow) {
            try { session.disconnect() } catch (_: Exception) {}
        } else {
            emitLog("INFO", "Old Slipstream SSH session retained for " + remaining + " active flow(s)")
        }
    }

    /**
     * Observe real TCP downlink rate while Slipstream+SSH is carrying traffic.
     * A 5-second window with at least two >=16 KiB/s samples and a mean of
     * >=16 KiB/s is treated as stream-like traffic. The lower threshold also
     * catches lower-bitrate and burst-delivered mobile video. The guard stays
     * active for 60 seconds after the last qualifying window to cover segment gaps.
     * This is passive telemetry: no test payloads, content inspection or app-usage permission.
     */
    private fun recordSlipstreamMediaStabilitySample(downBytesPerSecond: Long, nowMs: Long) {
        if (!tunnelType.equals("slipstream", ignoreCase = true) || slipstreamConnectionMethod != "ssh") return

        var shouldReport = false
        var mediaActive = false
        var average = 0L
        var variation = 0L
        var lowRateIntervals = 0
        synchronized(slipstreamMediaSampleLock) {
            slipstreamMediaDownloadSamples.addLast(downBytesPerSecond.coerceAtLeast(0L))
            while (slipstreamMediaDownloadSamples.size > 8) {
                slipstreamMediaDownloadSamples.removeFirst()
            }
            val samples = slipstreamMediaDownloadSamples.toList()
            average = if (samples.isEmpty()) 0L else samples.sum() / samples.size
            val variance = if (samples.isEmpty()) 0.0 else {
                samples.map { sample ->
                    val delta = (sample - average).toDouble()
                    delta * delta
                }.average()
            }
            variation = kotlin.math.sqrt(variance).toLong()

            val recent = samples.takeLast(5)
            val recentAverage = if (recent.isEmpty()) 0L else recent.sum() / recent.size
            if (recent.size >= 5 &&
                recent.count { it >= 16L * 1024L } >= 2 &&
                recentAverage >= 16L * 1024L
            ) {
                slipstreamMediaActiveUntilMs = nowMs + 60_000L
            }
            mediaActive = nowMs < slipstreamMediaActiveUntilMs
            // Count only near-idle intervals here. Low-bitrate video commonly
            // falls below 16 KiB/s between segments but is not truly idle.
            lowRateIntervals = if (mediaActive) recent.count { it < 8L * 1024L } else 0
            slipstreamMediaAverageDownBytesPerSec = average
            slipstreamMediaVariationDownBytesPerSec = variation
            slipstreamMediaLowRateIntervals = lowRateIntervals
            shouldReport = slipstreamMediaLastReportedMode != mediaActive ||
                nowMs - slipstreamMediaLastReportedAtMs >= 60_000L
            if (shouldReport) {
                slipstreamMediaLastReportedMode = mediaActive
                slipstreamMediaLastReportedAtMs = nowMs
            }
        }

        if (shouldReport) {
            val mode = if (mediaActive) "STREAM-LIKE TRANSFER" else "NORMAL/IDLE"
            emitLog(
                "INFO",
                "Video Stability Engine: mode=$mode, TCP downlink avg=${average / 1024} KiB/s, variation=${variation / 1024} KiB/s, low-rate samples=${lowRateIntervals}/5; passive guard only"
            )
        }
    }

    private fun resetSlipstreamMediaStability() {
        synchronized(slipstreamMediaSampleLock) {
            slipstreamMediaDownloadSamples.clear()
            slipstreamMediaActiveUntilMs = 0L
            slipstreamMediaLastReportedMode = null
            slipstreamMediaLastReportedAtMs = 0L
            slipstreamMediaAverageDownBytesPerSec = 0L
            slipstreamMediaVariationDownBytesPerSec = 0L
            slipstreamMediaLowRateIntervals = 0
        }
    }

    private fun scanAndSwitchSlipstreamSshSessionIfBetter() {
        if (!shouldRun.get() || slipstreamSshReconnectRequested.get()) return
        val now = android.os.SystemClock.elapsedRealtime()
        if (now - slipstreamLastQualityScanAtMs < 30_000L) return
        slipstreamLastQualityScanAtMs = now
        val mediaGuardActive = now < slipstreamMediaActiveUntilMs
        val requiredImprovementPercent = if (mediaGuardActive) 35L else 20L
        val requiredImprovementMs = if (mediaGuardActive) 50L else 20L

        // Never hold the session-swap lock during network I/O: new app flows must
        // continue acquiring the active session while a standby is being tested.
        val active = synchronized(slipstreamSshReconnectLock) { sshSession } ?: return
        if (!active.isConnected) return

        var candidate: com.jcraft.jsch.Session? = null
        try {
            val activeLatency = try { measureSlipstreamSshPath(active) } catch (probeError: Exception) {
                if (isSlipstreamSessionFailure(probeError)) {
                    slipstreamQualityCandidateWins = 0
                    if (slipstreamSshReconnectRequested.compareAndSet(false, true)) {
                        emitLog(
                            "WARN",
                            "Active Slipstream SSH probe found a dead session (" + probeError.message + "); requesting SSH recovery without restarting TUN"
                        )
                    }
                    return
                }
                emitLog("WARN", "Active Slipstream SSH probe failed: " + probeError.message)
                null
            }
            val recentLowRateIntervals = slipstreamMediaLowRateIntervals
            if (mediaGuardActive && activeLatency != null && activeLatency < 400L && recentLowRateIntervals < 4) {
                slipstreamQualityCandidateWins = 0
                emitLog(
                    "INFO",
                    "Video Stability Engine: keeping healthy active SSH path during sustained download; active-probe=${activeLatency}ms, downlink-avg=${slipstreamMediaAverageDownBytesPerSec / 1024}KiB/s, low-rate-samples=${recentLowRateIntervals}/5; standby login deferred"
                )
                return
            }

            candidate = createSlipstreamSshSession(12_000)
            if (connectingSshSession === candidate) connectingSshSession = null
            if (!shouldRun.get() || !candidate.isConnected) {
                try { candidate.disconnect() } catch (_: Exception) {}
                return
            }
            emitLog("INFO", "Live SSH scan: testing one standby session while VPN remains CONNECTED")

            val candidateLatency = try { measureSlipstreamSshPath(candidate) } catch (probeError: Exception) {
                emitLog("WARN", "Standby Slipstream SSH probe failed: " + probeError.message)
                null
            }

            if (candidateLatency == null) {
                slipstreamQualityCandidateWins = 0
                return
            }

            val activeFailed = activeLatency == null
            val minimumGain = if (activeLatency == null) requiredImprovementMs else {
                maxOf(requiredImprovementMs, activeLatency * requiredImprovementPercent / 100L)
            }
            val better = activeFailed || candidateLatency + minimumGain < activeLatency!!
            if (better) {
                slipstreamQualityCandidateWins += 1
                emitLog("INFO", "SSH scan: active=" + (activeLatency?.toString() ?: "failed") + "ms standby=" + candidateLatency + "ms; media-guard=" + (if (mediaGuardActive) "ON" else "OFF") + "; required-gain=" + requiredImprovementPercent + "%/" + requiredImprovementMs + "ms; confirmation " + slipstreamQualityCandidateWins + "/3")
            } else {
                slipstreamQualityCandidateWins = 0
                emitLog("INFO", "SSH scan: active=" + activeLatency + "ms standby=" + candidateLatency + "ms; media-guard=" + (if (mediaGuardActive) "ON" else "OFF") + "; keeping active path")
                return
            }

            if (activeFailed || slipstreamQualityCandidateWins >= 3) {
                val candidateToSwitch = candidate
                val switched = candidateToSwitch != null && synchronized(slipstreamSshReconnectLock) {
                    if (shouldRun.get() && sshSession === active && candidateToSwitch.isConnected) {
                        sshSession = candidateToSwitch
                        true
                    } else false
                }
                if (switched) {
                    slipstreamQualityCandidateWins = 0
                    retireSlipstreamSshSession(active)
                    emitLog("INFO", "Live SSH switch complete: standby validated" + (if (activeFailed) " after active probe failure" else " as at least 20% faster for 3 scans") + "; VPN/TUN stayed CONNECTED and old flows are draining")
                    candidate = null
                } else {
                    slipstreamQualityCandidateWins = 0
                }
            }
        } catch (scanError: Exception) {
            slipstreamQualityCandidateWins = 0
            if (shouldRun.get()) emitLog("WARN", "Live SSH scan skipped; current path remains active: " + scanError.message)
        } finally {
            try { candidate?.disconnect() } catch (_: Exception) {}
            if (candidate != null && connectingSshSession === candidate) connectingSshSession = null
        }
    }

    private fun startSlipstreamSshSessionMonitor() {
        if (!tunnelType.equals("slipstream", ignoreCase = true) || slipstreamConnectionMethod != "ssh") return
        slipstreamSshMonitorThread?.interrupt()
        slipstreamSshMonitorThread = Thread({
            var retryDelayMs = 1000L
            while (shouldRun.get() && !Thread.currentThread().isInterrupted) {
                try {
                    Thread.sleep(2000L)
                    if (!shouldRun.get()) break
                    cleanupSlipstreamHostGates()
                    maybeEmitSlipstreamMetrics()
                    val transportStopped = slipstreamBridge?.isRunning() != true
                    if (sshSession?.isConnected == true &&
                        !slipstreamSshReconnectRequested.get() &&
                        !transportStopped
                    ) {
                        retryDelayMs = 1000L
                        scanAndSwitchSlipstreamSshSessionIfBetter()
                        continue
                    }

                    synchronized(slipstreamSshReconnectLock) {
                        val bridgeStoppedNow = slipstreamBridge?.isRunning() != true
                        if (!shouldRun.get() ||
                            (sshSession?.isConnected == true &&
                                !slipstreamSshReconnectRequested.get() &&
                                !bridgeStoppedNow)
                        ) return@synchronized

                        if (bridgeStoppedNow) {
                            emitLog("WARN", "Slipstream QUIC process stopped; restarting the transport and rebuilding SSH while keeping TUN alive")
                            val previousBridge = slipstreamBridge
                            try { previousBridge?.stopClient() } catch (_: Exception) {}
                            val replacementBridge = SlipstreamBridge(this) { line ->
                                emitLog(
                                    if (line.contains("error", true) || line.contains("fatal", true)) "WARN" else "INFO",
                                    "Slipstream: $line"
                                )
                            }
                            if (!replacementBridge.startClient(
                                    tunnelDomain,
                                    dnsServer,
                                    slipstreamLocalPort,
                                    slipstreamAuthoritativeMode,
                                    getSlipstreamResolverCandidates().drop(1),
                                    slipstreamKeepAliveInterval,
                                    slipstreamCongestionControl,
                                    slipstreamGso
                                )
                            ) {
                                throw java.io.IOException(
                                    "Slipstream QUIC transport restart failed: ${replacementBridge.lastError ?: "unknown error"}"
                                )
                            }
                            slipstreamLocalPort = replacementBridge.boundPort
                                ?: throw java.io.IOException("Restarted Slipstream transport did not expose a local TCP port")
                            slipstreamBridge = replacementBridge
                            applyAdaptiveSlipstreamKeepAlive("QUIC transport restarted", force = true)
                            val previousSession = sshSession
                            sshSession = null
                            slipstreamSshReconnectRequested.set(true)
                            try { previousSession?.disconnect() } catch (_: Exception) {}
                            emitLog("INFO", "Slipstream QUIC transport restarted on 127.0.0.1:$slipstreamLocalPort; restoring SSH next")
                        }

                        val disconnected = sshSession?.isConnected != true
                        emitLog(
                            "WARN",
                            if (disconnected) {
                                "Slipstream SSH session disconnected; attempting to restore SSH without restarting TUN"
                            } else {
                                "Slipstream SSH channel circuit is open; replacing the connected-but-unhealthy SSH session without restarting TUN"
                            }
                        )
                        var restored = false
                        for (attempt in 1..5) {
                            if (!shouldRun.get()) break
                            var candidate: com.jcraft.jsch.Session? = null
                            try {
                                candidate = createSlipstreamSshSession(20000)
                                if (!shouldRun.get()) {
                                    candidate.disconnect()
                                    break
                                }
                                val previous = sshSession
                                sshSession = candidate
                                slipstreamSshReconnectRequested.set(false)
                                recordSlipstreamChannelOpenSuccess(countAsChannelOpen = false)
                                retireSlipstreamSshSession(previous)
                                emitLog("INFO", "Slipstream SSH session restored successfully (attempt $attempt/5); existing flows drain on the old session")
                                restored = true
                                retryDelayMs = 1000L
                                break
                            } catch (error: Exception) {
                                try { candidate?.disconnect() } catch (_: Exception) {}
                                emitLog("WARN", "Slipstream SSH reconnect attempt $attempt/5 failed: ${error.javaClass.simpleName}: ${error.message}")
                                if (attempt < 5 && shouldRun.get()) {
                                    try { Thread.sleep(retryDelayMs) } catch (_: InterruptedException) {
                                        Thread.currentThread().interrupt()
                                        break
                                    }
                                    retryDelayMs = (retryDelayMs * 2).coerceAtMost(15000L)
                                }
                            }
                        }
                        if (!restored && shouldRun.get()) {
                            emitLog("WARN", "Slipstream SSH is still unavailable; monitor will retry while the VPN service remains active")
                        }
                    }
                } catch (_: InterruptedException) {
                    break
                } catch (error: Exception) {
                    if (shouldRun.get()) emitLog("WARN", "Slipstream SSH monitor error: ${error.message}")
                }
            }
        }, "EtuzaSlipstreamSshMonitor").apply { isDaemon = true; start() }
    }

    private fun adaptiveKeepAliveForCurrentScreen(): Int {
        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
        return if (powerManager.isInteractive) 400 else 5000
    }

    private fun applyAdaptiveSlipstreamKeepAlive(reason: String, force: Boolean = false) {
        if (!tunnelType.equals("slipstream", ignoreCase = true)) return
        val interval = adaptiveKeepAliveForCurrentScreen()
        if (!force && interval == adaptiveKeepAliveIntervalApplied) return
        val bridge = slipstreamBridge ?: return
        if (bridge.updateKeepAliveInterval(interval)) {
            adaptiveKeepAliveIntervalApplied = interval
            slipstreamKeepAliveInterval = interval
            emitLog(
                "INFO",
                "Adaptive QUIC keep-alive set to ${interval} ms (${if (interval == 400) "screen on / app in use" else "screen off / battery-saving mode"}; $reason)"
            )
        } else {
            emitLog("WARN", "Could not apply adaptive QUIC keep-alive=$interval ms ($reason)")
        }
    }

    private fun adaptiveDnsttKeepAliveInterval(): Int {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH && power.isInteractive) 5000 else 15000
    }

    private fun applyAdaptiveDnsttKeepAlive(reason: String) {
        if (tunnelType.equals("slipstream", ignoreCase = true)) return
        val interval = adaptiveDnsttKeepAliveInterval()
        if (interval == dnsttKeepAliveIntervalApplied) return
        val session = sshSession
        if (session?.isConnected == true) {
            try {
                session.setServerAliveInterval(interval)
                session.setServerAliveCountMax(3)
                dnsttKeepAliveIntervalApplied = interval
                emitLog("INFO", "DNSTT SSH keep-alive set to ${interval}ms (${if (interval == 5000) "screen on" else "screen off"}; $reason)")
            } catch (error: Exception) {
                emitLog("WARN", "Could not update DNSTT SSH keep-alive: ${error.message}")
            }
        }
    }

    private fun startAdaptiveDnsttKeepAlive() {
        if (tunnelType.equals("slipstream", ignoreCase = true)) return
        if (dnsttKeepAliveReceiver == null) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    when (intent?.action) {
                        Intent.ACTION_SCREEN_ON -> applyAdaptiveDnsttKeepAlive("screen on")
                        Intent.ACTION_SCREEN_OFF -> applyAdaptiveDnsttKeepAlive("screen off")
                        Intent.ACTION_USER_PRESENT -> applyAdaptiveDnsttKeepAlive("user unlocked")
                    }
                }
            }
            val filter = IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_USER_PRESENT)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(receiver, filter)
            }
            dnsttKeepAliveReceiver = receiver
        }
        dnsttKeepAliveIntervalApplied = -1
        applyAdaptiveDnsttKeepAlive("tunnel established")
    }

    private fun stopAdaptiveDnsttKeepAlive() {
        dnsttKeepAliveReceiver?.let {
            try { unregisterReceiver(it) } catch (_: Exception) {}
        }
        dnsttKeepAliveReceiver = null
        dnsttKeepAliveIntervalApplied = -1
    }

    private fun startAdaptiveSlipstreamKeepAlive() {
        if (!tunnelType.equals("slipstream", ignoreCase = true)) return
        if (adaptiveKeepAliveReceiver == null) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    when (intent?.action) {
                        Intent.ACTION_SCREEN_ON -> applyAdaptiveSlipstreamKeepAlive("screen on")
                        Intent.ACTION_SCREEN_OFF -> applyAdaptiveSlipstreamKeepAlive("screen off")
                        Intent.ACTION_USER_PRESENT -> applyAdaptiveSlipstreamKeepAlive("user unlocked")
                    }
                }
            }
            val filter = IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_USER_PRESENT)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(receiver, filter)
            }
            adaptiveKeepAliveReceiver = receiver
        }
        applyAdaptiveSlipstreamKeepAlive("initial screen state", force = true)
        emitLog("INFO", "Adaptive keep-alive enabled: 400 ms while screen is on; 5000 ms while screen is off")
    }

    private fun stopAdaptiveSlipstreamKeepAlive() {
        adaptiveKeepAliveReceiver?.let { receiver ->
            try { unregisterReceiver(receiver) } catch (_: Exception) {}
        }
        adaptiveKeepAliveReceiver = null
        adaptiveKeepAliveIntervalApplied = -1
    }

    private fun stopSlipstreamSshSessionMonitor() {
        slipstreamSshMonitorThread?.interrupt()
        slipstreamSshMonitorThread = null
        slipstreamQualityCandidateWins = 0
    }


    private fun isConnectionActive(generation: Long): Boolean =
        shouldRun.get() && connectionGeneration.get() == generation &&
            !Thread.currentThread().isInterrupted

    private fun ensureConnectionActive(generation: Long) {
        if (!isConnectionActive(generation)) {
            throw InterruptedException("VPN connection attempt was cancelled")
        }
    }

    private fun connect(generation: Long) {
        if (!isConnectionActive(generation) || isRunning.get()) return
        var stage = "DNSTT"
        try {
            uploadBytes.set(0)
            downloadBytes.set(0)
            resetSlipstreamMediaStability()
            emitLog("INFO", "Server: $serverName")
            val useXray = tunnelType == "xray"
            val useSlipstream = tunnelType.contains("slipstream")
            // Slipstream on Halotel must bootstrap through Google DNS first.
            // Keep the carrier resolver as its only alternate QUIC path.
            if (useSlipstream) dnsServer = "8.8.8.8"
            val protocolLabel = when { useXray -> "Xray"; useSlipstream -> "Slipstream"; else -> "DNSTT" }
            if (!useXray) {
                emitLog("INFO", "$protocolLabel domain: $tunnelDomain")
                emitLog("INFO", "DNS resolver: $dnsServer:53")
                emitLog("INFO", "Transport: ${if (useSlipstream) "QUIC over DNS" else "DNSTT over DNS/UDP"}")
                emitLog("INFO", "Local tunnel endpoint: 127.0.0.1:${if (useSlipstream) slipstreamLocalPort else dnsttPort}")
            }
            val slipstreamSocksMode = useSlipstream && slipstreamConnectionMethod == "socks"
            val pathDescription = when {
                useXray -> "Xray-core -> Android TUN"
                slipstreamSocksMode -> "DNS/QUIC -> Slipstream -> remote SOCKS5 -> local SOCKS5 -> Rust TUN"
                useSlipstream -> "DNS/QUIC -> Slipstream -> SSH -> SOCKS5 -> Rust TUN"
                else -> "DNS/UDP -> DNSTT -> SSH -> SOCKS5 -> Rust TUN"
            }
            emitLog("INFO", "Tunnel path: $pathDescription")
            if (useXray) {
                emitLog("INFO", "Xray JSON profile selected; DNSTT/SSH bootstrap is bypassed.")
            } else if (!slipstreamSocksMode) {
                emitLog("INFO", "SSH user: $sshUsername")
                emitLog("INFO", "SSH authentication: $sshAuthMode")
            } else {
                emitLog("INFO", "Slipstream connection method: SOCKS5; remote credentials: ${if (slipstreamSocksUsername.isBlank()) "none" else "configured"}")
            }
            emitLog("INFO", "VPN permission granted by Android")
            emitLog("INFO", "VPN connection sequence started")
            createNotificationChannel()
            acquireWakeLock()
            ensureConnectionActive(generation)
            if (!useXray && !slipstreamSocksMode && (sshUsername.isBlank() || sshPassword.isBlank())) {
                throw IllegalArgumentException("SSH username and password are required")
            }
            if (slipstreamSocksMode && ((slipstreamSocksUsername.isBlank()) != (slipstreamSocksPassword.isBlank()))) {
                throw IllegalArgumentException("SOCKS5 username and password must both be provided, or both left blank")
            }
            if (slipstreamSocksMode && (slipstreamSocksUsername.toByteArray(Charsets.UTF_8).size > 255 || slipstreamSocksPassword.toByteArray(Charsets.UTF_8).size > 255)) {
                throw IllegalArgumentException("SOCKS5 username and password must each be 255 UTF-8 bytes or less")
            }
            if (!useXray && !useSlipstream && transportType != "udp") throw IllegalArgumentException("DNSTT currently requires DNS over UDP")
            if (!useXray && tunnelDomain.isBlank()) throw IllegalArgumentException("DNS tunnel domain is required")
            if (useXray && (xrayConfigJson.isBlank() || xrayConfigJson.length > 1_048_576)) throw IllegalArgumentException("A valid Xray JSON profile (maximum 1 MB) is required")
            // A resolver that completes the DNSTT handshake may still have a poor
            // data path for the following SSH stream. Retry the complete DNSTT+SSH
            // sequence with the next permitted resolver only for transport timeouts/
            // resets; authentication failures should be surfaced immediately.
            val resolvers = if (useXray) emptyList() else if (useSlipstream) getSlipstreamResolverCandidates() else getDnsttResolverCandidates()
            var connectedSession: com.jcraft.jsch.Session? = null
            var connectedResolver: String? = null
            var lastAttemptError: Exception? = null
            var slipstreamSocksReady = false

            if (useXray) {
                stage = "Xray"
                emitLog("INFO", "Preparing the on-demand Xray engine module and JSON profile.")
            } else if (useSlipstream) {
                stage = "Slipstream"
                if (!SlipstreamBridge.binaryAvailable(this)) throw IllegalStateException("Slipstream engine module is not supported on this device ABI.")
                // Clean up any stale child process before starting a fresh Slipstream client.
                try { slipstreamBridge?.stopClient() } catch (_: Exception) {}
                slipstreamBridge = null
                val bridge = SlipstreamBridge(this) { line -> emitLog(if (line.contains("error", true) || line.contains("fatal", true)) "WARN" else "INFO", "Slipstream: $line") }
                // Publish the bridge before startup so Disconnect can kill its child
                // process even while startClient() is still waiting for the listener.
                connectingSlipstreamBridge = bridge
                slipstreamBridge = bridge
                ensureConnectionActive(generation)
                if (!bridge.startClient(
                        tunnelDomain,
                        dnsServer,
                        slipstreamLocalPort,
                        slipstreamAuthoritativeMode,
                        resolvers.drop(1),
                        slipstreamKeepAliveInterval,
                        slipstreamCongestionControl,
                        slipstreamGso
                    )) throw IllegalStateException("Slipstream client failed to start: ${bridge.lastError ?: "unknown error"}")
                ensureConnectionActive(generation)
                connectingSlipstreamBridge = null
                slipstreamLocalPort = bridge.boundPort ?: throw IllegalStateException("Slipstream local port was not assigned")
                startAdaptiveSlipstreamKeepAlive()
                emitLog("INFO", "Slipstream QUIC keep-alive baseline=5000ms; runtime adaptive=400ms screen-on / 5000ms screen-off; SSH keepalive is 15000ms")
                if (slipstreamSocksMode) {
                    stage = "SOCKS5"
                    emitLog("INFO", "Slipstream SOCKS mode: verifying remote SOCKS5 auth and DNS TCP forwarding through QUIC")
                    verifySlipstreamSocksBackend()
                    startSshSocksProxy(null)
                    if (!verifyTcpListener(proxyPort, "Slipstream SOCKS5")) {
                        throw IllegalStateException("Slipstream SOCKS5 local bridge did not start")
                    }
                    slipstreamSocksReady = true
                    connectedResolver = dnsServer
                    emitLog("INFO", "Slipstream+SOCKS5 local bridge is ready; remote SOCKS5 handshake will be verified on first app connection")
                } else {
                emitLog("INFO", "Slipstream raw TCP tunnel ready on 127.0.0.1:$slipstreamLocalPort; SSH profile target=$sshHost:$sshPort")
                stage = "SSH"
                // Slipstream + SSH uses a raw TCP tunnel, like SlipNet's
                // startOverProxy() path. Its local listener is NOT a SOCKS5 proxy:
                // JSch must connect directly to the local Slipstream TCP port.
                // Sending a SOCKS5 greeting here causes the listener to close the stream.
                // Wait for the Slipstream data path by retrying SSH, matching SlipNet's
                // three-attempt startup. A local TCP listener alone does not prove QUIC
                // has completed its first bidirectional stream.
                var connectedSlipstreamSession: com.jcraft.jsch.Session? = null
                for (attempt in 1..3) {
                    ensureConnectionActive(generation)
                    var attemptSession: com.jcraft.jsch.Session? = null
                    try {
                        emitLog("INFO", "Waiting for SSH banner and authentication through Slipstream (attempt $attempt/3; 45-second timeout)")
                        attemptSession = createSlipstreamSshSession(45000)
                        ensureConnectionActive(generation)
                        connectingSshSession = null
                        if (!attemptSession.isConnected) {
                            throw IllegalStateException("SSH authentication did not establish through Slipstream")
                        }
                        connectedSlipstreamSession = attemptSession
                        break
                    } catch (error: Exception) {
                        try { attemptSession?.disconnect() } catch (_: Exception) {}
                        emitLog("WARN", "SSH over Slipstream attempt " + attempt + "/3 failed: " +
                            error.javaClass.simpleName + ": " + (error.message ?: "unknown error"))
                        if (!isRetryableSshPathFailure(error) || attempt == 3) throw error
                        Thread.sleep(1000L * attempt)
                    }
                }

                ensureConnectionActive(generation)
                val candidateSession = connectedSlipstreamSession
                    ?: throw IllegalStateException("SSH could not connect through Slipstream after 3 attempts")
                connectingSshSession = null
                sshSession = candidateSession
                slipstreamSshReconnectRequested.set(false)
                recordSlipstreamChannelOpenSuccess(countAsChannelOpen = false)
                emitLog("INFO", "TCP PROBE PASSED: SSH authentication completed through Slipstream")
                emitState("ssh_connected")
                startSshSocksProxy(candidateSession)
                if (!verifyTcpListener(proxyPort, "SSH SOCKS5")) {
                    throw IllegalStateException("SSH SOCKS5 listener did not start")
                }
                connectedSession = candidateSession
                connectedResolver = dnsServer
                }
            } else {
            for ((index, resolver) in resolvers.withIndex()) {
                stage = "DNSTT"
                val attempt = index + 1
                if (!startDnsttClient(resolver, attempt, resolvers.size)) {
                    lastAttemptError = IllegalStateException(
                        "DNSTT handshake failed through resolver $resolver:53"
                    )
                    continue
                }

                stage = "SSH"
                var candidateSession: com.jcraft.jsch.Session? = null
                try {
                    emitLog(
                        "INFO",
                        "TCP PROBE: opening SSH stream through DNSTT 127.0.0.1:$dnsttPort; configured backend target=$sshHost:$sshPort"
                    )
                    candidateSession = JSch().getSession(sshUsername, "127.0.0.1", dnsttPort)
                    if (sshAuthMode == "keyboard-interactive") {
                        candidateSession.setUserInfo(SinglePasswordKeyboardInteractive(sshPassword))
                    } else {
                        candidateSession.setPassword(sshPassword)
                    }

                    val config = Properties()
                    config.setProperty("StrictHostKeyChecking", "no")
                    config.setProperty(
                        "PreferredAuthentications",
                        if (sshAuthMode == "keyboard-interactive") "keyboard-interactive" else "password"
                    )
                    config.setProperty("compression.s2c", "none")
                    config.setProperty("compression.c2s", "none")
                    candidateSession.setConfig(config)
                    candidateSession.setServerAliveInterval(5000)
                    candidateSession.setServerAliveCountMax(3)
                    connectingSshSession = candidateSession
                    ensureConnectionActive(generation)

                    emitLog(
                        "INFO",
                        "TCP PROBE: waiting for SSH banner and authentication over DNSTT (45-second timeout)"
                    )
                    candidateSession.connect(45000)
                    ensureConnectionActive(generation)
                    connectingSshSession = null
                    if (!candidateSession.isConnected) {
                        throw IllegalStateException("SSH authentication did not establish a session")
                    }

                    sshSession = candidateSession
                    emitLog("INFO", "TCP PROBE PASSED: SSH TCP/banner/authentication completed via $resolver:53")
                    emitLog(
                        "INFO",
                        "SSH $sshAuthMode authentication succeeded via DNS resolver $resolver; starting SOCKS5 port $proxyPort"
                    )
                    emitState("ssh_connected")
                    startSshSocksProxy(candidateSession)
                    if (!verifyTcpListener(proxyPort, "SSH SOCKS5")) {
                        throw IllegalStateException("SSH SOCKS5 listener did not start")
                    }

                    connectedSession = candidateSession
                    connectedResolver = resolver
                    break
                } catch (e: Exception) {
                    if (!isConnectionActive(generation)) throw InterruptedException("VPN connection attempt was cancelled")
                    emitLog("WARN", "TCP PROBE FAILED via $resolver:53: ${e.javaClass.simpleName}: ${e.message}")
                    try { candidateSession?.disconnect() } catch (_: Exception) {}
                    if (connectingSshSession === candidateSession) connectingSshSession = null
                    sshSession = null
                    stopSshSocksProxy()
                    lastAttemptError = e

                    if (isRetryableSshPathFailure(e) && index < resolvers.lastIndex) {
                        emitLog(
                            "WARN",
                            "SSH stream timed out or reset via resolver $resolver:53; retrying DNSTT+SSH with the next resolver. Cause: ${e.message}"
                        )
                        stopDnsttClient()
                        continue
                    }
                    throw e
                }
            }

            }

            if (connectedSession == null && !slipstreamSocksReady && !useXray) {
                throw lastAttemptError
                    ?: IllegalStateException("No DNS resolver produced a working DNSTT+SSH connection")
            }

            // The TUN must advertise the resolver that actually completed DNSTT + SSH.
            // Otherwise a successful fallback can still leave Android apps querying a dead DNS.
            connectedResolver?.let { activeResolver ->
                dnsServer = activeResolver
                emitLog("INFO", "Active TUN DNS resolver selected after connection fallback: $dnsServer:53")
            }

            stage = "INTERNET"
            if (useXray) {
                emitLog("INFO", "Xray core will establish the encrypted outbound through its own TUN engine.")
            } else if (tunnelType.equals("slipstream", ignoreCase = true)) {
                if (slipstreamSocksMode) {
                    emitLog("INFO", "Slipstream+SOCKS5 ready: local bridge is listening; remote proxy connectivity will be confirmed by app requests")
                } else {
                    // Slipstream+SSH retains its existing startup path.
                    emitLog("INFO", "Slipstream+SSH ready: SSH authenticated and local SOCKS5 handshake passed; proceeding to TUN")
                }
            } else {
                emitLog("INFO", "Checking real HTTPS internet access through SSH SOCKS5 before marking VPN connected")
                // Preserve the established DNSTT connectivity check unchanged.
                verifyInternetThroughSocks()
            }

            stage = "TUN"
            ensureConnectionActive(generation)
            val activeMtu = mtu.coerceIn(576, 1500)
            val builder = Builder().setSession("ETUZA TUNNEL PLUS")
                .addAddress("10.8.0.2", 32).addRoute("0.0.0.0", 0)
                .addDnsServer(dnsServer).setMtu(activeMtu).setBlocking(false)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                // All engines run inside this app package, which is excluded from the VPN TUN.
                builder.addDisallowedApplication(packageName)
            }
            val establishedTun = builder.establish() ?: throw IllegalStateException("Android did not establish VPN TUN interface")
            if (!isConnectionActive(generation)) {
                try { establishedTun.close() } catch (_: Exception) {}
                return
            }
            vpnInterface = establishedTun
            ensureConnectionActive(generation)
            emitLog("INFO", "TUN established: 10.8.0.2/32 MTU=$activeMtu DNS=$dnsServer:53; Rust TUN engine")
            if (useXray) {
                val client = EngineModuleClient.bind(this, "xray")
                xrayEngineClient = client
                val started = client.remote.startXray(xrayConfigJson, establishedTun)
                if (!started || !client.remote.isRunning()) {
                    val detail = try { client.remote.getLastError() } catch (_: Exception) { "" }
                    client.close()
                    xrayEngineClient = null
                    throw IllegalStateException(detail.ifBlank { "Xray core did not start successfully." })
                }
                emitLog("INFO", "Xray core is running on the Android TUN interface.")
            } else {
                startSlipstreamSshSessionMonitor()
                startPacketEngine()
                if (!tunnelType.equals("slipstream", ignoreCase = true)) startAdaptiveDnsttKeepAlive()
            }
            isRunning.set(true)
            updateNotification("connected")
            emitLog("INFO", when {
                useXray -> "Xray core -> Android TUN is connected."
                slipstreamSocksMode -> "Rust TUN engine started; Slipstream QUIC -> remote SOCKS5 -> local SOCKS5 127.0.0.1:$proxyPort -> TUN"
                useSlipstream -> "Rust TUN engine started; Slipstream QUIC -> SSH -> SOCKS5 127.0.0.1:$proxyPort -> TUN"
                else -> "Rust TUN engine started; DNSTT -> SSH -> SOCKS5 127.0.0.1:$proxyPort -> TUN"
            })
            if (!useXray) emitLog("INFO", "DNS UDP queries are converted to DNS-over-TCP through the local SOCKS5 bridge; other UDP is not carried")
            reportUsage("connected", 0L, 0L)
            emitState("tunnel_started")
            beginAccessPolicyMonitoring()
        } catch (error: LinkageError) {
            if (!isConnectionActive(generation)) {
                emitLog("INFO", "Connection attempt cancelled; no reconnect will be started")
                return
            }
            emitLog("ERROR", "$stage native engine linkage failed: ${error.message ?: error.javaClass.simpleName}")
            emitState(if (stage == "SSH") "ssh_failed" else if (stage == "DNSTT") "dnstt_failed" else "tunnel_failed")
            disconnect()
        } catch (e: Exception) {
            if (!isConnectionActive(generation)) {
                emitLog("INFO", "Connection attempt cancelled; no reconnect will be started")
                return
            }
            emitLog("ERROR", "$stage stage failed: ${e.message}")
            emitState(if (stage == "SSH") "ssh_failed" else if (stage == "DNSTT") "dnstt_failed" else "tunnel_failed")
            disconnect()
        }
    }

    private fun startPacketEngine() {
        val activeTun = vpnInterface ?: throw IllegalStateException("TUN interface is not established")
        val duplicateFd = ParcelFileDescriptor.dup(activeTun.fileDescriptor).detachFd()
        val activeMtu = mtu.coerceIn(576, 1500)
        // For Slipstream, carry app DNS directly as DNS-over-TCP to the selected
        // resolver over the existing SSH SOCKS5 path. The previous DoH-first route
        // opened an extra TLS channel to dns.google:443 and could wait up to 12 seconds
        // before falling back to DNS-over-TCP, adding avoidable latency on DNS tunnels.
        // This does not change Slipstream's outer QUIC-over-DNS transport.
        val useDohForAppDns = false
        val isSlipstreamSsh = tunnelType.equals("slipstream", ignoreCase = true) && slipstreamConnectionMethod == "ssh"
        if (!rustTunEngine.start(duplicateFd, activeMtu, proxyHost, proxyPort, useDohForAppDns, isSlipstreamSsh)) {
            throw IllegalStateException(rustTunEngine.lastError ?: "Rust TUN-to-SOCKS5 engine failed to start")
        }
        startTrafficStats()
        emitLog(
            "INFO",
            if (isSlipstreamSsh) {
                "Slipstream+SSH QUIC fallback assist enabled for UDP/443; compatible apps may retry HTTPS over TCP. General UDP relay still requires a server-side UDP gateway."
            } else {
                "QUIC UDP fallback assist is enabled only for Slipstream+SSH; this tunnel mode does not relay general UDP."
            }
        )
        emitLog(
            "INFO",
            if (useDohForAppDns) {
                "Rust packet engine active: TCP via SSH SOCKS5 CONNECT; app DNS via DNS-over-HTTPS through SSH SOCKS5/443 (TCP DNS/53 fallback)"
            } else {
                "Rust packet engine active: TCP via SSH SOCKS5 CONNECT; app DNS via the original DNS-over-TCP route"
            }
        )
    }

    private fun startTrafficStats() {
        trafficStatsThread?.interrupt()
        pendingUsageUpBytes.set(0L)
        pendingUsageDownBytes.set(0L)
        trafficStatsThread = Thread {
            var previousUpload = 0L
            var previousDownload = 0L
            var previousSampleAt = android.os.SystemClock.elapsedRealtime()
            var lastUsageReportAt = previousSampleAt
            while (shouldRun.get()) {
                try {
                    Thread.sleep(1000)
                    val stats = rustTunEngine.stats()
                    val currentUpload = stats.getOrNull(0) ?: uploadBytes.get()
                    val currentDownload = stats.getOrNull(1) ?: downloadBytes.get()
                    uploadBytes.set(currentUpload)
                    downloadBytes.set(currentDownload)
                    val upDelta = (currentUpload - previousUpload).coerceAtLeast(0)
                    val downDelta = (currentDownload - previousDownload).coerceAtLeast(0)
                    previousUpload = currentUpload
                    previousDownload = currentDownload
                    pendingUsageUpBytes.addAndGet(upDelta)
                    pendingUsageDownBytes.addAndGet(downDelta)
                    val now = android.os.SystemClock.elapsedRealtime()
                    val sampleIntervalMs = (now - previousSampleAt).coerceAtLeast(1L)
                    previousSampleAt = now
                    val downBytesPerSecond = ((downDelta.toDouble() * 1000.0) / sampleIntervalMs.toDouble()).toLong()
                    recordSlipstreamMediaStabilitySample(downBytesPerSecond, now)
                    if (now - lastUsageReportAt >= 60_000L) {
                        val reportUp = pendingUsageUpBytes.getAndSet(0L)
                        val reportDown = pendingUsageDownBytes.getAndSet(0L)
                        reportUsage("heartbeat", reportUp, reportDown)
                        lastUsageReportAt = now
                    }
                    android.os.Handler(android.os.Looper.getMainLooper()).post {
                        MainActivity.eventSink?.success("traffic|$upDelta|$downDelta|$currentUpload|$currentDownload")
                    }
                } catch (_: InterruptedException) {
                    break
                }
            }
        }.apply { name = "EtuzaTrafficStats"; isDaemon = true; start() }
    }

    private fun reportUsage(event: String, bytesUp: Long, bytesDown: Long) {
        try {
            val deviceId = getUsageDeviceId(this)
            val safeUp = bytesUp.coerceIn(0L, 1_073_741_824L)
            val safeDown = bytesDown.coerceIn(0L, 1_073_741_824L)
            val sessionId = usageSessionId ?: UUID.randomUUID().toString()
            val profileId = serverProfileId?.takeIf {
                it.matches(Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))
            }
            val deviceLabel = "${Build.MANUFACTURER} ${Build.MODEL}".trim().take(160)
            val appVersion = try {
                packageManager.getPackageInfo(packageName, 0).versionName ?: "unknown"
            } catch (_: Exception) {
                "unknown"
            }

            usageExecutor.execute {
                // The app process is excluded from Android VPN routing. Use the
                // established SSH SOCKS5 tunnel explicitly, then physical fallback
                // routes only if the tunnel proxy is unavailable.
                val routes = mutableListOf<Pair<String, android.net.Network?>>()
                val physicalNetworks = underlyingInternetNetworks()
                val connectivity = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                val validatedNetworks = physicalNetworks.filter { network ->
                    connectivity.getNetworkCapabilities(network)
                        ?.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
                }
                val unvalidatedNetworks = physicalNetworks.filterNot { it in validatedNetworks }

                // Prefer a healthy direct network for lightweight telemetry. If
                // the carrier only permits tunnel traffic, use the active local SOCKS5 bridge.
                validatedNetworks.take(2).forEachIndexed { index, network ->
                    routes.add("validated physical network ${index + 1}" to network)
                }
                if (hasActiveSshSocksTunnel()) routes.add("VPN local SOCKS5 tunnel" to null)
                unvalidatedNetworks.take(2).forEachIndexed { index, network ->
                    routes.add("fallback physical network ${index + 1}" to network)
                }

                val payload = JSONObject()
                    .put("deviceId", deviceId)
                    .put("sessionId", sessionId)
                    .put("deviceLabel", deviceLabel)
                    .put("appVersion", appVersion)
                    .put("serverProfileId", profileId ?: JSONObject.NULL)
                    .put("event", event)
                    .put("bytesUp", safeUp)
                    .put("bytesDown", safeDown)

                var lastConnectionError: Exception? = null
                var lastRouteLabel = "no usable route"
                var payloadMayHaveBeenSent = false
                var delivered = false

                for ((networkIndex, route) in routes.withIndex()) {
                    val (routeLabel, network) = route
                    lastRouteLabel = routeLabel
                    var connection: HttpURLConnection? = null
                    var requestBodyStarted = false
                    try {
                        val usageUrl = URL(SUPABASE_USAGE_ENDPOINT)
                        connection = if (network == null) {
                            openConnectionThroughVpnTunnel(usageUrl)
                        } else {
                            network.openConnection(usageUrl) as HttpURLConnection
                        }
                        connection.apply {
                            requestMethod = "POST"
                            connectTimeout = 20_000
                            // The Edge Function acknowledges validated events quickly (202);
                            // allow slow VPN paths time to return the acknowledgement.
                            readTimeout = 30_000
                            doOutput = true
                            useCaches = false
                            instanceFollowRedirects = true
                            setRequestProperty("apikey", SUPABASE_USAGE_PUBLISHABLE_KEY)
                            setRequestProperty("Content-Type", "application/json")
                            setRequestProperty("Accept", "application/json")
                            setRequestProperty("Cache-Control", "no-cache")
                            setRequestProperty("Connection", "close")
                        }

                        // Establish the selected route before sending the event body.
                        // Retry another route only before the body is sent; replaying after send
                        // could count transferred bytes twice.
                        connection.connect()
                        requestBodyStarted = true
                        payloadMayHaveBeenSent = true
                        connection.outputStream.use {
                            it.write(payload.toString().toByteArray(Charsets.UTF_8))
                        }

                        val responseCode = connection.responseCode
                        emitLog(
                            if (responseCode in 200..299) "INFO" else "WARN",
                            "Usage report $event: HTTP $responseCode, upload=$safeUp, download=$safeDown"
                        )
                        try {
                            val responseStream = if (responseCode in 200..299) connection.inputStream else connection.errorStream
                            responseStream?.close()
                        } catch (_: Exception) { }
                        delivered = responseCode in 200..299
                        break
                    } catch (error: Exception) {
                        if (requestBodyStarted) {
                            // The server may already have committed this event. Do not replay a
                            // byte-count payload after a read/write timeout.
                            emitLog("WARN", "Usage report $event response timed out after send; not replayed to avoid duplicate usage: ${error.message}")
                            break
                        }
                        lastConnectionError = error
                        if (networkIndex < routes.lastIndex) {
                            emitLog("INFO", "Usage report $event: $routeLabel failed before send; trying another")
                        }
                    } finally {
                        connection?.disconnect()
                    }
                }

                if (!delivered && !payloadMayHaveBeenSent && event == "heartbeat" &&
                    (safeUp > 0L || safeDown > 0L)) {
                    // Nothing was sent, so preserve the measured bytes for the
                    // next heartbeat rather than silently losing usage totals.
                    pendingUsageUpBytes.addAndGet(safeUp)
                    pendingUsageDownBytes.addAndGet(safeDown)
                    emitLog("INFO", "Usage heartbeat could not reach the server; traffic totals were retained for retry")
                }
                if (!delivered && lastConnectionError != null) {
                    emitLog("WARN", "Usage report $event could not connect via $lastRouteLabel: ${lastConnectionError.message}")
                }
            }
        } catch (error: Exception) {
            emitLog("WARN", "Could not queue usage report $event: ${error.message}")
        }
    }

    private fun disconnect() {
        // Invalidate the current handshake before closing any resources. This also
        // prevents a late SSH/QUIC success from reviving a user-cancelled tunnel.
        connectionGeneration.incrementAndGet()
        shouldRun.set(false)
        activeServerProfileId = null
        accessSessionId = null
        currentAccessSessionId = null
        val worker = connectThread
        connectThread = null
        if (worker != null && worker !== Thread.currentThread()) worker.interrupt()
        val pendingSession = connectingSshSession
        connectingSshSession = null
        try { pendingSession?.disconnect() } catch (_: Exception) {}
        val pendingBridge = connectingSlipstreamBridge
        connectingSlipstreamBridge = null
        try { pendingBridge?.stopClient() } catch (_: Exception) {}

        AccessCodeNotification.cancel(this)
        expiryRunnable?.let { expiryHandler.removeCallbacks(it) }
        expiryRunnable = null
        accessPolicyRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
        accessPolicyRunnable = null
        accessGraceRunnable?.let { accessPolicyHandler.removeCallbacks(it) }
        accessGraceRunnable = null
        accessGracePending = false
        hasValidAccessGrant = false
        lastKnownPolicyEnabled = null
        stopSlipstreamSshSessionMonitor()
        stopAdaptiveSlipstreamKeepAlive()
        stopAdaptiveDnsttKeepAlive()
        val wasConnected = isRunning.getAndSet(false)
        trafficStatsThread?.interrupt()
        if (wasConnected) {
            val finalUp = pendingUsageUpBytes.getAndSet(0L)
            val finalDown = pendingUsageDownBytes.getAndSet(0L)
            reportUsage("disconnected", finalUp, finalDown)
        }
        trafficStatsThread = null
        emitLog("INFO", "Stopping Rust TUN, SSH, DNSTT and Slipstream components")
        try { xrayEngineClient?.remote?.stopEngine() } catch (e: Exception) { Log.w(TAG, "Xray stop: ${e.message}") }
        try { xrayEngineClient?.close() } catch (_: Exception) {}
        xrayEngineClient = null
        rustTunEngine.stop()
        try { vpnInterface?.close() } catch (e: Exception) { Log.w(TAG, "TUN close: ${e.message}") }
        vpnInterface = null
        stopSshSocksProxy()
        try { sshSession?.disconnect() } catch (e: Exception) { Log.w(TAG, "SSH close: ${e.message}") }
        sshSession = null
        retiredSlipstreamSessions.keys.toList().forEach { try { it.disconnect() } catch (_: Exception) {} }
        retiredSlipstreamSessions.clear()
        slipstreamSessionUseCounts.clear()
        stopDnsttClient()
        try { slipstreamBridge?.stopClient() } catch (e: Exception) { Log.w(TAG, "Slipstream close: ${e.message}") }
        slipstreamBridge = null
        releaseWakeLock()
        emitState("disconnected")
        stopForeground(STOP_FOREGROUND_REMOVE)
        getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
        stopSelf()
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
                action = ACTION_STOP
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // Use correct protocol name based on transport type
        val protocolName = if (tunnelType.contains("slipstream")) "Slipstream" else "DNSTT"

        val (title, text, icon) = when (state) {
            "connecting" -> Triple(
                "$protocolName VPN Connecting...",
                "Establishing tunnel via $dnsServer",
                android.R.drawable.ic_popup_sync
            )
            "connected" -> Triple(
                "$protocolName VPN Connected",
                "Tunneling via $dnsServer",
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
            ).apply {
                setReferenceCounted(false)
            }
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


private class SinglePasswordKeyboardInteractive(
    private val secret: String
) : UserInfo, UIKeyboardInteractive {
    override fun getPassphrase(): String? = null
    override fun getPassword(): String = secret
    override fun promptPassword(message: String?): Boolean = true
    override fun promptPassphrase(message: String?): Boolean = false
    override fun promptYesNo(message: String?): Boolean = true
    override fun showMessage(message: String?) = Unit

    override fun promptKeyboardInteractive(
        destination: String?,
        name: String?,
        instruction: String?,
        prompt: Array<String>?,
        echo: BooleanArray?
    ): Array<String>? {
        // This profile stores one secret, so only a single prompt can be answered safely.
        if (prompt == null || prompt.size != 1) return null
        return arrayOf(secret)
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