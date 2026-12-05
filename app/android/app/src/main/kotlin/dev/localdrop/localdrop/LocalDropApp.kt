package dev.localdrop.localdrop

import android.app.Application
import android.content.Context
import android.system.Os
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * Owns the Flutter engine, so the node (Rust, running in the Dart isolate) keeps going
 * while the window is closed and [TransferService] holds the process in the foreground.
 * [MainActivity] only attaches to it.
 */
class LocalDropApp : Application() {
    override fun onCreate() {
        super.onCreate()
        // Rust's temp_dir() is $TMPDIR, else /data/local/tmp, which apps can't write:
        // the outbox copies of files to send live under it (OutboxStorage::CopyToCache).
        Os.setenv("TMPDIR", cacheDir.path, true)
        engine(this)
    }

    companion object {
        private const val ENGINE_ID = "main"

        /** The one engine, started on first use. */
        fun engine(context: Context): FlutterEngine {
            FlutterEngineCache.getInstance().get(ENGINE_ID)?.let { return it }
            val app = context.applicationContext
            val engine = FlutterEngine(app)
            // The bridge answers `info` before Dart's main() asks for it.
            AndroidBridge.attach(app, engine)
            engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
            FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
            return engine
        }
    }
}
