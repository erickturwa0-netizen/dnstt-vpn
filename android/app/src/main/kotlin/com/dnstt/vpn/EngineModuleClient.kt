package com.dnstt.vpn

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.IBinder
import com.etuza.engine.api.IEtuzaEngine
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class EngineModuleClient private constructor(
    private val context: Context,
    private val connection: ServiceConnection,
    val remote: IEtuzaEngine
) {
    fun close() {
        try { context.unbindService(connection) } catch (_: Exception) {}
    }

    companion object {
        const val API_VERSION = 1
        const val DNSTT_PACKAGE = "com.etuza.tunnelplus.engine.dnstt"
        const val SLIPSTREAM_PACKAGE = "com.etuza.tunnelplus.engine.slipstream"
        const val XRAY_PACKAGE = "com.etuza.tunnelplus.engine.xray"
        const val HYSTERIA2_PACKAGE = "com.etuza.tunnelplus.engine.hysteria2"

        fun packageFor(engineId: String): String = when (engineId.lowercase()) {
            "dnstt" -> DNSTT_PACKAGE
            "slipstream" -> SLIPSTREAM_PACKAGE
            "xray" -> XRAY_PACKAGE
            "hysteria2" -> HYSTERIA2_PACKAGE
            else -> throw IllegalArgumentException("Unknown ETUZA engine: $engineId")
        }

        @Suppress("DEPRECATION")
        private fun signatures(context: Context, packageName: String): Set<String> {
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                PackageManager.GET_SIGNING_CERTIFICATES
            } else {
                PackageManager.GET_SIGNATURES
            }
            val info = context.packageManager.getPackageInfo(packageName, flags)
            val certs = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.signingInfo?.apkContentsSigners
            } else {
                info.signatures
            }
            return certs?.map { signature ->
                java.security.MessageDigest.getInstance("SHA-256").digest(signature.toByteArray())
                    .joinToString("") { "%02x".format(it) }
            }?.toSet() ?: emptySet()
        }

        @Suppress("DEPRECATION")
        fun isInstalledAndTrusted(context: Context, engineId: String, minimumVersionCode: Long): Boolean {
            return try {
                val packageName = packageFor(engineId)
                val info = context.packageManager.getPackageInfo(packageName, 0)
                val installedVersion = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    info.longVersionCode
                } else {
                    info.versionCode.toLong()
                }
                val expected = signatures(context, context.packageName)
                val actual = signatures(context, packageName)
                installedVersion >= minimumVersionCode && expected.isNotEmpty() && actual == expected
            } catch (_: Exception) {
                false
            }
        }

        fun bind(context: Context, engineId: String, timeoutSeconds: Long = 15): EngineModuleClient {
            val appContext = context.applicationContext
            val packageName = packageFor(engineId)
            require(isInstalledAndTrusted(appContext, engineId, 1L)) {
                "The signed ETUZA $engineId engine module is not installed. Reconnect to download it from the official ETUZA GitHub Release."
            }
            val serviceClass = when (engineId.lowercase()) {
                "dnstt" -> "com.etuza.tunnelplus.engine.dnstt.DnsttEngineService"
                "slipstream" -> "com.etuza.tunnelplus.engine.slipstream.SlipstreamEngineService"
                "xray" -> "com.etuza.tunnelplus.engine.xray.XrayEngineService"
                "hysteria2" -> "com.etuza.tunnelplus.engine.hysteria2.Hysteria2EngineService"
                else -> throw IllegalArgumentException("Unknown ETUZA engine: $engineId")
            }
            val latch = CountDownLatch(1)
            var connected: IEtuzaEngine? = null
            var failed = false
            val serviceConnection = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                    connected = IEtuzaEngine.Stub.asInterface(service)
                    latch.countDown()
                }
                override fun onServiceDisconnected(name: ComponentName?) {
                    connected = null
                }
                override fun onBindingDied(name: ComponentName?) {
                    failed = true
                    latch.countDown()
                }
                override fun onNullBinding(name: ComponentName?) {
                    failed = true
                    latch.countDown()
                }
            }
            val intent = Intent("com.etuza.tunnelplus.engine.BIND")
                .setComponent(ComponentName(packageName, serviceClass))
            if (!appContext.bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)) {
                throw IllegalStateException("Android refused to bind the ETUZA $engineId engine service.")
            }
            if (!latch.await(timeoutSeconds, TimeUnit.SECONDS) || failed || connected == null) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw IllegalStateException("Timed out connecting to the signed ETUZA $engineId engine service.")
            }
            val remote = connected!!
            if (remote.getProtocolVersion() != API_VERSION || remote.getEngineId() != engineId) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw IllegalStateException("The installed ETUZA $engineId engine has an incompatible service protocol.")
            }
            return EngineModuleClient(appContext, serviceConnection, remote)
        }
    }
}
