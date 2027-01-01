package com.dnstt.vpn

import android.content.Context
import android.os.Build
import org.json.JSONArray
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
    private const val MAX_MODULE_BYTES = 180L * 1024L * 1024L
    private const val MAX_LIBRARY_BYTES = 64L * 1024L * 1024L
    private const val MAX_ASSET_BYTES = 40L * 1024L * 1024L
    private val libraries = mapOf(
        "dnstt" to "libgojni.so",
        "slipstream" to "libetuza_slipstream.so",
        "xray" to "libgojni.so"
    )
    private val lock = Any()
    private val loaded = mutableSetOf<String>()

    fun isSupported(engineId: String): Boolean =
        libraries.containsKey(engineId.lowercase()) && supportedAbi() != null

    fun isInstalled(context: Context, engineId: String): Boolean {
        val id = engineId.trim().lowercase()
        val library = libraries[id] ?: return false
        val abi = supportedAbi() ?: return false
        val file = installedFile(context, releaseVersion(), id, abi, library)
        if (!file.isFile || file.length() !in 1..MAX_LIBRARY_BYTES || !isElfSharedObject(file, abi)) return false
        if (id == "xray") {
            val assets = assetDirectory(context, id)
            return listOf("geoip.dat", "geosite.dat").all { name ->
                val asset = File(assets, name)
                asset.isFile && asset.length() >= 1024L
            }
        }
        return true
    }

    fun ensureLoaded(
        context: Context,
        engineId: String,
        loadLibrary: Boolean = true,
        onProgress: ((Int) -> Unit)? = null
    ) {
        val id = engineId.trim().lowercase()
        val library = libraries[id] ?: throw IllegalArgumentException("Unsupported ETUZA engine module: $engineId")
        synchronized(lock) {
            onProgress?.invoke(0)
            val version = releaseVersion()
            val abi = supportedAbi() ?: throw IllegalStateException("This Android CPU ABI is not supported.")
            val output = installedFile(context, version, id, abi, library)
            val loadKey = "$id:$version:$abi"
            if (loadLibrary && loadKey in loaded) { onProgress?.invoke(100); return }

            val manifest = loadManifest(context, version)
            onProgress?.invoke(5)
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
            val libraryDigest = module.optJSONObject("librarySha256ByAbi")
                ?.optString(abi)?.lowercase()
                ?: module.optString("librarySha256").lowercase()
            require(libraryDigest.matches(Regex("[a-f0-9]{64}"))) { "The $id native library checksum is invalid for $abi." }
            val maxBytes = module.optLong("maxSizeBytes", MAX_MODULE_BYTES).coerceIn(1L, MAX_MODULE_BYTES)

            val cache = File(context.noBackupFilesDir, "engine-modules/cache").apply { mkdirs() }
            val archive = File(cache, assetName)
            if (!archive.isFile || archive.length() !in 1..maxBytes || sha256(archive) != digest) {
                archive.delete()
                download(RELEASE_BASE + "v$version/" + assetName, archive, maxBytes) { downloaded, total ->
                    val percent = if (total > 0L) 5 + (downloaded * 75L / total).toInt() else 5
                    onProgress?.invoke(percent.coerceIn(5, 80))
                }
            } else {
                onProgress?.invoke(80)
            }
            onProgress?.invoke(82)
            require(sha256(archive) == digest) { "The $id engine package failed SHA-256 verification." }
            verifyJarSignature(context, archive)
            extractModuleAssets(context, archive, module, id)

            // Reuse a previously verified native module without downloading it again.
            if (output.isFile && output.length() in 1..MAX_LIBRARY_BYTES &&
                sha256(output) == libraryDigest && isElfSharedObject(output, abi)) {
                if (loadLibrary) {
                    try {
                        System.load(output.absolutePath)
                    } catch (error: UnsatisfiedLinkError) {
                        throw IllegalStateException("Android could not load the cached $id engine library: ${error.message}", error)
                    }
                    loaded.add(loadKey)
                }
                onProgress?.invoke(100)
                return
            }

            onProgress?.invoke(88)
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
                verifyEntrySigner(context, entry.codeSigners?.flatMap { it.signerCertPath.certificates } ?: emptyList())
            }
            require(sha256(temporary) == libraryDigest) { "The extracted $id native library checksum is invalid." }
            require(isElfSharedObject(temporary, abi)) { "The $id module is not a valid $abi ELF shared library." }
            if (output.exists()) output.delete()
            require(temporary.renameTo(output)) { "Could not activate the downloaded $id engine library." }
            require(output.setReadOnly()) { "Could not make the verified $id engine library read-only." }
            if (loadLibrary) {
                try {
                    System.load(output.absolutePath)
                } catch (error: UnsatisfiedLinkError) {
                    throw IllegalStateException("Android could not load the $id engine library: ${error.message}", error)
                }
                loaded.add(loadKey)
            }
            onProgress?.invoke(100)
        }
    }


    fun assetDirectory(context: Context, engineId: String): File =
        File(context.noBackupFilesDir, "engine-modules/installed/${releaseVersion()}/${engineId.trim().lowercase()}/assets")

    private fun extractModuleAssets(context: Context, archive: File, module: JSONObject, engineId: String) {
        val assets = module.optJSONArray("assets") ?: JSONArray()
        if (engineId == "xray") {
            val names = (0 until assets.length()).mapNotNull { assets.optJSONObject(it)?.optString("name") }
            require("geoip.dat" in names && "geosite.dat" in names) {
                "The Xray module is missing its signed geoip.dat or geosite.dat data."
            }
        }
        if (assets.length() == 0) return
        val root = assetDirectory(context, engineId)
        require(root.mkdirs() || root.isDirectory) { "Could not create the $engineId data directory." }
        JarFile(archive, true).use { jar ->
            for (index in 0 until assets.length()) {
                val asset = assets.optJSONObject(index) ?: throw IllegalStateException("The $engineId module has invalid asset metadata.")
                val name = asset.optString("name")
                require(name.matches(Regex("[a-zA-Z0-9._-]{1,80}"))) { "The $engineId module asset name is invalid." }
                val entryName = asset.optString("entry")
                require(entryName == "assets/$name") { "The $engineId module asset path is invalid." }
                val expectedSize = asset.optLong("sizeBytes", -1L)
                require(expectedSize in 1..MAX_ASSET_BYTES) { "The $engineId module asset size is invalid." }
                val digest = asset.optString("sha256").lowercase()
                require(digest.matches(Regex("[a-f0-9]{64}"))) { "The $engineId module asset checksum is invalid." }

                val destination = File(root, name)
                if (destination.isFile && destination.length() == expectedSize && sha256(destination) == digest) continue
                val entry = jar.getJarEntry(entryName)
                    ?: throw IllegalStateException("The $engineId module is missing $entryName.")
                require(!entry.isDirectory && entry.size == expectedSize && entry.size in 1..MAX_ASSET_BYTES) {
                    "The $engineId module asset size does not match its manifest."
                }
                val temporary = File(root, "$name.part")
                try {
                    jar.getInputStream(entry).use { input ->
                        FileOutputStream(temporary).use { output ->
                            val buffer = ByteArray(64 * 1024)
                            var total = 0L
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                total += count
                                require(total <= MAX_ASSET_BYTES) { "The $engineId module asset exceeds the size limit." }
                                output.write(buffer, 0, count)
                            }
                            output.fd.sync()
                        }
                    }
                    verifyEntrySigner(context, entry.codeSigners?.flatMap { it.signerCertPath.certificates } ?: emptyList())
                    require(temporary.length() == expectedSize && sha256(temporary) == digest) {
                        "The $engineId module asset failed SHA-256 verification."
                    }
                    if (destination.exists()) require(destination.delete()) { "Could not replace cached $name." }
                    require(temporary.renameTo(destination)) { "Could not install verified $name." }
                    require(destination.setReadOnly()) { "Could not make $name read-only." }
                } finally {
                    temporary.delete()
                }
            }
        }
    }

    fun moduleStatuses(context: Context): List<Map<String, Any?>> {
        val catalog = context.assets.open("engines.json").bufferedReader().use { JSONObject(it.readText()) }
        val engines = catalog.optJSONArray("engines") ?: JSONArray()
        return (0 until engines.length()).mapNotNull { index ->
            val item = engines.optJSONObject(index) ?: return@mapNotNull null
            val id = item.optString("id").trim().lowercase()
            if (id.isBlank()) return@mapNotNull null
            val supported = isSupported(id)
            val installed = supported && isInstalled(context, id)
            val catalogStatus = item.optString("status", "planned")
            val state = when {
                installed -> "installed"
                supported -> "available"
                catalogStatus == "needs-upstream-identification" || catalogStatus == "needs-specification" -> "needs_source"
                else -> "planned"
            }
            mapOf(
                "id" to id,
                "name" to item.optString("name", id),
                "state" to state,
                "supported" to supported,
                "installed" to installed,
                // Only engines with a complete Custom Configure -> VPN service path are selectable.
                "customConfigureSupported" to item.optBoolean("customConfigureSupported", false),
                "note" to item.optString("note", ""),
                "abi" to (supportedAbi() ?: "")
            )
        }
    }

    fun remove(context: Context, engineId: String): Boolean {
        val id = engineId.trim().lowercase()
        val library = libraries[id] ?: throw IllegalArgumentException("Unsupported ETUZA engine module: $engineId")
        synchronized(lock) {
            val version = releaseVersion()
            val abi = supportedAbi() ?: throw IllegalStateException("This Android CPU ABI is not supported.")
            val installed = installedFile(context, version, id, abi, library)
            if (installed.exists() && !installed.delete()) {
                throw IllegalStateException("Could not remove the cached $id engine library.")
            }
            val assets = assetDirectory(context, id)
            if (assets.exists() && !assets.deleteRecursively()) {
                throw IllegalStateException("Could not remove the cached $id engine data.")
            }
            val label = when (id) {
                "dnstt" -> "DNSTT"
                "slipstream" -> "SLIPSTREAM"
                "xray" -> "XRAY"
                else -> throw IllegalArgumentException("Unsupported ETUZA engine module: $engineId")
            }
            val archive = File(context.noBackupFilesDir, "engine-modules/cache/ETUZA-ENGINE-$label-v$version.jar")
            if (archive.exists() && !archive.delete()) {
                throw IllegalStateException("Could not remove the cached $id engine package.")
            }
            loaded.remove("$id:$version:$abi")
            return true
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

    private fun download(url: String, destination: File, maxBytes: Long, onProgress: ((Long, Long) -> Unit)? = null) {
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
                        onProgress?.invoke(total, connection.contentLengthLong)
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
                verifyEntrySigner(context, entry.codeSigners?.flatMap { it.signerCertPath.certificates } ?: emptyList())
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

    private fun isElfSharedObject(file: File, abi: String): Boolean {
        return try {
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
}
