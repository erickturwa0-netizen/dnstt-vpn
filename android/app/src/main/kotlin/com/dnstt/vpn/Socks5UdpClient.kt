package com.dnstt.vpn

import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * RFC 1928 UDP ASSOCIATE client for the app's local SSH-backed SOCKS5 proxy.
 * The TCP control connection is kept open for the entire UDP association.
 */
class Socks5UdpClient(
    private val proxyHost: String,
    private val proxyPort: Int,
    private val onDatagram: (ByteArray) -> Unit
) {
    companion object {
        private const val TAG = "Socks5UdpClient"
    }

    private val running = AtomicBoolean(false)
    @Volatile private var controlSocket: Socket? = null
    @Volatile private var udpSocket: DatagramSocket? = null
    @Volatile private var relayAddress: InetAddress? = null
    @Volatile private var relayPort: Int = 0
    private var receiverThread: Thread? = null

    @Synchronized
    fun connect(): Boolean {
        if (running.get()) return true
        return try {
            val control = Socket()
            control.connect(InetSocketAddress(proxyHost, proxyPort), 10000)
            control.soTimeout = 10000
            control.tcpNoDelay = true
            controlSocket = control

            val input = control.getInputStream()
            val output = control.getOutputStream()

            // RFC 1928 greeting: one method, no authentication.
            output.write(byteArrayOf(0x05, 0x01, 0x00))
            output.flush()
            val greeting = readExact(input, 2)
                ?: throw IOException("SOCKS5 UDP greeting timed out")
            if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                throw IOException("SOCKS5 UDP no-auth negotiation rejected")
            }

            // RFC 1928 CMD=UDP ASSOCIATE, IPv4 wildcard endpoint.
            output.write(byteArrayOf(
                0x05, 0x03, 0x00, 0x01,
                0x00, 0x00, 0x00, 0x00,
                0x00, 0x00
            ))
            output.flush()

            val response = readExact(input, 4)
                ?: throw IOException("SOCKS5 UDP ASSOCIATE response timed out")
            if (response[0] != 0x05.toByte() || response[1] != 0x00.toByte()) {
                throw IOException("SOCKS5 UDP ASSOCIATE rejected: §{response[1].toInt() and 0xFF}")
            }
            if (response[2] != 0.toByte()) throw IOException("Invalid SOCKS5 UDP reserved field")

            val address = when (response[3].toInt() and 0xFF) {
                0x01 -> InetAddress.getByAddress(
                    readExact(input, 4) ?: throw IOException("Incomplete UDP relay IPv4 address")
                )
                0x03 -> {
                    val size = input.read()
                    if (size <= 0) throw IOException("Invalid UDP relay domain length")
                    val name = readExact(input, size) ?: throw IOException("Incomplete UDP relay domain")
                    InetAddress.getByName(String(name, Charsets.UTF_8))
                }
                0x04 -> InetAddress.getByAddress(
                    readExact(input, 16) ?: throw IOException("Incomplete UDP relay IPv6 address")
                )
                else -> throw IOException("Unsupported SOCKS5 UDP relay address type")
            }
            val portBytes = readExact(input, 2) ?: throw IOException("Incomplete UDP relay port")
            val port = ((portBytes[0].toInt() and 0xFF) shl 8) or
                (portBytes[1].toInt() and 0xFF)
            if (port !in 1..65535) throw IOException("Invalid SOCKS5 UDP relay port")

            relayAddress = if (address.isAnyLocalAddress) {
                InetAddress.getByName(proxyHost)
            } else {
                address
            }
            relayPort = port

            val datagram = DatagramSocket(null)
            datagram.reuseAddress = true
            datagram.bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0))
            udpSocket = datagram

            // The control channel must stay open while UDP packets are relayed.
            control.soTimeout = 0
            running.set(true)
            receiverThread = Thread({ receiveLoop(datagram) }, "Socks5Udp-Receive").apply {
                isDaemon = true
                start()
            }
            Log.i(TAG, "RFC 1928 UDP ASSOCIATE ready at §{relayAddress?.hostAddress}:$relayPort")
            true
        } catch (e: Exception) {
            Log.e(TAG, "SOCKS5 UDP ASSOCIATE failed: §{e.message}", e)
            disconnect()
            false
        }
    }

    fun send(destination: InetAddress, destinationPort: Int, payload: ByteArray) {
        if (!running.get()) throw IOException("SOCKS5 UDP association is not active")
        if (destinationPort !in 1..65535 || payload.size > 65507) {
            throw IOException("Invalid UDP destination or datagram size")
        }

        val address = destination.address
        val frame = ByteArrayOutputStream(10 + address.size + payload.size)
        frame.write(0) // RSV
        frame.write(0) // RSV
        frame.write(0) // FRAG=0 (no SOCKS UDP fragmentation)
        if (address.size == 4) {
            frame.write(0x01)
        } else if (address.size == 16) {
            frame.write(0x04)
        } else {
            throw IOException("Unsupported destination address length")
        }
        frame.write(address)
        frame.write((destinationPort shr 8) and 0xFF)
        frame.write(destinationPort and 0xFF)
        frame.write(payload)

        val bytes = frame.toByteArray()
        val target = relayAddress ?: throw IOException("SOCKS5 UDP relay address is missing")
        val socket = udpSocket ?: throw IOException("SOCKS5 UDP socket is closed")
        socket.send(DatagramPacket(bytes, bytes.size, target, relayPort))
    }

    private fun receiveLoop(socket: DatagramSocket) {
        val buffer = ByteArray(65535)
        while (running.get()) {
            try {
                val packet = DatagramPacket(buffer, buffer.size)
                socket.receive(packet)
                val data = packet.data.copyOfRange(packet.offset, packet.offset + packet.length)
                val payload = parseUdpResponse(data) ?: continue
                try {
                    onDatagram(payload)
                } catch (e: Exception) {
                    Log.e(TAG, "UDP response callback failed: §{e.message}", e)
                }
            } catch (e: SocketException) {
                if (running.get()) Log.e(TAG, "UDP relay socket error: §{e.message}", e)
                break
            } catch (e: Exception) {
                if (running.get()) Log.e(TAG, "UDP receive failed: §{e.message}", e)
            }
        }
    }

    private fun parseUdpResponse(data: ByteArray): ByteArray? {
        if (data.size < 4 || data[0] != 0.toByte() || data[1] != 0.toByte()) return null
        if (data[2] != 0.toByte()) {
            Log.w(TAG, "SOCKS5 UDP fragmented response received; FRAG!=0 is unsupported")
            return null
        }

        var offset = 4
        when (data[3].toInt() and 0xFF) {
            0x01 -> offset += 4
            0x03 -> {
                if (offset >= data.size) return null
                val length = data[offset].toInt() and 0xFF
                offset += 1 + length
            }
            0x04 -> offset += 16
            else -> return null
        }
        offset += 2 // DST.PORT
        if (offset > data.size) return null
        return data.copyOfRange(offset, data.size)
    }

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

    @Synchronized
    fun disconnect() {
        running.set(false)
        try { udpSocket?.close() } catch (_: Exception) {}
        udpSocket = null
        try { controlSocket?.close() } catch (_: Exception) {}
        controlSocket = null
        relayAddress = null
        relayPort = 0
        receiverThread = null
    }
}
