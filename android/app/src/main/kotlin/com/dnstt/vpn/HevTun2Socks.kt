package com.dnstt.vpn

import android.os.ParcelFileDescriptor
import android.util.Log

/**
 * Runs the native Hev SOCKS5 TUN engine. The local SSH SOCKS5 listener remains
 * owned by SshTunnelClient; this class only forwards Android VPN packets to it.
 */
class HevTun2Socks {
    companion object {
        private const val TAG = "HevTun2Socks"

        @Volatile
        private var nativeLibrariesLoaded = false

        @Synchronized
        private fun ensureNativeLibrariesLoaded() {
            if (nativeLibrariesLoaded) return
            try {
                System.loadLibrary("hev-socks5-tunnel")
                Log.i(TAG, "Loaded native library: libhev-socks5-tunnel.so")
                System.loadLibrary("hev-tunnel-jni")
                Log.i(TAG, "Loaded native library: libhev-tunnel-jni.so")
                nativeLibrariesLoaded = true
            } catch (t: Throwable) {
                Log.e(TAG, "Hev native library loading failed", t)
                throw IllegalStateException(
                    "Unable to load Hev native libraries for this ABI: ${t.message ?: t.javaClass.simpleName}",
                    t
                )
            }
        }
    }

    @Volatile
    private var started = false

    @Synchronized
    fun start(
        tun: ParcelFileDescriptor,
        socksHost: String,
        socksPort: Int,
        mtu: Int,
        enableUdpOverTcp: Boolean = true
    ) {
        ensureNativeLibrariesLoaded()
        if (started) stop()

        val config = buildString {
            appendLine("tunnel:")
            appendLine("  mtu: $mtu")
            appendLine("  ipv4: 10.8.0.2")
            appendLine("  ipv6: 'fd00::1'")
            appendLine()
            appendLine("socks5:")
            appendLine("  address: $socksHost")
            appendLine("  port: $socksPort")
            if (enableUdpOverTcp) appendLine("  udp: 'tcp'")
            appendLine()
            appendLine("misc:")
            appendLine("  task-stack-size: 32768")
            appendLine("  connect-timeout: 15000")
            appendLine("  tcp-read-write-timeout: 120000")
            appendLine("  udp-read-write-timeout: 60000")
            appendLine("  log-level: warning")
        }

        Log.i(TAG, "Starting tun2socks -> $socksHost:$socksPort, MTU=$mtu, UDP-over-TCP=$enableUdpOverTcp")
        val result = nativeStart(config, tun.fd)
        if (result != 0) {
            throw IllegalStateException("Native tun2socks failed to start (code $result)")
        }

        Thread.sleep(250)
        if (!nativeIsRunning()) {
            nativeStop()
            throw IllegalStateException("Native tun2socks exited immediately; check native logs and SOCKS5 listener")
        }

        started = true
        Log.i(TAG, "Native tun2socks is running")
    }

    @Synchronized
    fun stop() {
        try {
            nativeStop()
        } finally {
            started = false
        }
    }

    fun stats(): LongArray? = try {
        nativeGetStats()
    } catch (e: Exception) {
        Log.w(TAG, "Could not read native traffic counters", e)
        null
    }

    private external fun nativeStart(config: String, tunFd: Int): Int
    private external fun nativeStop()
    private external fun nativeIsRunning(): Boolean
    private external fun nativeGetStats(): LongArray?
}
