package com.dnstt.vpn

import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build

class EngineInstallReceiver : android.content.BroadcastReceiver() {
    companion object {
        const val ACTION_ENGINE_INSTALL = "com.dnstt.vpn.ENGINE_INSTALL_STATUS"
        const val PREF_STATE = "state"
        const val PREF_APK_PATH = "apk_path"
        const val PREF_ENGINE_ID = "engine_id"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_ENGINE_INSTALL) return
        val prefs = context.getSharedPreferences(EngineModuleInstaller.PREFS, Context.MODE_PRIVATE)
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val confirmation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT) as? Intent
                }
                confirmation?.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)?.let { context.startActivity(it) }
                prefs.edit().putString(PREF_STATE, "awaiting_confirmation").apply()
            }
            PackageInstaller.STATUS_SUCCESS -> {
                val path = prefs.getString(PREF_APK_PATH, null)
                path?.let { java.io.File(it).delete() }
                prefs.edit().putString(PREF_STATE, "installed").remove(PREF_APK_PATH).apply()
            }
            else -> {
                val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: "Android installer rejected the engine package."
                prefs.edit().putString(PREF_STATE, "failed").putString("error", message).apply()
            }
        }
    }
}
