package com.dnstt.vpn

import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean

/**
 * LAN-facing HTTP CONNECT proxy for tethered clients.
 * Connections are restricted to private/link-local client addresses and are
 * forwarded into the existing local SOCKS5 -> SSH tunnel.
 */
class EtuzaHttpProxyServer(
    private val upstreamPort: Int,
    private val listenPort: Int,
    private val onLog: (String, String) -> Unit
) {
    @Volatile private var listener: ServerSocket? = null
    @Volatile private var acceptThread: Thread? = null
    private val running = AtomicBoolean(false)

    fun start(): Boolean {
        if (running.get()) return true
        return try {
            val server = ServerSocket()
            server.reuseAddress = true
            server.bind(InetSocketAddress("0.0.0.0", listenPort), 32)
            listener = server
            running.set(true)
            acceptThread = Thread({
                while (running.get() && !server.isClosed) {
                    try {
                        val client = server.accept()
                        Thread({ handleClient(client) }, "EtuzaHttpProxyClient").apply {
                            isDaemon = true
                            start()
                        }
                    } catch (error: Exception) {
                        if (running.get()) onLog("WARN", "Share proxy accept failed: ${error.message}")
                        break
                    }
                }
            }, "EtuzaHttpProxyAccept").apply {
                isDaemon = true
                start()
            }
            onLog("INFO", "LAN HTTP proxy listening on 0.0.0.0:$listenPort (private clients only)")
            true
        } catch (error: Exception) {
            running.set(false)
            onLog("ERROR", "Could not start share proxy on port $listenPort: ${error.message}")
            false
        }
    }

    fun stop() {
        running.set(false)
        try { listener?.close() } catch (_: Exception) {}
        listener = null
        acceptThread?.interrupt()
        acceptThread = null
        onLog("INFO", "LAN HTTP proxy stopped")
    }

    fun isRunning(): Boolean = running.get()

    private fun handleClient(client: Socket) {
        var upstream: Socket? = null
        try {
            val source = client.inetAddress
            if (!source.isSiteLocalAddress && !source.isLinkLocalAddress) {
                onLog("WARN", "Share proxy rejected non-local client ${source.hostAddress}")
                client.close()
                return
            }
            client.soTimeout = 15000
            val input = BufferedInputStream(client.getInputStream())
            val output = client.getOutputStream()
            val requestLine = readLine(input, 8192) ?: throw IOException("Empty HTTP proxy request")
            val parts = requestLine.split(' ', limit = 3)
            if (parts.size != 3) throw IOException("Malformed HTTP proxy request line")
            val method = parts[0].uppercase(Locale.US)
            val target = parts[1]
            val httpVersion = parts[2]

            if (method == "CONNECT") {
                val (host, port) = parseAuthority(target, 443)
                upstream = openViaSocks(host, port)
                output.write("HTTP/1.1 200 Connection Established\r\nProxy-Agent: ETUZA-TUNNEL-PLUS\r\n\r\n".toByteArray(Charsets.US_ASCII))
                output.flush()
                client.soTimeout = 0
                onLog("INFO", "Share proxy CONNECT accepted: $host:$port from ${source.hostAddress}")
                relay(client, input, output, upstream)
                return
            }

            val uri = URI(target)
            if (!uri.isAbsolute || !uri.scheme.equals("http", ignoreCase = true) || uri.host.isNullOrBlank()) {
                output.write("HTTP/1.1 501 Not Implemented\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toByteArray(Charsets.US_ASCII))
                output.flush()
                return
            }
            val host = uri.host
            val port = if (uri.port > 0) uri.port else 80
            upstream = openViaSocks(host, port)
            val upstreamOut = upstream.getOutputStream()
            val path = (uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/") +
                (uri.rawQuery?.let { "?$it" } ?: "")
            upstreamOut.write("$method $path $httpVersion\r\n".toByteArray(Charsets.US_ASCII))

            var headerCount = 0
            var headerBytes = 0
            while (true) {
                val line = readLine(input, 8192) ?: throw IOException("HTTP headers ended unexpectedly")
                headerCount++
                headerBytes += line.length
                if (headerCount > 100 || headerBytes > 65536) throw IOException("HTTP headers exceed proxy limits")
                if (line.isEmpty()) break
                val name = line.substringBefore(':').trim().lowercase(Locale.US)
                if (name != "proxy-connection" && name != "proxy-authorization" && name != "connection") {
                    upstreamOut.write((line + "\r\n").toByteArray(Charsets.ISO_8859_1))
                }
            }
            upstreamOut.write("Connection: close\r\n\r\n".toByteArray(Charsets.US_ASCII))
            upstreamOut.flush()
            client.soTimeout = 0
            onLog("INFO", "Share proxy HTTP request: $host:$port from ${source.hostAddress}")
            relay(client, input, output, upstream)
        } catch (error: Exception) {
            if (!client.isClosed) {
                try {
                    client.getOutputStream().write("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toByteArray(Charsets.US_ASCII))
                    client.getOutputStream().flush()
                } catch (_: Exception) {}
            }
            onLog("WARN", "Share proxy client failed: ${error.message}")
        } finally {
            try { upstream?.close() } catch (_: Exception) {}
            try { client.close() } catch (_: Exception) {}
        }
    }

    private fun parseAuthority(authority: String, defaultPort: Int): Pair<String, Int> {
        val value = authority.trim()
        if (value.startsWith("[")) {
            val closing = value.indexOf(']')
            if (closing <= 1) throw IOException("Invalid IPv6 proxy target")
            val host = value.substring(1, closing)
            val port = if (closing + 1 < value.length && value[closing + 1] == ':') {
                value.substring(closing + 2).toIntOrNull() ?: throw IOException("Invalid proxy target port")
            } else defaultPort
            if (port !in 1..65535) throw IOException("Invalid proxy target port")
            return host to port
        }
        val colon = value.lastIndexOf(':')
        if (colon > 0 && value.indexOf(':') == colon) {
            val port = value.substring(colon + 1).toIntOrNull() ?: throw IOException("Invalid proxy target port")
            if (port !in 1..65535) throw IOException("Invalid proxy target port")
            return value.substring(0, colon) to port
        }
        return value to defaultPort
    }

    private fun openViaSocks(host: String, port: Int): Socket {
        val socket = Socket()
        try {
            socket.connect(InetSocketAddress("127.0.0.1", upstreamPort), 15000)
            socket.soTimeout = 45000
            val input = socket.getInputStream()
            val output = socket.getOutputStream()

            output.write(byteArrayOf(0x05, 0x01, 0x00))
            output.flush()
            val greeting = readExact(input, 2)
            if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                throw IOException("Local SOCKS5 proxy rejected no-auth handshake")
            }

            val hostBytes = host.toByteArray(Charsets.US_ASCII)
            if (hostBytes.isEmpty() || hostBytes.size > 255) throw IOException("Target hostname is too long")
            val request = ByteArray(7 + hostBytes.size)
            request[0] = 0x05
            request[1] = 0x01
            request[2] = 0x00
            request[3] = 0x03
            request[4] = hostBytes.size.toByte()
            System.arraycopy(hostBytes, 0, request, 5, hostBytes.size)
            request[5 + hostBytes.size] = (port shr 8).toByte()
            request[6 + hostBytes.size] = (port and 0xff).toByte()
            output.write(request)
            output.flush()

            val response = readExact(input, 4)
            if (response[0] != 0x05.toByte() || response[1] != 0x00.toByte()) {
                throw IOException("Local SOCKS5 CONNECT failed (reply=${response[1].toInt() and 0xff})")
            }
            when (response[3].toInt() and 0xff) {
                0x01 -> readExact(input, 6)
                0x03 -> {
                    val size = readExact(input, 1)[0].toInt() and 0xff
                    readExact(input, size + 2)
                }
                0x04 -> readExact(input, 18)
                else -> throw IOException("Invalid SOCKS5 response address type")
            }
            socket.soTimeout = 0
            return socket
        } catch (error: Exception) {
            try { socket.close() } catch (_: Exception) {}
            throw error
        }
    }

    private fun relay(client: Socket, clientInput: InputStream, clientOutput: java.io.OutputStream, upstream: Socket) {
        val upstreamInput = upstream.getInputStream()
        val upstreamOutput = upstream.getOutputStream()
        val upload = Thread({
            try {
                clientInput.copyTo(upstreamOutput, 16 * 1024)
                try { upstream.shutdownOutput() } catch (_: Exception) {}
            } catch (_: Exception) {}
        }, "EtuzaProxyUpload").apply { isDaemon = true }
        val download = Thread({
            try {
                upstreamInput.copyTo(clientOutput, 16 * 1024)
                clientOutput.flush()
            } catch (_: Exception) {
            } finally {
                try { client.shutdownOutput() } catch (_: Exception) {}
            }
        }, "EtuzaProxyDownload").apply { isDaemon = true }

        upload.start()
        download.start()
        try { download.join() } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
        try { client.close() } catch (_: Exception) {}
        try { upstream.close() } catch (_: Exception) {}
        try { upload.join(1000) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
    }

    private fun readLine(input: InputStream, maxBytes: Int): String? {
        val bytes = java.io.ByteArrayOutputStream()
        while (bytes.size() < maxBytes) {
            val value = input.read()
            if (value < 0) return if (bytes.size() == 0) null else bytes.toString("ISO-8859-1")
            if (value == 10) break
            if (value != 13) bytes.write(value)
        }
        if (bytes.size() >= maxBytes) throw IOException("HTTP proxy line is too long")
        return bytes.toString("ISO-8859-1")
    }

    private fun readExact(input: InputStream, count: Int): ByteArray {
        val bytes = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val read = input.read(bytes, offset, count - offset)
            if (read < 0) throw IOException("SOCKS5 peer closed during handshake")
            if (read == 0) continue
            offset += read
        }
        return bytes
    }
}
