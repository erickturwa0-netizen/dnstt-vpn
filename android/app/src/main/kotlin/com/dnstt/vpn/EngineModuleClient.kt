package com.dnstt.vpn

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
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
        const val API_VERSION = 2

        fun isInstalledAndTrusted(context: Context, engineId: String, minimumVersionCode: Long): Boolean =
            minimumVersionCode <= BuildConfig.VERSION_CODE.toLong() &&
                EngineModuleInstaller.isInstalled(context.applicationContext, engineId)

        fun bind(context: Context, engineId: String, timeoutSeconds: Long = 15): EngineModuleClient {
            val appContext = context.applicationContext
            val normalizedId = engineId.trim().lowercase()
            val serviceClassName = when (normalizedId) {
                "dnstt" -> "com.etuza.tunnelplus.engine.dnstt.DnsttEngineService"
                "slipstream" -> "com.etuza.tunnelplus.engine.slipstream.SlipstreamEngineService"
                "xray" -> "com.etuza.tunnelplus.engine.xray.XrayEngineService"
                else -> throw IllegalArgumentException("Unsupported ETUZA engine: $engineId")
            }

            // Use an explicit component name instead of Class.forName(). This keeps
            // the engine implementation class out of the VPN/UI process; Android
            // loads it only inside its declared :dnstt_engine/:slipstream_engine/
            // :xray_engine process.
            val serviceIntent = Intent().setClassName(appContext.packageName, serviceClassName)
            val latch = CountDownLatch(1)
            @Volatile var connected: IEtuzaEngine? = null
            @Volatile var failed = false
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

            if (!appContext.bindService(serviceIntent, serviceConnection, Context.BIND_AUTO_CREATE)) {
                throw IllegalStateException("Android refused to start the in-app $normalizedId engine service.")
            }
            val ready = try {
                latch.await(timeoutSeconds.coerceIn(1, 60), TimeUnit.SECONDS)
            } catch (error: InterruptedException) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                Thread.currentThread().interrupt()
                throw IllegalStateException("Waiting for the $normalizedId engine service was interrupted.", error)
            }
            if (!ready || failed || connected == null) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw IllegalStateException("Timed out connecting to the in-app $normalizedId engine service.")
            }
            val remote = connected!!
            try {
                if (remote.getProtocolVersion() != API_VERSION || remote.getEngineId() != normalizedId) {
                    throw IllegalStateException("The $normalizedId engine module API is incompatible with this app.")
                }
            } catch (error: Exception) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw error
            } catch (error: LinkageError) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw IllegalStateException("The $normalizedId engine service has a native/class-linkage problem: ${error.message}", error)
            }
            return EngineModuleClient(appContext, serviceConnection, remote)
        }
    }
}
