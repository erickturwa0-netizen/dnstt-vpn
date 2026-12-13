package com.dnstt.vpn

import android.content.Context
import android.util.Log
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.InetSocketAddress
import java.net.ServerSocket

class SlipstreamBridge(context: Context, private val onOutput: (String) -> Unit = {}) {
    companion object {
        private const val TAG = "EtuzaSlipstream"
        fun binaryAvailable(context: Context): Boolean =
            File(context.applicationInfo.nativeLibraryDir, "libslipstream_client.so").isFile
    }

    private val binary = File(context.applicationInfo.nativeLibraryDir, "libslipstream_client.so")
    private var process: Process? = null
    private var outputThread: Thread? = null
    var boundPort: Int? = null
        private set
    var lastError: String? = null
        private set

    private fun chooseAvailablePort(preferredPort: Int): Int {
        return try {
            ServerSocket().use { socket ->
                socket.reuseAddress = true
                socket.bind(InetSocketAddress("127.0.0.1", preferredPort))
                preferredPort
            }
        } catch (_: Exception) {
            ServerSocket(0).use { it.localPort }
        }
    }

    fun startClient(domain: String, dnsServer: String, preferredPort: Int, authoritative: Boolean): Boolean {
        if (!binary.isFile) {
            lastError = "Bundled libslipstream_client.so was not found"
            return false
        }
        if (process != null) {
            lastError = "Slipstream client is already running"
            return false
        }
        if (domain.isBlank() || dnsServer.isBlank() || preferredPort !in 1024..65535) {
            lastError = "Slipstream domain, resolver and local port are required"
            return false
        }

        return try {
            if (!binary.canExecute()) binary.setExecutable(true, false)
            if (!binary.canExecute()) throw IllegalStateException("Slipstream binary is not executable")

            // Port 2223 may still be occupied after a fast reconnect. Select a free
            // loopback port rather than attaching SSH to an unrelated old listener.
            val port = chooseAvailablePort(preferredPort)
            boundPort = port
            if (port != preferredPort) {
                onOutput("Local port $preferredPort is busy; using available port $port")
            }

            val args = mutableListOf(
                binary.absolutePath,
                "--tcp-listen-host", "127.0.0.1",
                "--tcp-listen-port", port.toString(),
                "--domain", domain.trim().trimEnd('.')
            )
            val configuredResolver = if (dnsServer.contains(":")) dnsServer else "$dnsServer:53"
            if (authoritative) {
                // Keep the profile's authoritative DNS endpoint as the primary path.
                args.add("--authoritative")
                args.add(configuredResolver)
                // Also offer recursive DNS fallbacks in case the carrier cannot reach
                // the configured authoritative endpoint. Slipstream accepts repeatable
                // --resolver/--authoritative flags and selects an available path.
                listOf("1.1.1.1:53", "9.9.9.9:53").forEach { fallback ->
                    args.add("--resolver")
                    args.add(fallback)
                }
            } else {
                // Keep the website/profile resolver first, then fall back when a mobile
                // carrier blocks or drops UDP/53 to that resolver (seen on Halotel).
                val resolvers = linkedSetOf(configuredResolver, "1.1.1.1:53", "9.9.9.9:53")
                resolvers.forEach { resolver ->
                    args.add("--resolver")
                    args.add(resolver)
                }
            }
            args.add("--congestion-control")
            args.add("bbr")
            args.add("--keep-alive-interval")
            args.add("5000")

            val started = ProcessBuilder(args).redirectErrorStream(true).start()
            process = started
            outputThread = Thread({
                try {
                    BufferedReader(InputStreamReader(started.inputStream)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.contains("error", true) || line.contains("fatal", true)) {
                                lastError = line
                                Log.w(TAG, line)
                            } else {
                                Log.i(TAG, line)
                            }
                            onOutput(line)
                        }
                    }
                } catch (e: Exception) {
                    if (process === started) onOutput("output monitor stopped: ${e.message}")
                }
            }, "EtuzaSlipstreamOutput").apply {
                isDaemon = true
                start()
            }

            val deadline = System.currentTimeMillis() + 7000L
            var ready = false
            while (System.currentTimeMillis() < deadline) {
                if (!isRunning()) {
                    val code = try { started.exitValue() } catch (_: Exception) { -1 }
                    throw IllegalStateException(lastError ?: "Slipstream exited during startup (code $code)")
                }
                // The chosen port was free immediately before launch. A failed bind
                // means the child has not opened it yet; never mistake an unrelated
                // process occupying the preferred port for Slipstream readiness.
                ready = try {
                    ServerSocket().use { probe ->
                        probe.reuseAddress = true
                        probe.bind(InetSocketAddress("127.0.0.1", port))
                        false
                    }
                } catch (_: Exception) {
                    true
                }
                if (ready) break
                Thread.sleep(150)
            }
            if (!ready) throw IllegalStateException("Slipstream TCP listener did not become ready on port $port")
            onOutput("Slipstream process and local TCP listener are ready on 127.0.0.1:$port")
            true
        } catch (e: Exception) {
            lastError = e.message ?: e.javaClass.simpleName
            onOutput("Startup failed: $lastError")
            stopClient()
            false
        }
    }

    fun isRunning(): Boolean {
        val current = process ?: return false
        return try {
            current.exitValue()
            false
        } catch (_: IllegalThreadStateException) {
            true
        } catch (_: Exception) {
            false
        }
    }

    fun stopClient() {
        val current = process
        process = null
        try {
            current?.destroy()
            if (current != null) {
                val stopped = try {
                    current.waitFor(1, java.util.concurrent.TimeUnit.SECONDS)
                } catch (_: Exception) {
                    false
                }
                if (!stopped) current.destroyForcibly()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Error stopping Slipstream: ${e.message}")
        }
        outputThread?.interrupt()
        outputThread = null
        boundPort = null
    }
}
