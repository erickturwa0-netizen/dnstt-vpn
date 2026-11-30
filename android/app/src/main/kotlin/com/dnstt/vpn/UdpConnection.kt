package com.dnstt.vpn

import android.util.Log
import java.io.FileOutputStream
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * One IPv4 UDP flow captured from Android's TUN and carried through RFC 1928
 * UDP ASSOCIATE to the SSH server's UDP relay.
 */
class UdpConnection(
    private val sourceIp: InetAddress,
    private val sourcePort: Int,
    private val destinationIp: InetAddress,
    private val destinationPort: Int,
    private val vpnOutput: FileOutputStream,
    proxyHost: String,
    proxyPort: Int,
    private val onPacketSent: ((Int) -> Unit)? = null,
    private val onLog: ((String) -> Unit)? = null
) {
    companion object {
        private const val TAG = "UdpConnection"
        const val IDLE_TIMEOUT_MS = 90_000L
        private val ipIdentification = AtomicInteger(1)
    }

    private val loggedFirstPacket = AtomicBoolean(false)
    private val socksUdp = Socks5UdpClient(proxyHost, proxyPort) { payload ->
        writeResponsePacket(payload)
    }

    @Volatile
    var lastActivityMs: Long = System.currentTimeMillis()
        private set

    fun connect(): Boolean = socksUdp.connect()

    fun send(payload: ByteArray) {
        lastActivityMs = System.currentTimeMillis()
        socksUdp.send(destinationIp, destinationPort, payload)
        if (loggedFirstPacket.compareAndSet(false, true)) {
            val message = "UDP forwarded: ${destinationIp.hostAddress}:$destinationPort -> SOCKS5"
            Log.i(TAG, message)
            try { onLog?.invoke(message) } catch (_: Exception) {}
        }
    }

    fun isExpired(now: Long = System.currentTimeMillis()): Boolean =
        now - lastActivityMs > IDLE_TIMEOUT_MS

    private fun writeResponsePacket(payload: ByteArray) {
        lastActivityMs = System.currentTimeMillis()
        try {
            val udp = UDPHeader(
                sourcePort = destinationPort,
                destinationPort = sourcePort,
                length = 8 + payload.size,
                checksum = 0,
                payload = payload
            )
            val responseIp = IPv4Header(
                version = 4,
                ihl = 5,
                totalLength = 20 + 8 + payload.size,
                identification = ipIdentification.getAndIncrement() and 0xFFFF,
                flags = 0,
                fragmentOffset = 0,
                ttl = 64,
                protocol = 17.toByte(),
                headerChecksum = 0,
                sourceIp = destinationIp,
                destinationIp = sourceIp,
                payload = udp.toByteArray(destinationIp, sourceIp)
            )
            val packet = responseIp.toByteArrayForUdp()
            synchronized(vpnOutput) {
                vpnOutput.write(packet)
                vpnOutput.flush()
            }
            try { onPacketSent?.invoke(packet.size) } catch (_: Exception) {}
        } catch (e: Exception) {
            Log.e(TAG, "Failed to write UDP response to TUN: ${e.message}", e)
        }
    }

    fun close() {
        socksUdp.disconnect()
    }
}
