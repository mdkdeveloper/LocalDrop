package dev.localdrop.localdrop

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * The window onto the engine that [LocalDropApp] keeps; closing it leaves the node running.
 * `singleTask`: *Share › LocalDrop* from another app comes back to this one window
 * ([onNewIntent]) instead of opening a second one in that app's task.
 */
class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine =
        LocalDropApp.engine(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AndroidBridge.instance?.activity = this
        if (savedInstanceState == null) AndroidBridge.instance?.onShare(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        AndroidBridge.instance?.onShare(intent)
    }

    override fun onDestroy() {
        AndroidBridge.instance?.let { if (it.activity === this) it.activity = null }
        super.onDestroy()
    }

    @Deprecated("FlutterActivity still delivers results here")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (AndroidBridge.instance?.onActivityResult(requestCode, resultCode, data) == true) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }
}
