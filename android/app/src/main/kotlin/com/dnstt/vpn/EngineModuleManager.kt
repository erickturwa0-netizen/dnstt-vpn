package com.dnstt.vpn

import android.content.Context
import android.os.Build
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.zip.ZipInputStream

/**
 * Installs optional native tunnel engines outside the base APK.
 *
 * The base app keeps Rust TUN + DNSTT. Slipstream is installed only when a
 * Slipstream profile is selected. A previously bundled Slipstream binary is
 * preferred for compatibility with older APKs.
 */
internal class EngineModuleManager(context: Context) {
    private val app = context.applicationContext

    private data class Manifest(
        val version: String,
        val archive: String,
        val archiveSha256: String,
        val abiSha256: String
    )

    companion object {
        private const val ENGINE_FILE = "libslipstream_client.so"
        private const val MAX_MANIFEST_BYTES = 64 * 1024L
        private const val MAX_ARCHIVE_BYTES = 100L * 1024L * 1024L
        private const val MAX_ENGINE_BYTES = 80L * 1024L * 1024L
        private const val CONNECT_TIMEOUT_MS = 15_000
        private const val READ_TIMEOUT_MS = 45_000
        private const val REPOSITORY = "erickturwa0-netizen/dnstt-vpn"
    }

    fun ensureSlipstreamInstalled(): File {
        val bundled = File(app.applicationInfo.nativeLibraryDir, ENGINE_FILE)
        if (bundled.isFile && bundled.canExecute()) return bundled

        val version = appVersion()
        val abi = selectSupportedAbi()
        val moduleDirectory = File(app.codeCacheDir, "etuza-engine-modules/slipstream/$version/$abi")
        if (!moduleDirectory.exists() && !moduleDirectory.mkdirs()) {
            throw IllegalStateException("Could not create the private engine module folder.")
        }

        val installedBinary = File(moduleDirectory, ENGINE_FILE)
        val cachedManifest = File(moduleDirectory.parentFile, "manifest.json")
        val cached = readManifest(cachedManifest, version)
        if (cached != null &&
            cached.archive == expectedArchive(version) &&
            isSha256(cached.abiSha256) &&
            installedBinary.isFile &&
            sha256(installedBinary).equals(cached.abiSha256, ignoreCase = true)
        ) {
            makeExecutableReadOnly(installedBinary)
            return installedBinary
        }

        installedBinary.delete()
        val manifest = loadManifest(cachedManifest, version)
        val archiveFile = File(moduleDirectory, "engine-download.tmp")
        val extractedFile = File(moduleDirectory, "$ENGINE_FILE.tmp")
        try {
            downloadToFile(
                "https://github.com/$REPOSITORY/releases/download/v$version/${manifest.archive}",
                archiveFile,
                MAX_ARCHIVE_BYTES
            )
            val actualArchiveHash = sha256(archiveFile)
            if (!actualArchiveHash.equals(manifest.archiveSha256, ignoreCase = true)) {
                throw IllegalStateException("Slipstream engine archive SHA-256 check failed.")
            }

            extractAbiLibrary(archiveFile, abi, extractedFile)
            val actualEngineHash = sha256(extractedFile)
            if (!actualEngineHash.equals(manifest.abiSha256, ignoreCase = true)) {
                throw IllegalStateException("Slipstream $abi engine SHA-256 check failed.")
            }

            makeExecutableReadOnly(extractedFile)
            if (installedBinary.exists() && !installedBinary.delete()) {
                throw IllegalStateException("Could not replace the previous Slipstream engine.")
            }
            if (!extractedFile.renameTo(installedBinary)) {
                throw IllegalStateException("Could not install the verified Slipstream engine.")
            }
            makeExecutableReadOnly(installedBinary)
            return installedBinary
        } finally {
            archiveFile.delete()
            extractedFile.delete()
        }
    }

    private fun appVersion(): String {
        @Suppress("DEPRECATION")
        val info = app.packageManager.getPackageInfo(app.packageName, 0)
        val fromName = info.versionName
            ?.substringBefore('.')
            ?.takeIf { it.isNotBlank() && it.all(Char::isDigit) }
        if (fromName != null) return fromName

        @Suppress("DEPRECATION")
        val code = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
        if (code <= 0L) throw IllegalStateException("Could not determine the ETUZA release version.")
        return code.toString()
    }

    private fun selectSupportedAbi(): String {
        for (abi in Build.SUPPORTED_ABIS) {
            when (abi) {
                "arm64-v8a", "armeabi-v7a", "x86_64" -> return abi
            }
        }
        throw IllegalStateException("This Android device does not have a supported Slipstream engine ABI.")
    }

    private fun expectedArchive(version: String): String =
        "ETUZA-ENGINE-SLIPSTREAM-v$version-android.zip"

    private fun loadManifest(destination: File, version: String): Manifest {
        val manifestUrl = "https://github.com/$REPOSITORY/releases/download/v$version/ETUZA-ENGINE-MANIFEST-v$version.json"
        val bytes = downloadBytes(manifestUrl, MAX_MANIFEST_BYTES)
        val manifest = parseManifest(bytes, version)
        val temp = File(destination.parentFile, "manifest.json.tmp")
        temp.writeBytes(bytes)
        if (destination.exists() && !destination.delete()) {
            temp.delete()
            throw IllegalStateException("Could not update the cached engine manifest.")
        }
        if (!temp.renameTo(destination)) {
            temp.delete()
            throw IllegalStateException("Could not save the engine manifest.")
        }
        return manifest
    }

    private fun readManifest(file: File, version: String): Manifest? {
        if (!file.isFile || file.length() > MAX_MANIFEST_BYTES) return null
        return try {
            parseManifest(file.readBytes(), version)
        } catch (_: Exception) {
            null
        }
    }

    private fun parseManifest(bytes: ByteArray, version: String): Manifest {
        val json = JSONObject(String(bytes, Charsets.UTF_8))
        if (json.optInt("schemaVersion", -1) != 1 ||
            json.optString("engine") != "slipstream" ||
            json.optString("platform") != "android" ||
            json.optString("version") != version
        ) {
            throw IllegalStateException("The downloaded Slipstream engine manifest does not match this app version.")
        }
        val archive = json.optString("archive")
        val archiveHash = json.optString("archiveSha256")
        val abiHashes = json.optJSONObject("abiSha256")
        val abi = selectSupportedAbi()
        val engineHash = abiHashes?.optString(abi).orEmpty()
        if (archive != expectedArchive(version) || !isSha256(archiveHash) || !isSha256(engineHash)) {
            throw IllegalStateException("The Slipstream engine manifest is incomplete or invalid for $abi.")
        }
        return Manifest(version, archive, archiveHash.lowercase(), engineHash.lowercase())
    }

    private fun downloadBytes(url: String, maximumBytes: Long): ByteArray {
        val connection = openConnection(url)
        try {
            if (connection.contentLengthLong > maximumBytes) {
                throw IllegalStateException("The engine manifest is larger than the allowed size.")
            }
            connection.inputStream.use { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(8 * 1024)
                var total = 0L
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    total += count
                    if (total > maximumBytes) {
                        throw IllegalStateException("The engine manifest exceeded the allowed size.")
                    }
                    output.write(buffer, 0, count)
                }
                return output.toByteArray()
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun downloadToFile(url: String, destination: File, maximumBytes: Long) {
        val connection = openConnection(url)
        try {
            if (connection.contentLengthLong > maximumBytes) {
                throw IllegalStateException("The Slipstream engine archive exceeds the download size limit.")
            }
            connection.inputStream.use { input ->
                FileOutputStream(destination).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        total += count
                        if (total > maximumBytes) {
                            throw IllegalStateException("The Slipstream engine archive exceeded the download size limit.")
                        }
                        output.write(buffer, 0, count)
                    }
                    output.fd.sync()
                }
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun openConnection(url: String): HttpURLConnection {
        val parsed = URL(url)
        if (parsed.protocol != "https" || parsed.host != "github.com") {
            throw IllegalArgumentException("Engine downloads must start from the trusted GitHub HTTPS release host.")
        }
        val connection = parsed.openConnection() as HttpURLConnection
        connection.instanceFollowRedirects = true
        connection.connectTimeout = CONNECT_TIMEOUT_MS
        connection.readTimeout = READ_TIMEOUT_MS
        connection.requestMethod = "GET"
        connection.setRequestProperty("User-Agent", "ETUZA-Tunnel-Plus")
        connection.setRequestProperty("Accept", "application/octet-stream")
        val status = connection.responseCode
        if (status !in 200..299 || connection.url.protocol != "https") {
            connection.disconnect()
            throw IllegalStateException("Could not download the Slipstream engine from GitHub (HTTP $status).")
        }
        return connection
    }

    private fun extractAbiLibrary(archive: File, abi: String, destination: File) {
        val wantedEntry = "$abi/$ENGINE_FILE"
        var extracted = false
        ZipInputStream(FileInputStream(archive)).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                if (entry.name == wantedEntry && !entry.isDirectory) {
                    if (extracted) throw IllegalStateException("The engine archive contains a duplicate $wantedEntry entry.")
                    FileOutputStream(destination).use { output ->
                        val buffer = ByteArray(64 * 1024)
                        var total = 0L
                        while (true) {
                            val count = zip.read(buffer)
                            if (count < 0) break
                            total += count
                            if (total > MAX_ENGINE_BYTES) {
                                throw IllegalStateException("The selected Slipstream engine binary is too large.")
                            }
                            output.write(buffer, 0, count)
                        }
                        output.fd.sync()
                    }
                    extracted = true
                }
                zip.closeEntry()
            }
        }
        if (!extracted || !destination.isFile || destination.length() == 0L) {
            throw IllegalStateException("The GitHub engine archive does not contain $wantedEntry.")
        }
    }

    private fun makeExecutableReadOnly(file: File) {
        if (!file.setReadable(true, false) || !file.setExecutable(true, false)) {
            throw IllegalStateException("Android could not prepare the downloaded Slipstream engine for execution.")
        }
        file.setWritable(false, false)
        if (!file.canRead() || !file.canExecute() || file.canWrite()) {
            throw IllegalStateException("The installed Slipstream engine permissions are not safe.")
        }
    }

    private fun isSha256(value: String): Boolean =
        value.matches(Regex("(?i)^[0-9a-f]{64}$"))

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { byte -> "%02x".format(byte) }
    }
}
