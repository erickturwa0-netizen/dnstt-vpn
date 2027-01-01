package com.dnstt.vpn

import android.app.Service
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
    fun close() { try { context.unbindService(connection) } catch (_: Exception) {} }

    companion object {
        const val API_VERSION = 2

        @Suppress("UNUSED_PARAMETER")
        fun isInstalledAndTrusted(context: Context, engineId: String, minimumVersionCode: Long): Boolean =
            EngineModuleInstaller.isSupported(engineId)

        fun bind(context: Context, engineId: String, timeoutSeconds: Long = 15): EngineModuleClient {
            val appContext = context.applicationContext
            val normalizedId = engineId.trim().lowercase()
            val serviceClassName = when (normalizedId) {
                "dnstt" -> "com.etuza.tunnelplus.engine.dnstt.DnsttEngineService"
                "slipstream" -> "com.etuza.tunnelplus.engine.slipstream.SlipstreamEngineService"
                "xray" -> "com.etuza.tunnelplus.engine.xray.XrayEngineService"
                else -> throw IllegalArgumentException("Unsupported ETUZA engine: $engineId")
            }
            // Xray loads its gomobile library only inside the isolated :xray_engine process.
            if (normalizedId != "xray") EngineModuleInstaller.ensureLoaded(appContext, normalizedId)
            val serviceClass = Class.forName(serviceClassName).asSubclass(Service::class.java)
            val latch = CountDownLatch(1)
            var connected: IEtuzaEngine? = null
            var failed = false
            val serviceConnection = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                    connected = IEtuzaEngine.Stub.asInterface(service)
                    latch.countDown()
                }
                override fun onServiceDisconnected(name: ComponentName?) { connected = null }
                override fun onBindingDied(name: ComponentName?) { failed = true; latch.countDown() }
                override fun onNullBinding(name: ComponentName?) { failed = true; latch.countDown() }
            }
            if (!appContext.bindService(Intent(appContext, serviceClass), serviceConnection, Context.BIND_AUTO_CREATE)) {
                throw IllegalStateException("Android refused to start the in-app $normalizedId engine service.")
            }
            if (!latch.await(timeoutSeconds, TimeUnit.SECONDS) || failed || connected == null) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw IllegalStateException("Timed out connecting to the in-app $normalizedId engine service.")
            }
            val remote = connected!!
            if (remote.getProtocolVersion() != API_VERSION || remote.getEngineId() != normalizedId) {
                try { appContext.unbindService(serviceConnection) } catch (_: Exception) {}
                throw IllegalStateException("The $normalizedId engine module API is incompatible with this app.")
            }
            return EngineModuleClient(appContext, serviceConnection, remote)
        }
    }
}
