package com.dnstt.vpn

import android.content.Context

class DnsttEngineBridge(private val context: Context) {
    @Volatile private var module: EngineModuleClient? = null
    @Volatile var lastError: String? = null
        private set

    fun startClient(dnsServer: String, domain: String, publicKeyHex: String, listenAddress: String): Boolean {
        return try {
            stopClient()
            val connected = EngineModuleClient.bind(context, "dnstt")
            module = connected
            if (!connected.remote.startDnstt(dnsServer, domain, publicKeyHex, listenAddress)) {
                throw IllegalStateException(connected.remote.getLastError().ifBlank { "DNSTT engine failed to start." })
            }
            if (!connected.remote.isRunning()) throw IllegalStateException("DNSTT engine did not remain running.")
            lastError = null
            true
        } catch (error: Exception) {
            lastError = error.message ?: error.javaClass.simpleName
            stopClient()
            false
        }
    }

    fun isRunning(): Boolean = try { module?.remote?.isRunning() == true } catch (_: Exception) { false }

    fun stopClient() {
        val current = module
        module = null
        try { current?.remote?.stopEngine() } catch (_: Exception) {}
        try { current?.close() } catch (_: Exception) {}
    }
}
