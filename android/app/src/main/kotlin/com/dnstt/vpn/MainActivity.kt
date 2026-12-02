package com.dnstt.vpn
import android.app.Activity
import android.content.Intent
import android.net.VpnService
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
        private const val DEVICE_KEY_ALIAS = "etuza_config_device_key_v1"
        @Volatile var eventSink: EventChannel.EventSink? = null
        @Volatile private var dnsttClient: mobile.DnsttClient? = null
        @Volatile private var sshClient: SshTunnelClient? = null
        private val engineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        private val startInProgress = AtomicBoolean(false)
    }
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingStartResult: MethodChannel.Result? = null
    private var pendingStartArgs: Map<String, Any?>? = null
    @Volatile private var continueStarting = true

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.plugins.add(LanSharePlugin())
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    val state = if (DnsttVpnService.isRunning.get()) {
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

            // If end-to-end verification or tun2socks startup fails, release both
            // upstream clients so a retry does not collide with stale local ports.
            if (state == "error" || state.startsWith("error:")) {
                engineScope.launch {
                    try { sshClient?.disconnect() } catch (_: Exception) {}
                    sshClient = null
                    try { dnsttClient?.stop() } catch (_: Exception) {}
                    dnsttClient = null
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "get_device_key_info" -> {
                        try { result.success(getDeviceKeyInfo()) }
                        catch (t: Throwable) { result.error("DEVICE_KEY_ERROR", t.message, null) }
                    }
                    "wrap_config_key" -> {
                        try {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val publicKey = android.util.Base64.decode(args["publicKey"] as? String ?: "", android.util.Base64.DEFAULT)
                            val rawKey = android.util.Base64.decode(args["key"] as? String ?: "", android.util.Base64.DEFAULT)
                            val key = java.security.KeyFactory.getInstance("RSA").generatePublic(java.security.spec.X509EncodedKeySpec(publicKey))
                            val cipher = javax.crypto.Cipher.getInstance("RSA/ECB/OAEPWithSHA-256AndMGF1Padding")
                            cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, key, javax.crypto.spec.OAEPParameterSpec("SHA-256", "MGF1", java.security.spec.MGF1ParameterSpec.SHA1, javax.crypto.spec.PSource.PSpecified.DEFAULT))
                            result.success(android.util.Base64.encodeToString(cipher.doFinal(rawKey), android.util.Base64.NO_WRAP))
                        } catch (t: Throwable) { result.error("DEVICE_KEY_WRAP_FAILED", t.message, null) }
                    }
                    "unwrap_config_key" -> {
                        try {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val wrapped = android.util.Base64.decode(args["wrappedKey"] as? String ?: "", android.util.Base64.DEFAULT)
                            val keyStore = java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                            val privateKey = keyStore.getKey(DEVICE_KEY_ALIAS, null) as java.security.PrivateKey
                            val cipher = javax.crypto.Cipher.getInstance("RSA/ECB/OAEPWithSHA-256AndMGF1Padding")
                            cipher.init(javax.crypto.Cipher.DECRYPT_MODE, privateKey, javax.crypto.spec.OAEPParameterSpec("SHA-256", "MGF1", java.security.spec.MGF1ParameterSpec.SHA1, javax.crypto.spec.PSource.PSpecified.DEFAULT))
                            result.success(android.util.Base64.encodeToString(cipher.doFinal(wrapped), android.util.Base64.NO_WRAP))
                        } catch (t: Throwable) { result.error("DEVICE_KEY_UNWRAP_FAILED", t.message, null) }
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



    private fun getDeviceKeyInfo(): Map<String, String> {
        val keyStore = java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!keyStore.containsAlias(DEVICE_KEY_ALIAS)) {
            val generator = java.security.KeyPairGenerator.getInstance("RSA", "AndroidKeyStore")
            val spec = android.security.keystore.KeyGenParameterSpec.Builder(
                DEVICE_KEY_ALIAS,
                android.security.keystore.KeyProperties.PURPOSE_ENCRYPT or android.security.keystore.KeyProperties.PURPOSE_DECRYPT
            )
                .setKeySize(2048)
                .setDigests(android.security.keystore.KeyProperties.DIGEST_SHA256, android.security.keystore.KeyProperties.DIGEST_SHA1)
                .setEncryptionPaddings(android.security.keystore.KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
                .setRandomizedEncryptionRequired(true)
                .build()
            generator.initialize(spec)
            generator.generateKeyPair()
        }
        val publicKey = keyStore.getCertificate(DEVICE_KEY_ALIAS).publicKey.encoded
        val id = java.security.MessageDigest.getInstance("SHA-256").digest(publicKey)
            .joinToString("") { "%02x".format(it) }
        return mapOf(
            "hardwareId" to id,
            "publicKey" to android.util.Base64.encodeToString(publicKey, android.util.Base64.NO_WRAP)
        )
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

    private fun postEvent(event: String) { Handler(Looper.getMainLooper()).post { eventSink?.success(event) } }
    private fun resolverHost(endpoint: String): String {
        val value = endpoint.trim()
        if (value.startsWith("[")) return value.substringAfter("[").substringBefore("]")
        return if (value.count { it == ':' } == 1) value.substringBeforeLast(':') else value
    }

    private fun normalizeDnsEndpoint(endpoint: String, dnsTransport: String = "udp"): String {
        val value = endpoint.trim()
        if (value.isEmpty()) return if (dnsTransport == "dot") "8.8.8.8:853" else if (dnsTransport == "doq") "dns.google:853" else if (dnsTransport == "doh") "https://dns.google/dns-query" else "8.8.8.8:53"
        if ((dnsTransport == "doh" || dnsTransport == "doh3") && value.contains("://")) return value
        if (value.startsWith("[")) {
            val close = value.indexOf(']')
            if (close >= 0 && value.substring(close + 1).startsWith(":")) return value
            return "$value:${if (dnsTransport == "dot" || dnsTransport == "doq") 853 else 53}"
        }
        return when (value.count { it == ':' }) {
            0 -> "$value:${if (dnsTransport == "dot" || dnsTransport == "doq") 853 else 53}"
            1 -> value
            else -> "[$value]:${if (dnsTransport == "doq" || dnsTransport == "dot") 853 else 53}"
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
     * DNSTT performs its own handshake over DNS/UDP. Retry the configured resolver
     * twice, then try Cloudflare DNS once before reporting a connection failure.
     */
    private fun startDnsttWithRetries(
        primaryEndpoint: String,
        domain: String,
        publicKey: String,
        listenAddress: String,
        authoritativeMode: Boolean,
        autoTune: Boolean,
        dnsQuerySize: String,
        dnsTransport: String
    ): Pair<mobile.DnsttClient, String> {
        val primary = normalizeDnsEndpoint(primaryEndpoint, dnsTransport)
        val fallback = when (dnsTransport) { "doq" -> if (primary.equals("cloudflare-dns.com:853", ignoreCase = true)) primary else "cloudflare-dns.com:853"; "doh", "doh3" -> if (primary.equals("https://cloudflare-dns.com/dns-query", ignoreCase = true)) primary else "https://cloudflare-dns.com/dns-query"; else -> if (primary.equals("1.1.1.1:53", ignoreCase = true)) primary else "1.1.1.1:53" }
        // Three bounded attempts: configured resolver twice, then Cloudflare fallback.
        val resolvers = listOf(primary, primary, fallback)
        var lastError: Throwable? = null

        resolvers.forEachIndexed { index, resolver ->
            if (!continueStarting || !startInProgress.get()) {
                throw java.util.concurrent.CancellationException("Connection cancelled by user")
            }
            var candidate: mobile.DnsttClient? = null
            try {
                postEvent("log:DNSTT ${dnsTransport.uppercase()} attempt ${index + 1}/3 via $resolver")
                val configuredClient = Mobile.newClientWithTransport(resolver, domain, publicKey, listenAddress, dnsTransport)
                candidate = configuredClient
                configuredClient.setAuthoritativeMode(authoritativeMode)
                configuredClient.setAutoTune(autoTune)
                val queryPercent = when (dnsQuerySize.lowercase()) {
                    "100" -> 100
                    "80" -> 80
                    "60" -> 60
                    "50" -> 50
                    else -> 0
                }
                configuredClient.setQuerySize(queryPercent.toLong())
                postEvent("log:DNS settings applied: authoritative=${authoritativeMode}, autoTune=${autoTune}, querySize=${dnsQuerySize}")
                candidate.start()
                if (candidate.isRunning != true) {
                    throw IllegalStateException("DNSTT client did not enter running state")
                }
                postEvent("log:DNSTT ${dnsTransport.uppercase()} handshake completed via $resolver")
                return Pair(candidate, resolver)
            } catch (t: Throwable) {
                lastError = t
                try { candidate?.stop() } catch (_: Throwable) {}
                postEvent("log:DNSTT attempt ${index + 1}/3 failed via $resolver: ${t.message ?: t.javaClass.simpleName}")
                if (index < resolvers.lastIndex) {
                    Thread.sleep(2000)
                    if (!continueStarting) {
                        throw java.util.concurrent.CancellationException("Connection cancelled by user")
                    }
                }
            }
        }

        throw IllegalStateException(
            "DNSTT ${dnsTransport.uppercase()} failed after 3 attempts: ${lastError?.message ?: "no response"}",
            lastError
        )
    }

    private fun startSshVpn(args: Map<String, Any?>, result: MethodChannel.Result) {
        if ((args["tunnel_type"] as? String)?.lowercase() == "vless") {
            startVlessVpn(args, result)
            return
        }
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
                    authoritativeMode, autoTune, dnsQuerySize, dnsTransport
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
                    putExtra(DnsttVpnService.EXTRA_MTU, (args["mtu"] as? Number)?.toInt() ?: 1500)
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


    private fun startVlessVpn(args: Map<String, Any?>, result: MethodChannel.Result) {
        val config = args["vless_config"] as? String ?: ""
        if (config.isBlank()) {
            result.error("INVALID_VLESS_CONFIG", "Xray VLESS configuration is empty", null)
            return
        }
        if (DnsttVpnService.isRunning.get()) {
            result.error("VPN_ALREADY_RUNNING", "Disconnect the current tunnel before switching profiles", null)
            return
        }
        if (!startInProgress.compareAndSet(false, true)) {
            result.error("CONNECTION_IN_PROGRESS", "Connection is already starting", null)
            return
        }
        continueStarting = true
        engineScope.launch {
            try {
                postEvent("log:Selected VLESS WS + TLS; DNSTT and SSH engines will not be started")
                val serviceIntent = Intent(this@MainActivity, DnsttVpnService::class.java).apply {
                    action = DnsttVpnService.ACTION_CONNECT
                    putExtra(DnsttVpnService.EXTRA_PROXY_HOST, "127.0.0.1")
                    putExtra(DnsttVpnService.EXTRA_PROXY_PORT, 1080)
                    putExtra(DnsttVpnService.EXTRA_VLESS_MODE, true)
                    putExtra(DnsttVpnService.EXTRA_VLESS_CONFIG, config)
                    putExtra(DnsttVpnService.EXTRA_MTU, (args["mtu"] as? Number)?.toInt() ?: 1500)
                }
                withContext(Dispatchers.Main) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
                    result.success(true)
                }
            } catch (t: Throwable) {
                postEvent("tunnel_failed:${t.message ?: "Xray start request failed"}")
                withContext(Dispatchers.Main) {
                    result.error("VLESS_START_FAILED", t.message ?: "Xray start request failed", null)
                }
            } finally {
                startInProgress.set(false)
            }
        }
    }

    private fun stopSshVpn(result: MethodChannel.Result) {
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
