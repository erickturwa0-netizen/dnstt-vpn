package com.dnstt.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.NetworkInterface
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import java.net.Inet4Address
import java.net.Socket
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean

class EtuzaShareProxyService : Service() {

    companion object {
        private const val TAG = "EtuzaShareProxy"
        private const val CHANNEL_ID = "etuza_share_proxy"
        private const val NOTIFICATION_ID = 2
        private const val DEFAULT_UPSTREAM_PORT = 10880

        @Volatile private var proxyServer: EtuzaHttpProxyServer? = null

        @Synchronized
        fun startProxy(context: Context, port: Int = 8080): Boolean {
            if (!DnsttVpnService.isRunning.get()) return false
            if (proxyServer?.isRunning() == true) return true

            val safePort = port.coerceIn(1024, 65535)
            val server = EtuzaHttpProxyServer(DEFAULT_UPSTREAM_PORT, safePort) { level, message ->
                when (level) {
                    "ERROR" -> Log.e(TAG, message)
                    "WARN" -> Log.w(TAG, message)
                    else -> Log.i(TAG, message)
                }
            }
            if (!server.start()) return false
            proxyServer = server
            try {
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, EtuzaShareProxyService::class.java)
                )
            } catch (error: Exception) {
                server.stop()
                proxyServer = null
                Log.e(TAG, "Could not start share proxy foreground service", error)
                return false
            }
            return true
        }

        @Synchronized
        fun stopProxy(context: Context) {
            proxyServer?.stop()
            proxyServer = null
            context.stopService(Intent(context, EtuzaShareProxyService::class.java))
        }

        fun info(): Map<String, Any> {
            return mapOf(
                "running" to (proxyServer?.isRunning() == true),
                "port" to 8080,
                "addresses" to localPrivateAddresses()
            )
        }

        private fun localPrivateAddresses(): List<Map<String, String>> {
            val result = mutableListOf<Map<String, String>>()
            try {
                val interfaces = NetworkInterface.getNetworkInterfaces()
                while (interfaces.hasMoreElements()) {
                    val networkInterface = interfaces.nextElement()
                    val interfaceName = networkInterface.name.lowercase()
                    val isTetherOrLan = interfaceName.contains("wlan") ||
                        interfaceName.contains("swlan") || interfaceName.contains("ap") ||
                        interfaceName.contains("rndis") || interfaceName.contains("usb") ||
                        interfaceName.contains("tether") || interfaceName.startsWith("br") ||
                        interfaceName.startsWith("eth")
                    if (!networkInterface.isUp || networkInterface.isLoopback || !isTetherOrLan) continue
                    val addresses = networkInterface.inetAddresses
                    while (addresses.hasMoreElements()) {
                        val address = addresses.nextElement()
                        if (address is Inet4Address &&
                            (address.isSiteLocalAddress || address.isLinkLocalAddress)
                        ) {
                            val host = address.hostAddress ?: continue
                            if (host != "127.0.0.1") {
                                result.add(mapOf(
                                    "interface" to networkInterface.name,
                                    "address" to host
                                ))
                            }
                        }
                    }
                }
            } catch (error: Exception) {
                Log.w(TAG, "Unable to list local proxy addresses: ${error.message}")
            }
            return result.distinctBy { "${it["interface"]}:${it["address"]}" }
        }
    }

    private val serviceRunning = AtomicBoolean(false)
    @Volatile private var monitorThread: Thread? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        startForeground(NOTIFICATION_ID, createNotification())
        serviceRunning.set(true)
        monitorThread = Thread({
            while (serviceRunning.get()) {
                try {
                    Thread.sleep(2500)
                    if (!DnsttVpnService.isRunning.get() || !isUpstreamSocksReady()) {
                        Log.i(TAG, "VPN tunnel/SOCKS5 stopped; closing share proxy")
                        stopSelf()
                        break
                    }
                } catch (_: InterruptedException) {
                    break
                }
            }
        }, "EtuzaShareProxyMonitor").apply {
            isDaemon = true
            start()
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_NOT_STICKY

    private fun isUpstreamSocksReady(): Boolean {
        return try {
            Socket().use { it.connect(java.net.InetSocketAddress("127.0.0.1", DEFAULT_UPSTREAM_PORT), 1200) }
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun onDestroy() {
        serviceRunning.set(false)
        monitorThread?.interrupt()
        monitorThread = null
        synchronized(EtuzaShareProxyService::class.java) {
            proxyServer?.stop()
            proxyServer = null
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "ETUZA VPN Internet Sharing",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Keeps the local VPN sharing proxy available for tethered devices"
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    private fun createNotification(): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentTitle("ETUZA VPN Proxy Sharing")
            .setContentText("HTTP proxy active on port 8080")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }
}
