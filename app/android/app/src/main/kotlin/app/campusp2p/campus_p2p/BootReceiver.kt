package app.campusp2p.campus_p2p

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Brings the service back after a reboot or an update, if the user left it on. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val expected = intent.action == Intent.ACTION_BOOT_COMPLETED ||
            intent.action == Intent.ACTION_MY_PACKAGE_REPLACED
        if (expected && CoreService.isEnabled(context)) CoreService.start(context)
    }
}
