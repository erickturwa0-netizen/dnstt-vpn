package com.dnstt.vpn

import android.content.BroadcastReceiver
import android.app.DownloadManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build

class UpdateDownloadReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != DownloadManager.ACTION_DOWNLOAD_COMPLETE) return
        val id = intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1L)
        if (id < 0L) return

        val manager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
        val query = DownloadManager.Query().setFilterById(id)
        val cursor = manager.query(query)
        val successful = try {
            cursor != null && cursor.moveToFirst() &&
                cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)) == DownloadManager.STATUS_SUCCESSFUL
        } finally {
            cursor?.close()
        }

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = "etuza_app_updates"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            notificationManager.createNotificationChannel(
                NotificationChannel(channelId, "ETUZA app updates", NotificationManager.IMPORTANCE_HIGH)
            )
        }

        if (!successful) {
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                android.app.Notification.Builder(context, channelId)
            else android.app.Notification.Builder(context)
            notificationManager.notify(2002, builder
                .setSmallIcon(context.applicationInfo.icon)
                .setContentTitle("ETUZA update download failed")
                .setContentText("Open ETUZA and try downloading the update again.")
                .setAutoCancel(true)
                .build())
            return
        }

        val apkUri: Uri = manager.getUriForDownloadedFile(id) ?: return
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(apkUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val pending = PendingIntent.getActivity(
            context, 2003, installIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            android.app.Notification.Builder(context, channelId)
        else android.app.Notification.Builder(context)
        notificationManager.notify(2003, builder
            .setSmallIcon(context.applicationInfo.icon)
            .setContentTitle("ETUZA update downloaded")
            .setContentText("Tap to install ETUZA TUNNEL PLUS.")
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build())
    }
}
