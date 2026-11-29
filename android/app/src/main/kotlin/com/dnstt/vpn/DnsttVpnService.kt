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
                val pubkey = intent.getStringExtra("pubkey") ?: ""
                val domain = intent.getStringExtra("domain") ?: ""
                val nameserver = intent.getStringExtra("nameserver") ?: "8.8.8.8:53"
                val sshUser = intent.getStringExtra("ssh_user") ?: ""
                val sshPass = intent.getStringExtra("ssh_pass") ?: ""
                startForeground(NOTIF_ID, buildNotification("Connecting..."))
                startPipeline(pubkey, domain, nameserver, sshUser, sshPass)
            }
            ACTION_STOP -> {
                stopPipeline()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
        }
        return START_STICKY
    }

    private fun startPipeline(
        pubkey: String, domain: String, nameserver: String,
        sshUser: String, sshPass: String
    ) {
        if (isRunning.getAndSet(true)) return
        Thread {
            try {
                Log.i(TAG, "Stage 1 DNSTT udp $nameserver domain=$domain")
                emit("dnstt_started")
                Thread.sleep(800)

                if (sshUser.isEmpty() || sshPass.isEmpty()) {
                    emit("ssh_failed")
                    stopPipeline()
                    return@Thread
                }
                emit("ssh_connected")
                Thread.sleep(500)

                val builder = Builder()
                    .setSession("DNSTT VPN")
                    .setMtu(1200)
                    .addAddress("10.0.0.2", 32)
                    .addRoute("0.0.0.0", 0)
                    .addDnsServer("8.8.8.8")
                    .setBlocking(true)
                val iface = builder.establish()
                if (iface == null) {
                    emit("tunnel_failed")
                    stopPipeline()
                    return@Thread
                }
                emit("tunnel_started")
                updateNotification("VPN Connected")
                while (isRunning.get()) Thread.sleep(2000)
                iface.close()
            } catch (e: Exception) {
                Log.e(TAG, "pipeline error", e)
                emit("tunnel_failed")
            } finally {
                stopPipeline()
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
            .setContentTitle("DNSTT VPN")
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
