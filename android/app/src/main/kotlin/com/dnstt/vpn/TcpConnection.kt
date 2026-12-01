package com.dnstt.vpn

import android.util.Log
import java.io.FileOutputStream
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicLong

/**
 * Manages TCP state for a single connection through the VPN
 */
class TcpConnection(
    val sourceIp: InetAddress,
    val sourcePort: Int,
    val destIp: InetAddress,
    val destPort: Int,
    private val vpnOutput: FileOutputStream,
    private val socks5Client: Socks5Client,
    private val onPacketSent: ((Int) -> Unit)? = null
) {
    companion object {
        private const val TAG = "TcpConnection"
        private const val INITIAL_SEQ = 1000L
        private const val TCP_SEQUENCE_MASK = 0xFFFF_FFFFL

        // Keep generated IPv4 packets comfortably below the app's 1500-byte TUN MTU.
        // 20-byte IPv4 + 20-byte TCP + 1360-byte payload = 1400 bytes.
        private const val MAX_TCP_PAYLOAD_BYTES = 1360
    }

    // Our sequence number (what we've sent to the client)
    private val ourSeq = AtomicLong(INITIAL_SEQ)

    // Client's sequence number (what we've received from the client)
    @Volatile private var clientSeq: Long = 0

    // Initial client sequence from SYN
    private var clientInitialSeq: Long = 0

    // State tracking
    enum class State { SYN_RECEIVED, ESTABLISHED, FIN_WAIT, CLOSED }
    @Volatile
    var state = State.SYN_RECEIVED

    private val outputLock = Any()

    fun handleSyn(clientSeqNum: Long): Boolean {
        clientInitialSeq = clientSeqNum
        clientSeq = (clientSeqNum + 1) and TCP_SEQUENCE_MASK // SYN consumes one sequence number

        // Set up data receive callback
        socks5Client.onDataReceived = { data ->
            sendDataToClient(data)
        }

        // Connect to SOCKS5 proxy
        if (!socks5Client.connect()) {
            Log.e(TAG, "Failed to connect to SOCKS5 proxy")
            return false
        }

        // Send SYN-ACK
        sendSynAck()
        return true
    }

    fun handleAck(seqNum: Long, ackNum: Long, payload: ByteArray) {
        when (state) {
            State.SYN_RECEIVED -> {
                // This is the ACK of our SYN-ACK, connection established.
                if ((ackNum and TCP_SEQUENCE_MASK) == ((ourSeq.get() + 1) and TCP_SEQUENCE_MASK)) {
                    ourSeq.set((ourSeq.get() + 1) and TCP_SEQUENCE_MASK)
                    state = State.ESTABLISHED
                    Log.d(TAG, "Connection established")
                }
            }
            State.ESTABLISHED -> {
                if (payload.isNotEmpty()) {
                    // Ignore retransmitted bytes and do not forward duplicate application
                    // data twice. Out-of-order data is left unacknowledged so the sender
                    // retransmits it after receiving our cumulative ACK.
                    val accepted = acceptClientPayload(seqNum, payload)
                    if (accepted.isNotEmpty()) {
                        socks5Client.send(accepted)
                    }
                    sendAck()
                }
            }
            else -> {}
        }
    }

    private fun acceptClientPayload(sequence: Long, payload: ByteArray): ByteArray {
        val incoming = sequence and TCP_SEQUENCE_MASK
        val expected = clientSeq and TCP_SEQUENCE_MASK
        val forwardDistance = (incoming - expected) and TCP_SEQUENCE_MASK

        if (forwardDistance == 0L) {
            clientSeq = (expected + payload.size.toLong()) and TCP_SEQUENCE_MASK
            return payload
        }

        // TCP sequence numbers wrap at 2^32. A distance in the upper half of the
        // sequence space means the segment starts behind the next expected byte.
        if (forwardDistance > 0x7FFF_FFFFL) {
            val duplicatePrefix = (expected - incoming) and TCP_SEQUENCE_MASK
            if (duplicatePrefix < payload.size.toLong()) {
                val newBytes = payload.copyOfRange(duplicatePrefix.toInt(), payload.size)
                clientSeq = (expected + newBytes.size.toLong()) and TCP_SEQUENCE_MASK
                return newBytes
            }
        }

        // Fully duplicated or out-of-order segment: do not pass it upstream.
        return ByteArray(0)
    }

    fun handleFin(seqNum: Long) {
        state = State.FIN_WAIT
        clientSeq = seqNum + 1

        // Send FIN-ACK
        sendFinAck()

        // Close the SOCKS5 connection
        socks5Client.disconnect()
        state = State.CLOSED
    }

    private fun sendSynAck() {
        synchronized(outputLock) {
            val tcpHeader = TCPHeader(
                sourcePort = destPort,
                destinationPort = sourcePort,
                sequenceNumber = ourSeq.get() and TCP_SEQUENCE_MASK,
                acknowledgmentNumber = clientSeq and TCP_SEQUENCE_MASK,
                dataOffset = 5,
                flags = TCPHeader.FLAG_SYN or TCPHeader.FLAG_ACK,
                windowSize = 65535,
                checksum = 0,
                urgentPointer = 0,
                payload = ByteArray(0)
            )

            sendTcpPacket(tcpHeader, ByteArray(0))
        }
    }

    private fun sendAck() {
        synchronized(outputLock) {
            val tcpHeader = TCPHeader(
                sourcePort = destPort,
                destinationPort = sourcePort,
                sequenceNumber = ourSeq.get() and TCP_SEQUENCE_MASK,
                acknowledgmentNumber = clientSeq and TCP_SEQUENCE_MASK,
                dataOffset = 5,
                flags = TCPHeader.FLAG_ACK,
                windowSize = 65535,
                checksum = 0,
                urgentPointer = 0,
                payload = ByteArray(0)
            )

            sendTcpPacket(tcpHeader, ByteArray(0))
        }
    }

    private fun sendDataToClient(data: ByteArray) {
        if (data.isEmpty() || state != State.ESTABLISHED) return

        // SOCKS reads may return up to 32 KiB at once. Do not write that whole
        // buffer as one raw IP packet: it would exceed the TUN MTU and be dropped.
        // Split the stream into MTU-safe TCP segments and serialize sequence updates.
        synchronized(outputLock) {
            if (state != State.ESTABLISHED) return
            var offset = 0
            while (offset < data.size && state == State.ESTABLISHED) {
                val end = minOf(offset + MAX_TCP_PAYLOAD_BYTES, data.size)
                val segment = data.copyOfRange(offset, end)
                val tcpHeader = TCPHeader(
                    sourcePort = destPort,
                    destinationPort = sourcePort,
                    sequenceNumber = ourSeq.get() and TCP_SEQUENCE_MASK,
                    acknowledgmentNumber = clientSeq and TCP_SEQUENCE_MASK,
                    dataOffset = 5,
                    flags = TCPHeader.FLAG_ACK or TCPHeader.FLAG_PSH,
                    windowSize = 65535,
                    checksum = 0,
                    urgentPointer = 0,
                    payload = segment
                )

                sendTcpPacket(tcpHeader, segment)
                ourSeq.set((ourSeq.get() + segment.size.toLong()) and TCP_SEQUENCE_MASK)
                offset = end
            }
        }
    }

    private fun sendFinAck() {
        synchronized(outputLock) {
            val tcpHeader = TCPHeader(
                sourcePort = destPort,
                destinationPort = sourcePort,
                sequenceNumber = ourSeq.get() and TCP_SEQUENCE_MASK,
                acknowledgmentNumber = clientSeq and TCP_SEQUENCE_MASK,
                dataOffset = 5,
                flags = TCPHeader.FLAG_FIN or TCPHeader.FLAG_ACK,
                windowSize = 65535,
                checksum = 0,
                urgentPointer = 0,
                payload = ByteArray(0)
            )

            sendTcpPacket(tcpHeader, ByteArray(0))
            ourSeq.set((ourSeq.get() + 1) and TCP_SEQUENCE_MASK) // FIN consumes one sequence number
        }
    }

    private fun sendTcpPacket(tcpHeader: TCPHeader, payload: ByteArray) {
        val ipHeader = IPv4Header(
            version = 4,
            ihl = 5,
            totalLength = 20 + 20 + payload.size,
            identification = (System.currentTimeMillis() and 0xFFFF).toInt(),
            flags = 0,
            fragmentOffset = 0,
            ttl = 64,
            protocol = 6,
            headerChecksum = 0,
            sourceIp = destIp,
            destinationIp = sourceIp,
            payload = ByteArray(0)
        )

        val packet = ipHeader.buildPacket(tcpHeader)

        synchronized(outputLock) {
            try {
                vpnOutput.write(packet)
                vpnOutput.flush()
                try { onPacketSent?.invoke(packet.size) } catch (_: Exception) {}
            } catch (e: Exception) {
                Log.e(TAG, "Failed to write packet", e)
            }
        }
    }

    fun close() {
        socks5Client.disconnect()
        state = State.CLOSED
    }
}
