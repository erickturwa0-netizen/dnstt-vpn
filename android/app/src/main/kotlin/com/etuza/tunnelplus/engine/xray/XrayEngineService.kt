package com.etuza.tunnelplus.engine.xray

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Base64
import android.util.Log
import com.dnstt.vpn.EngineModuleInstaller
import com.etuza.engine.api.IEtuzaEngine
import go.Seq
import libv2ray.CoreCallbackHandler
import libv2ray.CoreController
import libv2ray.Libv2ray
import org.json.JSONObject
import java.io.File
import java.security.SecureRandom

/** Runs in :xray_engine to isolate its gomobile libgojni.so from DNSTT's Go runtime. */
class XrayEngineService : Service() {
    companion object {
        private const val TAG = "EtuzaXrayEngine"
        private const val API_VERSION = 2
        private const val MAX_CONFIG_CHARS = 1_048_576
    }

    @Volatile private var controller: CoreController? = null
    @Volatile private var tunFd: Int = -1
    @Volatile private var engineLastError: String = ""
    @Volatile private var initialized = false

    private val binder = object : IEtuzaEngine.Stub() {
        override fun getProtocolVersion(): Int = API_VERSION
        override fun getEngineId(): String = "xray"

        override fun startDnstt(dnsServer: String, tunnelDomain: String, publicKeyHex: String, listenAddress: String): Boolean {
            engineLastError = "This service contains the Xray engine only."
            return false
        }

        override fun startSlipstream(
            domain: String, dnsServer: String, preferredPort: Int, authoritative: Boolean,
            resolverCandidates: Array<out String>, keepAliveInterval: Int, congestionControl: String, gso: Boolean
        ): Boolean {
            engineLastError = "This service contains the Xray engine only."
            return false
        }

        @Synchronized
        override fun startXray(configJson: String, tunFile: ParcelFileDescriptor): Boolean = startCore(configJson, tunFile)
        override fun getBoundPort(): Int = 0
        override fun getLastError(): String = engineLastError
        @Synchronized
        override fun isRunning(): Boolean = try { controller?.isRunning == true } catch (_: Throwable) { false }
        override fun updateKeepAliveInterval(intervalMs: Int): Boolean = false
        @Synchronized
        override fun stopEngine() = stopCurrent()
    }

    private fun xudpKey(): String {
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        return Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
    }

    private fun initializeRuntime() {
        if (initialized) return
        EngineModuleInstaller.ensureLoaded(applicationContext, "xray", loadLibrary = true)
        val assets = EngineModuleInstaller.assetDirectory(applicationContext, "xray")
        require(File(assets, "geoip.dat").isFile && File(assets, "geosite.dat").isFile) {
            "The verified Xray routing data files are missing."
        }
        Seq.setContext(applicationContext)
        Libv2ray.initCoreEnv(assets.absolutePath, xudpKey())
        initialized = true
        Log.i(TAG, Libv2ray.checkVersionX())
    }

    @Synchronized
    private fun startCore(configJson: String, tunFile: ParcelFileDescriptor): Boolean {
        stopCurrent()
        if (configJson.isBlank() || configJson.length > MAX_CONFIG_CHARS) {
            engineLastError = "A valid Xray JSON configuration (maximum 1 MB) is required."
            return false
        }
        return try {
            val config = JSONObject(configJson)
            require((config.optJSONArray("inbounds")?.length() ?: 0) > 0) { "The Xray configuration has no inbounds." }
            require((config.optJSONArray("outbounds")?.length() ?: 0) > 0) { "The Xray configuration has no outbounds." }
            initializeRuntime()

            val descriptor = ParcelFileDescriptor.dup(tunFile.fileDescriptor).detachFd()
            var created: CoreController? = null
            try {
                val callback = object : CoreCallbackHandler {
                    override fun startup(): Long { Log.i(TAG, "Xray core startup callback"); return 0L }
                    override fun shutdown(): Long { Log.i(TAG, "Xray core shutdown callback"); return 0L }
                    override fun onEmitStatus(code: Long, message: String?): Long {
                        if (!message.isNullOrBlank()) Log.i(TAG, "Xray[$code]: $message")
                        return 0L
                    }
                }
                val next = Libv2ray.newCoreController(callback)
                created = next
                next.startLoop(configJson, descriptor)
                if (!next.isRunning) throw IllegalStateException("Xray core did not enter the running state.")
                controller = next
                tunFd = descriptor
                engineLastError = ""
                Log.i(TAG, "Xray engine started with Android TUN descriptor.")
                true
            } catch (error: Throwable) {
                try { created?.stopLoop() } catch (_: Throwable) {}
                try { ParcelFileDescriptor.adoptFd(descriptor).close() } catch (_: Throwable) {}
                throw error
            }
        } catch (error: Throwable) {
            engineLastError = error.message ?: error.javaClass.simpleName
            Log.e(TAG, "Xray startup failed: $engineLastError", error)
            stopCurrent()
            false
        }
    }

    @Synchronized
    private fun stopCurrent() {
        val active = controller
        controller = null
        try { active?.stopLoop() } catch (error: Throwable) { Log.w(TAG, "Xray stop warning: ${error.message}") }
        val descriptor = tunFd
        tunFd = -1
        if (descriptor >= 0) {
            try { ParcelFileDescriptor.adoptFd(descriptor).close() } catch (_: Throwable) {}
        }
    }

    override fun onBind(intent: Intent?): IBinder = binder
    override fun onUnbind(intent: Intent?): Boolean { stopCurrent(); return false }
    override fun onDestroy() { stopCurrent(); super.onDestroy() }
}
