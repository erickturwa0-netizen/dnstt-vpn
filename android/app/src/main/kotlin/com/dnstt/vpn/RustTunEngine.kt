package com.dnstt.vpn

import android.util.Log

/**
 * Thin JNI lifecycle wrapper for ETUZA's Rust TUN-to-SOCKS5 packet engine.
 * The duplicated TUN descriptor is transferred to native code and closed there.
 */
class RustTunEngine {
    @Volatile
    private var running = false

    @Volatile
    var lastError: String? = null
        private set

    companion object {
        private const val TAG = "RustTunEngine"

        @Volatile
        private var libraryLoadError: String? = null

        init {
            // A missing ABI-specific library must not crash the entire VPN service
            // during object construction. Preserve the error and report it when
            // the packet engine is actually started.
            try {
                System.loadLibrary("etuza_tun2socks")
            } catch (error: LinkageError) {
                libraryLoadError = "Rust TUN native library could not be loaded: ${error.message ?: error.javaClass.simpleName}"
                Log.e(TAG, libraryLoadError!!, error)
            }
        }
    }

    @Synchronized
    fun start(tunFd: Int, mtu: Int, socksHost: String, socksPort: Int, dnsOverHttps: Boolean, slipstreamSsh: Boolean = false): Boolean {
        if (running) {
            lastError = "Rust TUN engine is already running."
            Log.w(TAG, lastError!!)
            return false
        }
        libraryLoadError?.let {
            lastError = it
            return false
        }
        val result = try {
            nativeStart(tunFd, mtu, socksHost, socksPort, if (dnsOverHttps) 1 else 0, if (slipstreamSsh) 1 else 0)
        } catch (error: Throwable) {
            lastError = "Native Rust engine start failed: ${error.message ?: error.javaClass.simpleName}"
            Log.e(TAG, lastError!!, error)
            return false
        }
        if (result != 0) {
            lastError = "Native Rust engine rejected startup with code $result."
            Log.e(TAG, lastError!!)
            return false
        }
        running = true
        lastError = null
        return true
    }

    @Synchronized
    fun stop() {
        if (!running) return
        try {
            nativeStop()
        } catch (error: Throwable) {
            Log.w(TAG, "Native Rust engine stop failed", error)
        }
        running = false
    }

    fun stats(): LongArray {
        return try {
            if (libraryLoadError != null) longArrayOf(0L, 0L) else nativeStats()
        } catch (error: Throwable) {
            Log.w(TAG, "Could not read Rust engine counters", error)
            longArrayOf(0L, 0L)
        }
    }

    private external fun nativeStart(
        tunFd: Int,
        mtu: Int,
        socksHost: String,
        socksPort: Int,
        dnsOverHttps: Int,
        slipstreamSsh: Int
    ): Int

    private external fun nativeStop()

    private external fun nativeStats(): LongArray
}
