package com.flutteriptv.flutter_iptv

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.util.Log

class TvBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED || !isEnabled(context)) return

        val launchIntent = Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            context.startActivity(launchIntent)
        } catch (error: RuntimeException) {
            Log.w(TAG, "Unable to open Lotus IPTV at boot", error)
        }
    }

    companion object {
        private const val TAG = "TvBootReceiver"

        internal fun isEnabled(context: Context): Boolean {
            val receiver = ComponentName(context, TvBootReceiver::class.java)
            return context.packageManager.getComponentEnabledSetting(receiver) ==
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
        }

        internal fun setEnabled(context: Context, enabled: Boolean) {
            val receiver = ComponentName(context, TvBootReceiver::class.java)
            val state = if (enabled) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
            context.packageManager.setComponentEnabledSetting(
                receiver, state, PackageManager.DONT_KILL_APP
            )
        }
    }
}
