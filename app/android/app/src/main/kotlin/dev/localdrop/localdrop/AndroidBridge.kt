package dev.localdrop.localdrop

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Channel `localdrop/android` (Dart side: `lib/platform/android.dart`).
 *
 * Dart → here: `info`, `multicast` (bool), `service` (map, or null to stop),
 * `pickFiles` (system picker: name, size and URI, nothing read yet), `importFiles`
 * (URIs → paths of streamed copies in the outbox).
 * Here → Dart: `pauseAll` (the service notification's *Pause* button).
 */
class AndroidBridge private constructor(private val context: Context, engine: FlutterEngine) :
    MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingPick: MethodChannel.Result? = null
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    /** The window, while there is one (pickers need it). */
    var activity: Activity? = null

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "info" -> result.success(info())
            "multicast" -> {
                setMulticast(call.arguments as? Boolean ?: false)
                result.success(null)
            }
            "service" -> {
                @Suppress("UNCHECKED_CAST")
                val args = call.arguments as? Map<String, Any?>
                result.success(
                    if (args == null) {
                        TransferService.stop(context)
                        true
                    } else {
                        TransferService.update(context, ServiceContent.from(args))
                    },
                )
            }
            "pickFiles" -> pickFiles(result)
            "importFiles" -> {
                @Suppress("UNCHECKED_CAST")
                val uris = (call.arguments as List<String>).map(Uri::parse)
                importFiles(uris, result)
            }
            else -> result.notImplemented()
        }
    }

    private fun info(): Map<String, Any> = mapOf(
        // App-private: settings, keys and the job store.
        "home" to File(context.filesDir, "localdrop").path,
        "inbox" to inbox().path,
        "deviceName" to deviceName(),
        "sdk" to Build.VERSION.SDK_INT,
    )

    /**
     * `Download/LocalDrop`. Android 11+ lets an app create files there by path without
     * a permission; before that the app's own Download folder is used until the
     * MediaStore inbox (M6c2).
     */
    private fun inbox(): File =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "LocalDrop")
        } else {
            File(context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: context.filesDir, "LocalDrop")
        }

    /** The name the user gave the phone ("Pixel 8"), else the model. */
    private fun deviceName(): String =
        Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
            ?.takeIf { it.isNotBlank() }
            ?: Build.MODEL

    // -- picking files to send ----------------------------------------------------------

    /**
     * `ACTION_OPEN_DOCUMENT`: files from any provider (Downloads, Photos, Drive…). Only
     * names and sizes are read here; Flutter's file_selector would load every file into
     * memory, which a phone can't do for videos.
     */
    private fun pickFiles(result: MethodChannel.Result) {
        val a = activity ?: return result.error("no-window", "LocalDrop isn't open", null)
        pendingPick?.success(emptyList<Any>())
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        @Suppress("DEPRECATION") // FlutterActivity is not a ComponentActivity.
        a.startActivityForResult(intent, PICK_FILES)
    }

    /** From [MainActivity.onActivityResult]; `true` if it was ours. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_FILES) return false
        val result = pendingPick ?: return true
        pendingPick = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(emptyList<Any>())
            return true
        }
        val uris = buildList {
            data.clipData?.let { c -> for (i in 0 until c.itemCount) add(c.getItemAt(i).uri) }
            if (isEmpty()) data.data?.let(::add)
        }
        result.success(uris.map(::describe))
        return true
    }

    private fun describe(uri: Uri): Map<String, Any?> {
        var name: String? = null
        var size: Long? = null
        context.contentResolver.query(
            uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null,
        )?.use { c ->
            if (c.moveToFirst()) {
                name = c.getString(0)
                if (!c.isNull(1)) size = c.getLong(1)
            }
        }
        return mapOf("uri" to uri.toString(), "name" to (name ?: "file"), "size" to size)
    }

    /**
     * Streams the picked files into `<cache>/localdrop-outbox/picked/<id>/`. The node moves
     * them from there into the job (no second copy). Leftovers older than a day go.
     */
    private fun importFiles(uris: List<Uri>, result: MethodChannel.Result) {
        io.execute {
            try {
                val picked = File(context.cacheDir, "localdrop-outbox/picked")
                val dayAgo = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
                picked.listFiles()?.filter { it.lastModified() < dayAgo }?.forEach { it.deleteRecursively() }
                val dir = File(picked, UUID.randomUUID().toString()).apply { mkdirs() }
                val paths = uris.map { uri ->
                    val name = (describe(uri)["name"] as String).replace('/', '_')
                    var target = File(dir, name)
                    var n = 1
                    val stem = File(name).nameWithoutExtension
                    val ext = File(name).extension.let { if (it.isEmpty()) "" else ".$it" }
                    while (target.exists()) target = File(dir, "$stem (${n++})$ext")
                    context.contentResolver.openInputStream(uri).use { input ->
                        requireNotNull(input) { "can't open $uri" }
                        target.outputStream().use { input.copyTo(it, 1 shl 20) }
                    }
                    target.path
                }
                main.post { result.success(paths) }
            } catch (e: Exception) {
                main.post { result.error("import", e.message, null) }
            }
        }
    }

    /** Multicast packets reach the app only while this lock is held (mDNS discovery). */
    @SuppressLint("WifiManagerLeak")
    private fun setMulticast(on: Boolean) {
        val lock = multicastLock ?: (context.getSystemService(Context.WIFI_SERVICE) as WifiManager)
            .createMulticastLock("LocalDrop:discovery")
            .apply { setReferenceCounted(false) }
            .also { multicastLock = it }
        if (on && !lock.isHeld) lock.acquire()
        if (!on && lock.isHeld) lock.release()
    }

    companion object {
        private const val CHANNEL = "localdrop/android"
        private const val PICK_FILES = 0x1D01
        var instance: AndroidBridge? = null
            private set

        fun attach(context: Context, engine: FlutterEngine) {
            instance = AndroidBridge(context, engine)
        }

        /** Calls Dart, e.g. `pauseAll` from the service notification. */
        fun send(method: String) {
            instance?.channel?.invokeMethod(method, null)
        }
    }
}
