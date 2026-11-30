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

class MainActivity : FlutterActivity() {
    companion object {
        private const val METHOD_CHANNEL = "com.dnstt.vpn/engine"
        private const val EVENT_CHANNEL = "vpn_status"
        private const val VPN_REQUEST_CODE = 1001
        @Volatile var eventSink: EventChannel.EventSink? = null
        @Volatile private var dnsttClient: mobile.DnsttClient? = null
        @Volatile private var sshClient: SshTunnelClient? = null
        private val engineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingStartResult: MethodChannel.Result? = null
    private var pendingStartArgs: Map<String, Any?>? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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

    private fun postEvent(event: String) { Handler(Looper.getMainLooper()).post { eventSink?.success(event) } }
    private fun resolverHost(endpoint: String): String {
        val value = endpoint.trim()
        if (value.startsWith("[")) return value.substringAfter("[").substringBefore("]")
        return if (value.count { it == ':' } == 1) value.substringBeforeLast(':') else value
    }

    private fun startSshVpn(args: Map<String, Any?>, result: MethodChannel.Result) {
        val publicKey = args["pubkey"] as? String ?: ""
        val domain = args["domain"] as? String ?: ""
        val dnsEndpoint = args["nameserver"] as? String ?: "8.8.8.8:53"
        val sshUser = args["ssh_user"] as? String ?: ""
        val sshPass = args["ssh_pass"] as? String ?: ""
        val dnsHost = resolverHost(dnsEndpoint)
        if (publicKey.isBlank() || domain.isBlank() || sshUser.isBlank() || sshPass.isBlank()) {
            postEvent("tunnel_failed")
            result.error("INVALID_CONFIG", "DNSTT domain, public key, SSH username and password are required.", null)
            return
        }
        if (sshClient?.isConnected() == true && DnsttVpnService.isRunning.get()) { result.success(true); return }
        engineScope.launch {
            var dnsttStarted = false
            try {
                postEvent("dnstt_started")
                val client = Mobile.newClient(dnsEndpoint, domain, publicKey, "127.0.0.1:7001")
                client.start()
                dnsttClient = client
                dnsttStarted = true
                val ssh = SshTunnelClient()
                sshClient = ssh
                if (!ssh.connect(username = sshUser, password = sshPass)) {
                    throw IllegalStateException(ssh.lastError ?: "SSH login failed")
                }
                postEvent("ssh_connected")
                val serviceIntent = Intent(this@MainActivity, DnsttVpnService::class.java).apply {
                    action = DnsttVpnService.ACTION_CONNECT
                    putExtra(DnsttVpnService.EXTRA_PROXY_HOST, "127.0.0.1")
                    putExtra(DnsttVpnService.EXTRA_PROXY_PORT, 7000)
                    putExtra(DnsttVpnService.EXTRA_DNS_SERVER, dnsHost)
                    putExtra(DnsttVpnService.EXTRA_TUNNEL_DOMAIN, domain)
                    putExtra(DnsttVpnService.EXTRA_PUBLIC_KEY, publicKey)
                    putExtra(DnsttVpnService.EXTRA_SSH_MODE, true)
                    putExtra(DnsttVpnService.EXTRA_MTU, (args["mtu"] as? Number)?.toInt() ?: 1280)
                }
                withContext(Dispatchers.Main) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
                    result.success(true)
                }
            } catch (e: Exception) {
                try { sshClient?.disconnect() } catch (_: Exception) {}
                sshClient = null
                try { dnsttClient?.stop() } catch (_: Exception) {}
                dnsttClient = null
                postEvent(if (dnsttStarted) "ssh_failed" else "dnstt_failed")
                postEvent("tunnel_failed")
                withContext(Dispatchers.Main) { result.error("TUNNEL_START_FAILED", e.message ?: "DNSTT/SSH connection failed", null) }
            }
        }
    }

    private fun stopSshVpn(result: MethodChannel.Result) {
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
