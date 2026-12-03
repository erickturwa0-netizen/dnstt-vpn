package com.dnstt.vpn

import android.util.Log
import java.io.FileOutputStream
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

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
    private val onPacketSent: ((Int) -> Unit)? = null,
    private val mtu: Int = 1280
) {
    private val tcpMss = (mtu - 40).coerceIn(536, 1200)
    companion object {
        private const val TAG = "TcpConnection"
        private const val INITIAL_SEQ = 1000L
        private val retransmitExecutor = Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "Etuza-TCP-Retransmit").apply { isDaemon = true }
        }
    }

    private data class PendingSegment(
        val header: TCPHeader,
        val payload: ByteArray,
        val endSequence: Long,
        @Volatile var lastSentAt: Long,
        @Volatile var retries: Int = 0
    )

    private val pendingSegments = CopyOnWriteArrayList<PendingSegment>()
    private val queuedPayloads = ConcurrentLinkedQueue<ByteArray>()
    private val queuedPayloadBytes = AtomicLong(0)
    private val maxQueuedPayloadBytes = 4L * 1024L * 1024L
    private val retransmitTask: ScheduledFuture<*> = retransmitExecutor.scheduleAtFixedRate(
        { retransmitUnackedSegments() }, 500, 500, TimeUnit.MILLISECONDS
    )
    private val maxPendingSegments = 256
    private val retransmitTimeoutMs = 1200L
    private val maxRetransmissions = 6

    // Our sequence number (what we've sent to the client)
    private val ourSeq = AtomicLong(INITIAL_SEQ)

    // Client's sequence number (what we've received from the client)
    private var clientSeq: Long = 0

    // Initial client sequence from SYN
    private var clientInitialSeq: Long = 0

    // State tracking
    enum class State { SYN_RECEIVED, ESTABLISHED, FIN_WAIT, CLOSED }
    @Volatile
    var state = State.SYN_RECEIVED

    private val outputLock = Any()

    fun handleSyn(clientSeqNum: Long): Boolean {
        clientInitialSeq = clientSeqNum
        clientSeq = clientSeqNum + 1  // After SYN, next expected is seq+1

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
                if (ackNum == ourSeq.get() + 1) {
                    ourSeq.incrementAndGet()
                    state = State.ESTABLISHED
                    Log.d(TAG, "Connection established; MSS=$tcpMss")
                    if (payload.isNotEmpty()) forwardClientPayload(seqNum, payload)
                }
            }
            State.ESTABLISHED -> {
                acknowledgeServerData(ackNum)
                if (payload.isNotEmpty()) forwardClientPayload(seqNum, payload)
            }
            else -> {}
        }
    }

    private fun forwardClientPayload(seqNum: Long, payload: ByteArray) {
        if (seqNum != clientSeq) {
            sendAck()
            return
        }
        socks5Client.send(payload)
        clientSeq = (seqNum + payload.size) and 0xFFFFFFFFL
        sendAck()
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
        val tcpHeader = TCPHeader(
            sourcePort = destPort,
            destinationPort = sourcePort,
            sequenceNumber = ourSeq.get(),
            acknowledgmentNumber = clientSeq,
            dataOffset = 6,
            flags = TCPHeader.FLAG_SYN or TCPHeader.FLAG_ACK,
            windowSize = 65535,
            checksum = 0,
            urgentPointer = 0,
            payload = ByteArray(0),
            options = byteArrayOf(2, 4, (tcpMss shr 8).toByte(), (tcpMss and 0xFF).toByte())
        )

        sendTcpPacket(tcpHeader, ByteArray(0))
    }

    private fun sendAck() {
        val tcpHeader = TCPHeader(
            sourcePort = destPort,
            destinationPort = sourcePort,
            sequenceNumber = ourSeq.get(),
            acknowledgmentNumber = clientSeq,
            dataOffset = 5,
            flags = TCPHeader.FLAG_ACK,
            windowSize = 65535,
            checksum = 0,
            urgentPointer = 0,
            payload = ByteArray(0)
        )

        sendTcpPacket(tcpHeader, ByteArray(0))
    }

    private fun sendDataToClient(data: ByteArray) {
        if (state != State.ESTABLISHED || data.isEmpty()) return
        var offset = 0
        while (offset < data.size && state == State.ESTABLISHED) {
            if (pendingSegments.size >= maxPendingSegments || queuedPayloads.isNotEmpty()) {
                val queuedSize = queuedPayloadBytes.addAndGet(data.size.toLong())
                if (queuedSize <= maxQueuedPayloadBytes) {
                    queuedPayloads.offer(data.copyOf())
                } else {
                    queuedPayloadBytes.addAndGet(-data.size.toLong())
                    Log.e(TAG, "TCP downstream backpressure buffer full; refusing excess chunk of " + data.size + " bytes")
                }
                return
            }
            val end = minOf(offset + tcpMss, data.size)
            val segment = data.copyOfRange(offset, end)
            val sequence = ourSeq.get()
            val tcpHeader = TCPHeader(
                sourcePort = destPort,
                destinationPort = sourcePort,
                sequenceNumber = sequence,
                acknowledgmentNumber = clientSeq,
                dataOffset = 5,
                flags = TCPHeader.FLAG_ACK or TCPHeader.FLAG_PSH,
                windowSize = 65535,
                checksum = 0,
                urgentPointer = 0,
                payload = segment
            )
            val pending = PendingSegment(
                header = tcpHeader,
                payload = segment,
                endSequence = (sequence + segment.size) and 0xFFFFFFFFL,
                lastSentAt = System.currentTimeMillis()
            )
            pendingSegments.add(pending)
            sendTcpPacket(tcpHeader, segment)
            ourSeq.addAndGet(segment.size.toLong())
            offset = end
        }
    }

    private fun acknowledgeServerData(ackNumber: Long) {
        if (pendingSegments.isEmpty()) return
        val ack = ackNumber and 0xFFFFFFFFL
        pendingSegments.removeAll { pending ->
            ((ack - pending.endSequence) and 0xFFFFFFFFL) < 0x80000000L
        }
        flushQueuedPayloads()
    }

    private fun flushQueuedPayloads() {
        while (state == State.ESTABLISHED && pendingSegments.size < maxPendingSegments) {
            val next = queuedPayloads.poll() ?: break
            queuedPayloadBytes.addAndGet(-next.size.toLong())
            sendDataToClient(next)
        }
    }

    private fun retransmitUnackedSegments() {
        if (state != State.ESTABLISHED || pendingSegments.isEmpty()) return
        val now = System.currentTimeMillis()
        for (pending in pendingSegments) {
            if (now - pending.lastSentAt < retransmitTimeoutMs) continue
            if (pending.retries >= maxRetransmissions) {
                Log.e(TAG, "TCP downstream segment exceeded retransmission limit; closing stalled flow")
                close()
                return
            }
            pending.retries += 1
            pending.lastSentAt = now
            Log.w(TAG, "Retransmitting downstream TCP segment seq=" + pending.header.sequenceNumber + ", attempt=" + pending.retries)
            sendTcpPacket(pending.header, pending.payload)
        }
    }

    private fun sendFinAck() {
        val tcpHeader = TCPHeader(
            sourcePort = destPort,
            destinationPort = sourcePort,
            sequenceNumber = ourSeq.get(),
            acknowledgmentNumber = clientSeq,
            dataOffset = 5,
            flags = TCPHeader.FLAG_FIN or TCPHeader.FLAG_ACK,
            windowSize = 65535,
            checksum = 0,
            urgentPointer = 0,
            payload = ByteArray(0)
        )

        sendTcpPacket(tcpHeader, ByteArray(0))
        ourSeq.incrementAndGet()  // FIN consumes 1 seq
    }

    private fun sendTcpPacket(tcpHeader: TCPHeader, payload: ByteArray) {
        val ipHeader = IPv4Header(
            version = 4,
            ihl = 5,
            totalLength = 20 + tcpHeader.dataOffset * 4 + tcpHeader.payload.size,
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
        retransmitTask.cancel(false)
        pendingSegments.clear()
        queuedPayloads.clear()
        queuedPayloadBytes.set(0)
        socks5Client.disconnect()
        state = State.CLOSED
    }
}
