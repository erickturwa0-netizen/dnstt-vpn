package com.dnstt.vpn

import android.content.BroadcastReceiver
import android.app.DownloadManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.provider.Settings
import java.io.File
import java.io.FileInputStream

class UpdateDownloadReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_INSTALL_STATUS = "com.dnstt.vpn.UPDATE_INSTALL_STATUS"
        private const val PREFS = "etuza_updates"
        private const val CHANNEL_ID = "etuza_app_updates"
        private const val NOTIFICATION_FAILED = 2002
        private const val NOTIFICATION_PERMISSION = 2003
        private const val NOTIFICATION_CONFIRM = 2004
        private const val NOTIFICATION_INSTALLED = 2005

        /**
         * Called when ETUZA returns to the foreground after the user enables
         * "Allow from this source". The APK remains in DownloadManager storage.
         */
        fun resumePendingUpdate(context: Context) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val state = prefs.getString("state", "") ?: ""
            if (state != "awaiting_install_permission" && state != "downloaded") return

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                !context.packageManager.canRequestPackageInstalls()) return

            val version = prefs.getString("version", "latest") ?: "latest"
            val localPath = prefs.getString("apk_file_path", null)
            val localFile = localPath?.let { File(it) }
            if (localFile != null && localFile.isFile && localFile.length() > 0L) {
                Thread {
                    installLocalApk(context.applicationContext, localFile, version)
                }.apply { name = "EtuzaResumeDeltaInstall"; isDaemon = true; start() }
                return
            }

            val uriValue = prefs.getString("apk_uri", null) ?: return
            val downloadId = prefs.getLong("download_id", -1L)
            val totalBytes = prefs.getLong("total_bytes", -1L)
            Thread {
                installDownloadedApk(context.applicationContext, Uri.parse(uriValue), version, downloadId, totalBytes)
            }.apply { name = "EtuzaResumeUpdateInstall"; isDaemon = true; start() }
        }

        /**
         * Installs a fully reconstructed, checksum-verified APK produced from a
         * delta patch. Android still receives a complete APK through PackageInstaller.
         */
        fun installLocalApk(context: Context, apkFile: File, version: String) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            try {
                require(apkFile.isFile && apkFile.length() > 0L) { "Prepared APK is missing" }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    !context.packageManager.canRequestPackageInstalls()) {
                    prefs.edit()
                        .putString("state", "awaiting_install_permission")
                        .putString("apk_file_path", apkFile.absolutePath)
                        .putString("version", version)
                        .apply()
                    showInstallPermissionNotification(context)
                    return
                }

                prefs.edit()
                    .putString("state", "installing")
                    .putString("stage", "Waiting for Android installer")
                    .putInt("progress", 100)
                    .putString("apk_file_path", apkFile.absolutePath)
                    .putString("version", version)
                    .apply()
                val installer = context.packageManager.packageInstaller
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                params.setAppPackageName(context.packageName)
                params.setSize(apkFile.length())
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
                }

                val sessionId = installer.createSession(params)
                val session = installer.openSession(sessionId)
                try {
                    FileInputStream(apkFile).use { source ->
                        session.openWrite("base.apk", 0, apkFile.length()).use { output ->
                            source.copyTo(output)
                            session.fsync(output)
                        }
                    }

                    val statusIntent = Intent(context, UpdateDownloadReceiver::class.java).apply {
                        action = ACTION_INSTALL_STATUS
                        putExtra("update_version", version)
                        putExtra("download_id", -1L)
                        putExtra("session_id", sessionId)
                    }
                    val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE
                        else PendingIntent.FLAG_IMMUTABLE
                    val statusPendingIntent = PendingIntent.getBroadcast(
                        context,
                        sessionId,
                        statusIntent,
                        flags
                    )
                    prefs.edit().putInt("session_id", sessionId).apply()
                    session.commit(statusPendingIntent.intentSender)
                } finally {
                    session.close()
                }
            } catch (error: Exception) {
                val message = error.message ?: error.javaClass.simpleName
                prefs.edit().putString("state", "install_failed").putString("last_error", message).apply()
                showNotification(
                    context,
                    NOTIFICATION_FAILED,
                    "ETUZA update needs attention",
                    "The prepared update v$version could not be installed. Open ETUZA and check again. $message",
                    Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            }
        }

        private fun installDownloadedApk(
            context: Context,
            apkUri: Uri,
            version: String,
            downloadId: Long,
            totalBytes: Long,
        ) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    !context.packageManager.canRequestPackageInstalls()) {
                    prefs.edit().putString("state", "awaiting_install_permission").apply()
                    showInstallPermissionNotification(context)
                    return
                }

                prefs.edit().putString("state", "installing").apply()
                val installer = context.packageManager.packageInstaller
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                params.setAppPackageName(context.packageName)
                if (totalBytes > 0L) params.setSize(totalBytes)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    // Android may silently update its own app only when all platform
                    // policy conditions are met. Otherwise it reports PENDING_USER_ACTION.
                    params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
                }

                val sessionId = installer.createSession(params)
                val session = installer.openSession(sessionId)
                try {
                    val input = context.contentResolver.openInputStream(apkUri)
                        ?: throw IllegalStateException("Downloaded APK cannot be opened")
                    input.use { source ->
                        session.openWrite("base.apk", 0, if (totalBytes > 0L) totalBytes else -1L).use { output ->
                            source.copyTo(output)
                            session.fsync(output)
                        }
                    }

                    val statusIntent = Intent(context, UpdateDownloadReceiver::class.java).apply {
                        action = ACTION_INSTALL_STATUS
                        putExtra("update_version", version)
                        putExtra("download_id", downloadId)
                        putExtra("session_id", sessionId)
                    }
                    val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE
                        else PendingIntent.FLAG_IMMUTABLE
                    val statusPendingIntent = PendingIntent.getBroadcast(
                        context,
                        sessionId,
                        statusIntent,
                        flags
                    )
                    prefs.edit()
                        .putString("state", "installing")
                        .putInt("session_id", sessionId)
                        .apply()
                    session.commit(statusPendingIntent.intentSender)
                } finally {
                    session.close()
                }
            } catch (error: Exception) {
                val message = error.message ?: error.javaClass.simpleName
                prefs.edit().putString("state", "install_failed").putString("last_error", message).apply()
                showFallbackInstallNotification(context, apkUri, version, message)
            }
        }

        private fun showInstallPermissionNotification(context: Context) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}")
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            showNotification(
                context,
                NOTIFICATION_PERMISSION,
                "Allow ETUZA to install updates",
                "Enable Allow from this source once. The downloaded update will continue automatically.",
                settingsIntent
            )
        }

        private fun showFallbackInstallNotification(
            context: Context,
            apkUri: Uri,
            version: String,
            reason: String,
        ) {
            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(apkUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            showNotification(
                context,
                NOTIFICATION_FAILED,
                "ETUZA update needs attention",
                "Automatic installation of v$version was blocked. Tap to continue in Android. $reason",
                installIntent
            )
        }

        private fun handleInstallStatus(context: Context, intent: Intent) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val version = intent.getStringExtra("update_version") ?: prefs.getString("version", "latest") ?: "latest"
            val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
            val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: ""

            when (status) {
                PackageInstaller.STATUS_SUCCESS -> {
                    prefs.getString("apk_file_path", null)?.let { path ->
                        try { File(path).delete() } catch (_: Exception) {}
                    }
                    prefs.edit()
                        .putString("state", "installed")
                        .putString("stage", "Update installed")
                        .putInt("progress", 100)
                        .putString("installed_version", version)
                        .remove("last_error")
                        .remove("apk_file_path")
                        .apply()
                    showNotification(
                        context,
                        NOTIFICATION_INSTALLED,
                        "ETUZA update installed",
                        "Version v$version was installed. Open ETUZA again to finish the update.",
                        Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                }

                PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                    prefs.edit()
                        .putString("state", "awaiting_user_action")
                        .putString("stage", "Waiting for Android confirmation")
                        .putInt("progress", 100)
                        .apply()
                    val confirmation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(Intent.EXTRA_INTENT) as? Intent
                    }
                    if (confirmation != null) {
                        showNotification(
                            context,
                            NOTIFICATION_CONFIRM,
                            "Android confirmation required",
                            "The update is downloaded. Android needs one confirmation to finish installing v$version.",
                            confirmation.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                    } else {
                        val uriValue = prefs.getString("apk_uri", null)
                        if (uriValue != null) {
                            showFallbackInstallNotification(context, Uri.parse(uriValue), version, message)
                        }
                    }
                }

                PackageInstaller.STATUS_FAILURE_BLOCKED -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !context.packageManager.canRequestPackageInstalls()) {
                        prefs.edit().putString("state", "awaiting_install_permission").apply()
                        showInstallPermissionNotification(context)
                    } else {
                        prefs.edit().putString("state", "install_failed").putString("last_error", message).apply()
                        val uriValue = prefs.getString("apk_uri", null)
                        if (uriValue != null) {
                            showFallbackInstallNotification(context, Uri.parse(uriValue), version, message)
                        }
                    }
                }

                else -> {
                    prefs.edit()
                        .putString("state", "install_failed")
                        .putString("last_error", message)
                        .apply()
                    val uriValue = prefs.getString("apk_uri", null)
                    if (uriValue != null) {
                        showFallbackInstallNotification(context, Uri.parse(uriValue), version, message)
                    } else {
                        showNotification(
                            context,
                            NOTIFICATION_FAILED,
                            "ETUZA update could not be installed",
                            "Open ETUZA and check the update again. $message",
                            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                    }
                }
            }
        }

        private fun showNotification(
            context: Context,
            id: Int,
            title: String,
            message: String,
            targetIntent: Intent,
        ) {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "ETUZA app updates", NotificationManager.IMPORTANCE_HIGH)
                )
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            val pending = PendingIntent.getActivity(context, id, targetIntent, flags)
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            manager.notify(
                id,
                builder
                    .setSmallIcon(context.applicationInfo.icon)
                    .setContentTitle(title)
                    .setContentText(message)
                    .setStyle(Notification.BigTextStyle().bigText(message))
                    .setAutoCancel(true)
                    .setContentIntent(pending)
                    .build()
            )
        }

        private fun handleDownloadComplete(context: Context, id: Long) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            if (prefs.getLong("download_id", -1L) != id) return

            val manager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
            val cursor = manager.query(DownloadManager.Query().setFilterById(id))
            var successful = false
            var reason = 0
            var totalBytes = -1L
            try {
                if (cursor != null && cursor.moveToFirst()) {
                    successful = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)) ==
                        DownloadManager.STATUS_SUCCESSFUL
                    reason = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON))
                    totalBytes = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
                }
            } finally {
                cursor?.close()
            }

            val version = prefs.getString("version", "latest") ?: "latest"
            if (!successful) {
                prefs.edit()
                    .putString("state", "download_failed")
                    .putInt("download_reason", reason)
                    .apply()
                showNotification(
                    context,
                    NOTIFICATION_FAILED,
                    "ETUZA update download failed",
                    "The download of v$version did not finish. Open ETUZA to retry.",
                    Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                return
            }

            val apkUri = manager.getUriForDownloadedFile(id)
            if (apkUri == null) {
                prefs.edit().putString("state", "download_failed").apply()
                showNotification(
                    context,
                    NOTIFICATION_FAILED,
                    "ETUZA update file unavailable",
                    "Android could not open the downloaded APK. Open ETUZA and retry.",
                    Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                return
            }

            prefs.edit()
                .putString("state", "downloaded")
                .putString("apk_uri", apkUri.toString())
                .putLong("total_bytes", totalBytes)
                .apply()

            installDownloadedApk(context, apkUri, version, id, totalBytes)
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            DownloadManager.ACTION_DOWNLOAD_COMPLETE -> {
                val id = intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1L)
                if (id < 0L) return
                val pending = goAsync()
                Thread {
                    try {
                        handleDownloadComplete(context.applicationContext, id)
                    } finally {
                        pending.finish()
                    }
                }.apply { name = "EtuzaUpdateDownloadComplete"; isDaemon = true; start() }
            }

            ACTION_INSTALL_STATUS -> handleInstallStatus(context, intent)
        }
    }
}
