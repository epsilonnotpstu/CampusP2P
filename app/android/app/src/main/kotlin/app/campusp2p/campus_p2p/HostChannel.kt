package app.campusp2p.campus_p2p

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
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
    }
}
