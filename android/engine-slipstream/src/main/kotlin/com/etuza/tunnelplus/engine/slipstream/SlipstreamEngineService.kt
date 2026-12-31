package com.etuza.tunnelplus.engine.slipstream

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.util.Log
import com.etuza.engine.api.IEtuzaEngine
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.InetSocketAddress
import java.net.ServerSocket

class SlipstreamEngineService : Service() {
    companion object {
        private const val TAG = "EtuzaSlipstreamEngine"
        private const val BIND_PERMISSION = "com.dnstt.vpn.permission.BIND_ETUZA_ENGINE"
        private const val API_VERSION = 1
        private val PUBLIC_RECURSIVE_DNS = setOf(
            "8.8.8.8", "8.8.4.4", "1.1.1.1", "1.0.0.1",
            "9.9.9.9", "149.112.112.112", "208.67.222.222", "208.67.220.220"
        )
    }

    @Volatile private var process: Process? = null
    @Volatile private var outputThread: Thread? = null
    @Volatile private var controlWriter: java.io.OutputStream? = null
    @Volatile private var boundPort: Int = 0
    @Volatile private var lastError: String = ""
    @Volatile private var stopRequested: Boolean = false

    private val binder = object : IEtuzaEngine.Stub() {
        override fun getProtocolVersion(): Int = API_VERSION
        override fun getEngineId(): String = "slipstream"

        @Synchronized
        override fun startDnstt(
            dnsServer: String,
            tunnelDomain: String,
            publicKeyHex: String,
            listenAddress: String
        ): Boolean {
            lastError = "This package contains the Slipstream engine only."
            return false
        }

        @Synchronized
        override fun startSlipstream(
            domain: String,
            dnsServer: String,
            preferredPort: Int,
            authoritative: Boolean,
            resolverCandidates: Array<out String>,
            keepAliveInterval: Int,
            congestionControl: String,
            gso: Boolean
        ): Boolean = startClient(
            domain, dnsServer, preferredPort, authoritative,
            resolverCandidates.toList(), keepAliveInterval, congestionControl, gso
        )

        override fun getBoundPort(): Int = boundPort
        override fun getLastError(): String = lastError
        override fun isRunning(): Boolean = isProcessRunning()
        override fun updateKeepAliveInterval(intervalMs: Int): Boolean {
            if (intervalMs !in 0..65535) return false
            val writer = controlWriter ?: return false
            return try {
                writer.write("KEEPALIVE=$intervalMs\n".toByteArray(Charsets.US_ASCII))
                writer.flush()
                true
            } catch (error: Exception) {
                lastError = "Could not update QUIC keep-alive interval: ${error.message}"
                false
            }
        }

        @Synchronized
        override fun stopEngine() {
            stopClient()
        }
    }

    private fun normalizeResolver(value: String): String? {
        val raw = value.trim().removePrefix("udp://").removePrefix("UDP://")
        if (raw.isEmpty()) return null
        if (raw.startsWith("[")) {
            val end = raw.indexOf(']')
            if (end < 2) return null
            val suffix = raw.substring(end + 1)
            if (suffix.isEmpty()) return "$raw:53"
            val port = suffix.removePrefix(":").toIntOrNull()
            return if (suffix.startsWith(":") && port in 1..65535) raw else null
        }
        return when (raw.count { it == ':' }) {
            0 -> "$raw:53"
            1 -> {
                val port = raw.substringAfterLast(':').toIntOrNull()
                if (port in 1..65535) raw else null
            }
            else -> "[$raw]:53"
        }
    }

    @Synchronized
    private fun startClient(
        domain: String,
        dnsServer: String,
        preferredPort: Int,
        authoritative: Boolean,
        resolverCandidates: List<String>,
        keepAliveInterval: Int,
        congestionControl: String,
        gso: Boolean
    ): Boolean {
        stopClient()
        stopRequested = false
        if (domain.isBlank() || preferredPort !in 1024..65535 ||
            keepAliveInterval !in 1..65535 ||
            congestionControl.trim().lowercase() !in setOf("auto", "bbr", "dcubic")) {
            lastError = "Slipstream domain, local port and QUIC settings are invalid."
            return false
        }
        val configuredResolver = normalizeResolver(dnsServer)
        if (configuredResolver == null) {
            lastError = "Slipstream DNS resolver is invalid."
            return false
        }
        val binary = File(applicationInfo.nativeLibraryDir, "libslipstream_client.so")
        if (!binary.isFile || !binary.canExecute()) {
            lastError = "The installed Slipstream engine binary is missing or not executable."
            return false
        }
        val port = choosePort(preferredPort)
        val args = mutableListOf(
            binary.absolutePath,
            "--tcp-listen-host", "127.0.0.1",
            "--tcp-listen-port", port.toString(),
            "--domain", domain.trim().trimEnd('.')
        )
        val resolverHost = if (configuredResolver.startsWith("[")) {
            configuredResolver.substringAfter('[').substringBefore(']')
        } else configuredResolver.substringBeforeLast(':')
        val useAuthoritative = authoritative && resolverHost !in PUBLIC_RECURSIVE_DNS
        if (useAuthoritative) {
            args.add("--authoritative"); args.add(configuredResolver)
        } else {
            args.add("--resolver"); args.add(configuredResolver)
        }
        val candidates = linkedSetOf<String>()
        resolverCandidates.forEach { normalizeResolver(it)?.let { normalized -> candidates.add(normalized) } }
        candidates.forEach { args.add("--resolver"); args.add(it) }
        if (congestionControl != "auto") {
            args.add("--congestion-control"); args.add(congestionControl.trim().lowercase())
        }
        args.add("--keep-alive-interval"); args.add(keepAliveInterval.toString())
        if (gso) args.add("--gso")

        return try {
            val started = ProcessBuilder(args).redirectErrorStream(true).start()
            process = started
            controlWriter = started.outputStream
            outputThread = Thread({
                try {
                    BufferedReader(InputStreamReader(started.inputStream)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            Log.i(TAG, line)
                            if (line.contains("error", true) || line.contains("fatal", true)) lastError = line
                        }
                    }
                } catch (error: Exception) {
                    Log.w(TAG, "Slipstream log reader stopped: ${error.message}")
                }
            }, "EtuzaSlipstreamEngineOutput").apply { isDaemon = true; start() }

            val deadline = System.currentTimeMillis() + 7000L
            var ready = false
            while (System.currentTimeMillis() < deadline) {
                if (!isProcessRunning()) {
                    throw IllegalStateException(lastError.ifBlank { "Slipstream exited during startup." })
                }
                ready = try {
                    ServerSocket().use { probe ->
                        probe.reuseAddress = true
                        probe.bind(InetSocketAddress("127.0.0.1", port))
                        false
                    }
                } catch (_: Exception) { true }
                if (ready) break
                Thread.sleep(150)
            }
            if (!ready) throw IllegalStateException("Slipstream did not open its local TCP listener.")
            boundPort = port
            lastError = ""
            true
        } catch (error: Exception) {
            lastError = error.message ?: error.javaClass.simpleName
            stopClient()
            false
        }
    }

    private fun choosePort(preferred: Int): Int {
        return try {
            ServerSocket().use { socket ->
                socket.reuseAddress = true
                socket.bind(InetSocketAddress("127.0.0.1", preferred))
                preferred
            }
        } catch (_: Exception) {
            ServerSocket(0).use { it.localPort }
        }
    }

    private fun isProcessRunning(): Boolean {
        val current = process ?: return false
        return try { current.exitValue(); false } catch (_: IllegalThreadStateException) { true } catch (_: Exception) { false }
    }

    @Synchronized
    private fun stopClient() {
        stopRequested = true
        val current = process
        process = null
        try {
            current?.destroy()
            if (current != null && !current.waitFor(1, java.util.concurrent.TimeUnit.SECONDS)) current.destroyForcibly()
        } catch (error: Exception) {
            Log.w(TAG, "Slipstream stop warning: ${error.message}")
        }
        try { controlWriter?.close() } catch (_: Exception) {}
        controlWriter = null
        outputThread?.interrupt()
        outputThread = null
        boundPort = 0
    }

    override fun onBind(intent: Intent?): IBinder? {
        if (checkCallingPermission(BIND_PERMISSION) != android.content.pm.PackageManager.PERMISSION_GRANTED) return null
        return binder
    }

    override fun onUnbind(intent: Intent?): Boolean {
        stopClient()
        return false
    }

    override fun onDestroy() {
        stopClient()
        super.onDestroy()
    }
}
