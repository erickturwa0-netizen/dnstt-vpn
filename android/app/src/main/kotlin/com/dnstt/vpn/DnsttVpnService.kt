package com.dnstt.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.net.IpPrefix
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.InetAddress
import java.nio.ByteBuffer
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.ServerSocket
import java.net.Socket
import com.jcraft.jsch.ChannelDirectTCPIP
import mobile.Mobile
import hev.htproxy.TProxyService
import com.jcraft.jsch.JSch
import com.jcraft.jsch.UserInfo
import com.jcraft.jsch.UIKeyboardInteractive
import java.util.Properties

class DnsttVpnService : VpnService() {

    companion object {
        const val TAG = "DnsttVpnService"
        const val NOTIFICATION_CHANNEL_ID = "dnstt_vpn_channel_v2"
        const val NOTIFICATION_ID = 1
        const val UDPGW_REMOTE_PORT = 17300

        const val ACTION_START = "com.dnstt.vpn.START"
        const val ACTION_STOP = "com.dnstt.vpn.STOP"

        const val EXTRA_PROXY_HOST = "proxy_host"
        const val EXTRA_PROXY_PORT = "proxy_port"
        const val EXTRA_DNS_SERVER = "dns_server"
        const val EXTRA_TUNNEL_DOMAIN = "tunnel_domain"
        const val EXTRA_PUBLIC_KEY = "public_key"
        const val EXTRA_SSH_MODE = "ssh_mode"
        const val EXTRA_SOCKS_USERNAME = "socks_username"
        const val EXTRA_SOCKS_PASSWORD = "socks_password"
        const val EXTRA_TRANSPORT_TYPE = "transport_type"
        const val EXTRA_CONGESTION_CONTROL = "congestion_control"
        const val EXTRA_KEEP_ALIVE_INTERVAL = "keep_alive_interval"
        const val EXTRA_GSO = "gso"

        var isRunning = AtomicBoolean(false)
        var stateCallback: ((String) -> Unit)? = null
    }

    private var vpnInterface: ParcelFileDescriptor? = null
    @Volatile private var hevTunnelThread: Thread? = null
    @Volatile private var hevEngineFd: Int? = null
    private var proxyHost: String = "127.0.0.1"
    private var proxyPort: Int = 10880
    private var dnsttPort: Int = 2222
    private var dnsServer: String = "8.8.8.8"
    private var tunnelDomain: String = ""
    private var publicKey: String = ""
    private var serverName: String = "ETUZA server"
    private var sshHost: String = ""
    private var sshPort: Int = 22
    private var sshUsername: String = ""
    private var sshPassword: String = ""
    private var sshAuthMode: String = "password"
    private var socksUsername: String? = null
    private var socksPassword: String? = null
    private var mtu: Int = 1200
    private var transportType: String = "udp"
    private var congestionControl: String = "dcubic"
    private var keepAliveInterval: Int = 400
    private var gso: Boolean = false
    private var sshSession: com.jcraft.jsch.Session? = null
    private var socksServer: ServerSocket? = null
    private var socksAcceptThread: Thread? = null

    private var runningThread: Thread? = null
    private val shouldRun = AtomicBoolean(false)
    @Volatile private var udpGatewayAvailable: Boolean = false

    // Wake lock to prevent CPU from sleeping
    private var wakeLock: PowerManager.WakeLock? = null

    private val tcpConnections = ConcurrentHashMap<String, TcpConnection>()

    // Track SYN packets being processed asynchronously to avoid duplicate handling
    private val pendingConnections: MutableSet<String> = Collections.synchronizedSet(HashSet())

    // Legacy packet-loop executor retained for compatibility; the active TUN data plane uses gVisor.
    private var synExecutor = Executors.newFixedThreadPool(16)

    // Semaphore to limit concurrent SOCKS5 handshakes through the tunnel
    // DNS tunnels have very limited bandwidth - too many concurrent handshakes will stall the tunnel
    private val handshakeSemaphore = Semaphore(3)
    private val uploadBytes = java.util.concurrent.atomic.AtomicLong(0)
    private val downloadBytes = java.util.concurrent.atomic.AtomicLong(0)
    @Volatile private var trafficStatsThread: Thread? = null

    // Go-based dnstt client from gomobile library
    private var dnsttClient: mobile.DnsttClient? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                val resolver = intent.getStringExtra("nameserver") ?: "8.8.8.8:53"
                dnsServer = resolver.substringBeforeLast(':').ifBlank { "8.8.8.8" }
                tunnelDomain = intent.getStringExtra("domain") ?: ""
                publicKey = intent.getStringExtra("pubkey") ?: ""
                sshUsername = intent.getStringExtra("ssh_user") ?: ""
                sshPassword = intent.getStringExtra("ssh_pass") ?: ""
                sshAuthMode = intent.getStringExtra("ssh_auth_mode")?.lowercase() ?: "password"
                val dnsttLocal = intent.getStringExtra("dnstt_local") ?: "127.0.0.1:2222"
                dnsttPort = dnsttLocal.substringAfterLast(':', "2222").toIntOrNull()?.coerceIn(1024, 65535) ?: 2222
                serverName = intent.getStringExtra("server_name") ?: "ETUZA server"
                sshHost = intent.getStringExtra("ssh_host") ?: ""
                sshPort = intent.getIntExtra("ssh_port", 22).coerceIn(1, 65535)
                mtu = intent.getIntExtra("mtu", 1200).coerceIn(576, 1500)
                proxyPort = intent.getIntExtra("socks_listen_port", 10880).coerceIn(1024, 65535)
                transportType = intent.getStringExtra("transport") ?: "udp"
                createNotificationChannel()
                startForeground(NOTIFICATION_ID, createNotification("connecting"))
                Thread { connect() }.start()
                return START_STICKY
            }
            ACTION_STOP -> {
                disconnect()
                return START_NOT_STICKY
            }
        }
        return START_NOT_STICKY
    }

    private fun emitLog(level: String, message: String) {
        Log.println(if (level == "ERROR") Log.ERROR else if (level == "WARN") Log.WARN else Log.INFO, TAG, message)
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            MainActivity.eventSink?.success("log|$level|$message")
        }
    }

    private fun emitState(event: String) {
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            stateCallback?.invoke(event)
        }
    }

    private fun startDnsttClient(): Boolean {
        if (tunnelDomain.isBlank() || publicKey.isBlank()) {
            emitLog("ERROR", "DNSTT domain/public key is missing")
            return false
        }
        // The bundled Go Mobile DNSTT client is UDP-only: Start() creates
        // a net.ListenUDP("udp4") socket. Retry the profile's resolver only.
        val resolver = dnsServer
        var lastError: Exception? = null
        for (attempt in 1..3) {
            try {
                stopDnsttClient()
                if (isPortInUse(dnsttPort)) waitForPortRelease(dnsttPort)
                if (isPortInUse(dnsttPort)) throw IllegalStateException("DNSTT local port $dnsttPort is occupied")
                emitLog("INFO", "Starting DNSTT over DNS/UDP: resolver=$resolver:53 attempt=$attempt/3 domain=$tunnelDomain local=127.0.0.1:$dnsttPort")
                dnsttClient = Mobile.newClient("$resolver:53", tunnelDomain, publicKey, "127.0.0.1:$dnsttPort")
                dnsttClient?.start()
                if (dnsttClient?.isRunning != true) throw IllegalStateException("DNSTT UDP client did not enter running state")
                if (!verifyTcpListener(dnsttPort, "DNSTT local stream")) throw IllegalStateException("DNSTT local TCP stream listener did not open")
                emitLog("INFO", "DNSTT UDP/4 client and local stream listener are ready via $resolver:53")
                emitState("dnstt_started")
                return true
            } catch (e: Exception) {
                lastError = e
                emitLog("WARN", "DNSTT DNS/UDP resolver $resolver:53 attempt $attempt/3 failed: " + e.message)
                stopDnsttClient()
                if (attempt < 3) {
                    try { Thread.sleep(attempt * 700L) }
                    catch (_: InterruptedException) { return false }
                }
            }
        }
        emitLog("ERROR", "DNSTT DNS/UDP startup failed after 3 attempts on $resolver:53: " + (lastError?.message ?: "unknown error"))
        return false
    }

    private fun verifyTcpListener(port: Int, label: String): Boolean {
        return try {
            java.net.Socket().use { socket -> socket.connect(java.net.InetSocketAddress("127.0.0.1", port), 2000) }
            true
        } catch (e: Exception) {
            emitLog("WARN", "$label TCP listener check failed on port $port: ${e.message}")
            false
        }
    }

    private fun stopDnsttClient() {
        dnsttClient?.let { client ->
            try {
                client.stop()
                Log.d(TAG, "DNSTT client stopped")
                // Wait for port to be released
                Thread.sleep(500)
            } catch (e: Exception) {
                Log.e(TAG, "Error stopping dnstt client", e)
            }
        }
        dnsttClient = null
    }

    private fun isPortInUse(port: Int): Boolean {
        return try {
            val socket = java.net.ServerSocket(port)
            socket.close()
            false
        } catch (e: Exception) {
            true
        }
    }

    private fun waitForPortRelease(port: Int, maxWaitMs: Int = 3000) {
        val startTime = System.currentTimeMillis()
        while (isPortInUse(port) && (System.currentTimeMillis() - startTime) < maxWaitMs) {
            Log.d(TAG, "Waiting for port $port to be released...")
            Thread.sleep(200)
        }
    }

    private fun startSshSocksProxy(session: com.jcraft.jsch.Session) {
        socksServer?.close()
        val server = ServerSocket()
        server.reuseAddress = true
        server.bind(java.net.InetSocketAddress("127.0.0.1", proxyPort))
        socksServer = server
        socksAcceptThread = Thread {
            while (!server.isClosed && !Thread.currentThread().isInterrupted) {
                try {
                    val client = server.accept()
                    Thread({ handleSocksClient(client, session) }, "EtuzaSocksClient").start()
                } catch (e: Exception) {
                    if (!server.isClosed) emitLog("WARN", "SOCKS accept failed: " + e.message)
                    break
                }
            }
        }.apply { name = "EtuzaSocksAccept"; isDaemon = true; start() }
        emitLog("INFO", "Local SOCKS5 proxy listening on 127.0.0.1:$proxyPort")
    }

    private fun isRemoteUdpGatewayListening(session: com.jcraft.jsch.Session): Boolean {
        var probe: ChannelDirectTCPIP? = null
        return try {
            probe = session.openChannel("direct-tcpip") as ChannelDirectTCPIP
            probe.setHost("127.0.0.1")
            probe.setPort(UDPGW_REMOTE_PORT)
            probe.setOrgIPAddress("127.0.0.1")
            probe.setOrgPort(0)
            probe.connect(2500)

            val input = probe.inputStream
            val output = probe.outputStream
            output.write(byteArrayOf(0x05, 0x01, 0x00))
            output.flush()
            val greeting = readExact(input, 2)
            if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                throw java.io.IOException("Remote relay does not accept SOCKS5 no-auth")
            }

            // Verify Hev's proprietary FWD UDP command, not just an open TCP port.
            output.write(byteArrayOf(0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
            output.flush()
            val reply = readExact(input, 4)
            if (reply[0] != 0x05.toByte() || reply[1] != 0x00.toByte()) {
                throw java.io.IOException("Remote relay rejected Hev FWD UDP (reply=${reply[1].toInt() and 0xff})")
            }
            when (reply[3].toInt() and 0xff) {
                0x01 -> readExact(input, 4)
                0x03 -> {
                    val size = readExact(input, 1)[0].toInt() and 0xff
                    readExact(input, size)
                }
                0x04 -> readExact(input, 16)
                else -> throw java.io.IOException("Invalid FWD UDP reply address type")
            }
            readExact(input, 2)
            true
        } catch (e: Exception) {
            emitLog("WARN", "Hev UDP-over-TCP relay probe failed on 127.0.0.1:$UDPGW_REMOTE_PORT: ${e.message}")
            false
        } finally {
            try { probe?.disconnect() } catch (_: Exception) {}
        }
    }

    private fun readExact(input: java.io.InputStream, count: Int): ByteArray {
        val data = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val read = input.read(data, offset, count - offset)
            if (read < 0) throw java.io.EOFException("SOCKS client closed during handshake")
            offset += read
        }
        return data
    }

    private fun handleSocksClient(client: Socket, session: com.jcraft.jsch.Session) {
        var channel: ChannelDirectTCPIP? = null
        var relayStage = "SOCKS greeting"
        var requestedTarget = "not parsed"
        try {
            client.soTimeout = 15000
            val input = client.getInputStream()
            val output = client.getOutputStream()

            // A SOCKS5 greeting is VER, NMETHODS, then exactly NMETHODS method bytes.
            val greeting = readExact(input, 2)
            if (greeting[0] != 0x05.toByte()) {
                val preview = ByteArray(16)
                greeting.copyInto(preview, 0, 0, greeting.size)
                var previewLength = greeting.size
                while (previewLength < preview.size && input.available() > 0) {
                    val count = input.read(preview, previewLength, minOf(preview.size - previewLength, input.available()))
                    if (count <= 0) break
                    previewLength += count
                }
                val hex = preview.copyOf(previewLength).joinToString(" ") { "%02X".format(it.toInt() and 0xff) }
                emitLog("WARN", "Rejected non-SOCKS5 client bytes (first ${previewLength} bytes): $hex")
                return
            }

            val methodCount = greeting[1].toInt() and 0xff
            if (methodCount == 0) {
                output.write(byteArrayOf(0x05, 0xff.toByte()))
                output.flush()
                throw java.io.IOException("SOCKS5 greeting contained zero authentication methods")
            }
            val methods = readExact(input, methodCount)
            if (methods.none { it == 0x00.toByte() }) {
                output.write(byteArrayOf(0x05, 0xff.toByte()))
                output.flush()
                throw java.io.IOException("SOCKS5 client did not offer no-authentication")
            }
            output.write(byteArrayOf(0x05, 0x00))
            output.flush()

            relayStage = "SOCKS request"
            val request = readExact(input, 4)
            if (request[0] != 0x05.toByte() || request[2] != 0x00.toByte()) {
                output.write(byteArrayOf(0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                output.flush()
                throw java.io.IOException("Malformed SOCKS5 request header")
            }

            val command = request[1].toInt() and 0xff
            val atyp = request[3].toInt() and 0xff
            val addressBytes = when (atyp) {
                0x01 -> readExact(input, 4)
                0x03 -> {
                    val size = readExact(input, 1)[0].toInt() and 0xff
                    if (size == 0) throw java.io.IOException("SOCKS5 domain address is empty")
                    byteArrayOf(size.toByte()) + readExact(input, size)
                }
                0x04 -> readExact(input, 16)
                else -> {
                    output.write(byteArrayOf(0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                    output.flush()
                    throw java.io.IOException("Unsupported SOCKS5 address type $atyp")
                }
            }
            val host = when (atyp) {
                0x01 -> InetAddress.getByAddress(addressBytes).hostAddress
                0x03 -> String(addressBytes.copyOfRange(1, addressBytes.size), Charsets.US_ASCII)
                0x04 -> InetAddress.getByAddress(addressBytes).hostAddress
                else -> "unknown"
            }
            val portBytes = readExact(input, 2)
            val port = ((portBytes[0].toInt() and 0xff) shl 8) or (portBytes[1].toInt() and 0xff)
            if (port == 0 && command != 0x05) throw java.io.IOException("SOCKS5 destination port is zero")
            requestedTarget = if (port == 0) "Hev UDP association" else "$host:$port"

            if (command == 0x05) {
                // Hev UDP-in-TCP uses the SOCKS5 FWD UDP extension (CMD=0x05).
                // Forward this request to the server-side Hev SOCKS5 relay over SSH direct-tcpip.
                relayFwdUdp(client, session, byteArrayOf(request[3]) + addressBytes + portBytes, requestedTarget)
                return
            }
            if (command != 0x01) {
                val commandName = when (command) {
                    0x02 -> "BIND"
                    0x03 -> "UDP_ASSOCIATE"
                    else -> "UNKNOWN(0x${command.toString(16)})"
                }
                output.write(byteArrayOf(0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
                output.flush()
                emitLog("WARN", "SOCKS5 $commandName is unsupported; Hev UDP-over-TCP uses FWD UDP CMD=0x05")
                return
            }

            if (!session.isConnected) throw java.io.IOException("SSH session is disconnected")
            relayStage = "opening SSH direct-tcpip channel"
            channel = session.openChannel("direct-tcpip") as ChannelDirectTCPIP
            channel.setHost(host)
            channel.setPort(port)
            channel.setOrgIPAddress(client.inetAddress.hostAddress ?: "127.0.0.1")
            channel.setOrgPort(client.port)
            channel.connect(45000)

            emitLog("INFO", "SSH direct-tcpip channel opened to $requestedTarget")
            output.write(byteArrayOf(0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0))
            output.flush()

            relayStage = "SOCKS5 bidirectional relay"
            client.soTimeout = 0
            val activeChannel = channel ?: throw java.io.IOException("SSH direct-tcpip channel was not created")
            val remoteInput = activeChannel.inputStream
            val remoteOutput = activeChannel.outputStream
            val uplink = Thread({
                try {
                    input.copyTo(remoteOutput)
                    remoteOutput.flush()
                } catch (e: Exception) {
                    if (!client.isClosed) emitLog("WARN", "SOCKS uplink ended for $requestedTarget: ${e.message}")
                } finally {
                    try { activeChannel.disconnect() } catch (_: Exception) {}
                }
            }, "EtuzaSocksUp")
            uplink.isDaemon = true
            uplink.start()

            try {
                remoteInput.copyTo(output)
                output.flush()
            } catch (e: Exception) {
                if (!client.isClosed) emitLog("WARN", "SOCKS downlink ended for $requestedTarget: ${e.message}")
            }
            try { activeChannel.disconnect() } catch (_: Exception) {}
            try { uplink.join(1000) } catch (_: InterruptedException) {}
        } catch (e: Exception) {
            if (e !is java.io.EOFException && !client.isClosed) {
                emitLog("WARN", "SOCKS relay failed at '$relayStage' for $requestedTarget (${e.javaClass.simpleName}): ${e.message}")
            }
        } finally {
            try { channel?.disconnect() } catch (_: Exception) {}
            try { client.close() } catch (_: Exception) {}
        }
    }

    private fun relayFwdUdp(
        client: Socket,
        session: com.jcraft.jsch.Session,
        requestTail: ByteArray,
        requestedTarget: String
    ) {
        var channel: ChannelDirectTCPIP? = null
        var replySent = false
        try {
            if (!session.isConnected) throw java.io.IOException("SSH session is disconnected")
            channel = session.openChannel("direct-tcpip") as ChannelDirectTCPIP
            channel.setHost("127.0.0.1")
            channel.setPort(UDPGW_REMOTE_PORT)
            channel.setOrgIPAddress("127.0.0.1")
            channel.setOrgPort(client.port)
            channel.connect(12000)

            val remoteInput = channel.inputStream
            val remoteOutput = channel.outputStream

            // Establish a fresh no-auth SOCKS5 session with the remote Hev SOCKS5 server.
            remoteOutput.write(byteArrayOf(0x05, 0x01, 0x00))
            remoteOutput.flush()
            val greeting = readExact(remoteInput, 2)
            if (greeting[0] != 0x05.toByte() || greeting[1] != 0x00.toByte()) {
                throw java.io.IOException("Remote Hev SOCKS5 relay rejected no-auth handshake")
            }

            // CMD 0x05 is Hev's FWD UDP extension; UDP datagrams then travel inside this TCP stream.
            remoteOutput.write(byteArrayOf(0x05, 0x05, 0x00) + requestTail)
            remoteOutput.flush()
            val replyHead = readExact(remoteInput, 4)
            if (replyHead[0] != 0x05.toByte()) throw java.io.IOException("Invalid remote FWD UDP SOCKS5 reply")
            val replyAddress = when (replyHead[3].toInt() and 0xff) {
                0x01 -> readExact(remoteInput, 4)
                0x03 -> {
                    val size = readExact(remoteInput, 1)[0].toInt() and 0xff
                    byteArrayOf(size.toByte()) + readExact(remoteInput, size)
                }
                0x04 -> readExact(remoteInput, 16)
                else -> throw java.io.IOException("Invalid remote FWD UDP reply address type")
            }
            val replyPort = readExact(remoteInput, 2)
            val reply = replyHead + replyAddress + replyPort
            val clientOutput = client.getOutputStream()
            clientOutput.write(reply)
            clientOutput.flush()
            replySent = true
            if (replyHead[1] != 0x00.toByte()) {
                throw java.io.IOException("Remote FWD UDP relay returned code ${replyHead[1].toInt() and 0xff}")
            }

            client.soTimeout = 0
            val activeChannel = channel ?: throw java.io.IOException("Remote Hev FWD UDP channel was not created")
            val uplink = Thread({
                try {
                    client.getInputStream().copyTo(remoteOutput)
                    remoteOutput.flush()
                } catch (e: Exception) {
                    if (!client.isClosed) emitLog("WARN", "Hev UDP-over-TCP uplink ended: ${e.message}")
                } finally {
                    try { activeChannel.disconnect() } catch (_: Exception) {}
                }
            }, "EtuzaHevUdpUp").apply { isDaemon = true; start() }

            emitLog("INFO", "Hev UDP-over-TCP relay opened for $requestedTarget")
            try {
                remoteInput.copyTo(clientOutput)
                clientOutput.flush()
            } finally {
                try { activeChannel.disconnect() } catch (_: Exception) {}
                try { uplink.join(1000) } catch (_: InterruptedException) {}
            }
        } catch (e: Exception) {
            if (!client.isClosed) {
                emitLog("WARN", "Hev UDP-over-TCP relay failed for $requestedTarget: ${e.javaClass.simpleName}: ${e.message}")
                if (!replySent) {
                    try { client.getOutputStream().write(byteArrayOf(0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0)); client.getOutputStream().flush() } catch (_: Exception) {}
                }
            }
        } finally {
            try { channel?.disconnect() } catch (_: Exception) {}
            try { client.close() } catch (_: Exception) {}
        }
    }

    private fun stopSshSocksProxy() {
        try { socksServer?.close() } catch (_: Exception) {}
        socksServer = null
        socksAcceptThread?.interrupt()
        socksAcceptThread = null
    }


    private fun connect() {
        if (isRunning.get()) return
        var stage = "DNSTT"
        try {
            uploadBytes.set(0)
            downloadBytes.set(0)
            emitLog("INFO", "Server: $serverName")
            emitLog("INFO", "DNSTT domain: $tunnelDomain")
            emitLog("INFO", "DNS resolver: $dnsServer:53")
            emitLog("INFO", "Transport: DNSTT over DNS/UDP")
            emitLog("INFO", "DNSTT local endpoint: 127.0.0.1:$dnsttPort")
            emitLog("INFO", "Tunnel path: outer DNS/UDP -> DNSTT -> SSH; TCP via SOCKS5; UDPGW is auto-detected or used when VPS permits it")
            emitLog("INFO", "SSH user: $sshUsername")
            emitLog("INFO", "SSH password and private key are hidden for security")
            emitLog("INFO", "VPN permission granted by Android")
            emitLog("INFO", "VPN connection sequence started")
            createNotificationChannel()
            acquireWakeLock()
            if (sshHost.isBlank() || sshUsername.isBlank() || sshPassword.isBlank()) {
                throw IllegalArgumentException("SSH host, username and password are required. Set SSH Host in this profile.")
            }
            if (transportType != "udp" && transportType != "dnstt") {
                throw IllegalArgumentException("This integrated engine currently supports DNSTT over UDP only; selected transport=$transportType")
            }
            // Start DNSTT while the device's ordinary network is still active.
            // DNSTT itself uses DNS/UDP; UDPGW is only an optional app-UDP enhancement.
            if (!startDnsttClient()) throw IllegalStateException("DNSTT startup failed")
            stage = "SSH"
            emitLog("INFO", "Opening SSH through DNSTT local TCP forward 127.0.0.1:$dnsttPort (profile SSH target: $sshHost:$sshPort)")
            // Mobile.newClient exposes a raw TCP stream listener, not a local SOCKS5
            // server. The DNSTT server forwards this stream to its configured SSH target.
            // Connect JSch directly to the local DNSTT endpoint; do not send a SOCKS5 greeting.
            val session = JSch().getSession(sshUsername, "127.0.0.1", dnsttPort)
            if (sshAuthMode == "keyboard-interactive") {
                session.setUserInfo(SinglePasswordKeyboardInteractive(sshPassword))
            } else {
                session.setPassword(sshPassword)
            }
            val config = Properties()
            config.setProperty("StrictHostKeyChecking", "no")
            config.setProperty(
                "PreferredAuthentications",
                if (sshAuthMode == "keyboard-interactive") "keyboard-interactive" else "password"
            )
            config.setProperty("compression.s2c", "none")
            config.setProperty("compression.c2s", "none")
            session.setConfig(config)
            session.setServerAliveInterval(15000)
            session.setServerAliveCountMax(3)
            session.connect(45000)
            if (!session.isConnected) throw IllegalStateException("SSH authentication failed")
            sshSession = session
            emitLog("INFO", "SSH $sshAuthMode authentication succeeded; starting dynamic SOCKS5 port $proxyPort")
            emitState("ssh_connected")
            startSshSocksProxy(session)
            if (!verifyTcpListener(proxyPort, "SSH SOCKS5")) throw IllegalStateException("SSH SOCKS5 listener did not start")
            // Hev tun2socks handles TCP and UDP-in-TCP; the remote relay is reached through SSH port forwarding.
            udpGatewayAvailable = isRemoteUdpGatewayListening(session)
            if (udpGatewayAvailable) {
                emitLog("INFO", "Remote Hev UDP-over-TCP relay reachable on 127.0.0.1:$UDPGW_REMOTE_PORT")
            } else {
                emitLog("WARN", "Remote Hev UDP-over-TCP relay unavailable on 127.0.0.1:$UDPGW_REMOTE_PORT; TCP will remain available but UDP relay cannot work")
            }
            stage = "TUN"
            val activeMtu = mtu.coerceAtMost(1200)
            val builder = Builder().setSession("ETUZA TUNNEL PLUS")
                .addAddress("10.8.0.2", 32).addRoute("0.0.0.0", 0)
                .addDnsServer(dnsServer).setMtu(activeMtu).setBlocking(false)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) builder.addDisallowedApplication(packageName)
            vpnInterface = builder.establish() ?: throw IllegalStateException("Android did not establish VPN TUN interface")
            emitLog("INFO", "TUN established: 10.8.0.2/32 MTU=$activeMtu DNS=$dnsServer:53; Hev SOCKS5 UDP-over-TCP")
            shouldRun.set(true)
            startPacketEngine()
            isRunning.set(true)
            updateNotification("connected")
            emitLog("INFO", "Hev TUN engine started; DNSTT -> SSH -> SOCKS5 127.0.0.1:$proxyPort -> TUN")
            emitLog("INFO", "UDP mode: Hev UDP-in-TCP via remote FWD UDP relay; no DNS-over-TCP bridge")
            emitState(if (udpGatewayAvailable) "tunnel_started" else "tunnel_tcp_only")
        } catch (e: Exception) {
            emitLog("ERROR", "$stage stage failed: ${e.message}")
            emitState(if (stage == "SSH") "ssh_failed" else if (stage == "DNSTT") "dnstt_failed" else "tunnel_failed")
            disconnect()
        }
    }

    private fun startHevTunnel() {
        val activeTun = vpnInterface ?: throw IllegalStateException("TUN interface is not established")
        val activeMtu = mtu.coerceAtMost(1200)
        val configFile = java.io.File(filesDir, "etuza-hev-socks5.yml")
        val config = """
tunnel:
  name: tun0
  mtu: $activeMtu
  ipv4: 10.8.0.2

socks5:
  address: 127.0.0.1
  port: $proxyPort
  udp: 'tcp'

misc:
  log-level: info
""".trimIndent()
        configFile.writeText(config)

        val engineFd = ParcelFileDescriptor.dup(activeTun.fileDescriptor).detachFd()
        hevEngineFd = engineFd
        val worker = Thread({
            try {
                val started = TProxyService.TProxyStartService(configFile.absolutePath, engineFd)
                if (!started) throw IllegalStateException("Hev TProxyStartService returned false")
                emitLog("INFO", "Hev SOCKS5 TUN service start accepted")
            } catch (t: Throwable) {
                emitLog("ERROR", "Hev SOCKS5 TUN start failed: ${t.javaClass.simpleName}: ${t.message}")
                if (shouldRun.get()) {
                    emitState("tunnel_failed")
                    disconnect()
                }
            }
        }, "EtuzaHevSocks5Tunnel").apply { isDaemon = true; start() }
        hevTunnelThread = worker

        var running = false
        for (attempt in 1..15) {
            try {
                if (TProxyService.TProxyIsRunning()) {
                    running = true
                    break
                }
                Thread.sleep(200)
            } catch (e: Exception) {
                throw IllegalStateException("Hev native status check failed: ${e.message}")
            }
        }
        if (!running) throw IllegalStateException("Hev SOCKS5 TUN did not enter running state")
        emitLog("INFO", "Hev SOCKS5 TUN running: MTU=$activeMtu SOCKS5=127.0.0.1:$proxyPort UDP=TCP (FWD UDP)")
    }

    private fun stopHevTunnel() {
        try {
            val stopped = TProxyService.TProxyStopService()
            emitLog("INFO", "Hev SOCKS5 TUN stop requested (result=$stopped)")
        } catch (t: Throwable) {
            emitLog("WARN", "Hev SOCKS5 TUN stop error: ${t.message}")
        }
        val worker = hevTunnelThread
        hevTunnelThread = null
        try { if (worker != null && worker !== Thread.currentThread()) worker.join(1500) } catch (_: InterruptedException) {}
        hevEngineFd?.let { fd ->
            try { ParcelFileDescriptor.adoptFd(fd).close() }
            catch (e: Exception) { emitLog("WARN", "Hev TUN fd close failed: ${e.message}") }
        }
        hevEngineFd = null
    }

    private fun startPacketEngine() {
        startHevTunnel()
        startTrafficStats()
        emitLog("INFO", "Hev packet engine active: TCP via SSH SOCKS5 CONNECT; UDP via Hev FWD UDP over TCP")
    }

    private fun runVpnLoop() {
        val vpnFd = vpnInterface?.fileDescriptor ?: return
        val inputStream = FileInputStream(vpnFd)
        val outputStream = FileOutputStream(vpnFd)
        val packet = ByteBuffer.allocate(32767)
        var lastCleanup = System.currentTimeMillis()

        try {
            while (shouldRun.get()) {
                val length = inputStream.channel.read(packet)
                if (length > 0) {
                    packet.flip()
                    val packetBytes = ByteArray(length)
                    packet.get(packetBytes)

                    val ipHeader = IPv4Header.parse(packetBytes)
                    if (ipHeader != null) {
                        when (ipHeader.protocol) {
                            6.toByte() -> processTcpPacket(ipHeader, outputStream)
                            17.toByte() -> processUdpPacket(ipHeader, outputStream, sshSession ?: return)
                            1.toByte() -> {} // ICMP discarded silently
                        }
                    }

                    packet.clear()
                } else {
                    Thread.sleep(1)
                }

                // Periodically clean up closed connections (every 10s)
                val now = System.currentTimeMillis()
                if (now - lastCleanup > 10000) {
                    lastCleanup = now
                    val closedKeys = tcpConnections.entries
                        .filter { it.value.state == TcpConnection.State.CLOSED }
                        .map { it.key }
                    for (key in closedKeys) {
                        tcpConnections.remove(key)
                    }
                    if (closedKeys.isNotEmpty()) {
                        Log.d(TAG, "Cleaned up ${closedKeys.size} closed connections, active: ${tcpConnections.size}")
                    }
                }
            }
        } catch (e: Exception) {
            if (shouldRun.get()) {
                Log.e(TAG, "VPN loop error", e)
            }
        } finally {
            try {
                inputStream.close()
                outputStream.close()
            } catch (e: Exception) {
                Log.e(TAG, "Error closing streams", e)
            }
        }
    }

    private fun processTcpPacket(ipHeader: IPv4Header, vpnOutput: FileOutputStream) {
        val tcpHeader = TCPHeader.parse(ipHeader.payload) ?: return
        val connectionId = "${ipHeader.sourceIp}:${tcpHeader.sourcePort}-${ipHeader.destinationIp}:${tcpHeader.destinationPort}"

        if (tcpHeader.isSYN && !tcpHeader.isACK) {
            // Skip if already being processed or already connected
            if (tcpConnections.containsKey(connectionId) || !pendingConnections.add(connectionId)) {
                return
            }

            val destHostAddress = ipHeader.destinationIp.hostAddress ?: run {
                pendingConnections.remove(connectionId)
                return
            }
            val clientSeqNum = tcpHeader.sequenceNumber

            // Capture connection parameters for async processing
            val srcIp = ipHeader.sourceIp
            val srcPort = tcpHeader.sourcePort
            val dstIp = ipHeader.destinationIp
            val dstPort = tcpHeader.destinationPort

            // Process SYN asynchronously to avoid blocking the VPN loop
            // Uses semaphore to limit concurrent SOCKS5 handshakes through the tunnel
            synExecutor.submit {
                try {
                    // Limit concurrent handshakes to avoid overwhelming the DNS tunnel
                    if (!handshakeSemaphore.tryAcquire(10, java.util.concurrent.TimeUnit.SECONDS)) {
                        Log.w(TAG, "Handshake queue full, dropping: $connectionId")
                        return@submit
                    }

                    try {
                        val socks5Client = Socks5Client(
                            proxyHost,
                            proxyPort,
                            destHostAddress,
                            dstPort,
                            socksUsername,
                            socksPassword
                        )

                        val tcpConnection = TcpConnection(
                            sourceIp = srcIp,
                            sourcePort = srcPort,
                            destIp = dstIp,
                            destPort = dstPort,
                            vpnOutput = vpnOutput,
                            socks5Client = socks5Client,
                            onUploadBytes = { count -> uploadBytes.addAndGet(count) },
                            onDownloadBytes = { count -> downloadBytes.addAndGet(count) }
                        )

                        if (tcpConnection.handleSyn(clientSeqNum)) {
                            tcpConnections[connectionId] = tcpConnection
                            Log.d(TAG, "New TCP connection: $connectionId")
                        } else {
                            Log.e(TAG, "Failed to establish connection: $connectionId")
                        }
                    } finally {
                        handshakeSemaphore.release()
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "Error processing SYN for $connectionId", e)
                } finally {
                    pendingConnections.remove(connectionId)
                }
            }
        } else if (tcpHeader.isFIN) {
            tcpConnections[connectionId]?.handleFin(tcpHeader.sequenceNumber)
            tcpConnections.remove(connectionId)
        } else if (tcpHeader.isRST) {
            tcpConnections[connectionId]?.close()
            tcpConnections.remove(connectionId)
        } else if (tcpHeader.isACK) {
            // ACK packet (possibly with data)
            tcpConnections[connectionId]?.handleAck(
                tcpHeader.sequenceNumber,
                tcpHeader.acknowledgmentNumber,
                tcpHeader.payload
            )
        }
    }


    private fun processUdpPacket(ipHeader: IPv4Header, vpnOutput: FileOutputStream, session: com.jcraft.jsch.Session) {
        val udpHeader = UDPHeader.parse(ipHeader.payload) ?: return
        if (udpHeader.destinationPort != 53) return
        if (!session.isConnected) {
            emitLog("WARN", "DNS UDP bridge skipped: SSH session is disconnected")
            return
        }
        Thread({
            var channel: ChannelDirectTCPIP? = null
            try {
                channel = session.openChannel("direct-tcpip") as ChannelDirectTCPIP
                channel.setHost(dnsServer)
                channel.setPort(53)
                channel.setOrgIPAddress("127.0.0.1")
                channel.setOrgPort(0)
                channel.connect(12000)
                val output = channel.outputStream
                val input = channel.inputStream
                val query = udpHeader.payload
                if (query.isEmpty() || query.size > 4096) throw java.io.IOException("Invalid DNS query size ${query.size}")
                output.write((query.size ushr 8) and 0xff)
                output.write(query.size and 0xff)
                output.write(query)
                output.flush()
                val sizeBytes = readExact(input, 2)
                val responseSize = ((sizeBytes[0].toInt() and 0xff) shl 8) or (sizeBytes[1].toInt() and 0xff)
                if (responseSize <= 0 || responseSize > 4096) throw java.io.IOException("Invalid DNS response size $responseSize")
                val responseData = readExact(input, responseSize)
                uploadBytes.addAndGet(query.size.toLong())
                downloadBytes.addAndGet(responseData.size.toLong())
                val responseUdp = UDPHeader(53, udpHeader.sourcePort, 8 + responseData.size, 0, responseData)
                val responseIp = IPv4Header(4, 5, 20 + 8 + responseData.size, (ipHeader.identification + 1) and 0xffff, 0, 0, 64, 17, 0, ipHeader.destinationIp, ipHeader.sourceIp, responseUdp.toByteArray(ipHeader.destinationIp, ipHeader.sourceIp))
                synchronized(vpnOutput) {
                    vpnOutput.write(responseIp.toByteArrayForUdp())
                    vpnOutput.flush()
                }
            } catch (e: Exception) {
                if (shouldRun.get()) emitLog("WARN", "DNS UDP bridge failed via SSH direct-tcpip to $dnsServer:53: ${e.javaClass.simpleName}: ${e.message}")
            } finally {
                try { channel?.disconnect() } catch (_: Exception) {}
            }
        }, "EtuzaDnsUdpBridge").apply { isDaemon = true; start() }
    }

    private fun startTrafficStats() {
        trafficStatsThread?.interrupt()
        trafficStatsThread = Thread {
            var previousUpload = 0L
            var previousDownload = 0L
            while (shouldRun.get()) {
                try {
                    Thread.sleep(1000)
                    val hevStats = try { TProxyService.TProxyGetStats() } catch (_: Throwable) { longArrayOf() }
                    val currentUpload = hevStats.getOrNull(1) ?: uploadBytes.get()
                    val currentDownload = hevStats.getOrNull(3) ?: downloadBytes.get()
                    uploadBytes.set(currentUpload)
                    downloadBytes.set(currentDownload)
                    val upDelta = (currentUpload - previousUpload).coerceAtLeast(0)
                    val downDelta = (currentDownload - previousDownload).coerceAtLeast(0)
                    previousUpload = currentUpload
                    previousDownload = currentDownload
                    android.os.Handler(android.os.Looper.getMainLooper()).post {
                        MainActivity.eventSink?.success("traffic|$upDelta|$downDelta|$currentUpload|$currentDownload")
                    }
                } catch (_: InterruptedException) {
                    break
                }
            }
        }.apply { name = "EtuzaTrafficStats"; start() }
    }

    private fun disconnect() {
        shouldRun.set(false)
        trafficStatsThread?.interrupt()
        trafficStatsThread = null
        emitLog("INFO", "Stopping TUN, SSH and DNSTT components")
        runningThread?.interrupt()
        runningThread = null
        stopHevTunnel()
        pendingConnections.clear()
        synExecutor.shutdownNow()
        tcpConnections.values.forEach { it.close() }
        tcpConnections.clear()
        try { vpnInterface?.close() } catch (e: Exception) { Log.w(TAG, "TUN close: ${e.message}") }
        vpnInterface = null
        stopSshSocksProxy()
        try { sshSession?.disconnect() } catch (e: Exception) { Log.w(TAG, "SSH close: ${e.message}") }
        sshSession = null
        stopDnsttClient()
        releaseWakeLock()
        isRunning.set(false)
        emitState("disconnected")
        stopForeground(STOP_FOREGROUND_REMOVE)
        getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
        stopSelf()
    }

    override fun onDestroy() {
        disconnect()
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                "DNSTT VPN Connection",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Shows when VPN is connected"
                setShowBadge(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                enableVibration(false)
                setSound(null, null)
            }

            val notificationManager = getSystemService(NotificationManager::class.java)
            notificationManager.createNotificationChannel(channel)
        }
    }

    private fun createNotification(state: String = "connecting"): Notification {
        // Intent to open the app when notification is clicked
        val openAppIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // Intent to disconnect VPN
        val disconnectIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, DnsttVpnService::class.java).apply {
                action = ACTION_STOP
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // Use correct protocol name based on transport type
        val protocolName = "DNSTT"

        val (title, text, icon) = when (state) {
            "connecting" -> Triple(
                "$protocolName VPN Connecting...",
                "Establishing tunnel via $dnsServer",
                android.R.drawable.ic_popup_sync
            )
            "connected" -> Triple(
                "$protocolName VPN Connected",
                "Tunneling via $dnsServer",
                android.R.drawable.ic_lock_lock
            )
            "disconnecting" -> Triple(
                "$protocolName VPN Disconnecting...",
                "Closing tunnel",
                android.R.drawable.ic_popup_sync
            )
            else -> Triple(
                "$protocolName VPN",
                "Status: $state",
                android.R.drawable.ic_lock_lock
            )
        }

        val builder = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(icon)
            .setContentIntent(openAppIntent)
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setShowWhen(false)
            .setOnlyAlertOnce(true)
            .setAutoCancel(false)
            .setSilent(true)

        // Add disconnect action only when connected
        if (state == "connected") {
            builder.addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Disconnect",
                disconnectIntent
            )
        }

        return builder.build()
    }

    private fun updateNotification(state: String) {
        val notificationManager = getSystemService(NotificationManager::class.java)
        notificationManager.notify(NOTIFICATION_ID, createNotification(state))
    }

    private fun acquireWakeLock() {
        if (wakeLock == null) {
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "DnsttVpnService::WakeLock"
            )
        }
        wakeLock?.let {
            if (!it.isHeld) {
                it.acquire()
                Log.d(TAG, "Wake lock acquired")
            }
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let {
            if (it.isHeld) {
                it.release()
                Log.d(TAG, "Wake lock released")
            }
        }
        wakeLock = null
    }

    override fun onRevoke() {
        disconnect()
        super.onRevoke()
    }
}


private class SinglePasswordKeyboardInteractive(
    private val secret: String
) : UserInfo, UIKeyboardInteractive {
    override fun getPassphrase(): String? = null
    override fun getPassword(): String = secret
    override fun promptPassword(message: String?): Boolean = true
    override fun promptPassphrase(message: String?): Boolean = false
    override fun promptYesNo(message: String?): Boolean = true
    override fun showMessage(message: String?) = Unit

    override fun promptKeyboardInteractive(
        destination: String?,
        name: String?,
        instruction: String?,
        prompt: Array<String>?,
        echo: BooleanArray?
    ): Array<String>? {
        // This profile stores one secret, so only a single prompt can be answered safely.
        if (prompt == null || prompt.size != 1) return null
        return arrayOf(secret)
    }
}

data class IPv4Header(
    val version: Int,
    val ihl: Int,
    val totalLength: Int,
    val identification: Int,
    val flags: Int,
    val fragmentOffset: Int,
    val ttl: Int,
    val protocol: Byte,
    var headerChecksum: Int,
    val sourceIp: InetAddress,
    val destinationIp: InetAddress,
    val payload: ByteArray
) {
    companion object {
        fun parse(data: ByteArray): IPv4Header? {
            if (data.size < 20) return null
            val buffer = ByteBuffer.wrap(data)
            
            val versionAndIhl = buffer.get().toInt()
            val version = versionAndIhl shr 4
            val ihl = versionAndIhl and 0x0F
            if (ihl < 5) return null

            buffer.get() // DSCP & ECN
            val totalLength = buffer.short.toInt() and 0xFFFF
            val identification = buffer.short.toInt() and 0xFFFF
            val flagsAndFragment = buffer.short.toInt() and 0xFFFF
            val flags = flagsAndFragment shr 13
            val fragmentOffset = flagsAndFragment and 0x1FFF
            val ttl = buffer.get().toInt() and 0xFF
            val protocol = buffer.get()
            val headerChecksum = buffer.short.toInt() and 0xFFFF

            val sourceIpBytes = ByteArray(4)
            buffer.get(sourceIpBytes)
            val sourceIp = InetAddress.getByAddress(sourceIpBytes)

            val destIpBytes = ByteArray(4)
            buffer.get(destIpBytes)
            val destinationIp = InetAddress.getByAddress(destIpBytes)
            
            val payload = data.copyOfRange(ihl * 4, totalLength)

            return IPv4Header(
                version, ihl, totalLength, identification, flags,
                fragmentOffset, ttl, protocol, headerChecksum, sourceIp, destinationIp, payload
            )
        }
    }
    
    fun buildPacket(tcpHeader: TCPHeader): ByteArray {
         val ipHeaderBytes = toByteArray()
         val tcpHeaderBytes = tcpHeader.toByteArray(sourceIp, destinationIp)
         return ipHeaderBytes + tcpHeaderBytes
    }

    fun toByteArrayForUdp(): ByteArray {
        val ipHeaderSize = ihl * 4
        val buffer = ByteBuffer.allocate(ipHeaderSize)
        buffer.put(((version shl 4) or ihl).toByte())
        buffer.put(0) // DSCP & ECN
        buffer.putShort(totalLength.toShort())
        buffer.putShort(identification.toShort())
        buffer.putShort(((flags shl 13) or fragmentOffset).toShort())
        buffer.put(ttl.toByte())
        buffer.put(protocol)
        buffer.putShort(0) // Checksum placeholder
        buffer.put(sourceIp.address)
        buffer.put(destinationIp.address)

        // Calculate IP header checksum
        val array = buffer.array()
        val checksum = calculateChecksum(array, 0, ipHeaderSize)
        buffer.putShort(10, checksum.toShort())

        return array + payload
    }

    private fun toByteArray(): ByteArray {
        val buffer = ByteBuffer.allocate(ihl * 4)
        buffer.put(((version shl 4) or ihl).toByte())
        buffer.put(0) // DSCP & ECN
        buffer.putShort(totalLength.toShort())
        buffer.putShort(identification.toShort())
        buffer.putShort(((flags shl 13) or fragmentOffset).toShort())
        buffer.put(ttl.toByte())
        buffer.put(protocol)
        buffer.putShort(0) // Checksum placeholder

        buffer.put(sourceIp.address)
        buffer.put(destinationIp.address)

        // Calculate checksum
        val array = buffer.array()
        val checksum = calculateChecksum(array, 0, buffer.position())
        buffer.putShort(10, checksum.toShort())

        return array
    }
}

data class TCPHeader(
    val sourcePort: Int,
    val destinationPort: Int,
    val sequenceNumber: Long,
    val acknowledgmentNumber: Long,
    val dataOffset: Int,
    val flags: Int,
    val windowSize: Int,
    var checksum: Int,
    val urgentPointer: Int,
    val payload: ByteArray
) {
    companion object {
        const val FLAG_FIN = 1
        const val FLAG_SYN = 2
        const val FLAG_RST = 4
        const val FLAG_PSH = 8
        const val FLAG_ACK = 16
        const val FLAG_URG = 32

        fun parse(data: ByteArray): TCPHeader? {
            if (data.size < 20) return null
            val buffer = ByteBuffer.wrap(data)

            val sourcePort = buffer.short.toInt() and 0xFFFF
            val destinationPort = buffer.short.toInt() and 0xFFFF
            val sequenceNumber = buffer.int.toLong() and 0xFFFFFFFF
            val acknowledgmentNumber = buffer.int.toLong() and 0xFFFFFFFF
            val dataOffsetAndFlags = buffer.short.toInt() and 0xFFFF
            val dataOffset = (dataOffsetAndFlags shr 12) and 0xF
            val flags = dataOffsetAndFlags and 0x1FF
            val windowSize = buffer.short.toInt() and 0xFFFF
            val checksum = buffer.short.toInt() and 0xFFFF
            val urgentPointer = buffer.short.toInt() and 0xFFFF

            val payload = data.copyOfRange(dataOffset * 4, data.size)

            return TCPHeader(
                sourcePort, destinationPort, sequenceNumber, acknowledgmentNumber,
                dataOffset, flags, windowSize, checksum, urgentPointer, payload
            )
        }
    }
    
    val isFIN: Boolean get() = (flags and FLAG_FIN) != 0
    val isSYN: Boolean get() = (flags and FLAG_SYN) != 0
    val isRST: Boolean get() = (flags and FLAG_RST) != 0
    val isACK: Boolean get() = (flags and FLAG_ACK) != 0

    fun toByteArray(sourceIp: InetAddress, destIp: InetAddress): ByteArray {
        val tcpLength = (dataOffset * 4) + payload.size
        val buffer = ByteBuffer.allocate(tcpLength)

        buffer.putShort(sourcePort.toShort())
        buffer.putShort(destinationPort.toShort())
        buffer.putInt(sequenceNumber.toInt())
        buffer.putInt(acknowledgmentNumber.toInt())
        buffer.putShort(((dataOffset shl 12) or flags).toShort())
        buffer.putShort(windowSize.toShort())
        buffer.putShort(0) // Checksum placeholder
        buffer.putShort(urgentPointer.toShort())
        buffer.put(payload)

        // Calculate checksum
        val array = buffer.array()
        val pseudoHeader = createPseudoHeader(sourceIp, destIp, tcpLength)
        val checksum = calculateChecksum(pseudoHeader + array, 0, pseudoHeader.size + array.size)
        buffer.putShort(16, checksum.toShort())

        return array
    }
    
     private fun createPseudoHeader(sourceIp: InetAddress, destIp: InetAddress, tcpLength: Int): ByteArray {
        val buffer = ByteBuffer.allocate(12)
        buffer.put(sourceIp.address)
        buffer.put(destIp.address)
        buffer.put(0.toByte())
        buffer.put(6.toByte()) // Protocol TCP
        buffer.putShort(tcpLength.toShort())
        return buffer.array()
    }
}

fun calculateChecksum(data: ByteArray, offset: Int, length: Int): Int {
    var sum = 0
    var i = offset
    while (i < length - 1) {
        val word = ((data[i].toInt() and 0xFF) shl 8) or (data[i + 1].toInt() and 0xFF)
        sum += word
        i += 2
    }
    if (length % 2 != 0) {
        sum += (data[length - 1].toInt() and 0xFF) shl 8
    }
    while (sum shr 16 > 0) {
        sum = (sum and 0xFFFF) + (sum shr 16)
    }
    return sum.inv() and 0xFFFF
}

data class UDPHeader(
    val sourcePort: Int,
    val destinationPort: Int,
    val length: Int,
    var checksum: Int,
    val payload: ByteArray
) {
    companion object {
        fun parse(data: ByteArray): UDPHeader? {
            if (data.size < 8) return null
            val buffer = ByteBuffer.wrap(data)

            val sourcePort = buffer.short.toInt() and 0xFFFF
            val destinationPort = buffer.short.toInt() and 0xFFFF
            val length = buffer.short.toInt() and 0xFFFF
            val checksum = buffer.short.toInt() and 0xFFFF

            val payload = if (data.size > 8) data.copyOfRange(8, minOf(length, data.size)) else ByteArray(0)

            return UDPHeader(sourcePort, destinationPort, length, checksum, payload)
        }
    }

    fun toByteArray(sourceIp: InetAddress, destIp: InetAddress): ByteArray {
        val buffer = ByteBuffer.allocate(8 + payload.size)
        buffer.putShort(sourcePort.toShort())
        buffer.putShort(destinationPort.toShort())
        buffer.putShort((8 + payload.size).toShort())
        buffer.putShort(0) // Checksum placeholder
        buffer.put(payload)

        // Calculate UDP checksum with pseudo-header
        val array = buffer.array()
        val pseudoHeader = createUdpPseudoHeader(sourceIp, destIp, 8 + payload.size)
        val checksum = calculateChecksum(pseudoHeader + array, 0, pseudoHeader.size + array.size)
        buffer.putShort(6, checksum.toShort())

        return array
    }

    private fun createUdpPseudoHeader(sourceIp: InetAddress, destIp: InetAddress, udpLength: Int): ByteArray {
        val buffer = ByteBuffer.allocate(12)
        buffer.put(sourceIp.address)
        buffer.put(destIp.address)
        buffer.put(0.toByte())
        buffer.put(17.toByte()) // Protocol UDP
        buffer.putShort(udpLength.toShort())
        return buffer.array()
    }
}