package com.dnstt.vpn

import android.util.Log
import com.jcraft.jsch.JSch
import com.jcraft.jsch.Session
import com.jcraft.jsch.ChannelDirectTCPIP
import kotlinx.coroutines.*
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.Properties
import java.util.concurrent.atomic.AtomicBoolean

/**
 * SSH Tunnel Client that creates a local SOCKS5 proxy through SSH dynamic port forwarding.
 *
 * Flow:
 * 1. DNSTT creates TCP tunnel to SSH server (127.0.0.1:7000 -> SSH server port 22)
 * 2. This SSH client connects to 127.0.0.1:7000 (which is the SSH server through DNSTT)
 * 3. Sets up SSH dynamic port forwarding (-D equivalent)
 * 4. Creates local SOCKS5 proxy on specified port (e.g., 1080)
 * 5. User apps connect to 127.0.0.1:1080 for proxied internet access
 */
class SshTunnelClient {
    companion object {
        private const val TAG = "SshTunnelClient"

        // DNSTT tunnel endpoint - SSH server is accessible through this internal port
        private const val DNSTT_TUNNEL_HOST = "127.0.0.1"
        private const val DNSTT_TUNNEL_PORT = 7001

        // SOCKS5 proxy output port (same as other modes)
        private const val SOCKS5_PROXY_PORT = 7000
    }

    private var session: Session? = null
    private var socksServerSocket: ServerSocket? = null
    private var isRunning = AtomicBoolean(false)
    private var socksJob: Job? = null
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private var shareProxyEnabled = false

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
            Log.i(TAG, "Connecting SSH through DNSTT tunnel at $DNSTT_TUNNEL_HOST:$DNSTT_TUNNEL_PORT")

            val jsch = JSch()

            // Add private key if provided
            if (!privateKey.isNullOrEmpty()) {
                try {
                    jsch.addIdentity("dnstt_key", privateKey.toByteArray(), null, null)
                    Log.d(TAG, "Added SSH private key")
                } catch (e: Exception) {
                    Log.e(TAG, "Failed to add private key: ${e.message}")
                }
            }

            // Create session connecting THROUGH the DNSTT tunnel
            // The DNSTT tunnel (127.0.0.1:7000) forwards to the SSH server
            session = jsch.getSession(username, DNSTT_TUNNEL_HOST, DNSTT_TUNNEL_PORT).apply {
                // Set password if provided
                if (!password.isNullOrEmpty()) {
                    setPassword(password)
                }

                // Configure session
                val config = Properties().apply {
                    put("StrictHostKeyChecking", "no")
                    put("PreferredAuthentications", "publickey,password,keyboard-interactive")
                    put("compression.s2c", "none")
                    put("compression.c2s", "none")
                }
                setConfig(config)

                // Set timeouts
                timeout = 30000 // 30 seconds connection timeout
                setServerAliveInterval(15000) // Keep-alive every 15 seconds
                setServerAliveCountMax(3)
            }

            Log.i(TAG, "Attempting SSH connection as user '$username'...")
            session?.connect(30000)

            if (session?.isConnected != true) {
                lastError = "SSH session failed to connect"
                Log.e(TAG, lastError!!)
                return@withContext false
            }

            Log.i(TAG, "SSH session connected successfully")

            // Mark the tunnel running before launching the accept loop.
            // Otherwise the IO coroutine can observe false and exit immediately.
            isRunning.set(true)
            startSocksProxy(SOCKS5_PROXY_PORT)
            Log.i(TAG, "SSH tunnel with SOCKS5 proxy started on port $SOCKS5_PROXY_PORT")

            true
        } catch (e: Exception) {
            lastError = e.message ?: "Unknown SSH error"
            Log.e(TAG, "SSH connection failed: $lastError", e)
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
            InetSocketAddress(InetAddress.getByName("127.0.0.1"), port)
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

            // Read the fixed request header and then its complete variable address.
            val requestHeader = readExact(input, 4)
            if (requestHeader == null || requestHeader[0] != 0x05.toByte() ||
                requestHeader[1] != 0x01.toByte()) {
                Log.w(TAG, "Invalid SOCKS5 request")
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

            Log.d(TAG, "SOCKS5 connect request to $host:$port")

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
