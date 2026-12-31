package com.dnstt.vpn

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

class MainActivity : FlutterActivity() {
    private val METHOD_CHANNEL = "com.dnstt.vpn/engine"
    private val EVENT_CHANNEL = "vpn_status"
    private val UPDATE_CHANNEL = "com.dnstt.vpn/updater"
    private val SHARE_CHANNEL = "com.dnstt.vpn/share"
    private val VPN_REQUEST_CODE = 1001
    private val ENGINE_INSTALL_PERMISSION_REQUEST_CODE = 1002

    private var pendingEngineId: String? = null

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
                        val parsed = try { android.net.Uri.parse(url ?: "") } catch (_: Exception) { null }
                        if (parsed == null || parsed.scheme != "https" || parsed.host != "github.com") {
                            result.error("BAD_URL", "A trusted HTTPS GitHub APK URL is required", null)
                        } else {
                            try {
                                val prefs = getSharedPreferences("etuza_updates", MODE_PRIVATE)
                                val manager = getSystemService(android.content.Context.DOWNLOAD_SERVICE) as android.app.DownloadManager
                                val savedVersion = prefs.getString("version", null)
                                val savedId = prefs.getLong("download_id", -1L)
                                var existingStatus: Int? = null
                                if (savedVersion == version && savedId >= 0L) {
                                    val cursor = manager.query(android.app.DownloadManager.Query().setFilterById(savedId))
                                    try {
                                        if (cursor != null && cursor.moveToFirst()) {
                                            existingStatus = cursor.getInt(cursor.getColumnIndexOrThrow(android.app.DownloadManager.COLUMN_STATUS))
                                        }
                                    } finally {
                                        cursor?.close()
                                    }
                                }

                                if (existingStatus == android.app.DownloadManager.STATUS_PENDING ||
                                    existingStatus == android.app.DownloadManager.STATUS_RUNNING ||
                                    existingStatus == android.app.DownloadManager.STATUS_PAUSED ||
                                    existingStatus == android.app.DownloadManager.STATUS_SUCCESSFUL) {
                                    result.success(savedId)
                                } else {
                                    val request = android.app.DownloadManager.Request(parsed)
                                        .setTitle("ETUZA TUNNEL PLUS $version")
                                        .setDescription("Downloading app update automatically in the background")
                                        .setMimeType("application/vnd.android.package-archive")
                                        .setNotificationVisibility(android.app.DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                                        .setDestinationInExternalFilesDir(
                                            this,
                                            android.os.Environment.DIRECTORY_DOWNLOADS,
                                            "etuza-tunnel-$version.apk"
                                        )
                                    val id = manager.enqueue(request)
                                    prefs.edit()
                                        .putString("version", version)
                                        .putLong("download_id", id)
                                        .putString("state", "downloading")
                                        .remove("apk_uri")
                                        .remove("apk_file_path")
                                        .apply()
                                    result.success(id)
                                }
                            } catch (e: Exception) {
                                result.error("DOWNLOAD_FAILED", e.message, null)
                            }
                        }
                    }
                    "applyDeltaUpdate" -> {
                        val patchUrl = call.argument<String>("patchUrl")
                        val version = call.argument<String>("version")
                        val baseVersionCode = call.argument<Number>("baseVersionCode")?.toLong()
                        val targetVersionCode = call.argument<Number>("targetVersionCode")?.toLong()
                        val patchSha256 = call.argument<String>("patchSha256")
                        val baseSha256 = call.argument<String>("baseSha256")
                        val apkSha256 = call.argument<String>("apkSha256")
                        if (patchUrl.isNullOrBlank() || version.isNullOrBlank() ||
                            baseVersionCode == null || targetVersionCode == null ||
                            patchSha256.isNullOrBlank() || baseSha256.isNullOrBlank() ||
                            apkSha256.isNullOrBlank() ||
                            !patchUrl.startsWith("https://github.com/")) {
                            result.error("BAD_DELTA_METADATA", "The update patch metadata is incomplete or untrusted.", null)
                        } else {
                            Thread {
                                try {
                                    downloadAndApplyDelta(
                                        patchUrl,
                                        version,
                                        baseVersionCode,
                                        targetVersionCode,
                                        patchSha256,
                                        baseSha256,
                                        apkSha256
                                    )
                                    runOnUiThread { result.success(true) }
                                } catch (error: Exception) {
                                    val message = error.message ?: error.javaClass.simpleName
                                    getSharedPreferences("etuza_updates", MODE_PRIVATE).edit()
                                        .putString("state", "delta_failed")
                                        .putString("last_error", message)
                                        .apply()
                                    runOnUiThread { result.error("DELTA_UPDATE_FAILED", message, null) }
                                }
                            }.apply { name = "EtuzaDeltaUpdate"; isDaemon = true; start() }
                        }
                    }
                    "getUpdateDownloadState" -> {
                        val prefs = getSharedPreferences("etuza_updates", MODE_PRIVATE)
                        result.success(mapOf(
                            "version" to prefs.getString("version", ""),
                            "state" to prefs.getString("state", ""),
                            "downloadId" to prefs.getLong("download_id", -1L),
                            "progress" to prefs.getInt("progress", 0),
                            "stage" to prefs.getString("stage", "")
                        ))
                    }
                    "clearUpdateState" -> {
                        getSharedPreferences("etuza_updates", MODE_PRIVATE).edit().clear().apply()
                        result.success(true)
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
                    events?.success(DnsttVpnService.currentState)
                }
                override fun onCancel(arguments: Any?) {
                    eventSink = null
                    DnsttVpnService.stateCallback = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getNetworkOperatorName" -> {
                        try {
                            val connectivity = getSystemService(android.content.Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
                            val active = connectivity.activeNetwork
                            val activeCaps = active?.let { connectivity.getNetworkCapabilities(it) }
                            val isCellular = activeCaps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) == true
                            val isVpn = activeCaps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN) == true
                            if (!isCellular && !isVpn) {
                                result.success("")
                            } else {
                                val telephony = getSystemService(android.content.Context.TELEPHONY_SERVICE) as android.telephony.TelephonyManager
                                result.success(telephony.networkOperatorName ?: "")
                            }
                        } catch (_: Exception) {
                            result.success("")
                        }
                    }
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
                    "openBatterySettings" -> {
                        try {
                            val intent = Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = android.net.Uri.parse("package:$packageName")
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (error: Exception) {
                            result.error(
                                "BATTERY_SETTINGS_UNAVAILABLE",
                                error.message ?: "Could not open ETUZA app settings",
                                null
                            )
                        }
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
                        requestVpnStart(args, result)
                    }
                    "getVpnState" -> {
                        result.success(DnsttVpnService.currentState)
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


    private fun publishDeltaProgress(version: String, stage: String, progress: Int) {
        getSharedPreferences("etuza_updates", MODE_PRIVATE).edit()
            .putString("version", version)
            .putString("stage", stage)
            .putInt("progress", progress.coerceIn(0, 100))
            .apply()
    }

    /**
     * Downloads a verified BSDIFF40 patch, reconstructs the complete signed APK,
     * validates its package/version/signing certificate, then hands it to Android.
     */
    private fun downloadAndApplyDelta(
        patchUrl: String,
        version: String,
        baseVersionCode: Long,
        targetVersionCode: Long,
        patchSha256: String,
        baseSha256: String,
        apkSha256: String,
    ) {
        require(targetVersionCode > baseVersionCode) { "The update version is not newer than the installed app." }
        require(patchSha256.matches(Regex("(?i)[0-9a-f]{64}")) &&
            baseSha256.matches(Regex("(?i)[0-9a-f]{64}")) &&
            apkSha256.matches(Regex("(?i)[0-9a-f]{64}"))) {
            "The update manifest contains invalid SHA-256 checksums."
        }

        val prefs = getSharedPreferences("etuza_updates", MODE_PRIVATE)
        prefs.edit()
            .putString("version", version)
            .putString("state", "downloading_patch")
            .putString("stage", "Downloading patch")
            .putInt("progress", 0)
            .apply()
        publishDeltaProgress(version, "Downloading patch", 0)

        val installedFlags = android.content.pm.PackageManager.GET_SIGNATURES or
            android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES
        val installedInfo = packageManager.getPackageInfo(packageName, installedFlags)
        val installedCode = packageLongVersionCode(installedInfo)
        require(installedCode == baseVersionCode) {
            "This patch is for v$baseVersionCode, but this phone has build $installedCode."
        }

        val installedApk = File(applicationInfo.sourceDir)
        require(installedApk.isFile && sha256(installedApk).equals(baseSha256, ignoreCase = true)) {
            "The installed APK does not match the delta patch base. A full update is required."
        }

        val patchFile = File(cacheDir, "etuza-update-$targetVersionCode.bsdiff")
        val preparedApk = File(cacheDir, "etuza-update-$targetVersionCode.apk")
        try {
            downloadHttpsFile(
                patchUrl,
                patchFile,
                100L * 1024L * 1024L,
                onProgress = { downloaded, total ->
                    val percent = if (total > 0L) (downloaded * 30L / total).toInt() else 0
                    publishDeltaProgress(version, "Downloading patch", percent.coerceIn(0, 30))
                }
            )
            publishDeltaProgress(version, "Verifying patch checksum", 30)
            require(sha256(patchFile).equals(patchSha256, ignoreCase = true)) {
                "The downloaded delta patch failed SHA-256 verification."
            }

            prefs.edit().putString("state", "applying_patch").apply()
            publishDeltaProgress(version, "Applying patch", 30)
            EtuzaBsdiff.apply(installedApk, patchFile, preparedApk) { written, total ->
                val percent = if (total > 0L) 30 + (written * 60L / total).toInt() else 30
                publishDeltaProgress(version, "Applying patch", percent.coerceIn(30, 90))
            }
            publishDeltaProgress(version, "Verifying reconstructed APK", 92)
            require(sha256(preparedApk).equals(apkSha256, ignoreCase = true)) {
                "The reconstructed APK failed SHA-256 verification."
            }

            val archiveInfo = packageManager.getPackageArchiveInfo(preparedApk.absolutePath, installedFlags)
                ?: throw IllegalStateException("Android could not read the reconstructed APK.")
            require(archiveInfo.packageName == packageName) { "The update APK belongs to another application." }
            require(packageLongVersionCode(archiveInfo) == targetVersionCode) {
                "The reconstructed APK has an unexpected version number."
            }
            require(packageSigningDigests(installedInfo) == packageSigningDigests(archiveInfo)) {
                "The update APK signing certificate does not match the installed app."
            }

            publishDeltaProgress(version, "Opening Android installer", 98)
            prefs.edit()
                .putString("state", "downloaded")
                .putString("stage", "Opening Android installer")
                .putInt("progress", 100)
                .putString("apk_file_path", preparedApk.absolutePath)
                .putString("version", version)
                .apply()
            UpdateDownloadReceiver.installLocalApk(applicationContext, preparedApk, version)
            require((prefs.getString("state", "") ?: "") != "install_failed") {
                prefs.getString("last_error", "Android could not start the package installer") ?: "Android could not start the package installer"
            }
        } finally {
            patchFile.delete()
            // The prepared APK is retained if Android is waiting for install permission.
            val state = prefs.getString("state", "") ?: ""
            if (state != "awaiting_install_permission" && state != "installing") {
                preparedApk.delete()
            }
        }
    }

    private fun downloadHttpsFile(
        url: String,
        destination: File,
        maxBytes: Long,
        onProgress: ((Long, Long) -> Unit)? = null
    ) {
        val connection = java.net.URL(url).openConnection() as javax.net.ssl.HttpsURLConnection
        connection.instanceFollowRedirects = true
        connection.connectTimeout = 30_000
        connection.readTimeout = 0
        connection.requestMethod = "GET"
        connection.setRequestProperty("User-Agent", "ETUZA-TUNNEL-PLUS-Updater")
        try {
            val status = connection.responseCode
            require(status in 200..299) { "GitHub returned HTTP $status while downloading the patch." }
            val contentLength = connection.contentLengthLong
            require(contentLength <= 0L || contentLength <= maxBytes) { "The update patch is unexpectedly large." }
            destination.parentFile?.mkdirs()
            connection.inputStream.use { input ->
                FileOutputStream(destination).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        total += count
                        require(total <= maxBytes) { "The update patch exceeded the allowed size." }
                        output.write(buffer, 0, count)
                        onProgress?.invoke(total, contentLength)
                    }
                    output.fd.sync()
                }
            }
        } finally {
            connection.disconnect()
        }
        require(destination.isFile && destination.length() > 0L) { "The update patch download was empty." }
    }

    private fun sha256(file: File): String {
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    @Suppress("DEPRECATION")
    private fun packageLongVersionCode(info: android.content.pm.PackageInfo): Long {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode
        else info.versionCode.toLong()
    }

    @Suppress("DEPRECATION")
    private fun packageSigningDigests(info: android.content.pm.PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
        } else {
            info.signatures
        }
        return signatures?.map { signature ->
            java.security.MessageDigest.getInstance("SHA-256")
                .digest(signature.toByteArray())
                .joinToString("") { "%02x".format(it) }
        }?.toSet() ?: emptySet()
    }

    override fun onResume() {
        super.onResume()
        // If the user has just enabled "Allow from this source", resume a
        // downloaded update without requiring them to press Download again.
        UpdateDownloadReceiver.resumePendingUpdate(this)
        resumeEngineModuleInstall()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == ENGINE_INSTALL_PERMISSION_REQUEST_CODE) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && packageManager.canRequestPackageInstalls()) {
                resumeEngineModuleInstall()
            } else {
                failPendingEngineInstall("ETUZA cannot install its engine module until you allow installs from this source.")
            }
            return
        }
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

    private fun requestVpnStart(args: Map<String, Any?>?, result: MethodChannel.Result) {
        val tunnelType = (args?.get("tunnel_type") as? String)?.trim()?.lowercase() ?: "dnstt"
        val engineId = if (tunnelType.contains("slipstream")) "slipstream" else "dnstt"
        if (!EngineModuleClient.isInstalledAndTrusted(this, engineId, BuildConfig.VERSION_CODE.toLong())) {
            if (pendingResult != null) {
                result.error("ENGINE_BUSY", "Another ETUZA engine installation is already in progress.", null)
                return
            }
            pendingResult = result
            pendingArgs = args
            pendingEngineId = engineId
            getSharedPreferences(EngineModuleInstaller.PREFS, MODE_PRIVATE).edit()
                .putString(EngineInstallReceiver.PREF_STATE, "downloading")
                .putString(EngineInstallReceiver.PREF_ENGINE_ID, engineId)
                .remove("error")
                .apply()
            Thread {
                try {
                    val apk = EngineModuleInstaller.download(applicationContext, engineId)
                    runOnUiThread {
                        getSharedPreferences(EngineModuleInstaller.PREFS, MODE_PRIVATE).edit()
                            .putString(EngineInstallReceiver.PREF_APK_PATH, apk.absolutePath)
                            .putString(EngineInstallReceiver.PREF_STATE, "downloaded")
                            .apply()
                        resumeEngineModuleInstall()
                    }
                } catch (error: Exception) {
                    runOnUiThread { failPendingEngineInstall(error.message ?: "Could not download the ETUZA engine module.") }
                }
            }.apply { name = "EtuzaEngineModuleDownload"; isDaemon = true; start() }
            return
        }
        continueVpnStart(args, result)
    }

    private fun continueVpnStart(args: Map<String, Any?>?, result: MethodChannel.Result) {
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

    private fun resumeEngineModuleInstall() {
        val prefs = getSharedPreferences(EngineModuleInstaller.PREFS, MODE_PRIVATE)
        val state = prefs.getString(EngineInstallReceiver.PREF_STATE, "") ?: ""
        if (state == "downloaded" || state == "awaiting_permission") {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                if (state != "awaiting_permission") {
                    prefs.edit().putString(EngineInstallReceiver.PREF_STATE, "awaiting_permission").apply()
                    val settings = Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, android.net.Uri.parse("package:$packageName"))
                    startActivityForResult(settings, ENGINE_INSTALL_PERMISSION_REQUEST_CODE)
                }
                return
            }
            val path = prefs.getString(EngineInstallReceiver.PREF_APK_PATH, null)
            val file = path?.let { File(it) }
            if (file == null || !file.isFile || file.length() == 0L) {
                failPendingEngineInstall("The downloaded ETUZA engine APK is missing. Please retry the connection.")
                return
            }
            prefs.edit().putString(EngineInstallReceiver.PREF_STATE, "installing").apply()
            Thread {
                try {
                    EngineModuleInstaller.install(applicationContext, file)
                } catch (error: Exception) {
                    runOnUiThread { failPendingEngineInstall(error.message ?: "Android could not install the engine module.") }
                }
            }.apply { name = "EtuzaEngineModuleInstall"; isDaemon = true; start() }
            return
        }
        if (state == "installed") {
            val engineId = pendingEngineId ?: prefs.getString(EngineInstallReceiver.PREF_ENGINE_ID, null)
            if (engineId != null && EngineModuleClient.isInstalledAndTrusted(this, engineId, BuildConfig.VERSION_CODE.toLong())) {
                prefs.edit().putString(EngineInstallReceiver.PREF_STATE, "ready").remove(EngineInstallReceiver.PREF_APK_PATH).apply()
                pendingEngineId = null
                val args = pendingArgs
                val callback = pendingResult
                pendingArgs = null
                pendingResult = null
                if (callback != null) continueVpnStart(args, callback)
            }
            return
        }
        if (state == "failed" && pendingResult != null) {
            failPendingEngineInstall(prefs.getString("error", "Android could not install the ETUZA engine module.") ?: "Engine module installation failed.")
        }
    }

    private fun failPendingEngineInstall(message: String) {
        val callback = pendingResult
        pendingResult = null
        pendingArgs = null
        pendingEngineId = null
        getSharedPreferences(EngineModuleInstaller.PREFS, MODE_PRIVATE).edit()
            .putString(EngineInstallReceiver.PREF_STATE, "failed")
            .putString("error", message)
            .apply()
        callback?.error("ENGINE_INSTALL_FAILED", message, null)
    }

    private fun startVpnService(args: Map<String, Any?>?) {
        val intent = Intent(this, DnsttVpnService::class.java)
        intent.action = DnsttVpnService.ACTION_START
        if (args != null) {
            intent.putExtra("server_name", args["server_name"] as? String ?: "ETUZA server")
            intent.putExtra("server_profile_id", args["server_profile_id"] as? String)
            intent.putExtra("access_code_required", args["access_code_required"] as? Boolean ?: false)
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
            // Preserve the selected website/app tunnel type through the Android service boundary.
            // Without this extra, Slipstream silently falls back to the service's DNSTT default.
            intent.putExtra("tunnel_type", (args["tunnel_type"] as? String)?.trim()?.lowercase() ?: "dnstt")
            intent.putExtra("authoritative_mode", args["authoritative_mode"] as? Boolean ?: true)
            intent.putExtra("slipstream_keep_alive_interval", (args["slipstream_keep_alive_interval"] as? Int) ?: 5000)
            intent.putExtra("slipstream_congestion_control", args["slipstream_congestion_control"] as? String ?: "bbr")
            intent.putExtra("slipstream_gso", args["slipstream_gso"] as? Boolean ?: false)
            intent.putExtra("slipstream_connection_method", args["slipstream_connection_method"] as? String ?: "ssh")
            intent.putExtra("slipstream_socks_username", args["slipstream_socks_username"] as? String ?: "")
            intent.putExtra("slipstream_socks_password", args["slipstream_socks_password"] as? String ?: "")
            intent.putExtra("config_expires_at", (args["config_expires_at"] as? Number)?.toLong() ?: 0L)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }
}
