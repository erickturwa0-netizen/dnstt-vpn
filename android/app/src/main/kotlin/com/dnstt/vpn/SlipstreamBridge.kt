package com.dnstt.vpn

import android.content.Context

class SlipstreamBridge(private val context: Context, private val onOutput: (String) -> Unit = {}) {
    companion object {
        fun binaryAvailable(context: Context): Boolean =
            EngineModuleInstaller.isSupported("slipstream")
    }

    @Volatile private var module: EngineModuleClient? = null
    @Volatile var boundPort: Int? = null
        private set
    @Volatile var lastError: String? = null
        private set

    fun startClient(
        domain: String,
        dnsServer: String,
        preferredPort: Int,
        authoritative: Boolean,
        resolverCandidates: List<String> = emptyList(),
        keepAliveInterval: Int = 5000,
        congestionControl: String = "auto",
        gso: Boolean = false
    ): Boolean {
        stopClient()
        return try {
            // Verify and extract the signed module on this worker thread first.
            // Avoid downloading a module inside the remote Binder call.
            EngineModuleInstaller.ensureLoaded(
                context.applicationContext,
                "slipstream",
                loadLibrary = false
            )
            val connected = EngineModuleClient.bind(context, "slipstream")
            module = connected
            val ok = connected.remote.startSlipstream(
                domain, dnsServer, preferredPort, authoritative,
                resolverCandidates.toTypedArray(), keepAliveInterval, congestionControl, gso
            )
            if (!ok) throw IllegalStateException(connected.remote.getLastError().ifBlank { "Slipstream engine failed to start." })
            val port = connected.remote.getBoundPort()
            if (port !in 1024..65535) throw IllegalStateException("Slipstream engine returned an invalid local port.")
            boundPort = port
            lastError = null
            onOutput("Signed Slipstream engine is running on 127.0.0.1:$port")
            true
        } catch (error: LinkageError) {
            lastError = "Slipstream native engine linkage failed: ${error.message ?: error.javaClass.simpleName}"
            onOutput("Slipstream engine error: $lastError")
            stopClient()
            false
        } catch (error: Exception) {
            lastError = error.message ?: error.javaClass.simpleName
            onOutput("Slipstream engine error: $lastError")
            stopClient()
            false
        }
    }

    fun updateKeepAliveInterval(intervalMs: Int): Boolean = try {
        module?.remote?.updateKeepAliveInterval(intervalMs) == true
    } catch (error: LinkageError) {
        lastError = "Slipstream native linkage error: ${error.message ?: error.javaClass.simpleName}"
        false
    } catch (error: Exception) {
        lastError = error.message ?: error.javaClass.simpleName
        false
    }

    fun isRunning(): Boolean = try {
        module?.remote?.isRunning() == true
    } catch (_: LinkageError) {
        false
    } catch (_: Exception) {
        false
    }

    fun stopClient() {
        val current = module
        module = null
        try { current?.remote?.stopEngine() } catch (_: LinkageError) {} catch (_: Exception) {}
        try { current?.close() } catch (_: LinkageError) {} catch (_: Exception) {}
        boundPort = null
    }
}
