package com.etuza.tunnelplus.engine.dnstt

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Log
import com.etuza.engine.api.IEtuzaEngine
import com.dnstt.vpn.EngineModuleInstaller
import mobile.Mobile

class DnsttEngineService : Service() {
    companion object {
        private const val TAG = "EtuzaDnsttEngine"
        private const val API_VERSION = 2
    }

    @Volatile private var client: mobile.DnsttClient? = null
    @Volatile private var engineLastError: String = ""

    private val binder = object : IEtuzaEngine.Stub() {
        override fun getProtocolVersion(): Int = API_VERSION
        override fun getEngineId(): String = "dnstt"

        @Synchronized
        override fun startDnstt(
            dnsServer: String,
            tunnelDomain: String,
            publicKeyHex: String,
            listenAddress: String
        ): Boolean {
            stopCurrent()
            if (dnsServer.isBlank() || tunnelDomain.isBlank() || publicKeyHex.isBlank() || listenAddress.isBlank()) {
                engineLastError = "DNSTT resolver, domain, public key and local TCP endpoint are required."
                return false
            }
            return try {
                // Load the verified Go library in :dnstt_engine, not the UI process.
                EngineModuleInstaller.ensureLoaded(applicationContext, "dnstt", loadLibrary = true)
                val next = Mobile.newClient(dnsServer, tunnelDomain, publicKeyHex, listenAddress)
                client = next
                next.start()
                if (next.isRunning != true) {
                    throw IllegalStateException("DNSTT did not enter running state.")
                }
                engineLastError = ""
                Log.i(TAG, "DNSTT engine started on $listenAddress")
                true
            } catch (error: LinkageError) {
                engineLastError = "DNSTT native engine could not be loaded: ${error.message ?: error.javaClass.simpleName}"
                Log.e(TAG, "DNSTT native engine linkage failed: $engineLastError", error)
                stopCurrent()
                false
            } catch (error: Exception) {
                engineLastError = error.message ?: error.javaClass.simpleName
                Log.e(TAG, "DNSTT engine startup failed: $engineLastError", error)
                stopCurrent()
                false
            }
        }

        override fun startSlipstream(
            domain: String,
            dnsServer: String,
            preferredPort: Int,
            authoritative: Boolean,
            resolverCandidates: Array<out String>,
            keepAliveInterval: Int,
            congestionControl: String,
            gso: Boolean
        ): Boolean {
            engineLastError = "This service contains the DNSTT engine only."
            return false
        }

        override fun startXray(configJson: String, tunFile: ParcelFileDescriptor): Boolean {
            engineLastError = "This service contains the DNSTT engine only."
            return false
        }

        override fun getBoundPort(): Int = 0
        override fun getLastError(): String = engineLastError
        @Synchronized
        override fun isRunning(): Boolean = client?.isRunning == true
        override fun updateKeepAliveInterval(intervalMs: Int): Boolean = false

        @Synchronized
        override fun stopEngine() {
            stopCurrent()
        }
    }

    @Synchronized
    private fun stopCurrent() {
        val current = client
        client = null
        try {
            current?.stop()
            if (current != null) Thread.sleep(250)
        } catch (error: LinkageError) {
            Log.e(TAG, "DNSTT native stop linkage warning: ${error.message}", error)
        } catch (error: Exception) {
            Log.w(TAG, "DNSTT stop warning: ${error.message}")
        }
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onUnbind(intent: Intent?): Boolean {
        stopCurrent()
        return false
    }

    override fun onDestroy() {
        stopCurrent()
        super.onDestroy()
    }
}
