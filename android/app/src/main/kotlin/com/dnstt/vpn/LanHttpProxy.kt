package com.dnstt.vpn

import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.nio.charset.StandardCharsets
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * LAN HTTP proxy for sharing the already-established VPN SOCKS5 tunnel.
 * Only private/link-local clients are accepted. The upstream connection always
 * goes through the SSH/DNSTT SOCKS5 listener on 127.0.0.1:1080.
 */
object LanHttpProxy {
    private const val TAG = "EtuzaLanProxy"
    private const val UPSTREAM_HOST = "127.0.0.1"
    private const val UPSTREAM_PORT = 1080
    @Volatile private var listener: ServerSocket? = null
    @Volatile private var running = false
    @Volatile private var listenPort = 8080
    private val clients = ConcurrentHashMap.newKeySet<Socket>()
    private val workers: ExecutorService = Executors.newCachedThreadPool()

    @Synchronized
    fun start(port: Int): Map<String, Any> {
        require(port in 1024..65535) { "Proxy port must be between 1024 and 65535" }
        check(DnsttVpnService.isRunning.get()) { "Connect ETUZA VPN before enabling Share Internet" }
        if (running && listener?.isBound == true && listenPort == port) return info()
        stop()
        val server = ServerSocket()
        server.reuseAddress = true
        server.bind(InetSocketAddress("0.0.0.0", port), 32)
        listener = server
        listenPort = port
        running = true
        Thread({
            Log.i(TAG, "LAN HTTP proxy listening on 0.0.0.0:$port; upstream SOCKS5 127.0.0.1:$UPSTREAM_PORT")
            while (running) {
                try {
                    val client = server.accept()
                    if (!isLocalClient(client.inetAddress)) {
                        Log.w(TAG, "Rejected non-local proxy client: ${client.inetAddress.hostAddress}")
                        client.close()
                        continue
                    }
                    clients.add(client)
                    workers.execute { handleClient(client) }
                } catch (e: IOException) {
                    if (running) Log.e(TAG, "Proxy accept failed: ${e.message}", e)
                }
            }
        }, "Etuza-LAN-Proxy-Accept").apply { isDaemon = true; start() }
        return info()
    }

    @Synchronized
    fun stop() {
        running = false
        try { listener?.close() } catch (_: Exception) {}
        listener = null
        clients.toList().forEach { try { it.close() } catch (_: Exception) {} }
        clients.clear()
        Log.i(TAG, "LAN HTTP proxy stopped")
    }

    fun info(): Map<String, Any> = mapOf(
        "running" to running,
        "port" to listenPort,
        "addresses" to localAddresses()
    )

    private fun localAddresses(): List<Map<String, String>> {
        val result = mutableListOf<Map<String, String>>()
        try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return result
            while (interfaces.hasMoreElements()) {
                val network = interfaces.nextElement()
                try {
                    if (!network.isUp || network.isLoopback || network.name.startsWith("tun", true)) continue
                    val addresses = network.inetAddresses
                    while (addresses.hasMoreElements()) {
                        val address = addresses.nextElement()
                        if (address !is Inet4Address || address.isLoopbackAddress) continue
                        if (address.hostAddress == "10.8.0.2") continue
                        if (address.isSiteLocalAddress || address.isLinkLocalAddress) {
                            result.add(mapOf("interface" to network.name, "ip" to address.hostAddress))
                        }
                    }
                } catch (_: Exception) {}
            }
        } catch (e: Exception) {
            Log.w(TAG, "Could not enumerate LAN addresses: ${e.message}")
        }
        return result.distinctBy { it["ip"] }
    }

    private fun isLocalClient(address: InetAddress): Boolean =
        address.isSiteLocalAddress || address.isLinkLocalAddress || address.isLoopbackAddress

    private fun handleClient(client: Socket) {
        var upstream: Socket? = null
        try {
            client.soTimeout = 30000
            val input = client.getInputStream()
            val output = client.getOutputStream()
            val headerBytes = readHeader(input)
            val header = String(headerBytes, StandardCharsets.ISO_8859_1)
            val lines = header.split("\r\n")
            val request = lines.firstOrNull()?.split(" ") ?: throw IOException("Invalid HTTP proxy request")
            if (request.size < 3) throw IOException("Invalid HTTP request line")
            val method = request[0].uppercase()
            val target = request[1]

            if (method == "CONNECT") {
                val (host, port) = parseAuthority(target, 443)
                upstream = connectThroughSocks(host, port)
                output.write("HTTP/1.1 200 Connection Established\r\nProxy-Agent: ETUZA-TUNNEL-PLUS\r\n\r\n".toByteArray(StandardCharsets.US_ASCII))
                output.flush()
                relay(client, upstream)
            } else {
                val uri = URI(target)
                val host = uri.host ?: lines.firstOrNull { it.startsWith("Host:", true) }
                    ?.substringAfter(":")?.trim()?.substringBefore(":")
                    ?: throw IOException("HTTP proxy request has no destination host")
                val port = if (uri.port > 0) uri.port else 80
                if (uri.scheme != null && uri.scheme != "http") throw IOException("Use HTTPS CONNECT for secure websites")
                upstream = connectThroughSocks(host, port)
                val path = (uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/") +
                    (uri.rawQuery?.let { "?$it" } ?: "")
                val rewritten = buildString {
                    append(method).append(' ').append(path).append(' ').append(request[2]).append("\r\n")
                    lines.drop(1).filter { it.isNotBlank() &&
                        !it.startsWith("Proxy-Connection:", true) &&
                        !it.startsWith("Proxy-Authorization:", true) &&
                        !it.startsWith("Connection:", true)
                    }.forEach { append(it).append("\r\n") }
                    append("Connection: close\r\n\r\n")
                }
                upstream.getOutputStream().write(rewritten.toByteArray(StandardCharsets.ISO_8859_1))
                upstream.getOutputStream().flush()
                relay(client, upstream)
            }
        } catch (e: Exception) {
            Log.w(TAG, "LAN proxy client failed: ${e.message}")
            try {
                if (!client.isClosed) client.getOutputStream().write(
                    "HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toByteArray(StandardCharsets.US_ASCII)
                )
            } catch (_: Exception) {}
        } finally {
            try { upstream?.close() } catch (_: Exception) {}
            try { client.close() } catch (_: Exception) {}
            clients.remove(client)
        }
    }

    private fun parseAuthority(value: String, defaultPort: Int): Pair<String, Int> {
        val target = value.trim()
        if (target.startsWith("[")) {
            val end = target.indexOf(']')
            if (end < 0) throw IOException("Invalid IPv6 proxy destination")
            val host = target.substring(1, end)
            val port = target.substring(end + 1).removePrefix(":").toIntOrNull() ?: defaultPort
            if (port !in 1..65535) throw IOException("Invalid destination port")
            return host to port
        }
        val colon = target.lastIndexOf(':')
        if (colon > 0 && target.indexOf(':') == colon) {
            val port = target.substring(colon + 1).toIntOrNull() ?: defaultPort
            if (port !in 1..65535) throw IOException("Invalid destination port")
            return target.substring(0, colon) to port
        }
        return target to defaultPort
    }

    private fun readHeader(input: java.io.InputStream): ByteArray {
        val out = ByteArrayOutputStream()
        var matched = 0
        while (out.size() < 32768) {
            val value = input.read()
            if (value < 0) throw IOException("Client closed before sending HTTP headers")
            out.write(value)
            matched = when {
                matched == 0 && value == 13 -> 1
                matched == 1 && value == 10 -> 2
                matched == 2 && value == 13 -> 3
                matched == 3 && value == 10 -> 4
                value == 13 -> 1
                else -> 0
            }
            if (matched == 4) return out.toByteArray()
        }
        throw IOException("HTTP headers exceed 32 KB")
    }

    private fun connectThroughSocks(host: String, port: Int): Socket {
        val socket = Socket()
        socket.connect(InetSocketAddress(UPSTREAM_HOST, UPSTREAM_PORT), 15000)
        socket.soTimeout = 60000
        val input = socket.getInputStream()
        val output = socket.getOutputStream()
        output.write(byteArrayOf(0x05, 0x01, 0x00))
        output.flush()
        val greeting = readExact(input, 2)
        if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
            socket.close()
            throw IOException("Upstream SOCKS5 authentication negotiation failed")
        }
        val hostBytes = host.toByteArray(StandardCharsets.US_ASCII)
        if (hostBytes.isEmpty() || hostBytes.size > 255) throw IOException("Invalid destination host")
        output.write(byteArrayOf(0x05, 0x01, 0x00, 0x03, hostBytes.size.toByte()) + hostBytes +
            byteArrayOf((port shr 8).toByte(), port.toByte()))
        output.flush()
        val reply = readExact(input, 4)
        if (reply[0] != 0x05.toByte() || reply[1] != 0x00.toByte()) {
            socket.close()
            throw IOException("Upstream SOCKS5 CONNECT failed: ${reply[1].toInt() and 0xff}")
        }
        when (reply[3].toInt() and 0xff) {
            0x01 -> readExact(input, 6)
            0x03 -> {
                val size = input.read()
                if (size < 0) throw IOException("Invalid SOCKS5 domain reply")
                readExact(input, size + 2)
            }
            0x04 -> readExact(input, 18)
            else -> throw IOException("Invalid SOCKS5 address type")
        }
        return socket
    }

    private fun readExact(input: java.io.InputStream, size: Int): ByteArray {
        val data = ByteArray(size)
        var offset = 0
        while (offset < size) {
            val count = input.read(data, offset, size - offset)
            if (count < 0) throw IOException("Unexpected EOF during SOCKS5 handshake")
            offset += count
        }
        return data
    }

    private fun relay(client: Socket, upstream: Socket) {
        val done = CountDownLatch(2)
        workers.execute {
            try { client.getInputStream().copyTo(upstream.getOutputStream()) } catch (_: Exception) {}
            finally { try { upstream.shutdownOutput() } catch (_: Exception) {}; done.countDown() }
        }
        workers.execute {
            try { upstream.getInputStream().copyTo(client.getOutputStream()) } catch (_: Exception) {}
            finally { try { client.shutdownOutput() } catch (_: Exception) {}; done.countDown() }
        }
        done.await(10, TimeUnit.MINUTES)
    }
}
