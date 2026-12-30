package app.campusp2p.campus_p2p

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import java.util.Locale

/** Keeps the process, and with it the Dart isolate, alive without an activity. */
class CoreService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        running = this
    }

    override fun onDestroy() {
        if (running === this) running = null
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // First in every case: after startForegroundService, Android kills an app
        // whose service stops without having shown its notification.
        val promoted = enterForeground()
        val app = application as CampusApp
        if (intent?.action == ACTION_STOP) {
            disable(this)
            app.host?.stopRequested()
            return START_NOT_STICKY
        }
        // Not enabled: it was stopped again before this command arrived.
        if (!promoted || !isEnabled(this)) {
            shutDown()
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_WAKE) {
            // The phone would sleep again before the router has answered.
            getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "campusp2p:wake")
                .acquire(WAKE_MILLIS)
            app.ensureHost().wake()
        } else {
            app.ensureHost()
        }
        scheduleWake()
        return START_STICKY
    }

    /**
     * Dart timers stand still while the phone sleeps, but the router closes our
     * port after an hour without renewal.
     */
    private fun scheduleWake() {
        val at = SystemClock.elapsedRealtime() + AlarmManager.INTERVAL_FIFTEEN_MINUTES
        getSystemService(AlarmManager::class.java)
            .setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, command(ACTION_WAKE))
    }

    private fun command(action: String): PendingIntent = PendingIntent.getService(
        this,
        0,
        Intent(this, CoreService::class.java).setAction(action),
        PendingIntent.FLAG_IMMUTABLE,
    )

    private fun shutDown() {
        getSystemService(AlarmManager::class.java).cancel(command(ACTION_WAKE))
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    /** False when Android does not allow it from the background right now. */
    private fun enterForeground(): Boolean = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                buildNotification(),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(NOTIFICATION_ID, buildNotification())
        }
        true
    } catch (e: IllegalStateException) {
        // ForegroundServiceStartNotAllowedException, by its superclass because the
        // class itself does not exist before Android 12.
        false
    }

    private fun buildNotification(): Notification {
        // The app's own language setting, which can differ from the phone's.
        val texts = createConfigurationContext(
            Configuration(resources.configuration).apply {
                setLocale(Locale.forLanguageTag(prefs(this@CoreService).getString(KEY_LANGUAGE, null) ?: "bn"))
            },
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    texts.getString(R.string.service_channel),
                    NotificationManager.IMPORTANCE_LOW,
                ).apply { setShowBadge(false) },
            )
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        // The same intent as the launcher's, so that it returns to the existing task.
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java)
                .setAction(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return builder
            .setSmallIcon(R.drawable.ic_service)
            .setContentTitle(texts.getString(R.string.service_running))
            .setContentIntent(open)
            .setOngoing(true)
            .addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(this, R.drawable.ic_service),
                    texts.getString(R.string.service_stop),
                    command(ACTION_STOP),
                ).build(),
            )
            .build()
    }

    companion object {
        private const val ACTION_STOP = "app.campusp2p.campus_p2p.STOP"
        private const val ACTION_WAKE = "app.campusp2p.campus_p2p.WAKE"
        private const val WAKE_MILLIS = 15_000L
        private const val CHANNEL_ID = "service"
        private const val NOTIFICATION_ID = 0x4350
        private const val KEY_ENABLED = "service_enabled"
        private const val KEY_LANGUAGE = "language"

        /** Main thread only. */
        private var running: CoreService? = null

        private fun prefs(context: Context): SharedPreferences =
            context.getSharedPreferences("host", Context.MODE_PRIVATE)

        fun setLanguage(context: Context, code: String) {
            if (prefs(context).getString(KEY_LANGUAGE, null) == code) return
            prefs(context).edit().putString(KEY_LANGUAGE, code).apply()
            running?.let {
                it.getSystemService(NotificationManager::class.java)
                    .notify(NOTIFICATION_ID, it.buildNotification())
            }
        }

        fun isEnabled(context: Context): Boolean = prefs(context).getBoolean(KEY_ENABLED, false)

        /** Remembers the user's choice and starts. False when Android refused the start. */
        fun enable(context: Context): Boolean {
            prefs(context).edit().putBoolean(KEY_ENABLED, true).apply()
            return start(context)
        }

        /**
         * Does not use Context.stopService: that crashes the app when a requested
         * start has not been delivered yet. Such a start sees the cleared flag.
         */
        fun disable(context: Context) {
            prefs(context).edit().putBoolean(KEY_ENABLED, false).apply()
            running?.shutDown()
        }

        fun start(context: Context): Boolean {
            val intent = Intent(context, CoreService::class.java)
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (e: IllegalStateException) {
                // Android 12+ refuses some starts from the background.
                false
            }
        }
    }
}
