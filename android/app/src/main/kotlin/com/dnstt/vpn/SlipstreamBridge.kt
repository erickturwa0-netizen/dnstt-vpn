package com.dnstt.vpn

import android.content.Context
import android.util.Log
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader

/**
 * Starts the official Slipstream QUIC-over-DNS client binary bundled in jniLibs.
 * The client exposes a local TCP stream endpoint which ETUZA connects to with SSH.
 */
class SlipstreamBridge {
    companion object {
        private const val TAG = "EtuzaSlipstream"
        @Volatile private var binaryPath: String? = null

        fun init(context: Context) {
            val candidate = File(context.applicationInfo.nativeLibraryDir, "libslipstream_client.so")
            val executable = candidate.exists() && (candidate.canExecute() || candidate.setExecutable(true, true))
            binaryPath = if (executable) candidate.absolutePath else null
            Log.i(TAG, if (binaryPath != null) "Slipstream client binary ready" else "Slipstream client binary unavailable for this ABI")
        }

        fun isAvailable(): Boolean = binaryPath != null
    }

    private var process: Process? = null
    private var stderrThread: Thread? = null
    @Volatile var lastError: String? = null
        private set

    @Synchronized
    fun startClient(
        domain: String,
        dnsServer: String,
        congestionControl: String = "dcubic",
        keepAliveInterval: Int = 400,
        port: Int = 2222,
        host: String = "127.0.0.1",
        gso: Boolean = false
    ): Boolean {
        val binary = binaryPath ?: run {
            lastError = "Slipstream client binary not found"
            return false
        }
        if (isRunning()) {
            lastError = "Slipstream client is already running"
            return false
        }
        lastError = null
        return try {
            val args = mutableListOf(
                binary,
                "--tcp-listen-host", host,
                "--tcp-listen-port", port.toString(),
                "--domain", domain,
                "--resolver", "$dnsServer:53",
                "--congestion-control", congestionControl,
                "--keep-alive-interval", keepAliveInterval.toString()
            )
            if (gso) args.add("--gso")
            val started = ProcessBuilder(args).redirectErrorStream(false).start()
            process = started
            stderrThread = Thread({
                try {
                    BufferedReader(InputStreamReader(started.errorStream)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            Log.i(TAG, line)
                            val normalized = line.lowercase()
                            if (normalized.contains("error") || normalized.contains("fatal") || normalized.contains("panic")) {
                                lastError = line
                            }
                        }
                    }
                } catch (error: Exception) {
                    Log.d(TAG, "Slipstream log reader ended: ${error.message}")
                }
            }, "EtuzaSlipstreamLogs").apply {
                isDaemon = true
                start()
            }

            Thread.sleep(1200)
            if (!isRunning()) {
                val code = try { started.exitValue() } catch (_: Exception) { -1 }
                lastError = lastError ?: "Slipstream exited during startup (code $code)"
                process = null
                false
            } else {
                Log.i(TAG, "Slipstream client started on $host:$port via $dnsServer")
                true
            }
        } catch (error: Exception) {
            lastError = error.message ?: error.javaClass.simpleName
            Log.e(TAG, "Could not start Slipstream", error)
            process = null
            false
        }
    }

    @Synchronized
    fun stopClient() {
        val current = process
        process = null
        try {
            current?.destroy()
            Thread.sleep(200)
            if (current != null) {
                val stillRunning = try {
                    current.exitValue()
                    false
                } catch (_: IllegalThreadStateException) {
                    true
                }
                if (stillRunning) current.destroyForcibly()
            }
        } catch (error: Exception) {
            Log.w(TAG, "Error stopping Slipstream: ${error.message}")
            try { current?.destroyForcibly() } catch (_: Exception) {}
        }
        stderrThread = null
    }

    fun isRunning(): Boolean {
        val current = process ?: return false
        return try {
            current.exitValue()
            false
        } catch (_: IllegalThreadStateException) {
            true
        }
    }
}
