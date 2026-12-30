package app.campusp2p.campus_p2p

import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    private lateinit var host: HostChannel

    override fun onCreate(savedInstanceState: Bundle?) {
        // The cached engine must exist before FlutterActivity looks it up, and
        // FLAG_SECURE must be set before anything is drawn.
        host = (application as CampusApp).ensureHost()
        host.attach(this)
        super.onCreate(savedInstanceState)
        // No chat in the preview of recent apps. Older versions have no way to do
        // this without also forbidding screenshots.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) setRecentsScreenshotEnabled(false)
    }

    override fun onDestroy() {
        host.detach(this)
        super.onDestroy()
    }

    override fun getCachedEngineId(): String = CampusApp.ENGINE_ID

    // By default an intent extra decides this, and other apps can start this activity.
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == HostChannel.NOTIFICATION_REQUEST) host.finishNotificationRequest()
    }
}
