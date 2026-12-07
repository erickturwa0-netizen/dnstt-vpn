package com.dnstt.vpn

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val METHOD_CHANNEL = "com.dnstt.vpn/engine"
    private val EVENT_CHANNEL = "vpn_status"
    private val UPDATE_CHANNEL = "com.dnstt.vpn/updater"
    private val SHARE_CHANNEL = "com.dnstt.vpn/share"
    private val VPN_REQUEST_CODE = 1001

    private var pendingResult: MethodChannel.Result? = null
    private var pendingArgs: Map<String, Any?>? = null

    companion object {
        var eventSink: EventChannel.EventSink? = null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "downloadApk" -> {
                        val url = call.argument<String>("url")
                        val version = call.argument<String>("version") ?: "latest"
                        if (url.isNullOrBlank() || !url.startsWith("https://")) {
                            result.error("BAD_URL", "A valid HTTPS APK URL is required", null)
                        } else {
                            try {
                                val request = android.app.DownloadManager.Request(android.net.Uri.parse(url))
                                    .setTitle("ETUZA TUNNEL PLUS $version")
                                    .setDescription("Downloading app update in background")
                                    .setMimeType("application/vnd.android.package-archive")
                                    .setNotificationVisibility(android.app.DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                                    .setDestinationInExternalFilesDir(this, android.os.Environment.DIRECTORY_DOWNLOADS, "etuza-tunnel-$version.apk")
                                val manager = getSystemService(android.content.Context.DOWNLOAD_SERVICE) as android.app.DownloadManager
                                result.success(manager.enqueue(request))
                            } catch (e: Exception) {
                                result.error("DOWNLOAD_FAILED", e.message, null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }


        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getProxySharingInfo" -> result.success(EtuzaShareProxyService.info())
                    "startProxySharing" -> {
                        val port = call.argument<Int>("port") ?: 8080
                        if (!DnsttVpnService.isRunning.get()) {
                            result.error("VPN_NOT_CONNECTED", "Connect ETUZA VPN before enabling proxy sharing.", null)
                        } else if (EtuzaShareProxyService.startProxy(this, port)) {
                            result.success(EtuzaShareProxyService.info())
                        } else {
                            result.error("PROXY_START_FAILED", "Could not start the sharing proxy on port $port.", null)
                        }
                    }
                    "stopProxySharing" -> {
                        EtuzaShareProxyService.stopProxy(this)
                        result.success(EtuzaShareProxyService.info())
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    DnsttVpnService.stateCallback = { state -> eventSink?.success(state) }
                }
                override fun onCancel(arguments: Any?) {
                    eventSink = null
                    DnsttVpnService.stateCallback = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getUsageDeviceId" -> {
                        result.success(DnsttVpnService.getUsageDeviceId(this))
                    }
                    "getAccessDeviceId" -> {
                        result.success(DnsttVpnService.getAccessDeviceId(this))
                    }
                    "getHardwareId" -> {
                        val androidId = android.provider.Settings.Secure.getString(
                            contentResolver,
                            android.provider.Settings.Secure.ANDROID_ID
                        )
                        result.success(androidId ?: "")
                    }
                    "prepare" -> {
                        val intent = VpnService.prepare(this)
                        if (intent != null) {
                            pendingResult = result
                            startActivityForResult(intent, VPN_REQUEST_CODE)
                        } else {
                            result.success(true)
                        }
                    }
                    "start" -> {
                        val args = call.arguments as? Map<String, Any?>
                        val intent = VpnService.prepare(this)
                        if (intent != null) {
                            pendingResult = result
                            pendingArgs = args
                            startActivityForResult(intent, VPN_REQUEST_CODE)
                        } else {
                            startVpnService(args)
                            result.success(true)
                        }
                    }
                    "stop" -> {
                        val stopIntent = Intent(this, DnsttVpnService::class.java)
                        stopIntent.action = DnsttVpnService.ACTION_STOP
                        startService(stopIntent)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_REQUEST_CODE) {
            val ok = resultCode == Activity.RESULT_OK
            if (ok && pendingArgs != null) {
                startVpnService(pendingArgs)
            }
            pendingResult?.success(ok)
            pendingResult = null
            pendingArgs = null
        }
    }

    private fun startVpnService(args: Map<String, Any?>?) {
        val intent = Intent(this, DnsttVpnService::class.java)
        intent.action = DnsttVpnService.ACTION_START
        if (args != null) {
            intent.putExtra("server_name", args["server_name"] as? String ?: "ETUZA server")
            intent.putExtra("server_profile_id", args["server_profile_id"] as? String)
            intent.putExtra("pubkey", args["pubkey"] as? String)
            intent.putExtra("domain", args["domain"] as? String)
            intent.putExtra("nameserver", args["nameserver"] as? String)
            intent.putExtra("ssh_user", args["ssh_user"] as? String)
            intent.putExtra("ssh_pass", args["ssh_pass"] as? String)
            intent.putExtra("ssh_auth_mode", args["ssh_auth_mode"] as? String ?: "password")
            intent.putExtra("ssh_host", args["ssh_host"] as? String)
            intent.putExtra("ssh_port", (args["ssh_port"] as? Int) ?: 22)
            intent.putExtra("dnstt_local", args["dnstt_local"] as? String ?: "127.0.0.1:2222")
            intent.putExtra("socks_local", args["socks_local"] as? String ?: "127.0.0.1:10880")
            intent.putExtra("socks_listen_address", args["socks_listen_address"] as? String ?: "127.0.0.1")
            intent.putExtra("socks_listen_port", (args["socks_listen_port"] as? Int) ?: 10880)
            intent.putExtra("mtu", (args["mtu"] as? Int) ?: 1280)
            intent.putExtra("transport", args["transport"] as? String ?: "udp")
            intent.putExtra("super_dns_enabled", args["super_dns_enabled"] as? Boolean ?: false)
            intent.putExtra("super_dns_frequency", (args["super_dns_frequency"] as? Int ?: 3).coerceIn(1, 10))
            intent.putExtra("config_expires_at", (args["config_expires_at"] as? Number)?.toLong() ?: 0L)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }
}
