package com.dnstt.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean

class DnsttVpnService : VpnService() {
    companion object {
        const val ACTION_START = "com.dnstt.vpn.START"
        const val ACTION_STOP = "com.dnstt.vpn.STOP"
        private const val TAG = "DnsttVpnService"
        private const val NOTIF_ID = 1
        private const val CHANNEL_ID = "vpn_service"
        private const val FALLBACK_DNS = "169.255.187.58"
        private const val DNS_PROBE_TIMEOUT_MS = 1800
    }

    private val isRunning = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())

    private fun emit(event: String) {
        Log.i(TAG, "emit: $event")
        mainHandler.post {
            try { MainActivity.eventSink?.success(event) } catch (_: Exception) {}
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                val pubkey = intent.getStringExtra("pubkey") ?: ""
                val domain = intent.getStringExtra("domain") ?: ""
                val nameserver = intent.getStringExtra("nameserver") ?: "8.8.8.8:53"
                val sshUser = intent.getStringExtra("ssh_user") ?: ""
                val sshPass = intent.getStringExtra("ssh_pass") ?: ""
                val requestedMtu = intent.getIntExtra("mtu", 1280)
                val mtu = if (requestedMtu in 1280..1500) requestedMtu else 1280
                val socksAddress = intent.getStringExtra("socks_listen_address") ?: "127.0.0.1"
                val socksPort = intent.getIntExtra("socks_listen_port", 10880)
                    .takeIf { it in 1024..65535 } ?: 10880
                startForeground(NOTIF_ID, buildNotification("Connecting..."))
                startPipeline(pubkey, domain, nameserver, sshUser, sshPass, mtu, socksAddress, socksPort)
            }
            ACTION_STOP -> {
                stopPipeline()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
        }
        return START_STICKY
    }

    private fun parseResolver(value: String): Pair<String, Int> {
        val raw = value.trim().removePrefix("[").removeSuffix("]")
        val separator = raw.lastIndexOf(':')
        if (separator > 0 && raw.substring(separator + 1).toIntOrNull() != null) {
            return raw.substring(0, separator) to raw.substring(separator + 1).toInt()
        }
        return raw to 53
    }

    /**
     * Test DNS with a real UDP query (not ping). The socket is protected so
     * the probe uses the physical network and cannot recurse into this VPN.
     */
    private fun resolverAnswers(host: String, port: Int): Boolean {
        var socket: DatagramSocket? = null
        return try {
            val address = InetAddress.getByName(host)
            socket = DatagramSocket()
            socket.soTimeout = DNS_PROBE_TIMEOUT_MS
            if (!protect(socket)) {
                Log.w(TAG, "Could not protect DNS probe socket")
                return false
            }

            val id = (System.nanoTime() and 0xffff).toInt()
            val query = buildDnsAQuery(id, "example.com")
            socket.send(DatagramPacket(query, query.size, address, port))

            val response = ByteArray(1500)
            val packet = DatagramPacket(response, response.size)
            socket.receive(packet)
            if (packet.length < 12) return false

            val data = packet.data
            val responseId = ((data[0].toInt() and 0xff) shl 8) or
                (data[1].toInt() and 0xff)
            val flags = ((data[2].toInt() and 0xff) shl 8) or
                (data[3].toInt() and 0xff)
            val answers = ((data[6].toInt() and 0xff) shl 8) or
                (data[7].toInt() and 0xff)
            responseId == id && (flags and 0x8000) != 0 &&
                (flags and 0x000f) == 0 && answers > 0
        } catch (e: Exception) {
            Log.w(TAG, "DNS probe failed for $host:$port: ${e.message}")
            false
        } finally {
            socket?.close()
        }
    }

    private fun buildDnsAQuery(id: Int, hostname: String): ByteArray {
        val bytes = ArrayList<Byte>()
        bytes.add(((id shr 8) and 0xff).toByte())
        bytes.add((id and 0xff).toByte())
        bytes.add(0x01); bytes.add(0x00) // recursion desired
        bytes.add(0x00); bytes.add(0x01) // one question
        bytes.add(0x00); bytes.add(0x00)
        bytes.add(0x00); bytes.add(0x00)
        bytes.add(0x00); bytes.add(0x00)
        hostname.split('.').forEach { label ->
            val encoded = label.toByteArray(Charsets.US_ASCII)
            bytes.add(encoded.size.toByte())
            encoded.forEach { bytes.add(it) }
        }
        bytes.add(0x00)
        bytes.add(0x00); bytes.add(0x01) // A
        bytes.add(0x00); bytes.add(0x01) // IN
        return ByteArray(bytes.size) { bytes[it] }
    }

    private fun selectWorkingResolver(configured: String): Pair<String, Int> {
        val (primaryHost, primaryPort) = parseResolver(configured)
        if (resolverAnswers(primaryHost, primaryPort)) {
            Log.i(TAG, "Smart DNS selected primary resolver $primaryHost:$primaryPort")
            emit("smart_dns_primary")
            return primaryHost to primaryPort
        }

        Log.w(TAG, "Primary resolver $primaryHost:$primaryPort unavailable; trying $FALLBACK_DNS:53")
        if (resolverAnswers(FALLBACK_DNS, 53)) {
            Log.i(TAG, "Smart DNS failover selected $FALLBACK_DNS:53")
            emit("smart_dns_fallback")
            return FALLBACK_DNS to 53
        }

        throw IllegalStateException(
            "DNS unavailable: $primaryHost:$primaryPort and $FALLBACK_DNS:53 did not answer"
        )
    }

    // Fail closed until the real DNSTT + SSH + TUN/SOCKS forwarding
    // implementation is packaged. Never establish a dummy VPN or emit CONNECTED.
    private fun startPipeline(
        pubkey: String, domain: String, nameserver: String,
        sshUser: String, sshPass: String,
        mtu: Int, socksAddress: String, socksPort: Int
    ) {
        if (isRunning.getAndSet(true)) return
        Thread {
            try {
                emit("log|INFO|Connect requested for $domain")
                if (pubkey.isBlank() || domain.isBlank() || nameserver.isBlank()) {
                    throw IllegalArgumentException("Missing DNSTT public key, tunnel domain, or DNS resolver")
                }
                if (sshUser.isBlank() || sshPass.isBlank()) {
                    emit("ssh_failed")
                    throw IllegalArgumentException("SSH username or password is empty")
                }
                Log.e(TAG, "Connection refused: native traffic engine is not integrated")
                emit("log|ERROR|DNSTT client was not started: native engine is missing")
                emit("log|ERROR|SSH authentication was not attempted")
                emit("log|ERROR|TUN to SOCKS5 forwarding is unavailable")
                throw IllegalStateException(
                    "CONNECT BLOCKED: real tunnel engine is not integrated; refusing false CONNECTED status"
                )
            } catch (e: Exception) {
                val reason = e.message ?: "Unknown tunnel error"
                Log.e(TAG, "Tunnel start failed: $reason", e)
                emit("log|ERROR|$reason")
                emit(if (reason.contains("SSH", ignoreCase = true)) "ssh_failed" else "tunnel_failed")
                updateNotification("Connection failed")
            } finally {
                isRunning.set(false)
                emit("disconnected")
            }
        }.start()
    }

    private fun stopPipeline() {
        isRunning.set(false)
        emit("disconnected")
    }

    private fun buildNotification(text: String): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(CHANNEL_ID, "VPN Service", NotificationManager.IMPORTANCE_HIGH)
            getSystemService(NotificationManager::class.java).createNotificationChannel(ch)
        }
        val open = packageManager.getLaunchIntentForPackage(packageName)
        val pi = PendingIntent.getActivity(this, 0, open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("ETUZA TUNNEL PLUS")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentIntent(pi)
            .setOngoing(true)
            .build()
    }

    private fun updateNotification(text: String) {
        getSystemService(NotificationManager::class.java)
            .notify(NOTIF_ID, buildNotification(text))
    }

    override fun onDestroy() { stopPipeline(); super.onDestroy() }
    override fun onRevoke() { stopPipeline(); super.onRevoke() }
}
