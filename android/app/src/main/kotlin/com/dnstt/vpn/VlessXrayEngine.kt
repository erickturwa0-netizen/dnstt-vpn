package com.dnstt.vpn

import android.util.Log
import libv2ray.CoreCallbackHandler
import libv2ray.CoreController
import libv2ray.Libv2ray
import org.json.JSONArray
import org.json.JSONObject

/**
 * Xray VLESS/WS engine for a DNSTT-forwarded local TCP endpoint.
 * The existing Rust TUN engine uses this instance's local SOCKS5 inbound.
 */
class VlessXrayEngine(
    private val onLog: (String, String) -> Unit
) {
    companion object {
        private const val TAG = "EtuzaVlessXray"
    }

    @Volatile private var controller: CoreController? = null

    private val callback = object : CoreCallbackHandler {
        override fun startup(): Int {
            onLog("INFO", "Xray core started")
            return 0
        }

        override fun shutdown(): Int {
            onLog("INFO", "Xray core stopped")
            return 0
        }

        override fun onEmitStatus(status: Int, message: String): Int {
            if (message.isNotBlank()) onLog(if (status == 0) "INFO" else "WARN", message)
            return 0
        }
    }

    @Synchronized
    fun start(
        serverAddress: String,
        serverPort: Int,
        uuid: String,
        network: String,
        wsPath: String,
        security: String,
        tls: Boolean,
        sni: String,
        socksPort: Int
    ) {
        if (isRunning()) return
        require(serverAddress == "127.0.0.1" || serverAddress == "localhost") {
            "The VLESS endpoint must be the local DNSTT TCP listener."
        }
        require(serverPort in 1024..65535 && socksPort in 1024..65535) {
            "VLESS and SOCKS ports must be valid local TCP ports."
        }
        require(uuid.matches(Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))) {
            "VLESS UUID is invalid."
        }
        require(network.equals("ws", ignoreCase = true) && wsPath.startsWith("/")) {
            "Only WebSocket VLESS profiles with an absolute WS path are supported."
        }
        require((!tls && security.equals("none", true)) || (tls && security.equals("tls", true))) {
            "VLESS TLS and security options are inconsistent."
        }

        val user = JSONObject()
            .put("id", uuid)
            .put("encryption", "none")

        val vnext = JSONObject()
            .put("address", serverAddress)
            .put("port", serverPort)
            .put("users", JSONArray().put(user))

        val streamSettings = JSONObject()
            .put("network", "ws")
            .put("security", if (tls) "tls" else "none")
            .put("wsSettings", JSONObject().put("path", wsPath))

        if (tls) {
            val tlsSettings = JSONObject().put("allowInsecure", false)
            if (sni.isNotBlank()) tlsSettings.put("serverName", sni)
            streamSettings.put("tlsSettings", tlsSettings)
        }

        val inbound = JSONObject()
            .put("tag", "etuza-socks-in")
            .put("listen", "127.0.0.1")
            .put("port", socksPort)
            .put("protocol", "socks")
            .put("settings", JSONObject().put("auth", "noauth").put("udp", false))

        val outbound = JSONObject()
            .put("tag", "etuza-vless-out")
            .put("protocol", "vless")
            .put("settings", JSONObject().put("vnext", JSONArray().put(vnext)))
            .put("streamSettings", streamSettings)

        val config = JSONObject()
            .put("log", JSONObject().put("loglevel", "warning"))
            .put("inbounds", JSONArray().put(inbound))
            .put("outbounds", JSONArray().put(outbound))
            .put("routing", JSONObject().put("domainStrategy", "AsIs"))

        val core = Libv2ray.newCoreController(callback)
        try {
            core.startLoop(config.toString(), 0)
            if (!core.getIsRunning()) {
                throw IllegalStateException("Xray core did not enter the running state.")
            }
            controller = core
            onLog("INFO", "Xray VLESS/WS outbound and local SOCKS5 inbound started")
        } catch (error: Exception) {
            try { core.stopLoop() } catch (_: Exception) {}
            Log.e(TAG, "Could not start Xray core", error)
            throw IllegalStateException("Xray VLESS startup failed: \${error.message}", error)
        }
    }

    fun isRunning(): Boolean = controller?.getIsRunning() == true

    @Synchronized
    fun stop() {
        val active = controller
        controller = null
        if (active != null) {
            try {
                active.stopLoop()
            } catch (error: Exception) {
                Log.w(TAG, "Xray core stop failed", error)
            }
        }
    }
}
