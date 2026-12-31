package com.dnstt.vpn

import android.content.Context
import android.os.Build
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.jar.JarFile
import javax.net.ssl.HttpsURLConnection

object EngineModuleInstaller {
    private const val RELEASE_BASE = "https://github.com/erickturwa0-netizen/dnstt-vpn/releases/download/"
    private const val MAX_MANIFEST_BYTES = 256 * 1024L
    private const val MAX_MODULE_BYTES = 64L * 1024L * 1024L
    private const val MAX_LIBRARY_BYTES = 48L * 1024L * 1024L
    private val libraries = mapOf("dnstt" to "libgojni.so", "slipstream" to "libetuza_slipstream.so")
    private val lock = Any()
    private val loaded = mutableSetOf<String>()

    fun isSupported(engineId: String): Boolean =
        libraries.containsKey(engineId.lowercase()) && supportedAbi() != null

    fun isInstalled(context: Context, engineId: String): Boolean {
        val library = libraries[engineId.lowercase()] ?: return false
        val abi = supportedAbi() ?: return false
        val file = installedFile(context, releaseVersion(), engineId.lowercase(), abi, library)
        return file.isFile && file.length() in 1..MAX_LIBRARY_BYTES && isElfSharedObject(file, abi)
    }

    fun ensureLoaded(context: Context, engineId: String) {
        val id = engineId.trim().lowercase()
        val library = libraries[id] ?: throw IllegalArgumentException("Unsupported ETUZA engine module: $engineId")
        synchronized(lock) {
            val version = releaseVersion()
            val abi = supportedAbi() ?: throw IllegalStateException("This Android CPU ABI is not supported.")
            val output = installedFile(context, version, id, abi, library)
            val loadKey = "$id:$version:$abi"
            if (loadKey in loaded) return

            val manifest = loadManifest(context, version)
            require(manifest.optInt("schemaVersion", -1) == 1) { "ETUZA module manifest schema is unsupported." }
            require(manifest.optString("version") == version &&
                manifest.optInt("versionCode", -1) == BuildConfig.VERSION_CODE) {
                "ETUZA engine module does not match this app version."
            }
            val module = manifest.optJSONObject("modules")?.optJSONObject(id)
                ?: throw IllegalStateException("The $id engine module is not published for this app version.")
            require(module.optString("library") == library) { "The $id engine library name is invalid." }
            val abiArray = module.optJSONArray("abis") ?: throw IllegalStateException("The $id engine has no ABI list.")
            require((0 until abiArray.length()).any { abiArray.optString(it) == abi }) {
                "The $id module does not support this device ABI ($abi)."
            }
            val assetName = module.optString("assetName")
            require(assetName.matches(Regex("ETUZA-ENGINE-[A-Z0-9-]+-v[0-9]+\\.jar"))) {
                "The $id engine asset name is invalid."
            }
            val digest = module.optString("sha256").lowercase()
            require(digest.matches(Regex("[a-f0-9]{64}"))) { "The $id engine checksum is invalid." }
            val libraryDigest = module.optString("librarySha256").lowercase()
            require(libraryDigest.matches(Regex("[a-f0-9]{64}"))) { "The $id native library checksum is invalid." }
            val maxBytes = module.optLong("maxSizeBytes", MAX_MODULE_BYTES).coerceIn(1L, MAX_MODULE_BYTES)

            val cache = File(context.noBackupFilesDir, "engine-modules/cache").apply { mkdirs() }
            val archive = File(cache, assetName)
            if (!archive.isFile || archive.length() !in 1..maxBytes || sha256(archive) != digest) {
                archive.delete()
                download(RELEASE_BASE + "v$version/" + assetName, archive, maxBytes)
            }
            require(sha256(archive) == digest) { "The $id engine package failed SHA-256 verification." }
            verifyJarSignature(context, archive)

            // Reuse a previously verified native module without downloading it again.
            if (output.isFile && output.length() in 1..MAX_LIBRARY_BYTES &&
                sha256(output) == libraryDigest && isElfSharedObject(output, abi)) {
                try {
                    System.load(output.absolutePath)
                } catch (error: UnsatisfiedLinkError) {
                    throw IllegalStateException("Android could not load the cached $id engine library: ${error.message}", error)
                }
                loaded.add(loadKey)
                return
            }

            val entryName = "lib/$abi/$library"
            output.parentFile?.mkdirs()
            val temporary = File(output.parentFile, "$library.part")
            JarFile(archive, true).use { jar ->
                val entry = jar.getJarEntry(entryName) ?: throw IllegalStateException("The $id module is missing $entryName.")
                require(!entry.isDirectory && entry.size in 1..MAX_LIBRARY_BYTES) { "The $id native library size is invalid." }
                jar.getInputStream(entry).use { input ->
                    FileOutputStream(temporary).use { out ->
                        val buffer = ByteArray(64 * 1024)
                        var total = 0L
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            total += count
                            require(total <= MAX_LIBRARY_BYTES) { "The $id native library exceeds the size limit." }
                            out.write(buffer, 0, count)
                        }
                        out.fd.sync()
                    }
                }
                verifyEntrySigner(context, entry.codeSigners?.flatMap { it.certPath.certificates } ?: emptyList())
            }
            require(sha256(temporary) == libraryDigest) { "The extracted $id native library checksum is invalid." }
            require(isElfSharedObject(temporary, abi)) { "The $id module is not a valid $abi ELF shared library." }
            if (output.exists()) output.delete()
            require(temporary.renameTo(output)) { "Could not activate the downloaded $id engine library." }
            require(output.setReadOnly()) { "Could not make the verified $id engine library read-only." }
            try {
                System.load(output.absolutePath)
            } catch (error: UnsatisfiedLinkError) {
                throw IllegalStateException("Android could not load the $id engine library: ${error.message}", error)
            }
            loaded.add(loadKey)
        }
    }

    private fun releaseVersion(): String {
        val version = BuildConfig.VERSION_NAME.substringBefore('.')
        require(version.isNotBlank() && version.all { it.isDigit() }) { "ETUZA release version is invalid." }
        return version
    }

    private fun supportedAbi(): String? =
        Build.SUPPORTED_ABIS.firstOrNull { it == "arm64-v8a" || it == "armeabi-v7a" || it == "x86_64" }

    private fun installedFile(context: Context, version: String, id: String, abi: String, library: String) =
        File(context.noBackupFilesDir, "engine-modules/installed/$version/$id/$abi/$library")

    private fun loadManifest(context: Context, version: String): JSONObject {
        val cache = File(context.noBackupFilesDir, "engine-modules/cache").apply { mkdirs() }
        val name = "ETUZA-ENGINE-MANIFEST-v$version.jar"
        val archive = File(cache, name)
        if (!archive.isFile || archive.length() !in 1..MAX_MANIFEST_BYTES) {
            archive.delete()
            download(RELEASE_BASE + "v$version/" + name, archive, MAX_MANIFEST_BYTES)
        }
        try {
            verifyJarSignature(context, archive)
            return JarFile(archive, true).use { jar ->
                val entry = jar.getJarEntry("manifest.json") ?: throw IllegalStateException("Signed module manifest is missing.")
                val data = jar.getInputStream(entry).use { it.readBytes() }
                require(data.size <= MAX_MANIFEST_BYTES) { "ETUZA module manifest is too large." }
                JSONObject(String(data, Charsets.UTF_8))
            }
        } catch (error: Exception) {
            archive.delete()
            throw error
        }
    }

    private fun download(url: String, destination: File, maxBytes: Long) {
        require(url.startsWith("https://")) { "ETUZA engine modules must be downloaded over HTTPS." }
        destination.parentFile?.mkdirs()
        val temporary = File(destination.parentFile, destination.name + ".part")
        val connection = URL(url).openConnection() as HttpsURLConnection
        connection.connectTimeout = 20_000
        connection.readTimeout = 45_000
        connection.instanceFollowRedirects = true
        try {
            connection.connect()
            require(connection.url.protocol == "https" && connection.responseCode == HttpsURLConnection.HTTP_OK) {
                "ETUZA module download failed (HTTP ${connection.responseCode})."
            }
            require(connection.contentLengthLong <= maxBytes || connection.contentLengthLong < 0) {
                "ETUZA engine package exceeds the download size limit."
            }
            connection.inputStream.use { input ->
                FileOutputStream(temporary).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        total += count
                        require(total <= maxBytes) { "ETUZA engine package exceeds the download size limit." }
                        output.write(buffer, 0, count)
                    }
                    output.fd.sync()
                }
            }
            require(temporary.length() > 0) { "GitHub returned an empty ETUZA module." }
            if (destination.exists()) destination.delete()
            require(temporary.renameTo(destination)) { "Could not save the ETUZA module download." }
        } finally {
            connection.disconnect()
            temporary.delete()
        }
    }

    private fun verifyJarSignature(context: Context, archive: File) {
        var count = 0
        JarFile(archive, true).use { jar ->
            val entries = jar.entries()
            while (entries.hasMoreElements()) {
                val entry = entries.nextElement()
                if (entry.isDirectory || entry.name.startsWith("META-INF/", true)) continue
                jar.getInputStream(entry).use { input ->
                    val buffer = ByteArray(32 * 1024)
                    while (input.read(buffer) >= 0) { /* Force JAR signature verification. */ }
                }
                verifyEntrySigner(context, entry.codeSigners?.flatMap { it.certPath.certificates } ?: emptyList())
                count++
            }
        }
        require(count > 0) { "ETUZA module archive contains no signed payloads." }
    }

    private fun verifyEntrySigner(context: Context, certificates: List<java.security.cert.Certificate>) {
        val accepted = apkSignerDigests(context)
        require(certificates.any { sha256(it.encoded) in accepted }) {
            "ETUZA module signature does not match the installed APK signing certificate."
        }
    }

    @Suppress("DEPRECATION")
    private fun apkSignerDigests(context: Context): Set<String> {
        val flags = if (Build.VERSION.SDK_INT >= 28)
            android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES
        else android.content.pm.PackageManager.GET_SIGNATURES
        val info = context.packageManager.getPackageInfo(context.packageName, flags)
        val signatures = if (Build.VERSION.SDK_INT >= 28) info.signingInfo?.apkContentsSigners else info.signatures
        return signatures?.map { sha256(it.toByteArray()) }?.toSet() ?: emptySet()
    }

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
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun sha256(data: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }

    private fun isElfSharedObject(file: File, abi: String): Boolean = try {
        val header = ByteArray(20)
        FileInputStream(file).use { stream ->
            var read = 0
            while (read < header.size) {
                val n = stream.read(header, read, header.size - read)
                if (n <= 0) return false
                read += n
            }
        }
        if (header[0] != 0x7f.toByte() || header[1] != 'E'.code.toByte() ||
            header[2] != 'L'.code.toByte() || header[3] != 'F'.code.toByte()) return false
        val clazz = header[4].toInt() and 0xff
        val type = ByteBuffer.wrap(header, 16, 2).order(ByteOrder.LITTLE_ENDIAN).short.toInt() and 0xffff
        val machine = ByteBuffer.wrap(header, 18, 2).order(ByteOrder.LITTLE_ENDIAN).short.toInt() and 0xffff
        val expected = when (abi) {
            "armeabi-v7a" -> 1 to 40
            "arm64-v8a" -> 2 to 183
            "x86_64" -> 2 to 62
            else -> return false
        }
        clazz == expected.first && machine == expected.second && type == 3
    } catch (_: Exception) { false }
}
