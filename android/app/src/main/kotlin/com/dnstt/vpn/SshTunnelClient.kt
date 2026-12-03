package com.dnstt.vpn

import android.util.Log
import com.jcraft.jsch.JSch
import com.jcraft.jsch.Session
import com.jcraft.jsch.UserInfo
import com.jcraft.jsch.UIKeyboardInteractive
import com.jcraft.jsch.ChannelDirectTCPIP
import com.jcraft.jsch.ChannelExec
import kotlinx.coroutines.*
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.net.SocketTimeoutException
import java.util.Properties
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * SSH Tunnel Client that creates a local SOCKS5 proxy through SSH dynamic port forwarding.
 *
 * Flow:
 * 1. DNSTT opens a local TCP stream endpoint at 127.0.0.1:2222 for the SSH client
 * 2. This SSH client connects to 127.0.0.1:2222 (the SSH stream carried through DNSTT)
 * 3. Sets up SSH dynamic port forwarding (-D equivalent)
 * 4. Creates local SOCKS5 proxy on specified port (e.g., 1080)
 * 5. User apps connect to 127.0.0.1:1080 for proxied internet access
 */
class SshTunnelClient(
    private val dnsttHost: String = "127.0.0.1",
    private val dnsttPort: Int = 2222,
    private val socksHost: String = "127.0.0.1",
    private val socksPort: Int = 1080,
    private val onLog: (String) -> Unit = {}
) {
    companion object {
        private const val TAG = "SshTunnelClient"
        private const val TUNNEL_CONNECT_TIMEOUT_MS = 60_000
        private const val UDP_RELAY_IDLE_TIMEOUT_MS = 90_000L
        private const val SMART_DNS_CACHE_TTL_MS = 30_000L
        private const val SMART_DNS_CACHE_MAX_ENTRIES = 512
        private const val KEX_ORDER =
            "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group-exchange-sha256,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group14-sha256"

        init {
            // Match SlipNet's Android SSH setup: register BC for X25519 and
            // explicitly advertise modern KEX algorithms supported by OpenSSH.
            try {
                val provider = org.bouncycastle.jce.provider.BouncyCastleProvider()
                if (java.security.Security.getProvider(provider.name) == null) {
                    java.security.Security.addProvider(provider)
                }
            } catch (e: Exception) {
                Log.e(TAG, "BouncyCastle provider registration failed", e)
            }
            JSch.setConfig("CheckKexes", "")
            JSch.setConfig("kex", KEX_ORDER)
        }

    }

    /**
     * Supplies the configured SSH password to keyboard-interactive challenges.
     * The password is deliberately kept byte-for-byte as received: no trim,
     * URL decoding, escaping, or character replacement is performed.
     */
    private class PasswordKeyboardInteractive(
        private val password: String
    ) : UserInfo, UIKeyboardInteractive {
        override fun getPassphrase(): String? = null
        override fun getPassword(): String = password
        override fun promptPassword(message: String?): Boolean = true
        override fun promptPassphrase(message: String?): Boolean = false
        override fun promptYesNo(message: String?): Boolean = false
        override fun showMessage(message: String?) {
            Log.d(TAG, "SSH server message: ${message ?: "(empty)"}")
        }

        override fun promptKeyboardInteractive(
            destination: String?,
            name: String?,
            instruction: String?,
            prompt: Array<out String>?,
            echo: BooleanArray?
        ): Array<String>? {
            val prompts = prompt ?: return null
            Log.i(TAG, "SSH keyboard-interactive challenge from ${destination ?: "server"}; prompts=${prompts.size}")
            return Array(prompts.size) { index ->
                Log.d(TAG, "SSH keyboard-interactive prompt ${index + 1}: ${prompts[index]}")
                password
            }
        }
    }

    private var session: Session? = null
    private var socksServerSocket: ServerSocket? = null
    private var isRunning = AtomicBoolean(false)
    private var socksJob: Job? = null
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private var shareProxyEnabled = false
    private data class SmartDnsCacheEntry(val response: ByteArray, val expiresAt: Long)
    private val smartDnsCache = ConcurrentHashMap<String, SmartDnsCacheEntry>()

    private fun emitAuthLog(message: String) {
        Log.i(TAG, message)
        try { onLog(message) } catch (_: Exception) {}
    }

    var lastError: String? = null
        private set

    private fun readExact(input: InputStream, size: Int): ByteArray? {
        val result = ByteArray(size)
        var offset = 0
        while (offset < size) {
            val count = input.read(result, offset, size - offset)
            if (count < 0) return null
            if (count == 0) continue
            offset += count
        }
        return result
    }

    /**
     * Connect to SSH server through DNSTT tunnel and start SOCKS5 proxy on port 1080.
     *
     * @param username SSH username
     * @param password SSH password (optional if using key)
     * @param privateKey SSH private key in OpenSSH format (optional if using password)
     * @param shareProxy If true, bind to 0.0.0.0 to allow network access; if false, bind to 127.0.0.1
     * @return true if connection successful
     */
    private class PasswordPromptHandler(private val rawPassword: String) : UserInfo, UIKeyboardInteractive {
        override fun getPassphrase(): String? = null
        override fun getPassword(): String = rawPassword
        override fun promptPassphrase(message: String?): Boolean = false
        override fun promptPassword(message: String?): Boolean = true
        override fun promptYesNo(message: String?): Boolean = false
        override fun showMessage(message: String?) {
            Log.d(TAG, "SSH keyboard-interactive message received")
        }

        override fun promptKeyboardInteractive(
            destination: String?,
            name: String?,
            instruction: String?,
            prompt: Array<out String>?,
            echo: BooleanArray?
        ): Array<String>? {
            val prompts = prompt ?: return emptyArray()
            Log.i(TAG, "SSH keyboard-interactive password prompt received (\${prompts.size} prompt(s))")
            return Array(prompts.size) { rawPassword }
        }
    }

    /**
     * Connect through the existing DNSTT local TCP endpoint. Authentication is
     * attempted independently so a rejected method cannot suppress the next one.
     */
    suspend fun connect(
        username: String,
        password: String? = null,
        privateKey: String? = null,
        shareProxy: Boolean = false
    ): Boolean = withContext(Dispatchers.IO) {
        shareProxyEnabled = shareProxy
        try {
            if (isRunning.get()) {
                Log.w(TAG, "SSH tunnel already running")
                return@withContext true
            }

            lastError = null
            Log.i(TAG, "SSH transport target: $dnsttHost:$dnsttPort (DNSTT local endpoint)")
            val jsch = JSch()

            if (!privateKey.isNullOrEmpty()) {
                try {
                    jsch.addIdentity("dnstt_key", privateKey.toByteArray(Charsets.UTF_8), null, null)
                    Log.i(TAG, "SSH private-key identity loaded")
                } catch (e: Exception) {
                    Log.e(TAG, "SSH private-key identity could not be loaded: ${e.message}")
                }
            }

            if (password.isNullOrEmpty() && privateKey.isNullOrEmpty()) {
                lastError = "SSH authentication requires a password or private key"
                Log.e(TAG, lastError!!)
                return@withContext false
            }

            val authAttempts = mutableListOf<String>()
            if (!password.isNullOrEmpty()) {
                authAttempts.add("password")
                authAttempts.add("keyboard-interactive")
            }
            if (!privateKey.isNullOrEmpty()) {
                authAttempts.add("publickey")
            } else {
                emitAuthLog("SSH auth: publickey imerukwa; hakuna SSH private key iliyowekwa (DNSTT server public key si SSH login private key)")
            }

            var connectedSession: Session? = null
            val authErrors = mutableListOf<String>()

            for (method in authAttempts) {
                var attemptSession: Session? = null
                try {
                    emitAuthLog("SSH auth: inajaribu njia $method")
                    attemptSession = jsch.getSession(username, dnsttHost, dnsttPort).apply {
                        if (method == "password" || method == "keyboard-interactive") {
                            setPassword(password!!)
                            setUserInfo(PasswordPromptHandler(password!!))
                        }
                        val config = Properties().apply {
                            put("StrictHostKeyChecking", "no")
                            put("PreferredAuthentications", method)
                            put("compression.s2c", "none")
                            put("compression.c2s", "none")
                        }
                        setConfig(config)
                        timeout = TUNNEL_CONNECT_TIMEOUT_MS
                        setServerAliveInterval(15000)
                        setServerAliveCountMax(3)
                    }
                    attemptSession.connect(TUNNEL_CONNECT_TIMEOUT_MS)
                    if (attemptSession.isConnected) {
                        connectedSession = attemptSession
                        emitAuthLog("SSH auth: imefanikiwa kwa njia $method")
                        break
                    }
                    throw IOException("SSH session did not reach connected state")
                } catch (e: Exception) {
                    val reason = e.message ?: e.javaClass.simpleName
                    authErrors.add("$method: $reason")
                    emitAuthLog("SSH auth: $method imeshindwa: $reason")
                    try { attemptSession?.disconnect() } catch (_: Exception) {}
                }
            }

            if (connectedSession == null) {
                lastError = if (authErrors.isEmpty()) {
                    "SSH authentication failed: no usable authentication method"
                } else {
                    "SSH authentication failed; " + authErrors.joinToString(" | ")
                }
                Log.e(TAG, lastError!!)
                return@withContext false
            }

            session = connectedSession
            isRunning.set(true)
            startSocksProxy(socksPort)
            Log.i(TAG, "SSH tunnel connected; SOCKS5 proxy listening on $socksHost:$socksPort")
            true
        } catch (e: Exception) {
            lastError = e.message ?: "Unknown SSH error"
            Log.e(TAG, "SSH tunnel setup failed: $lastError", e)
            disconnect()
            false
        }
    }

    /**
     * Start local SOCKS5 proxy server that forwards through SSH.
     */
    private fun startSocksProxy(port: Int) {
        // Bind to 0.0.0.0 if sharing is enabled, otherwise bind to localhost only
        val bindAddress = if (shareProxyEnabled) {
            InetSocketAddress(InetAddress.getByName("0.0.0.0"), port)
        } else {
            InetSocketAddress(InetAddress.getByName(socksHost), port)
        }

        socksServerSocket = ServerSocket().apply {
            reuseAddress = true
            bind(bindAddress)
        }

        Log.i(TAG, "SOCKS5 proxy binding to ${bindAddress.address.hostAddress}:$port (sharing: $shareProxyEnabled)")

        socksJob = scope.launch {
            Log.i(TAG, "SOCKS5 proxy listening on port $port")

            while (isActive && isRunning.get()) {
                try {
                    val clientSocket = socksServerSocket?.accept() ?: break

                    launch {
                        handleSocksClient(clientSocket)
                    }
                } catch (e: IOException) {
                    if (isRunning.get()) {
                        Log.e(TAG, "Error accepting SOCKS connection: ${e.message}")
                    }
                    break
                }
            }
        }
    }

    /**
     * Handle SOCKS5 client connection.
     */
    private suspend fun handleSocksClient(clientSocket: Socket) = withContext(Dispatchers.IO) {
        try {
            val input = clientSocket.getInputStream()
            val output = clientSocket.getOutputStream()

            // Read the complete SOCKS5 greeting; TCP reads may return partial data.
            val greetingHeader = readExact(input, 2)
            if (greetingHeader == null || greetingHeader[0] != 0x05.toByte()) {
                Log.w(TAG, "Invalid SOCKS5 greeting")
                clientSocket.close()
                return@withContext
            }
            val methodCount = greetingHeader[1].toInt() and 0xFF
            if (methodCount == 0 || readExact(input, methodCount) == null) {
                Log.w(TAG, "Invalid SOCKS5 authentication methods")
                clientSocket.close()
                return@withContext
            }

            // This local proxy supports no-authentication only.
            output.write(byteArrayOf(0x05, 0x00))
            output.flush()

            // CONNECT (0x01) handles TCP flows; private command 0x05 carries DNS UDP frames over SSH.
            val requestHeader = readExact(input, 4)
            if (requestHeader == null || requestHeader[0] != 0x05.toByte()) {
                Log.w(TAG, "Invalid SOCKS5 request header")
                clientSocket.close()
                return@withContext
            }
            val command = requestHeader[1].toInt() and 0xFF
            if (command != 0x01 && command != 0x03 && command != 0x05) {
                Log.w(TAG, "Unsupported SOCKS5 command: $command")
                sendSocksError(output, 0x07)
                clientSocket.close()
                return@withContext
            }

            val (host, port) = when (requestHeader[3].toInt() and 0xFF) {
                0x01 -> {
                    val addressAndPort = readExact(input, 6)
                        ?: throw IOException("Incomplete SOCKS5 IPv4 destination")
                    val addr = addressAndPort.take(4).joinToString(".") { (it.toInt() and 0xFF).toString() }
                    val p = ((addressAndPort[4].toInt() and 0xFF) shl 8) or
                        (addressAndPort[5].toInt() and 0xFF)
                    Pair(addr, p)
                }
                0x03 -> {
                    val length = input.read()
                    if (length <= 0) throw IOException("Invalid SOCKS5 domain length")
                    val addressAndPort = readExact(input, length + 2)
                        ?: throw IOException("Incomplete SOCKS5 domain destination")
                    val domain = String(addressAndPort, 0, length, Charsets.UTF_8)
                    val p = ((addressAndPort[length].toInt() and 0xFF) shl 8) or
                        (addressAndPort[length + 1].toInt() and 0xFF)
                    Pair(domain, p)
                }
                0x04 -> {
                    val addressAndPort = readExact(input, 18)
                        ?: throw IOException("Incomplete SOCKS5 IPv6 destination")
                    val addr = InetAddress.getByAddress(addressAndPort.copyOfRange(0, 16)).hostAddress
                    val p = ((addressAndPort[16].toInt() and 0xFF) shl 8) or
                        (addressAndPort[17].toInt() and 0xFF)
                    Pair(addr, p)
                }
                else -> {
                    Log.w(TAG, "Unknown SOCKS5 address type")
                    sendSocksError(output, 0x08)
                    clientSocket.close()
                    return@withContext
                }
            }

            if (command == 0x03) {
                Log.i(TAG, "SOCKS5 UDP ASSOCIATE requested by " + clientSocket.inetAddress.hostAddress)
                handleSocksUdpAssociate(clientSocket, input, output)
                clientSocket.close()
                return@withContext
            }

            if (command == 0x05) {
                Log.d(TAG, "SOCKS5 FWD_UDP stream requested (initial target $host:$port)")
                handleFwdUdp(input, output)
                clientSocket.close()
                return@withContext
            }

            // Match the DNSTT+SSH behavior used by SlipNet: the SSH server may
            // not have IPv6 egress, so fail IPv6 CONNECT quickly and let clients
            // retry with the IPv4 A record. IPv6 DNS AAAA is answered with NODATA below.
            if ((requestHeader[3].toInt() and 0xFF) == 0x04) {
                Log.d(TAG, "Rejecting IPv6 CONNECT to $host:$port; IPv4 fallback is preferred")
                sendSocksError(output, 0x04)
                clientSocket.close()
                return@withContext
            }

            Log.d(TAG, "SOCKS5 CONNECT request to $host:$port")

            // Create SSH direct-tcpip channel to forward the connection
            try {
                val channel = session?.openChannel("direct-tcpip") as? ChannelDirectTCPIP
                if (channel == null) {
                    Log.e(TAG, "Failed to open SSH channel")
                    sendSocksError(output, 0x01)
                    clientSocket.close()
                    return@withContext
                }

                channel.setHost(host)
                channel.setPort(port)
                channel.connect(10000)

                // Send success response
                output.write(byteArrayOf(
                    0x05, 0x00, 0x00, 0x01,
                    0x00, 0x00, 0x00, 0x00, // Bind address (0.0.0.0)
                    0x00, 0x00 // Bind port (0)
                ))
                output.flush()

                // Bidirectional forwarding
                val sshInput = channel.inputStream
                val sshOutput = channel.outputStream

                val job1 = scope.launch {
                    try {
                        val buffer = ByteArray(8192)
                        while (isActive) {
                            val read = input.read(buffer)
                            if (read <= 0) break
                            sshOutput.write(buffer, 0, read)
                            sshOutput.flush()
                        }
                    } catch (e: Exception) {
                        // Connection closed
                    }
                }

                val job2 = scope.launch {
                    try {
                        val buffer = ByteArray(8192)
                        while (isActive) {
                            val read = sshInput.read(buffer)
                            if (read <= 0) break
                            output.write(buffer, 0, read)
                            output.flush()
                        }
                    } catch (e: Exception) {
                        // Connection closed
                    }
                }

                // Wait for either direction to complete
                job1.join()
                job2.cancel()

                channel.disconnect()
            } catch (e: Exception) {
                Log.e(TAG, "Failed to forward to $host:$port: ${e.message}")
                sendSocksError(output, 0x01)
            }

            clientSocket.close()
        } catch (e: Exception) {
            Log.e(TAG, "SOCKS client error: ${e.message}")
            try { clientSocket.close() } catch (_: Exception) {}
        }
    }


    private data class SocksUdpTarget(
        val host: String,
        val port: Int,
        val payload: ByteArray
    )

    /**
     * RFC 1928 UDP ASSOCIATE endpoint. UDP datagrams are received on a local
     * UDP relay socket; each destination gets a persistent SSH exec channel
     * running a small Python 3 UDP socket relay on the SSH server.
     */
    private fun handleSocksUdpAssociate(
        clientSocket: Socket,
        input: InputStream,
        output: java.io.OutputStream
    ) {
        val loopback = InetAddress.getByName("127.0.0.1")
        val relaySocket = DatagramSocket(null)
        relaySocket.reuseAddress = true
        relaySocket.bind(InetSocketAddress(loopback, 0))
        val boundPort = relaySocket.localPort

        output.write(byteArrayOf(
            0x05, 0x00, 0x00, 0x01,
            127.toByte(), 0, 0, 1,
            ((boundPort shr 8) and 0xFF).toByte(),
            (boundPort and 0xFF).toByte()
        ))
        output.flush()

        val associationRunning = AtomicBoolean(true)
        val clientUdpEndpoint = AtomicReference<InetSocketAddress?>(null)
        val udpFlows = ConcurrentHashMap<String, SshUdpFlow>()

        val receiver = Thread({
            val buffer = ByteArray(65535)
            while (associationRunning.get()) {
                try {
                    val packet = DatagramPacket(buffer, buffer.size)
                    relaySocket.receive(packet)
                    if (packet.address != clientSocket.inetAddress) {
                        Log.w(TAG, "Ignoring SOCKS5 UDP datagram from an unexpected address")
                        continue
                    }

                    val target = parseSocksUdpRequest(packet.data, packet.offset, packet.length)
                        ?: continue
                    val endpoint = InetSocketAddress(packet.address, packet.port)
                    clientUdpEndpoint.set(endpoint)

                    // Preserve DNS/UDP as the first choice. The profile's DNS transport
                    // dropdown selects the DNSTT carrier; this SOCKS UDP relay handles
                    // application DNS packets. SSH DNS-over-TCP is only a fallback if
                    // the UDP relay cannot be opened, never a forced replacement.
                    if (target.port == 53 && isAaaaDnsQuery(target.payload)) {
                        val answer = buildAaaaNoDataResponse(target.payload)
                        val frame = buildSocksUdpResponse(target.host, target.port, answer)
                        relaySocket.send(DatagramPacket(frame, frame.size, endpoint))
                        continue
                    }

                    val key = "${target.host}:${target.port}"
                    val flow = try {
                        udpFlows.computeIfAbsent(key) {
                            createSshUdpFlowWithRetry(target.host, target.port) { response ->
                                val clientEndpoint = clientUdpEndpoint.get()
                                if (clientEndpoint != null && associationRunning.get()) {
                                    val frame = buildSocksUdpResponse(target.host, target.port, response)
                                    try {
                                        relaySocket.send(DatagramPacket(frame, frame.size, clientEndpoint))
                                    } catch (e: Exception) {
                                        if (associationRunning.get()) {
                                            Log.w(TAG, "Could not return UDP response to SOCKS client: ${e.message}")
                                        }
                                    }
                                }
                            }
                        }
                    } catch (e: Exception) {
                        // Keep DNS working through the previously supported
                        // SSH DNS-over-TCP path if the server has no Python 3
                        // executable or denies SSH exec channels.
                        if (target.port == 53) {
                            val dnsResponse = try {
                                forwardDnsOverSsh(target.host, target.payload)
                            } catch (dnsError: Exception) {
                                emitAuthLog("DNS fallback failed: ${dnsError.message}")
                                null
                            }
                            if (dnsResponse != null) {
                                val endpoint = clientUdpEndpoint.get()
                                if (endpoint != null) {
                                    val frame = buildSocksUdpResponse(target.host, 53, dnsResponse)
                                    relaySocket.send(DatagramPacket(frame, frame.size, endpoint))
                                    emitAuthLog("DNS fallback: SSH DNS-over-TCP is active")
                                    continue
                                }
                            }
                        }
                        emitAuthLog(
                            "UDP relay failed for ${target.host}:${target.port}: " +
                                "${e.message ?: e.javaClass.simpleName}; non-DNS UDP relay requires Python 3 and SSH exec access"
                        )
                        continue
                    }

                    try {
                        flow.send(target.payload)
                    } catch (e: Exception) {
                        emitAuthLog("UDP send failed for ${target.host}:${target.port}: ${e.message}")
                        udpFlows.remove(key, flow)
                        flow.close()
                    }
                } catch (e: SocketException) {
                    if (associationRunning.get()) {
                        Log.e(TAG, "SOCKS5 UDP relay socket error: ${e.message}", e)
                    }
                    break
                } catch (e: Exception) {
                    if (associationRunning.get()) {
                        Log.e(TAG, "SOCKS5 UDP receive error: ${e.message}", e)
                    }
                }
            }
        }, "SshTunnel-UDP-Relay").apply {
            isDaemon = true
            start()
        }

        clientSocket.soTimeout = 1000
        var lastCleanup = System.currentTimeMillis()
        try {
            // RFC 1928 keeps the TCP control socket open for the UDP association.
            while (isRunning.get() && session?.isConnected == true && !clientSocket.isClosed) {
                try {
                    val unexpected = input.read()
                    if (unexpected < 0) break
                    Log.w(TAG, "Unexpected bytes on SOCKS5 UDP control connection")
                    break
                } catch (_: SocketTimeoutException) {
                    val now = System.currentTimeMillis()
                    if (now - lastCleanup >= 10_000) {
                        lastCleanup = now
                        val expired = udpFlows.entries
                            .filter { now - it.value.lastActivityMs > UDP_RELAY_IDLE_TIMEOUT_MS }
                        for (entry in expired) {
                            if (udpFlows.remove(entry.key, entry.value)) {
                                entry.value.close()
                            }
                        }
                    }
                }
            }
        } finally {
            associationRunning.set(false)
            try { relaySocket.close() } catch (_: Exception) {}
            udpFlows.values.forEach { it.close() }
            udpFlows.clear()
            try { receiver.join(500) } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        Log.i(TAG, "SOCKS5 UDP ASSOCIATE closed; relay sessions released")
    }

    private fun parseSocksUdpRequest(
        data: ByteArray,
        offset: Int,
        length: Int
    ): SocksUdpTarget? {
        val end = offset + length
        if (length < 7 || end > data.size) return null
        if (data[offset] != 0.toByte() || data[offset + 1] != 0.toByte()) return null
        if (data[offset + 2] != 0.toByte()) {
            Log.w(TAG, "SOCKS5 UDP FRAG is non-zero; fragmented SOCKS datagram ignored")
            return null
        }

        var cursor = offset + 4
        val host = when (data[offset + 3].toInt() and 0xFF) {
            0x01 -> {
                if (cursor + 4 > end) return null
                val value = InetAddress.getByAddress(data.copyOfRange(cursor, cursor + 4)).hostAddress
                cursor += 4
                value
            }
            0x03 -> {
                if (cursor >= end) return null
                val size = data[cursor].toInt() and 0xFF
                cursor++
                if (size == 0 || cursor + size > end) return null
                val value = String(data, cursor, size, Charsets.UTF_8)
                cursor += size
                value
            }
            0x04 -> {
                if (cursor + 16 > end) return null
                val value = InetAddress.getByAddress(data.copyOfRange(cursor, cursor + 16)).hostAddress
                cursor += 16
                value
            }
            else -> return null
        }

        if (cursor + 2 > end) return null
        val port = ((data[cursor].toInt() and 0xFF) shl 8) or
            (data[cursor + 1].toInt() and 0xFF)
        cursor += 2
        if (port !in 1..65535) return null
        return SocksUdpTarget(host, port, data.copyOfRange(cursor, end))
    }

    private fun buildSocksUdpResponse(host: String, port: Int, payload: ByteArray): ByteArray {
        val frame = ByteArrayOutputStream(22 + payload.size)
        frame.write(0)
        frame.write(0)
        frame.write(0)

        val address = try {
            if (host.contains(":") || host.matches(Regex("[0-9.]+"))) {
                InetAddress.getByName(host)
            } else {
                null
            }
        } catch (_: Exception) {
            null
        }

        if (address != null && address.address.size == 4) {
            frame.write(0x01)
            frame.write(address.address)
        } else if (address != null && address.address.size == 16) {
            frame.write(0x04)
            frame.write(address.address)
        } else {
            val name = host.toByteArray(Charsets.UTF_8)
            if (name.isEmpty() || name.size > 255) throw IOException("Invalid UDP response domain")
            frame.write(0x03)
            frame.write(name.size)
            frame.write(name)
        }

        frame.write((port shr 8) and 0xFF)
        frame.write(port and 0xFF)
        frame.write(payload)
        return frame.toByteArray()
    }

    /**
     * Retry transient SSH exec/channel-open failures with bounded backoff.
     * A permanently unavailable Python/SSH-exec feature still fails clearly.
     */
    private fun createSshUdpFlowWithRetry(
        host: String,
        port: Int,
        onDatagram: (ByteArray) -> Unit
    ): SshUdpFlow {
        var lastError: Exception? = null
        for (attempt in 1..3) {
            try {
                val flow = SshUdpFlow(host, port, onDatagram)
                if (attempt > 1) emitAuthLog("Smart SSH Channel Recovery: UDP channel reopened for $host:$port (attempt $attempt)")
                return flow
            } catch (e: Exception) {
                lastError = e
                emitAuthLog("Smart SSH Channel Recovery: opening $host:$port failed ($attempt/3): ${e.message}")
                if (attempt < 3) {
                    try { Thread.sleep(250L * attempt) } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        throw IOException("SSH UDP channel recovery interrupted", e)
                    }
                }
            }
        }
        throw IOException("Smart SSH Channel Recovery exhausted retries for $host:$port: ${lastError?.message}", lastError)
    }

    /**
     * One persistent UDP socket on the SSH server, transported over a full
     * duplex SSH exec channel. Two-byte length framing preserves datagram
     * boundaries while allowing arbitrary UDP ports and payloads.
     */
    private inner class SshUdpFlow(
        host: String,
        port: Int,
        private val onDatagram: (ByteArray) -> Unit
    ) {
        private val channel: ChannelExec
        private val channelInput: InputStream
        private val channelOutput: java.io.OutputStream
        private val writeLock = Any()

        @Volatile
        var lastActivityMs: Long = System.currentTimeMillis()
            private set

        init {
            val activeSession = session
                ?: throw IOException("SSH session is unavailable for UDP forwarding")
            if (!activeSession.isConnected) throw IOException("SSH session is not connected")

            val script = """
import base64
import socket
import struct
import sys
import threading

host = base64.b64decode(sys.argv[1]).decode("utf-8")
port = int(sys.argv[2])
info = socket.getaddrinfo(host, port, type=socket.SOCK_DGRAM)[0]
sock = socket.socket(info[0], socket.SOCK_DGRAM)
sock.connect(info[4])
write_lock = threading.Lock()

def read_exact(stream, size):
    parts = []
    remaining = size
    while remaining:
        part = stream.read(remaining)
        if not part:
            return None
        parts.append(part)
        remaining -= len(part)
    return b"".join(parts)

def receive_loop():
    while True:
        data = sock.recv(65535)
        with write_lock:
            sys.stdout.buffer.write(struct.pack("!H", len(data)) + data)
            sys.stdout.buffer.flush()

threading.Thread(target=receive_loop, daemon=True).start()
while True:
    header = read_exact(sys.stdin.buffer, 2)
    if header is None:
        break
    size = struct.unpack("!H", header)[0]
    payload = read_exact(sys.stdin.buffer, size)
    if payload is None:
        break
    sock.send(payload)
sock.close()
""".trimIndent()

            val scriptHex = script.toByteArray(Charsets.UTF_8)
                .joinToString("") { byte -> "%02x".format(byte.toInt() and 0xFF) }
            val hostBase64 = android.util.Base64.encodeToString(
                host.toByteArray(Charsets.UTF_8),
                android.util.Base64.NO_WRAP
            )
            val command = "python3 -u -c \"exec(bytes.fromhex('$scriptHex').decode())\" '$hostBase64' $port"

            val execChannel = activeSession.openChannel("exec") as? ChannelExec
                ?: throw IOException("Could not open SSH exec channel for UDP")
            execChannel.setCommand(command)
            channelInput = execChannel.inputStream
            channelOutput = execChannel.outputStream
            channel = execChannel
            execChannel.connect(10_000)
            Thread.sleep(100)
            if (execChannel.isClosed) {
                val status = try { execChannel.exitStatus } catch (_: Exception) { -1 }
                throw IOException(
                    "Remote UDP relay exited (status $status); install Python 3 and allow SSH exec commands"
                )
            }

            Thread({
                readLoop()
            }, "SshUdpFlow-$port").apply {
                isDaemon = true
                start()
            }
            emitAuthLog("UDP relay channel ready: $host:$port")
        }

        fun send(payload: ByteArray) {
            if (payload.size > 65507) throw IOException("UDP payload is too large")
            if (channel.isClosed) throw IOException("Remote UDP relay channel is closed")
            val header = byteArrayOf(
                ((payload.size shr 8) and 0xFF).toByte(),
                (payload.size and 0xFF).toByte()
            )
            synchronized(writeLock) {
                channelOutput.write(header)
                channelOutput.write(payload)
                channelOutput.flush()
            }
            lastActivityMs = System.currentTimeMillis()
        }

        private fun readLoop() {
            try {
                while (!channel.isClosed) {
                    val header = readExact(channelInput, 2) ?: break
                    val size = ((header[0].toInt() and 0xFF) shl 8) or
                        (header[1].toInt() and 0xFF)
                    if (size > 65507) throw IOException("Invalid remote UDP response length: $size")
                    val payload = readExact(channelInput, size)
                        ?: throw IOException("Incomplete remote UDP response")
                    lastActivityMs = System.currentTimeMillis()
                    onDatagram(payload)
                }
                if (isRunning.get()) {
                    emitAuthLog("UDP relay channel closed; check remote Python 3/SSH exec support")
                }
            } catch (e: Exception) {
                if (isRunning.get()) emitAuthLog("UDP relay read failed: " + e.message)
            }
        }

        fun close() {
            try { channel.disconnect() } catch (_: Exception) {}
        }
    }

    /**
     * Handles the private SOCKS5 FWD_UDP command used by the Android packet forwarder.
     * DNS datagrams are transported as length-prefixed DNS-over-TCP messages through
     * SSH direct-tcpip to resolver:53. Other UDP is not relayed by this DNS-only bridge.
     */
    private fun handleFwdUdp(input: java.io.InputStream, output: java.io.OutputStream) {
        output.write(byteArrayOf(
            0x05, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ))
        output.flush()

        while (isRunning.get() && session?.isConnected == true) {
            val frameHeader = readExact(input, 3) ?: break
            val dataLength = ((frameHeader[0].toInt() and 0xFF) shl 8) or
                (frameHeader[1].toInt() and 0xFF)
            val fullHeaderLength = frameHeader[2].toInt() and 0xFF
            val addressLength = fullHeaderLength - 3
            if (dataLength <= 0 || dataLength > 65507 || addressLength <= 0 || addressLength > 259) {
                Log.w(TAG, "Invalid FWD_UDP frame: data=$dataLength address=$addressLength")
                break
            }

            val addressBytes = readExact(input, addressLength) ?: break
            val payload = readExact(input, dataLength) ?: break
            val destination = parseFwdUdpAddress(addressBytes) ?: continue
            val (host, port) = destination

            if (port != 53) {
                Log.d(TAG, "Closing unsupported non-DNS UDP session over SSH: $host:$port")
                break
            }

            val response = if (isAaaaDnsQuery(payload)) {
                Log.d(TAG, "Answering DNS AAAA locally with NODATA")
                buildAaaaNoDataResponse(payload)
            } else {
                getSmartDnsCachedResponse(host, payload) ?: try {
                    forwardDnsOverSsh(host, payload).also { answer ->
                        if (answer != null) putSmartDnsCachedResponse(host, payload, answer)
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "DNS-over-SSH request failed for $host:53: ${e.message}")
                    null
                }
            } ?: continue

            if (response.isEmpty() || response.size > 65507) continue
            val responseHeader = byteArrayOf(
                ((response.size shr 8) and 0xFF).toByte(),
                (response.size and 0xFF).toByte(),
                (3 + addressBytes.size).toByte()
            )
            synchronized(output) {
                output.write(responseHeader)
                output.write(addressBytes)
                output.write(response)
                output.flush()
            }
        }
        Log.d(TAG, "FWD_UDP stream ended")
    }


    /**
     * Short-lived positive DNS cache for repeated app lookups. The transaction ID
     * is excluded from the key and restored on each hit, as required by DNS.
     * Negative answers and malformed packets are never cached.
     */
    private fun smartDnsCacheKey(host: String, query: ByteArray): String {
        if (query.size < 12) return ""
        val keyBytes = query.copyOfRange(2, query.size)
        val hex = StringBuilder(keyBytes.size * 2)
        for (byte in keyBytes) hex.append(String.format("%02x", byte.toInt() and 0xFF))
        return host.lowercase() + ":" + hex.toString()
    }

    private fun getSmartDnsCachedResponse(host: String, query: ByteArray): ByteArray? {
        val key = smartDnsCacheKey(host, query)
        if (key.isEmpty()) return null
        val entry = smartDnsCache[key] ?: return null
        if (System.currentTimeMillis() >= entry.expiresAt) {
            smartDnsCache.remove(key, entry)
            return null
        }
        if (entry.response.size < 12) {
            smartDnsCache.remove(key, entry)
            return null
        }
        return entry.response.copyOf().also {
            it[0] = query[0]
            it[1] = query[1]
        }
    }

    private fun putSmartDnsCachedResponse(host: String, query: ByteArray, response: ByteArray) {
        if (query.size < 12 || response.size < 12) return
        val flags = ((response[2].toInt() and 0xFF) shl 8) or (response[3].toInt() and 0xFF)
        val rcode = flags and 0x000F
        val answerCount = ((response[6].toInt() and 0xFF) shl 8) or (response[7].toInt() and 0xFF)
        if ((flags and 0x8000) == 0 || rcode != 0 || answerCount == 0) return
        val key = smartDnsCacheKey(host, query)
        if (key.isEmpty()) return
        if (smartDnsCache.size >= SMART_DNS_CACHE_MAX_ENTRIES) {
            val now = System.currentTimeMillis()
            smartDnsCache.entries.removeIf { it.value.expiresAt <= now }
            if (smartDnsCache.size >= SMART_DNS_CACHE_MAX_ENTRIES) {
                val oldest = smartDnsCache.entries.minByOrNull { it.value.expiresAt }
                if (oldest != null) smartDnsCache.remove(oldest.key, oldest.value)
            }
        }
        smartDnsCache[key] = SmartDnsCacheEntry(
            response.copyOf(),
            System.currentTimeMillis() + SMART_DNS_CACHE_TTL_MS,
        )
    }

    /**
     * Return true for a single-question DNS AAAA query. This avoids returning
     * unusable IPv6 answers when the SSH egress server has no IPv6 connectivity.
     */
    private fun isAaaaDnsQuery(packet: ByteArray): Boolean {
        if (packet.size < 17) return false
        val questionCount = ((packet[4].toInt() and 0xFF) shl 8) or
            (packet[5].toInt() and 0xFF)
        if (questionCount != 1) return false

        var offset = 12
        while (offset < packet.size) {
            val labelLength = packet[offset].toInt() and 0xFF
            offset++
            if (labelLength == 0) break
            if ((labelLength and 0xC0) != 0 || labelLength > 63 ||
                offset + labelLength > packet.size) return false
            offset += labelLength
        }
        if (offset + 4 > packet.size) return false
        val qtype = ((packet[offset].toInt() and 0xFF) shl 8) or
            (packet[offset + 1].toInt() and 0xFF)
        val qclass = ((packet[offset + 2].toInt() and 0xFF) shl 8) or
            (packet[offset + 3].toInt() and 0xFF)
        return qtype == 28 && qclass == 1
    }

    /** Build a valid successful DNS response with no AAAA answers. */
    private fun buildAaaaNoDataResponse(query: ByteArray): ByteArray {
        val response = query.copyOf()
        val flags = ((query[2].toInt() and 0xFF) shl 8) or
            (query[3].toInt() and 0xFF)
        val responseFlags = flags or 0x8080 // QR=1, RA=1; preserve RD and opcode bits.
        response[2] = ((responseFlags shr 8) and 0xFF).toByte()
        response[3] = (responseFlags and 0xFF).toByte()
        response[6] = 0
        response[7] = 0
        response[8] = 0
        response[9] = 0
        response[10] = 0
        response[11] = 0
        return response
    }

    /** SOCKS5 address bytes: ATYP + address + two-byte port. */
    private fun parseFwdUdpAddress(bytes: ByteArray): Pair<String, Int>? {
        if (bytes.isEmpty()) return null
        return try {
            when (bytes[0].toInt() and 0xFF) {
                0x01 -> {
                    if (bytes.size < 7) return null
                    val host = bytes.copyOfRange(1, 5).joinToString(".") {
                        (it.toInt() and 0xFF).toString()
                    }
                    val port = ((bytes[5].toInt() and 0xFF) shl 8) or
                        (bytes[6].toInt() and 0xFF)
                    Pair(host, port)
                }
                0x03 -> {
                    if (bytes.size < 4) return null
                    val length = bytes[1].toInt() and 0xFF
                    if (bytes.size < 2 + length + 2) return null
                    val host = String(bytes, 2, length, Charsets.UTF_8)
                    val port = ((bytes[2 + length].toInt() and 0xFF) shl 8) or
                        (bytes[3 + length].toInt() and 0xFF)
                    Pair(host, port)
                }
                0x04 -> {
                    if (bytes.size < 19) return null
                    val host = InetAddress.getByAddress(bytes.copyOfRange(1, 17)).hostAddress
                    val port = ((bytes[17].toInt() and 0xFF) shl 8) or
                        (bytes[18].toInt() and 0xFF)
                    Pair(host, port)
                }
                else -> null
            }
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Carry a DNS packet over SSH direct-tcpip using DNS-over-TCP framing.
     * Try the requested resolver first, then common loopback resolver addresses
     * on the SSH server. Many VPS providers block outbound TCP/53 while their
     * own local resolver remains reachable.
     */
    private fun forwardDnsOverSsh(host: String, payload: ByteArray): ByteArray {
        val activeSession = session
        if (activeSession == null || !activeSession.isConnected) {
            throw IOException("SSH session is not connected")
        }
        if (payload.size !in 12..65535) throw IOException("Invalid DNS query size")

        val candidates = linkedSetOf(host, "127.0.0.53", "127.0.0.1")
        var lastError: Exception? = null
        for (resolver in candidates) {
            var channel: ChannelDirectTCPIP? = null
            try {
                channel = activeSession.openChannel("direct-tcpip") as? ChannelDirectTCPIP
                    ?: throw IOException("Could not create SSH DNS channel")
                channel.setHost(resolver)
                channel.setPort(53)
                channel.connect(6000)
                if (channel.isClosed || !channel.isConnected) {
                    throw IOException("SSH DNS channel closed while connecting to $resolver:53")
                }

                val channelInput = channel.inputStream
                val channelOutput = channel.outputStream
                channelOutput.write(byteArrayOf(
                    ((payload.size shr 8) and 0xFF).toByte(),
                    (payload.size and 0xFF).toByte()
                ))
                channelOutput.write(payload)
                channelOutput.flush()

                val responseLengthBytes = readExact(channelInput, 2)
                    ?: throw IOException("Resolver $resolver:53 closed without a DNS TCP length")
                val responseLength = ((responseLengthBytes[0].toInt() and 0xFF) shl 8) or
                    (responseLengthBytes[1].toInt() and 0xFF)
                if (responseLength !in 12..65535) {
                    throw IOException("Resolver $resolver returned invalid DNS TCP length: $responseLength")
                }
                val response = readExact(channelInput, responseLength)
                    ?: throw IOException("Resolver $resolver returned an incomplete DNS TCP response")
                if (response.size < 12) throw IOException("Resolver $resolver returned a short DNS response")
                if (resolver != host) emitAuthLog("DNS resolver fallback succeeded via SSH server $resolver:53")
                return response
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "SSH DNS resolver $resolver:53 failed: ${e.message}")
            } finally {
                try { channel?.disconnect() } catch (_: Exception) {}
            }
        }
        throw IOException("All SSH DNS-over-TCP resolvers failed: ${lastError?.message ?: "unknown error"}", lastError)
    }

    private fun sendSocksError(output: java.io.OutputStream, errorCode: Int) {
        try {
            output.write(byteArrayOf(
                0x05, errorCode.toByte(), 0x00, 0x01,
                0x00, 0x00, 0x00, 0x00,
                0x00, 0x00
            ))
            output.flush()
        } catch (_: Exception) {}
    }

    /**
     * Disconnect SSH session and stop SOCKS5 proxy.
     */
    fun disconnect() {
        Log.i(TAG, "Disconnecting SSH tunnel")
        isRunning.set(false)

        socksJob?.cancel()
        socksJob = null

        try {
            socksServerSocket?.close()
        } catch (e: Exception) {
            Log.e(TAG, "Error closing SOCKS server: ${e.message}")
        }
        socksServerSocket = null

        try {
            session?.disconnect()
        } catch (e: Exception) {
            Log.e(TAG, "Error disconnecting SSH: ${e.message}")
        }
        session = null

        Log.i(TAG, "SSH tunnel disconnected")
    }

    /**
     * Check if SSH tunnel is connected.
     */
    fun isConnected(): Boolean {
        return isRunning.get() && session?.isConnected == true
    }

    /**
     * Clean up resources.
     */
    fun cleanup() {
        disconnect()
        scope.cancel()
    }
}
