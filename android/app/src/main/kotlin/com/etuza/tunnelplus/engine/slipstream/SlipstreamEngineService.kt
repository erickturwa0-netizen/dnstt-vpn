package com.etuza.tunnelplus.engine.slipstream

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Log
import com.etuza.engine.api.IEtuzaEngine
import com.dnstt.vpn.EngineModuleInstaller
import org.json.JSONArray
import org.json.JSONObject
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket

class SlipstreamEngineService : Service() {
    companion object {
        private const val TAG = "EtuzaSlipstreamEngine"
        private const val API_VERSION = 2
        private val PUBLIC_RECURSIVE_DNS = setOf(
            "8.8.8.8", "8.8.4.4", "1.1.1.1", "1.0.0.1",
            "9.9.9.9", "149.112.112.112", "208.67.222.222", "208.67.220.220"
        )
    }

    @Volatile private var nativeHandle: Long = 0L
    @Volatile private var localBoundPort: Int = 0
    @Volatile private var engineLastError: String = ""

    private val binder = object : IEtuzaEngine.Stub() {
        override fun getProtocolVersion(): Int = API_VERSION
        override fun getEngineId(): String = "slipstream"

        override fun startDnstt(
            dnsServer: String,
            tunnelDomain: String,
            publicKeyHex: String,
            listenAddress: String
        ): Boolean {
            engineLastError = "This service contains the Slipstream engine only."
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

        override fun startXray(configJson: String, tunFile: ParcelFileDescriptor): Boolean {
            engineLastError = "This service contains the Slipstream engine only."
            return false
        }

        override fun getBoundPort(): Int = localBoundPort
        override fun getLastError(): String = engineLastError
        @Synchronized
        override fun isRunning(): Boolean =
            nativeHandle != 0L && try { SlipstreamNative.nativeIsRunning(nativeHandle) } catch (_: Exception) { false }

        @Synchronized
        override fun updateKeepAliveInterval(intervalMs: Int): Boolean {
            val handle = nativeHandle
            if (handle == 0L || intervalMs !in 1..65535) return false
            return try { SlipstreamNative.nativeUpdateKeepAliveInterval(handle, intervalMs) } catch (_: Exception) { false }
        }

        @Synchronized
        override fun stopEngine() { stopClient() }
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
        if (domain.isBlank() || preferredPort !in 1024..65535 ||
            keepAliveInterval !in 1..65535 ||
            congestionControl.trim().lowercase() !in setOf("auto", "bbr", "dcubic")) {
            engineLastError = "Slipstream domain, local port and QUIC settings are invalid."
            return false
        }
        val configuredResolver = normalizeResolver(dnsServer)
        if (configuredResolver == null) {
            engineLastError = "Slipstream DNS resolver is invalid."
            return false
        }
        val resolverHost = if (configuredResolver.startsWith("[")) {
            configuredResolver.substringAfter('[').substringBefore(']')
        } else configuredResolver.substringBeforeLast(':')
        val useAuthoritative = authoritative && resolverHost !in PUBLIC_RECURSIVE_DNS
        val candidates = linkedSetOf<String>()
        resolverCandidates.forEach { normalizeResolver(it)?.let { value -> if (value != configuredResolver) candidates.add(value) } }

        val port = choosePort(preferredPort)
        val config = JSONObject()
            .put("listenHost", "127.0.0.1")
            .put("listenPort", port)
            .put("domain", domain.trim().trimEnd('.'))
            .put("resolver", configuredResolver)
            .put("authoritative", useAuthoritative)
            .put("resolverCandidates", JSONArray(candidates.toList()))
            .put("keepAliveInterval", keepAliveInterval)
            .put("congestionControl", congestionControl.trim().lowercase())
            .put("gso", gso)

        return try {
            // Keep the Rust/PicoQUIC library in :slipstream_engine, away from the UI process.
            EngineModuleInstaller.ensureLoaded(applicationContext, "slipstream", loadLibrary = true)
            val handle = SlipstreamNative.nativeStart(config.toString())
            if (handle == 0L) throw IllegalStateException("Could not create the native Slipstream engine.")
            nativeHandle = handle

            val deadline = System.currentTimeMillis() + 10_000L
            var ready = false
            while (System.currentTimeMillis() < deadline) {
                if (!SlipstreamNative.nativeIsRunning(handle)) {
                    val detail = try { SlipstreamNative.nativeLastError(handle) } catch (_: Exception) { "" }
                    throw IllegalStateException(detail.ifBlank { "Slipstream stopped during startup." })
                }
                ready = probePort(port)
                if (ready) break
                Thread.sleep(100)
            }
            if (!ready) {
                val detail = try { SlipstreamNative.nativeLastError(handle) } catch (_: Exception) { "" }
                throw IllegalStateException(detail.ifBlank { "Slipstream did not open its local TCP listener." })
            }
            localBoundPort = port
            engineLastError = ""
            Log.i(TAG, "Native Slipstream engine started on 127.0.0.1:$port")
            true
        } catch (error: LinkageError) {
            engineLastError = "Slipstream native engine could not be loaded: ${error.message ?: error.javaClass.simpleName}"
            Log.e(TAG, "Slipstream native linkage failed: $engineLastError", error)
            stopClient()
            false
        } catch (error: Exception) {
            engineLastError = error.message ?: error.javaClass.simpleName
            Log.e(TAG, "Native Slipstream startup failed: $engineLastError", error)
            stopClient()
            false
        }
    }

    private fun probePort(port: Int): Boolean {
        return try {
            Socket().use { socket ->
                socket.connect(InetSocketAddress("127.0.0.1", port), 250)
                true
            }
        } catch (_: Exception) {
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

    @Synchronized
    private fun stopClient() {
        val current = nativeHandle
        nativeHandle = 0L
        if (current != 0L) {
            try { SlipstreamNative.nativeStop(current) } catch (error: LinkageError) {
                Log.e(TAG, "Slipstream native stop linkage warning: ${error.message}", error)
            } catch (error: Exception) {
                Log.w(TAG, "Slipstream stop warning: ${error.message}")
            }
        }
        localBoundPort = 0
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onUnbind(intent: Intent?): Boolean {
        stopClient()
        return false
    }

    override fun onDestroy() {
        stopClient()
        super.onDestroy()
    }
}
