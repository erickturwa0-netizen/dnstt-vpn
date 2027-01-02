package com.dnstt.vpn

// ETUZA v667 notification reply is restricted to the active VPN profile.

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.core.app.RemoteInput
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import java.net.HttpURLConnection
import java.net.URL
import org.json.JSONObject

/**
 * A separate high-priority notification lets users submit an access code even
 * when the Flutter activity is closed. The VPN foreground service owns the
 * access timer and polls the website policy after a code is redeemed.
 */
object AccessCodeNotification {
    const val CHANNEL_ID = "etuza_access_code_v1"
    const val NOTIFICATION_ID = 2002
    const val REMOTE_INPUT_KEY = "etuza_access_code_reply"

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "ETUZA access-code requests",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "Enter the one-time VPN access code while ETUZA runs in the background."
            enableVibration(true)
            lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
        }
        manager.createNotificationChannel(channel)
    }

    fun showRequired(context: Context, profileId: String, sessionId: String, message: String) {
        val uuidPattern = Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
        if (!uuidPattern.matches(profileId) || !uuidPattern.matches(sessionId)) return
        ensureChannel(context)
        val openIntent = PendingIntent.getActivity(
            context,
            2003,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val replyIntent = Intent(context, AccessCodeReplyReceiver::class.java).apply {
            putExtra("server_profile_id", profileId)
            putExtra("access_session_id", sessionId)
        }
        val replyPendingIntent = PendingIntent.getBroadcast(
            context,
            2004 + ((profileId + sessionId).hashCode() and 0x3fff),
            replyIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0)
        )
        val remoteInput = RemoteInput.Builder(REMOTE_INPUT_KEY)
            .setLabel("Enter ETUZA access code")
            .setAllowFreeFormInput(true)
            .build()
        val replyAction = NotificationCompat.Action.Builder(
            android.R.drawable.ic_menu_send,
            "ENTER CODE",
            replyPendingIntent
        ).addRemoteInput(remoteInput).build()

        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentTitle("ETUZA ACCESS CODE REQUIRED")
            .setContentText(message)
            .setStyle(NotificationCompat.BigTextStyle().bigText("$message\nUse ENTER CODE to reply here, or open ETUZA to use the dialog."))
            .setContentIntent(openIntent)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setAutoCancel(false)
            .setOngoing(true)
            .setOnlyAlertOnce(false)
            .addAction(replyAction)
            .build()
        try { NotificationManagerCompat.from(context).notify(NOTIFICATION_ID, notification) } catch (_: SecurityException) { }
    }

    fun showAccepted(context: Context) {
        ensureChannel(context)
        val openIntent = PendingIntent.getActivity(
            context,
            2005,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentTitle("ETUZA ACCESS CODE ACCEPTED")
            .setContentText("VPN access is authorized. Your connection remains active.")
            .setContentIntent(openIntent)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setOngoing(false)
            .build()
        try { NotificationManagerCompat.from(context).notify(NOTIFICATION_ID, notification) } catch (_: SecurityException) { }
    }

    fun cancel(context: Context) {
        NotificationManagerCompat.from(context).cancel(NOTIFICATION_ID)
    }
}

class AccessCodeReplyReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val profileId = intent.getStringExtra("server_profile_id")?.trim().orEmpty()
        val sessionId = intent.getStringExtra("access_session_id")?.trim().orEmpty()
        val results: Bundle? = RemoteInput.getResultsFromIntent(intent)
        val code = results?.getCharSequence(AccessCodeNotification.REMOTE_INPUT_KEY)
            ?.toString()?.trim().orEmpty()

        val uuidPattern = Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
        if (!uuidPattern.matches(profileId) || !uuidPattern.matches(sessionId) || code.length !in 10..40) {
            if (uuidPattern.matches(profileId) &&
                uuidPattern.matches(sessionId) &&
                DnsttVpnService.currentState == "access_code_required" &&
                DnsttVpnService.isRunning.get() &&
                DnsttVpnService.activeServerProfileId == profileId &&
                DnsttVpnService.currentAccessSessionId == sessionId) {
                AccessCodeNotification.showRequired(
                    context,
                    profileId,
                    sessionId,
                    "The code was empty or invalid. Enter the complete one-time access code."
                )
            }
            return
        }

        // A notification reply is valid only for the exact active VPN connection.
        if (DnsttVpnService.currentState != "access_code_required" ||
            !DnsttVpnService.isRunning.get() ||
            DnsttVpnService.activeServerProfileId != profileId ||
            DnsttVpnService.currentAccessSessionId != sessionId) {
            return
        }

        val pendingResult = goAsync()
        Thread({
            var connection: HttpURLConnection? = null
            try {
                val deviceId = DnsttVpnService.getAccessDeviceId(context.applicationContext)
                val payload = JSONObject()
                    .put("deviceId", deviceId)
                    .put("code", code)
                    .put("serverProfileId", profileId)
                    .put("sessionId", sessionId)
                connection = (URL("https://etuza-tunnel-plus-web.vercel.app/api/access-redeem")
                    .openConnection() as HttpURLConnection).apply {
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
                if (DnsttVpnService.currentState != "access_code_required" ||
                    !DnsttVpnService.isRunning.get() ||
                    DnsttVpnService.activeServerProfileId != profileId ||
                    DnsttVpnService.currentAccessSessionId != sessionId) {
                    return@Thread
                }
                if (status in 200..299 &&
                    data.optBoolean("ok", false) &&
                    data.optString("sessionId") == sessionId) {
                    AccessCodeNotification.showRequired(
                        context,
                        profileId,
                        sessionId,
                        "Code submitted successfully. ETUZA is checking authorization; your VPN stays connected."
                    )
                } else {
                    val reason = data.optString("error").ifBlank { "Code rejected. Check it and try again." }
                    AccessCodeNotification.showRequired(
                        context,
                        profileId,
                        sessionId,
                        reason
                    )
                }
            } catch (error: Exception) {
                if (DnsttVpnService.currentState == "access_code_required" &&
                    DnsttVpnService.isRunning.get() &&
                    DnsttVpnService.activeServerProfileId == profileId &&
                    DnsttVpnService.currentAccessSessionId == sessionId) {
                    AccessCodeNotification.showRequired(
                        context,
                        profileId,
                        sessionId,
                        "Could not verify the code: ${error.message ?: error.javaClass.simpleName}. Try again."
                    )
                }
            } finally {
                connection?.disconnect()
                pendingResult.finish()
            }
        }, "EtuzaAccessCodeReply").apply {
            isDaemon = true
            start()
        }
    }
}
