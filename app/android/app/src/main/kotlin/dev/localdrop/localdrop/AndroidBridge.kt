package dev.localdrop.localdrop

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.os.storage.StorageManager
import android.os.storage.StorageVolume
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Channel `localdrop/android` (Dart side: `lib/platform/android.dart`).
 *
 * Dart → here:
 * - `info`: folders, the phone's name, the SDK and the file key (`FileKey`);
 * - `multicast` (bool), `service` (map, or null to stop);
 * - `pickFiles` / `pickFolder`: the system pickers (name, size and URI; nothing copied);
 * - `pickPath`: a folder from the folder picker as a path on the phone or SD card (for
 *   shares and receive folders, used by path), or an error for other providers;
 * - `importFiles`: URIs (files or folder trees) → paths of streamed copies in the outbox;
 * - `takeShared`: what another app shared (*Share › LocalDrop*) and nobody took yet;
 * - `watchWifi`: (re)starts following the Wi-Fi network (binding and name);
 * - `scan`: received files to index in MediaStore;
 * - `openFile`: a file by path, in the app Android picks for its type (an `.apk` in the
 *   package installer, asking for *Install unknown apps* first): `opened` or `denied`.
 *
 * Here → Dart: `pauseAll` (the service notification's *Pause*), `shared` (something was
 * shared: call `takeShared`), `wifi` (the Wi-Fi name, or null).
 */
class AndroidBridge private constructor(private val context: Context, engine: FlutterEngine) :
    MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingPick: Pair<Int, MethodChannel.Result>? = null
    private var pendingInstall: Pair<File, MethodChannel.Result>? = null
    private var shared: List<Map<String, Any?>> = emptyList()
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var wifiName: String? = null
    private val wifi = WifiWatcher(context) { name ->
        main.post {
            if (name != wifiName) {
                wifiName = name
                channel.invokeMethod("wifi", name)
            }
        }
    }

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
            "pickFiles" -> pick(PICK_FILES, result)
            "pickFolder" -> pick(PICK_FOLDER, result)
            "pickPath" -> pick(PICK_PATH, result)
            "importFiles" -> {
                @Suppress("UNCHECKED_CAST")
                val uris = (call.arguments as List<String>).map(Uri::parse)
                importFiles(uris, result)
            }
            "takeShared" -> {
                result.success(shared)
                shared = emptyList()
            }
            "watchWifi" -> {
                wifi.start()
                result.success(null)
            }
            "scan" -> {
                @Suppress("UNCHECKED_CAST")
                scan(call.arguments as List<String>)
                result.success(null)
            }
            "openFile" -> openFile(File(call.arguments as String), result)
            else -> result.notImplemented()
        }
    }

    private fun info(): Map<String, Any> {
        // App-private: settings, sealed keys and the job store.
        val home = File(context.filesDir, "localdrop")
        return mapOf(
            "home" to home.path,
            "inbox" to inbox().path,
            "deviceName" to deviceName(),
            "sdk" to Build.VERSION.SDK_INT,
            "fileKey" to FileKey.get(context, home),
        )
    }

    /**
     * `Download/LocalDrop`. Android 11+ lets an app create files there by path without
     * a permission; before that the app's own Download folder is used (shares and receive
     * folders anywhere come with the storage access framework, M6c3).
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

    // -- picking what to send ------------------------------------------------------------

    /**
     * `ACTION_OPEN_DOCUMENT` (files from any provider: Downloads, Photos, Drive…) or
     * `ACTION_OPEN_DOCUMENT_TREE` (a folder). Only names and sizes are read here;
     * Flutter's file_selector would load every file into memory, which a phone can't do
     * for videos.
     */
    private fun pick(code: Int, result: MethodChannel.Result) {
        val a = activity ?: return result.error("no-window", "LocalDrop isn't open", null)
        pendingPick?.let { (c, r) -> r.success(if (c == PICK_PATH) null else emptyList<Any>()) }
        pendingPick = code to result
        val intent = if (code == PICK_FOLDER || code == PICK_PATH) {
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        } else {
            Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*")
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        @Suppress("DEPRECATION") // FlutterActivity is not a ComponentActivity.
        a.startActivityForResult(intent, code)
    }

    /** From [MainActivity.onActivityResult]; `true` if it was ours. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == INSTALL_PERMISSION) {
            val (file, result) = pendingInstall ?: return true
            pendingInstall = null
            if (canInstall()) view(file, result) else result.success("denied")
            return true
        }
        if (requestCode !in listOf(PICK_FILES, PICK_FOLDER, PICK_PATH)) return false
        val (code, result) = pendingPick ?: return true
        if (code != requestCode) return true
        pendingPick = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(if (code == PICK_PATH) null else emptyList<Any>())
            return true
        }
        if (code == PICK_PATH) {
            val path = data.data?.let(::treePath)
            if (path == null) {
                result.error(
                    "not-local",
                    "Pick a folder on this phone or its SD card, not in an app or online storage.",
                    null,
                )
            } else {
                result.success(path)
            }
            return true
        }
        val uris = buildList {
            data.clipData?.let { c -> for (i in 0 until c.itemCount) add(c.getItemAt(i).uri) }
            if (isEmpty()) data.data?.let(::add)
        }
        // A folder is walked to measure it: off the main thread.
        io.execute {
            val described = runCatching { uris.map(::describe) }
            main.post {
                described.fold(
                    { result.success(it) },
                    { result.error("pick", it.message, null) },
                )
            }
        }
        return true
    }

    // -- folders used by path ---------------------------------------------------------

    private fun volumeDir(v: StorageVolume): File? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            v.directory
        } else if (v.isPrimary) {
            @Suppress("DEPRECATION")
            Environment.getExternalStorageDirectory()
        } else {
            v.uuid?.let { File("/storage/$it") }
        }

    /**
     * `content://com.android.externalstorage.documents/tree/primary:Music` →
     * `/storage/emulated/0/Music`; `…/tree/1A2B-3C4D:DCIM` → `/storage/1A2B-3C4D/DCIM`.
     * `null` for other providers (Drive, Photos…), which have no path.
     */
    private fun treePath(tree: Uri): String? {
        val id = runCatching { DocumentsContract.getTreeDocumentId(tree) }.getOrNull() ?: return null
        if (tree.authority == "com.android.providers.downloads.documents") {
            // *Downloads* in the picker: its root, or a folder as `raw:<path>`.
            @Suppress("DEPRECATION")
            return when {
                id == "downloads" -> Environment
                    .getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).path
                id.startsWith("raw:") -> id.removePrefix("raw:")
                else -> null
            }
        }
        if (tree.authority != "com.android.externalstorage.documents") return null
        val volume = id.substringBefore(':')
        val rel = id.substringAfter(':', "")
        val sm = context.getSystemService(StorageManager::class.java)
        val root = sm.storageVolumes.firstOrNull { v ->
            if (volume == "primary") v.isPrimary else v.uuid.equals(volume, ignoreCase = true)
        }?.let(::volumeDir) ?: return null
        return if (rel.isEmpty()) root.path else File(root, rel).path
    }

    /** `Share › LocalDrop` (from [MainActivity]): kept until Dart takes it. */
    fun onShare(intent: Intent) {
        val uris: List<Uri> = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(intent.streamExtra())
            Intent.ACTION_SEND_MULTIPLE -> intent.streamListExtra()
            else -> return
        }
        if (uris.isEmpty()) return
        io.execute {
            val described = uris.mapNotNull { runCatching { describe(it) }.getOrNull() }
            main.post {
                shared = described
                channel.invokeMethod("shared", null)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun Intent.streamExtra(): Uri? =
        if (Build.VERSION.SDK_INT >= 33) {
            getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            getParcelableExtra(Intent.EXTRA_STREAM)
        }

    @Suppress("DEPRECATION")
    private fun Intent.streamListExtra(): List<Uri> =
        if (Build.VERSION.SDK_INT >= 33) {
            getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            getParcelableArrayListExtra(Intent.EXTRA_STREAM)
        } ?: emptyList()

    /** Name and size; for a folder also the number of files, walking the whole tree. */
    private fun describe(uri: Uri): Map<String, Any?> {
        if (isTree(uri)) {
            val root = treeDocument(uri)
            var count = 0
            var size = 0L
            walk(uri, DocumentsContract.getTreeDocumentId(uri), "") { _, doc ->
                count++
                size += doc.size
            }
            return mapOf(
                "uri" to uri.toString(), "name" to root.name, "size" to size,
                "count" to count, "folder" to true,
            )
        }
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

    private fun isTree(uri: Uri): Boolean =
        uri.pathSegments.firstOrNull() == "tree" && !DocumentsContract.isDocumentUri(context, uri)

    private class Doc(val id: String, val name: String, val dir: Boolean, val size: Long, val modified: Long)

    private fun treeDocument(tree: Uri): Doc {
        val id = DocumentsContract.getTreeDocumentId(tree)
        val uri = DocumentsContract.buildDocumentUriUsingTree(tree, id)
        return query(uri).firstOrNull() ?: Doc(id, "Folder", true, 0, 0)
    }

    private fun query(uri: Uri): List<Doc> = buildList {
        context.contentResolver.query(
            uri,
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            ),
            null, null, null,
        )?.use { c ->
            while (c.moveToNext()) {
                add(
                    Doc(
                        id = c.getString(0),
                        name = safeName(c.getString(1) ?: "file"),
                        dir = c.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR,
                        size = if (c.isNull(3)) 0 else c.getLong(3),
                        modified = if (c.isNull(4)) 0 else c.getLong(4),
                    ),
                )
            }
        }
    }

    /** Calls [onFile] with the `/`-separated path under the tree of every file in it. */
    private fun walk(tree: Uri, dirId: String, prefix: String, onFile: (String, Doc) -> Unit) {
        for (doc in query(DocumentsContract.buildChildDocumentsUriUsingTree(tree, dirId))) {
            val path = if (prefix.isEmpty()) doc.name else "$prefix/${doc.name}"
            if (doc.dir) walk(tree, doc.id, path, onFile) else onFile(path, doc)
        }
    }

    /**
     * Streams the picked files or folders into `<cache>/localdrop-outbox/picked/<id>/`.
     * The node moves them from there into the job (no second copy). Leftovers older than
     * a day go.
     */
    private fun importFiles(uris: List<Uri>, result: MethodChannel.Result) {
        io.execute {
            try {
                val picked = File(context.cacheDir, "localdrop-outbox/picked")
                val dayAgo = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
                picked.listFiles()?.filter { it.lastModified() < dayAgo }?.forEach { it.deleteRecursively() }
                val dir = File(picked, UUID.randomUUID().toString()).apply { mkdirs() }
                val paths = uris.map { uri ->
                    if (isTree(uri)) {
                        importTree(uri, dir).path
                    } else {
                        val target = unique(dir, safeName(describe(uri)["name"] as String))
                        copy(uri, target)
                        target.path
                    }
                }
                main.post { result.success(paths) }
            } catch (e: Exception) {
                main.post { result.error("import", e.message, null) }
            }
        }
    }

    /** The folder with its subfolders and the files' modification times. */
    private fun importTree(tree: Uri, into: File): File {
        val root = unique(into, treeDocument(tree).name).apply { mkdirs() }
        walk(tree, DocumentsContract.getTreeDocumentId(tree), "") { path, doc ->
            val target = File(root, path)
            target.parentFile?.mkdirs()
            copy(DocumentsContract.buildDocumentUriUsingTree(tree, doc.id), target)
            if (doc.modified > 0) target.setLastModified(doc.modified)
        }
        return root
    }

    private fun copy(uri: Uri, target: File) {
        context.contentResolver.openInputStream(uri).use { input ->
            requireNotNull(input) { "can't open $uri" }
            target.outputStream().use { input.copyTo(it, 1 shl 20) }
        }
    }

    private fun unique(dir: File, name: String): File {
        var target = File(dir, name)
        var n = 1
        val stem = File(name).nameWithoutExtension
        val ext = File(name).extension.let { if (it.isEmpty()) "" else ".$it" }
        while (target.exists()) target = File(dir, "$stem (${n++})$ext")
        return target
    }

    private fun safeName(name: String): String =
        name.replace('/', '_').takeUnless { it == "." || it == ".." || it.isEmpty() } ?: "file"

    // -- received files ------------------------------------------------------------------

    /**
     * Indexes received files in MediaStore, so Files, Photos and the pickers of other
     * apps see them. The node writes by path (`.ldpart`, then a rename), which the
     * media provider doesn't pick up reliably on its own.
     */
    private fun scan(paths: List<String>) {
        if (paths.isEmpty()) return
        paths.chunked(500).forEach { chunk ->
            MediaScannerConnection.scanFile(context, chunk.toTypedArray(), null, null)
        }
    }

    // -- opening files -------------------------------------------------------------------

    /**
     * `ACTION_VIEW` on a `content://` URI from our [FileProvider]: photos open in the
     * gallery, videos in the player, documents in their apps. Only that one file is
     * readable by the app that opens it, and only while it needs it.
     *
     * An `.apk` goes to the package installer, which needs *Install unknown apps* for
     * LocalDrop (Android 8+): without it the setting is opened first, and the install
     * goes on when the user comes back with it allowed.
     */
    private fun openFile(file: File, result: MethodChannel.Result) {
        if (!file.isFile) return result.error("missing", "The file is gone.", null)
        if (isApk(file) && !canInstall()) {
            val a = activity ?: return result.error("no-window", "LocalDrop isn't open", null)
            pendingInstall?.second?.success("denied")
            pendingInstall = file to result
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}"),
            )
            try {
                @Suppress("DEPRECATION") // FlutterActivity is not a ComponentActivity.
                a.startActivityForResult(intent, INSTALL_PERMISSION)
            } catch (e: ActivityNotFoundException) {
                pendingInstall = null
                result.success("denied")
            }
            return
        }
        view(file, result)
    }

    private fun view(file: File, result: MethodChannel.Result) {
        val uri = try {
            FileProvider.getUriForFile(context, "${context.packageName}.files", file)
        } catch (e: IllegalArgumentException) {
            return result.error("not-shareable", "LocalDrop can't open files in this folder.", null)
        }
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, mimeOf(file))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        val starter: Context = activity ?: context.also { intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
        try {
            starter.startActivity(intent)
            result.success("opened")
        } catch (e: ActivityNotFoundException) {
            result.error("no-app", "No app on this phone opens ${file.extension.ifEmpty { "this kind of" }} files.", null)
        }
    }

    private fun isApk(file: File) = file.extension.equals("apk", ignoreCase = true)

    private fun canInstall(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || context.packageManager.canRequestPackageInstalls()

    private fun mimeOf(file: File): String =
        if (isApk(file)) {
            "application/vnd.android.package-archive"
        } else {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
                ?: "*/*"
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
        private const val PICK_FOLDER = 0x1D02
        private const val PICK_PATH = 0x1D03
        private const val INSTALL_PERMISSION = 0x1D04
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
