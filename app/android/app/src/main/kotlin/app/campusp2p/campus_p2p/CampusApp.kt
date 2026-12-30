package app.campusp2p.campus_p2p

import android.app.Application
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/** Owns the only Flutter engine, so that the Dart isolate outlives every activity. */
class CampusApp : Application() {
    /** Null until something needs Dart. Main thread only. */
    var host: HostChannel? = null
        private set

    /** Starts the engine on first use. Main thread only. */
    fun ensureHost(): HostChannel {
        host?.let { return it }
        // This constructor also registers the plugins. FlutterActivity skips its
        // own registration for a cached engine, so they are registered once.
        val engine = FlutterEngine(this)
        val created = HostChannel(this, engine.dartExecutor.binaryMessenger)
        host = created
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return created
    }

    companion object {
        const val ENGINE_ID = "campus"
    }
}
