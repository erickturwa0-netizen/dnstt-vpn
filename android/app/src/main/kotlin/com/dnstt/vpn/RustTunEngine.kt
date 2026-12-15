package com.dnstt.vpn

import android.util.Log

/**
 * Thin JNI lifecycle wrapper for ETUZA's Rust TUN-to-SOCKS5 packet engine.
 * The duplicated TUN descriptor is transferred to native code and closed there.
 */
class RustTunEngine {
    @Volatile
    private var running = false

    companion object {
        private const val TAG = "RustTunEngine"

        init {
            System.loadLibrary("etuza_tun2socks")
        }
    }

    @Synchronized
    fun start(tunFd: Int, mtu: Int, socksHost: String, socksPort: Int, dnsOverHttps: Boolean, slipstreamSsh: Boolean = false): Boolean {
        if (running) {
            Log.w(TAG, "Rust TUN engine is already running")
            return false
        }
        val result = try {
            nativeStart(tunFd, mtu, socksHost, socksPort, if (dnsOverHttps) 1 else 0, if (slipstreamSsh) 1 else 0)
        } catch (error: Throwable) {
            Log.e(TAG, "Native Rust engine start failed", error)
            return false
        }
        if (result != 0) {
            Log.e(TAG, "Native Rust engine rejected startup: code=$result")
            return false
        }
        running = true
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
            nativeStats()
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
