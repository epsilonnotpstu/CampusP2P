package app.campusp2p.campus_p2p

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AppOpsManager
import android.app.NotificationManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.os.PowerManager
import android.os.Process
import android.provider.Settings
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** The `campusp2p/host` channel. Lives as long as the engine. Main thread only. */
class HostChannel(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "campusp2p/host")
    private val wifi = WifiBinder(context) { channel.invokeMethod("networkChanged", null) }
    private val notificationResults = mutableListOf<MethodChannel.Result>()
    private var activity: Activity? = null
    private var secureScreen = false

    init {
        channel.setMethodCallHandler(this)
        wifi.register()
    }

    fun attach(newActivity: Activity) {
        activity = newActivity
        applySecureScreen()
    }

    fun detach(oldActivity: Activity) {
        if (activity !== oldActivity) return
        activity = null
        // The dialog's answer can no longer reach us, but Dart is still waiting.
        finishNotificationRequest()
    }

    fun wake() = channel.invokeMethod("wake", null)

    fun stopRequested() = channel.invokeMethod("stopRequested", null)

    fun finishNotificationRequest() {
        val waiting = notificationResults.toList()
        notificationResults.clear()
        val allowed = notificationsAllowed()
        waiting.forEach { it.success(allowed) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "networkInfo" -> result.success(wifi.info())
            "startService" -> result.success(CoreService.enable(context))
            "stopService" -> {
                CoreService.disable(context)
                result.success(null)
            }
            "isIgnoringBattery" -> result.success(isIgnoringBattery())
            "requestIgnoreBattery" -> result.success(requestIgnoreBattery())
            "autostartBlocked" -> result.success(autostartBlocked())
            "openAutostart" -> result.success(openAutostart())
            "requestNotifications" -> requestNotifications(result)
            "setLanguage" -> {
                val code = call.arguments as? String
                if (code == null) {
                    result.error("bad-arguments", null, null)
                } else {
                    CoreService.setLanguage(context, code)
                    result.success(null)
                }
            }
            "copySensitive" -> {
                val text = call.arguments as? String
                if (text == null) {
                    result.error("bad-arguments", null, null)
                } else {
                    copySensitive(text)
                    result.success(null)
                }
            }
            "setSecureScreen" -> {
                val secure = call.arguments as? Boolean
                if (secure == null) {
                    result.error("bad-arguments", null, null)
                } else {
                    secureScreen = secure
                    applySecureScreen()
                    result.success(null)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun copySensitive(text: String) {
        val clip = ClipData.newPlainText("CampusP2P", text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            // ClipDescription.EXTRA_IS_SENSITIVE, a constant only since Android 13.
            clip.description.extras =
                PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
        }
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
    }

    private fun applySecureScreen() {
        val window = activity?.window ?: return
        if (secureScreen) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    private fun isIgnoringBattery(): Boolean =
        context.getSystemService(PowerManager::class.java)
            .isIgnoringBatteryOptimizations(context.packageName)

    /**
     * Xiaomi phones start no app after a reboot unless the user allows it, and
     * nothing tells the app. True only if we know that it is blocked.
     */
    private fun autostartBlocked(): Boolean {
        if (!Build.MANUFACTURER.equals("Xiaomi", ignoreCase = true)) return false
        return try {
            val mode = AppOpsManager::class.java
                .getMethod("checkOpNoThrow", Integer.TYPE, Integer.TYPE, String::class.java)
                .invoke(
                    context.getSystemService(AppOpsManager::class.java),
                    MIUI_OP_AUTO_START,
                    Process.myUid(),
                    context.packageName,
                )
            mode != AppOpsManager.MODE_ALLOWED
        } catch (e: Exception) {
            false // not a MIUI system, or one that works differently
        }
    }

    /** Xiaomi's list of apps, or our page in the settings, which has the switch too. */
    private fun openAutostart(): Boolean {
        val current = activity ?: return false
        val list = Intent().setClassName(
            "com.miui.securitycenter",
            "com.miui.permcenter.autostart.AutoStartManagementActivity",
        )
        val details = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", context.packageName, null),
        )
        return listOf(list, details).any {
            try {
                current.startActivity(it)
                true
            } catch (e: ActivityNotFoundException) {
                false
            } catch (e: SecurityException) {
                false
            }
        }
    }

    /** True when the dialog was opened; the user's answer is read with isIgnoringBattery. */
    @SuppressLint("BatteryLife") // Play policy only; without push, a sleeping app gets no messages.
    private fun requestIgnoreBattery(): Boolean {
        val current = activity ?: return false
        val intent = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.fromParts("package", context.packageName, null),
        )
        return try {
            current.startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            false
        }
    }

    private fun notificationsAllowed(): Boolean =
        context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()

    private fun requestNotifications(result: MethodChannel.Result) {
        val current = activity
        if (notificationsAllowed() || current == null ||
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
        ) {
            result.success(notificationsAllowed())
            return
        }
        notificationResults.add(result)
        // Android cancels a second request while one is showing; share the first.
        if (notificationResults.size == 1) {
            current.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_REQUEST,
            )
        }
    }

    companion object {
        const val NOTIFICATION_REQUEST = 0x4350
        private const val MIUI_OP_AUTO_START = 10008
    }
}
