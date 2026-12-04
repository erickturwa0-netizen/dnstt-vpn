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
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Fail-closed VPN service.
 *
 * The previous implementation only created a TUN interface and emitted
 * "connected" events. It did not run a DNSTT client, SSH transport, SOCKS5
 * proxy, or TUN packet forwarder. Routing traffic into that empty interface
 * blackholed device traffic. Until the real engine is integrated, refuse to
 * establish a VPN interface and report a clear error instead of faking a
 * successful connection.
 */
class DnsttVpnService : VpnService() {
    companion object {
        const val ACTION_START = "com.dnstt.vpn.START"
        const val ACTION_STOP = "com.dnstt.vpn.STOP"
        private const val TAG = "DnsttVpnService"
        private const val NOTIF_ID = 1
        private const val CHANNEL_ID = "vpn_service"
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
                startForeground(NOTIF_ID, buildNotification("VPN engine unavailable"))
                val pubkey = intent.getStringExtra("pubkey").orEmpty()
                val domain = intent.getStringExtra("domain").orEmpty()
                val nameserver = intent.getStringExtra("nameserver").orEmpty()
                val sshUser = intent.getStringExtra("ssh_user").orEmpty()

                // Validate inputs, but do not claim that validation means connected.
                if (pubkey.isBlank() || domain.isBlank() || nameserver.isBlank() || sshUser.isBlank()) {
                    emit("tunnel_failed")
                } else {
                    Log.e(TAG, "Refusing to establish TUN: DNSTT/SSH/SOCKS5 packet engine is not integrated")
                    emit("engine_missing")
                }
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf(startId)
            }
            ACTION_STOP -> {
                isRunning.set(false)
                emit("disconnected")
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf(startId)
            }
        }
        return START_NOT_STICKY
    }

    private fun buildNotification(text: String): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(CHANNEL_ID, "VPN Service", NotificationManager.IMPORTANCE_LOW)
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
        val open = packageManager.getLaunchIntentForPackage(packageName)
        val pendingIntent = PendingIntent.getActivity(
            this, 0, open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("DNSTT VPN")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentIntent(pendingIntent)
            .setOngoing(false)
            .build()
    }

    override fun onDestroy() {
        isRunning.set(false)
        super.onDestroy()
    }

    override fun onRevoke() {
        isRunning.set(false)
        emit("disconnected")
        super.onRevoke()
    }
}
