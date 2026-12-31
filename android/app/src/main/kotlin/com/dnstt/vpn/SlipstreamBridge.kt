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
        fun prepareBinary(context: Context): File =
            EngineModuleManager(context).ensureSlipstreamInstalled()
    }

    private val engineModules = EngineModuleManager(context)
    @Volatile private var process: Process? = null
    @Volatile private var outputThread: Thread? = null
    @Volatile private var controlWriter: java.io.OutputStream? = null
    @Volatile private var stopRequested: Boolean = false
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

    private val knownRecursiveResolverHosts = setOf(
        "8.8.8.8", "8.8.4.4",
        "1.1.1.1", "1.0.0.1",
        "9.9.9.9", "149.112.112.112",
        "208.67.222.222", "208.67.220.220"
    )

    private fun normalizeResolverEndpoint(value: String): String? {
        val raw = value.trim().replaceFirst(Regex("^udp://", RegexOption.IGNORE_CASE), "")
        if (raw.isEmpty()) return null
        if (raw.startsWith("[")) {
            val close = raw.indexOf(']')
            if (close <= 1) return null
            val suffix = raw.substring(close + 1)
            if (suffix.isEmpty()) return "$raw:53"
            val port = suffix.removePrefix(":").toIntOrNull()
            return if (suffix.startsWith(":") && port != null && port in 1..65535) raw else null
        }
        val colonCount = raw.count { it == ':' }
        return when (colonCount) {
            0 -> "$raw:53"
            1 -> {
                val port = raw.substringAfterLast(':').toIntOrNull()
                if (port != null && port in 1..65535) raw else null
            }
            else -> "[$raw]:53"
        }
    }

    private fun resolverHost(endpoint: String): String =
        if (endpoint.startsWith("[")) endpoint.substringAfter('[').substringBefore(']').lowercase()
        else endpoint.substringBeforeLast(':').lowercase()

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
        if (stopRequested) {
            lastError = "Slipstream startup was cancelled"
            return false
        }
        val binary = try {
            engineModules.ensureSlipstreamInstalled()
        } catch (error: Exception) {
            lastError = error.message ?: "Slipstream engine module could not be installed"
            onOutput("Engine module unavailable: $lastError")
            return false
        }
        if (!binary.isFile || !binary.canExecute()) {
            lastError = "Slipstream engine module is missing or is not executable"
            return false
        }
        if (process != null) {
            lastError = "Slipstream client is already running"
            return false
        }
        if (domain.isBlank() || dnsServer.isBlank() || preferredPort !in 1024..65535 || keepAliveInterval !in 1..65535 || congestionControl.trim().lowercase() !in setOf("auto", "bbr", "dcubic")) {
            lastError = "Slipstream domain, resolver, valid QUIC settings and local port are required"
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
            val configuredResolver = normalizeResolverEndpoint(dnsServer)
                ?: throw IllegalArgumentException("Invalid Slipstream DNS resolver: $dnsServer")
            // Use the profile resolver first, then the DNS servers supplied by Android's
            // active physical network. Do not inject public DNS addresses that may be
            // blocked by mobile carriers (for example 1.1.1.1/9.9.9.9 on Halotel).
            val resolvers = linkedSetOf(configuredResolver)
            resolverCandidates.forEach { candidate ->
                normalizeResolverEndpoint(candidate)?.let { resolvers.add(it) }
            }

            // Public recursive DNS services must use --resolver. --authoritative is
            // only for a DNS endpoint controlled by the tunnel operator/server owner.
            val configuredHost = resolverHost(configuredResolver)
            val useAuthoritative = authoritative && configuredHost !in knownRecursiveResolverHosts
            if (authoritative && !useAuthoritative) {
                onOutput(
                    "Public recursive DNS $configuredResolver cannot be used as an authoritative path; switching to recursive resolver mode"
                )
            }
            val resolverMode = if (useAuthoritative) "authoritative" else "recursive"
            onOutput("Slipstream DNS mode: $resolverMode; resolver paths: ${resolvers.joinToString()}")

            if (useAuthoritative) {
                args.add("--authoritative")
                args.add(configuredResolver)
            } else {
                args.add("--resolver")
                args.add(configuredResolver)
            }
            // Secondary addresses discovered from Android are always recursive paths.
            resolvers.drop(1).forEach { resolver ->
                args.add("--resolver")
                args.add(resolver)
            }
            // "auto" leaves congestion control to Slipstream: its native
            // per-path defaults are appropriate for recursive vs authoritative DNS.
            val selectedCongestionControl = congestionControl.trim().lowercase()
            if (selectedCongestionControl != "auto") {
                args.add("--congestion-control")
                args.add(selectedCongestionControl)
            }
            args.add("--keep-alive-interval")
            args.add(keepAliveInterval.toString())
            if (gso) {
                // The current upstream CLI accepts --gso, but its docs say the Rust loop
                // does not implement GSO yet. Keep the explicit profile option visible
                // and let the bundled client report its current warning rather than hide it.
                args.add("--gso")
            }

            val congestionLabel = if (selectedCongestionControl == "auto") {
                "auto (native per-path default)"
            } else {
                selectedCongestionControl
            }
            onOutput("Slipstream QUIC options: congestion=$congestionLabel, keep-alive=${keepAliveInterval}ms, authoritative=$useAuthoritative, gso=$gso")
            if (stopRequested || Thread.currentThread().isInterrupted) {
                throw InterruptedException("Slipstream startup cancelled before process launch")
            }
            val started = ProcessBuilder(args).redirectErrorStream(true).start()
            process = started
            controlWriter = started.outputStream
            if (stopRequested || Thread.currentThread().isInterrupted) {
                stopClient()
                throw InterruptedException("Slipstream startup cancelled after process launch")
            }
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
                if (stopRequested || Thread.currentThread().isInterrupted) {
                    throw InterruptedException("Slipstream startup cancelled while waiting for QUIC listener")
                }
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

    @Synchronized
    fun updateKeepAliveInterval(intervalMs: Int): Boolean {
        if (intervalMs !in 0..65535) return false
        val writer = controlWriter ?: return false
        return try {
            writer.write("KEEPALIVE=$intervalMs\n".toByteArray(Charsets.US_ASCII))
            writer.flush()
            true
        } catch (error: Exception) {
            lastError = "Could not update QUIC keep-alive interval: ${error.message}"
            onOutput(lastError!!)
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
        stopRequested = true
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
        try { controlWriter?.close() } catch (_: Exception) {}
        controlWriter = null
        outputThread?.interrupt()
        outputThread = null
        boundPort = null
    }
}
