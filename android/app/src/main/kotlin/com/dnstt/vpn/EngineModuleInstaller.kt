package com.dnstt.vpn

import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.app.PendingIntent
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

object EngineModuleInstaller {
    private const val REPOSITORY = "erickturwa0-netizen/dnstt-vpn"
    private const val MAX_MANIFEST_BYTES = 64 * 1024L
    private const val MAX_ENGINE_APK_BYTES = 100L * 1024L * 1024L
    const val PREFS = "etuza_engine_modules"

    private fun releaseVersion(context: Context): String {
        val versionName = context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: ""
        val value = versionName.substringBefore('.')
        require(value.matches(Regex("[0-9]+"))) { "The installed ETUZA version is not a numeric release version." }
        return value
    }

    private fun readHttps(urlValue: String, destination: File, maxBytes: Long) {
        val url = URL(urlValue)
        require(url.protocol.equals("https", true) && url.host == "github.com") {
            "Only official HTTPS GitHub release downloads are allowed."
        }
        val connection = (url.openConnection() as HttpURLConnection).apply {
            connectTimeout = 20000
            readTimeout = 45000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "ETUZA-Tunnel-Plus-Engine-Installer")
            setRequestProperty("Accept", "application/octet-stream")
        }
        try {
            connection.connect()
            require(connection.responseCode in 200..299) {
                "GitHub release download failed with HTTP ${connection.responseCode}."
            }
            val length = connection.contentLengthLong
            require(length <= maxBytes || length < 0L) { "The engine package exceeds the allowed download size." }
            destination.parentFile?.mkdirs()
            var total = 0L
            connection.inputStream.use { input ->
                FileOutputStream(destination).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        total += count
                        require(total <= maxBytes) { "The engine package exceeds the allowed download size." }
                        output.write(buffer, 0, count)
                    }
                    output.fd.sync()
                }
            }
            require(total > 0L) { "GitHub returned an empty engine package." }
        } finally {
            connection.disconnect()
        }
    }

    fun download(context: Context, engineId: String): File {
        require(engineId in setOf("dnstt", "slipstream", "xray", "hysteria2")) { "Unknown ETUZA engine module." }
        val version = releaseVersion(context)
        val tag = "v$version"
        val cacheDirectory = File(context.cacheDir, "etuza-engine-modules").apply { mkdirs() }
        val manifestFile = File(cacheDirectory, "manifest-$version.json")
        val manifestUrl = "https://github.com/$REPOSITORY/releases/download/$tag/ETUZA-ENGINE-MANIFEST-$tag.json"
        readHttps(manifestUrl, manifestFile, MAX_MANIFEST_BYTES)
        val manifest = JSONObject(manifestFile.readText(Charsets.UTF_8))
        require(manifest.optString("version") == version) { "The engine manifest does not match this ETUZA app version." }
        require(manifest.optLong("versionCode", -1L) == BuildConfig.VERSION_CODE.toLong()) {
            "The engine manifest version code does not match the installed ETUZA app."
        }
        val entry = manifest.getJSONObject("engines").getJSONObject(engineId)
        val packageName = entry.getString("packageName")
        val expectedPackage = EngineModuleClient.packageFor(engineId)
        require(packageName == expectedPackage) { "The engine manifest package identity is invalid." }
        val assetName = entry.getString("assetName")
        require(assetName.matches(Regex("[A-Za-z0-9._-]+")) && assetName.endsWith(".apk")) {
            "The engine manifest contains an invalid APK asset name."
        }
        require(entry.optLong("versionCode", -1L) == BuildConfig.VERSION_CODE.toLong()) {
            "The engine module version does not match the installed ETUZA app."
        }
        val checksum = entry.getString("sha256").lowercase()
        require(checksum.matches(Regex("[0-9a-f]{64}"))) { "The engine manifest SHA-256 is invalid." }
        val file = File(cacheDirectory, assetName)
        if (!file.isFile || !sha256(file).equals(checksum, true)) {
            file.delete()
            val assetUrl = "https://github.com/$REPOSITORY/releases/download/$tag/$assetName"
            readHttps(assetUrl, file, MAX_ENGINE_APK_BYTES)
        }
        require(sha256(file).equals(checksum, true)) { "The downloaded engine package failed SHA-256 verification." }
        verifyEngineApk(context, file, packageName)
        return file
    }

    @Suppress("DEPRECATION")
    private fun signingDigests(packageInfo: android.content.pm.PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageInfo.signingInfo?.apkContentsSigners
        } else {
            packageInfo.signatures
        }
        return signatures?.map { signature ->
            MessageDigest.getInstance("SHA-256").digest(signature.toByteArray())
                .joinToString("") { "%02x".format(it) }
        }?.toSet() ?: emptySet()
    }

    @Suppress("DEPRECATION")
    private fun verifyEngineApk(context: Context, apkFile: File, expectedPackage: String) {
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            android.content.pm.PackageManager.GET_SIGNATURES
        }
        val archive = context.packageManager.getPackageArchiveInfo(apkFile.absolutePath, flags)
            ?: throw IllegalStateException("Android could not inspect the downloaded ETUZA engine APK.")
        require(archive.packageName == expectedPackage) {
            "The downloaded engine package identity does not match the requested ETUZA engine."
        }
        val archiveCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) archive.longVersionCode else archive.versionCode.toLong()
        require(archiveCode == BuildConfig.VERSION_CODE.toLong()) {
            "The downloaded engine version does not match this ETUZA app release."
        }
        val ownInfo = context.packageManager.getPackageInfo(context.packageName, flags)
        val expected = signingDigests(ownInfo)
        val actual = signingDigests(archive)
        require(expected.isNotEmpty() && actual == expected) {
            "The downloaded engine APK is not signed with the ETUZA application signing key."
        }
    }

    fun install(context: Context, apkFile: File) {
        require(apkFile.isFile && apkFile.length() > 0L) { "The downloaded ETUZA engine APK is missing." }
        val engineId = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(EngineInstallReceiver.PREF_ENGINE_ID, null)
            ?: throw IllegalStateException("The requested ETUZA engine identity is missing.")
        val expectedPackage = EngineModuleClient.packageFor(engineId)
        verifyEngineApk(context, apkFile, expectedPackage)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            require(context.packageManager.canRequestPackageInstalls()) {
                "Allow ETUZA TUNNEL PLUS to install engine modules from this source, then retry."
            }
        }
        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(expectedPackage)
        params.setSize(apkFile.length())
        val sessionId = installer.createSession(params)
        try {
            installer.openSession(sessionId).use { session ->
                apkFile.inputStream().use { input ->
                    session.openWrite("etuza-engine.apk", 0, apkFile.length()).use { output ->
                        input.copyTo(output)
                        session.fsync(output)
                    }
                }
                val callback = Intent(context, EngineInstallReceiver::class.java)
                    .setAction(EngineInstallReceiver.ACTION_ENGINE_INSTALL)
                val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                    (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0)
                val pending = PendingIntent.getBroadcast(context, sessionId, callback, pendingFlags)
                session.commit(pending.intentSender)
            }
        } catch (error: Exception) {
            try { installer.abandonSession(sessionId) } catch (_: Exception) {}
            throw error
        }
    }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}
