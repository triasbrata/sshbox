package dev.triasbrata.sshbox

import android.app.ActivityManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.util.Log
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.ref.WeakReference
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Receives what another app's share sheet hands us and puts it somewhere
// Dart can read.
//
// A file arrives as a content:// URI owned by the sending app, which SFTP
// cannot open — so it is copied into our own cache first, and only the path
// crosses the channel. A link or a snippet arrives as text and crosses as it
// is, for Dart to paste at the prompt.
class MainActivity : FlutterFragmentActivity() {
    private var channel: MethodChannel? = null

    // A cold start: the app was dead, so the share, forwarded by ShareActivity,
    // is what launched us and Dart is not listening yet. The files wait here until Dart
    // asks — the same shape as app_links' getInitialLink.
    private var pending: List<Map<String, String>>? = null

    // A download waiting in the save dialog: Dart's copy, and who to tell.
    private var saving: Pair<File, MethodChannel.Result>? = null

    // Ctrl+S for the file editor, taken before the IME: see SaveChord.
    private val saveChord = SaveChord()

    // Rich text's Ctrl+B/I/E/K and Shift+arrows, taken the same way: see
    // RichChords.
    private val richChords = RichChords()

    // Native to Dart: "save", when saveChord takes a Ctrl+S, and "rich" with
    // a chord's name when richChords takes one.
    private var keys: MethodChannel? = null

    // FlutterActivity's view goes into a frame of ours, the one place a key
    // can be seen before the IME: ViewRootImpl hands it down the focus path
    // through dispatchKeyEventPreIme first. What saveChord takes stops here:
    // its first down asks Dart to save, and none of it goes on, so neither
    // the IME nor Flutter's key handling sees an S. Flutter's own path was
    // tried first and lost the chord: on the emulator a Ctrl+S it was handed
    // came back unhandled. Everything else passes on untouched.
    override fun setContentView(view: View) {
        trace("frame around ${view.javaClass.simpleName}")
        val frame = object : FrameLayout(this) {
            override fun dispatchKeyEventPreIme(event: KeyEvent): Boolean {
                val taken = saveChord.take(event.action, event.keyCode, event.metaState)
                trace(event, "pre-IME", taken)
                if (taken) {
                    if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                        keys?.invokeMethod("save", null)
                    }
                    return true
                }
                val chord = richChords.take(event.action, event.keyCode, event.metaState)
                    ?: return super.dispatchKeyEventPreIme(event)
                if (chord.isNotEmpty()) {
                    // The chord's name, never the key typed.
                    trace("rich $chord")
                    keys?.invokeMethod("rich", chord)
                }
                return true
            }
        }
        frame.addView(
            view,
            ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
        )
        super.setContentView(frame)
    }

    // After the IME: what reached the window at all.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        trace(event, "post-IME", null)
        return super.dispatchKeyEvent(event)
    }

    // A debug build's trail for the e2e, `adb logcat -s SaveChord`: Ctrl and
    // S alone, never another key, so it is no record of what is typed.
    private val debuggable by lazy {
        applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0
    }

    private fun trace(event: KeyEvent, where: String, taken: Boolean?) {
        val code = event.keyCode
        if (code != KeyEvent.KEYCODE_S && code != KeyEvent.KEYCODE_CTRL_LEFT &&
            code != KeyEvent.KEYCODE_CTRL_RIGHT
        ) return
        trace(
            "$where ${KeyEvent.keyCodeToString(code)} action=${event.action} " +
                "meta=0x${Integer.toHexString(event.metaState)} device=${event.deviceId} " +
                "flags=0x${Integer.toHexString(event.flags)} wanted=${saveChord.wanted} taken=$taken",
        )
    }

    private fun trace(what: String) {
        if (debuggable) Log.i("SaveChord", what)
    }

    // One Jeansh at a time, however it was started. A second MainActivity is
    // a second FlutterEngine: another SessionManager, notification handler
    // and set of sessions beside the first. Android makes one whenever a
    // launch misses the running activity: a tap on a stale Jeansh card in
    // Recents, restored as the root of its old task; a launcher or
    // notification tap over a file picker or Custom Tab, added on top of our
    // task when another intent started it; a floating window, split screen or
    // "new window" started as a task of its own; a sshbox:// link fired
    // inside another app's task.
    //
    // The copy brings the running one's task forward, hands it the intent
    // through onNewIntent, as singleTop would have, so a link, notification
    // tap or share still lands, and finishes before super.onCreate, which is
    // where FlutterActivity makes its engine and starts Dart. As the root of
    // a task of its own it takes that task along, so no empty card stays in
    // Recents; anywhere else it leaves the task as it was.
    //
    // A relaunch for a config change is no copy: Android destroys the old
    // instance, which lets go of [live], before it creates the new one.
    override fun onCreate(savedInstanceState: Bundle?) {
        val running = live?.get()?.takeUnless { it.isFinishing || it.isDestroyed }
        if (running == null) {
            live = WeakReference(this)
        } else {
            // Our own tasks need no permission for this. Failing only leaves
            // the running one where it was; a crash here would end its sessions.
            runCatching {
                getSystemService(ActivityManager::class.java).appTasks
                    .firstOrNull { it.id() == running.taskId }
                    ?.moveToFront()
            }
            // A card from Recents, or an instance restored after the process
            // died, carries an old intent rather than a new request: Android
            // never hands those to a running activity either.
            if (savedInstanceState == null &&
                (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) == 0
            ) {
                running.onNewIntent(intent)
            }
            if (isTaskRoot && taskId != running.taskId) finishAndRemoveTask() else finish()
        }
        super.onCreate(savedInstanceState)
    }

    override fun onDestroy() {
        if (live?.get() === this) live = null
        super.onDestroy()
    }

    // The copy finished above gets an engine with no plugins that never runs
    // Dart, so nothing of the app starts for it, and it is destroyed with the
    // copy. Every other start gets FlutterActivity's own engine, as before.
    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        if (isFinishing) FlutterEngine(context, null, false)
        else super.provideFlutterEngine(context)

    override fun shouldDestroyEngineWithHost(): Boolean =
        isFinishing || super.shouldDestroyEngineWithHost()

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        // The copy finished in onCreate: it must not clear the cache the
        // running Jeansh may still be uploading shared files from.
        if (isFinishing) return
        keys = MethodChannel(engine.dartExecutor.binaryMessenger, "sshbox/keys")
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                if (call.method == "takeShared") {
                    result.success(pending)
                    pending = null
                } else if (call.method == "saveAs") {
                    saveAs(call.argument("path")!!, call.argument("name")!!, result)
                } else if (call.method == "copyImage") {
                    copyImage(call.argument("path")!!, call.argument("name")!!, result)
                } else if (call.method == "clipboardImage") {
                    clipboardImage((call.arguments as Number).toLong(), result)
                } else if (call.method == "open") {
                    result.success(open(Uri.parse(call.argument("uri")!!), call.argument("name")!!))
                } else if (call.method == "saveChord") {
                    saveChord.wanted = call.arguments as Boolean
                    trace("wanted=${saveChord.wanted}")
                    result.success(null)
                } else if (call.method == "richChords") {
                    richChords.wanted = call.arguments as Boolean
                    trace("rich wanted=${richChords.wanted}")
                    result.success(null)
                } else if (call.method == "secureWindow") {
                    // App lock's screen protection: FLAG_SECURE blanks the
                    // window in Recents and keeps it out of screenshots and
                    // screen recordings.
                    val on = call.arguments as Boolean
                    runOnUiThread {
                        if (on) window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                        else window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    result.success(null)
                } else if (call.method == "notificationIcon") {
                    // By id, never by name: JEANSH-8, see NotificationIcon.
                    result.success(NotificationIcon.name())
                } else if (call.method == "isTestLab") {
                    // Firebase Test Lab, which Play's pre-launch robot runs on.
                    result.success(NativeCrashes.isTestLab(this@MainActivity))
                } else if (call.method == "startCrashReporting") {
                    NativeCrashes.start(applicationContext, call.argument("dsn")!!, call.argument("environment")!!)
                    result.success(null)
                } else if (call.method == "stopCrashReporting") {
                    NativeCrashes.stop()
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        }
        // Copies from an earlier run were uploaded or abandoned with it; a
        // shared photo or document should not sit in our cache for good.
        File(cacheDir, "shared").deleteRecursively()
        pending = sharesIn(intent)
    }

    // A share while we are already running: ShareActivity brings our task
    // forward and, with launchMode singleTop, delivers it here rather than to
    // a new instance; a copy turned away in onCreate hands its intent over
    // here too. Dart is listening by now.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val shares = sharesIn(intent) ?: return
        channel?.invokeMethod("shared", shares)
    }

    // A download, the other way. file_picker's saveFile wants the whole file
    // as bytes over the channel, which froze the app on a big one; Dart
    // streams it to a file of its own instead and hands over the path. The
    // answer is the picked document's URI once the copy is in it, for Open
    // in the Transfers tab, and null when the dialog is dismissed. The copy
    // is Dart's to delete either way.
    private fun saveAs(path: String, name: String, result: MethodChannel.Result) {
        if (saving != null) {
            result.error("busy", "another download is waiting to be saved", null)
            return
        }
        saving = File(path) to result
        startActivityForResult(
            Intent(Intent.ACTION_CREATE_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                // file_picker's type for it too: a specific one lets some
                // providers put an extension of their own on the name.
                .setType("application/octet-stream")
                .putExtra(Intent.EXTRA_TITLE, name),
            SAVE_AS,
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != SAVE_AS) return
        val (file, result) = saving ?: return
        saving = null
        val target = data?.data
        if (resultCode != RESULT_OK || target == null) {
            result.success(null)
            return
        }
        // Off the main thread, which is Flutter's UI thread too: 70 MB copied
        // there is an "isn't responding".
        Thread {
            val error = try {
                file.inputStream().use { input ->
                    contentResolver.openOutputStream(target)!!.use { input.copyTo(it) }
                }
                null
            } catch (e: Exception) {
                e
            }
            runOnUiThread {
                if (error == null) {
                    result.success(target.toString())
                } else {
                    result.error("save_failed", error.message ?: error.toString(), null)
                }
            }
        }.start()
    }

    // An image on the clipboard, to paste into a chat or an editor. Android
    // has no clipboard for pixels: a clip holds a content:// URI the pasting
    // app reads, so the file behind it has to outlive this call and has to
    // sit where ClipFileProvider serves it. Dart's copy is neither — it is in
    // code_cache and goes when the tab closes — so it is copied into
    // cache/clip, which holds one image: the next Copy image replaces it.
    private fun copyImage(path: String, name: String, result: MethodChannel.Result) {
        // The name comes from a remote host, and it is about to build a path
        // of ours: one segment of it, and never one that walks out of the
        // directory.
        val safe = name.substringAfterLast('/').substringAfterLast('\\')
            .takeUnless { it.isEmpty() || it == "." || it == ".." } ?: "image"
        // Up to 20 MB of copying, which is not for the main thread — Flutter's
        // UI runs on it.
        Thread {
            val clip = runCatching {
                val dir = File(cacheDir, "clip")
                dir.deleteRecursively()
                dir.mkdirs()
                val target = File(dir, safe)
                File(path).copyTo(target, overwrite = true)
                // newUri takes the type from the provider, which takes it from
                // the extension: the name has to keep its .png.
                ClipData.newUri(
                    contentResolver,
                    safe,
                    FileProvider.getUriForFile(this, "$packageName.files", target),
                )
            }
            runOnUiThread {
                // The system grants the pasting app read access to a URI on
                // the clipboard, which is why the provider grants URI
                // permissions and stays unexported.
                val error = clip.exceptionOrNull() ?: runCatching {
                    (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager)
                        .setPrimaryClip(clip.getOrThrow())
                }.exceptionOrNull()
                if (error == null) {
                    result.success(null)
                } else {
                    result.error("copy_failed", error.message ?: error.toString(), null)
                }
            }
        }.start()
    }

    // The image on the clipboard, for a paste into a terminal — the other
    // direction to copyImage, and the same fact behind it: a clip holds a
    // content:// URI rather than pixels, which Flutter's Clipboard cannot read
    // and SFTP cannot open. So it is copied into a file of ours, exactly as a
    // share is, and only the path crosses the channel; sending the picture
    // over as bytes is what freezes the app on anything large.
    //
    // Answers null when the clipboard holds no picture, which is the common
    // case: the paste then goes on to be text. A clip that says it holds one
    // and then cannot be read is an error rather than a null, because silence
    // here reads to the user as a feature that does nothing.
    //
    // Every step is logged under [PASTE], the one thing that can be read off a
    // tablet when a paste does not do what it should: what the clip declared,
    // where its items come from, and the reason for every failure. Never any
    // of the picture, and never a URI's query, which can carry a token.
    private fun clipboardImage(limit: Long, result: MethodChannel.Result) {
        val clipboard = runCatching {
            getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        }.onFailure { Log.w(PASTE, "no clipboard service", it) }.getOrNull()

        // Asked before the clip itself: the description is metadata the
        // clipboard service keeps, so it needs no round trip to the app that
        // did the copying and no grant. It is also the only reliable answer.
        // getType() has to reach that app's provider, and Chrome's writes the
        // picture lazily, so it answers null while the file is still being
        // made — which read as "no image here", and a paste from Chrome did
        // nothing at all.
        val described = runCatching { clipboard?.primaryClipDescription }
            .onFailure { Log.w(PASTE, "no clip description", it) }.getOrNull()
        val declaredTypes = (0 until (described?.mimeTypeCount ?: 0))
            .mapNotNull { described?.getMimeType(it) }
        val saysImage = described?.hasMimeType("image/*") == true
        Log.i(PASTE, "clip declares $declaredTypes, image=$saysImage")

        val clip = runCatching { clipboard?.primaryClip }
            .onFailure { Log.w(PASTE, "clip could not be read", it) }.getOrNull()
        val uris = (0 until (clip?.itemCount ?: 0)).mapNotNull { clip?.getItemAt(it)?.uri }
        // The authority alone: it names the app the picture comes from, which
        // is the whole of what is worth knowing, and carries none of it.
        Log.i(PASTE, "${uris.size} of ${clip?.itemCount ?: 0} items are uris, " +
            "from ${uris.map { it.authority }}")

        // What it says it is comes first; asking each provider is the fallback
        // for a clip that declares nothing useful.
        val uri = if (saysImage) {
            uris.firstOrNull()
        } else {
            uris.firstOrNull { typeOf(it)?.startsWith("image/") == true }
        }
        if (uri == null) {
            Log.i(PASTE, "no picture on the clipboard; the paste is text")
            result.success(null)
            return
        }
        val type = declaredTypes.firstOrNull { it.startsWith("image/") } ?: typeOf(uri)

        // What the provider says it is, before a byte is read: a video or a
        // RAW photo pasted by accident is refused without being copied at all.
        val declaredSize = sizeOf(uri)
        Log.i(PASTE, "taking a $type from ${uri.authority}, $declaredSize bytes declared")
        if (declaredSize != null && declaredSize > limit) {
            result.error("too_big", tooBig(limit), null)
            return
        }
        // Up to 20 MB of copying, and a provider that prepares the file only
        // when it is opened blocks until it has: neither is for the main
        // thread, which is Flutter's UI thread too.
        Thread {
            val copied = copyToCache(uri)
            val file = copied?.let {
                mapOf("path" to it["path"]!!, "name" to pasteName(it["name"]!!, type))
            }
            // A provider that declared nothing, or lied: the copy is ours and
            // goes again rather than sitting in the cache.
            val tooBig = file != null && File(file["path"]!!).let {
                (it.length() > limit).also { over -> if (over) it.delete() }
            }
            runOnUiThread {
                when {
                    tooBig -> {
                        Log.w(PASTE, "over the ${limit / (1024 * 1024)} MB ceiling once copied")
                        result.error("too_big", tooBig(limit), null)
                    }
                    file == null -> {
                        // copyToCache has already logged why.
                        result.error(
                            "unreadable",
                            "${uri.authority ?: "That app"} would not hand over the picture on " +
                                "the clipboard. Try copying it again, or share it into Jeansh.",
                            null,
                        )
                    }
                    else -> {
                        Log.i(PASTE, "took it as ${file["name"]}, " +
                            "${File(file["path"]!!).length()} bytes")
                        result.success(file)
                    }
                }
            }
        }.start()
    }

    private fun tooBig(limit: Long) =
        "That image is bigger than ${limit / (1024 * 1024)} MB — send it from " +
            "the files drawer instead."

    // What the picture is called once it is on the host, where the user reads
    // it and types it at a prompt. A clip rarely carries a name anybody chose:
    // Chrome's was 17896822620575726385647394774611.png, a wall of digits. A
    // base with no letter in it is no name, so it is called what it is and
    // when it arrived; one that reads as a name — a screenshot's — is kept.
    //
    // The extension comes from the type the clipboard declared when the name
    // carries none, since without one nothing on the host can tell the file is
    // a picture at all.
    private fun pasteName(given: String, type: String?): String {
        val extension = given.substringAfterLast('.', "").takeIf { it.length in 1..5 }
            ?: MimeTypeMap.getSingleton().getExtensionFromMimeType(type)
            ?: "png"
        val base = given.substringBeforeLast('.', given)
        if (base.any(Char::isLetter)) return "$base.$extension"
        val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date())
        return "pasted-$stamp.$extension"
    }

    // A finished download, in whatever app the phone has for its kind: the
    // document the save dialog made, which that app reads through the grant
    // the dialog gave us. Its kind comes from its name, since the dialog was
    // asked for a plain octet stream. False when no app will, or the grant
    // has gone.
    private fun open(uri: Uri, name: String): Boolean = try {
        val type = MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: contentResolver.getType(uri)
            ?: "*/*"
        startActivity(
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, type)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
        )
        true
    } catch (e: ActivityNotFoundException) {
        false
    } catch (e: SecurityException) {
        false
    }

    // Each file as {path, name}, or a text share as {text}.
    //
    // A file is the payload whenever there is one: a photo's caption is not
    // typed after its path, being another app's words on a command line.
    // With no file, EXTRA_TEXT is the share — a link from Chrome, a snippet
    // from a notes app — and EXTRA_SUBJECT, the page title Chrome sends beside
    // a link, is left out: the link is what was asked for. Dart decides how it
    // is pasted, and nothing of it is ever logged.
    private fun sharesIn(intent: Intent?): List<Map<String, String>>? {
        val uris: List<Uri> = when (intent?.action) {
            Intent.ACTION_SEND -> listOfNotNull(intent.streamExtra())
            Intent.ACTION_SEND_MULTIPLE -> intent.streamExtras()
            else -> emptyList()
        }
        if (uris.isEmpty() && intent?.action == Intent.ACTION_SEND) {
            val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
            return if (text.isNullOrBlank()) null else listOf(mapOf("text" to text))
        }
        return uris.mapNotNull(::copyToCache).ifEmpty { null }
    }

    private fun copyToCache(uri: Uri): Map<String, String>? {
        // The display name comes from another app, so strip path separators
        // before it is used to build a path of ours.
        val name = (displayName(uri) ?: uri.lastPathSegment ?: "shared")
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .ifEmpty { "shared" }

        val target = File(File(cacheDir, "shared"), "${System.nanoTime()}-$name")
        target.parentFile?.mkdirs()

        return try {
            val input = contentResolver.openInputStream(uri)
            if (input == null) {
                say("open", uri, IllegalStateException("no stream"))
                return null
            }
            input.use { source ->
                target.outputStream().use { sink -> source.copyTo(sink) }
            }
            mapOf("path" to target.absolutePath, "name" to name)
        } catch (error: Exception) {
            // A revoked or dead content URI is the sender's problem, not a
            // reason to take the app down — but the reason is worth keeping,
            // since this is where a paste that found a picture gives up.
            say("open", uri, error)
            target.delete()
            null
        }
    }

    // All three ask a provider in another app about a URI the clipboard handed
    // us, and a grant that has lapsed answers with a SecurityException rather
    // than a null. Not knowing is fine — the copy itself is still guarded, and
    // the clip's own description is asked first — but taking the app down over
    // a paste is not, and neither is losing the reason: swallowing these is
    // what made the Chrome case impossible to diagnose from the tablet.
    private fun typeOf(uri: Uri): String? = runCatching {
        contentResolver.getType(uri)
    }.onFailure { say("getType", uri, it) }.getOrNull()

    private fun sizeOf(uri: Uri): Long? = runCatching {
        contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            val column = cursor.getColumnIndex(OpenableColumns.SIZE)
            if (column >= 0 && cursor.moveToFirst() && !cursor.isNull(column)) {
                cursor.getLong(column)
            } else {
                null
            }
        }
    }.onFailure { say("size", uri, it) }.getOrNull()

    private fun displayName(uri: Uri): String? = runCatching {
        contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            val column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (column >= 0 && cursor.moveToFirst()) cursor.getString(column) else null
        }
    }.onFailure { say("name", uri, it) }.getOrNull()

    // The authority and the failure, never the URI itself: its path or query
    // can carry a token, and its content is the user's.
    private fun say(asked: String, uri: Uri, error: Throwable) =
        Log.w(PASTE, "$asked refused by ${uri.authority}: ${error.javaClass.simpleName}: " +
            "${error.message}")

    @Suppress("DEPRECATION")
    private fun Intent.streamExtra(): Uri? = getParcelableExtra(Intent.EXTRA_STREAM)

    @Suppress("DEPRECATION")
    private fun Intent.streamExtras(): List<Uri> =
        getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM) ?: emptyList()

    // TaskInfo.taskId came in API 29; before it, persistentId is the same id.
    @Suppress("DEPRECATION")
    private fun ActivityManager.AppTask.id(): Int? = taskInfo?.let {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) it.taskId else it.persistentId
    }

    private companion object {
        const val CHANNEL = "sshbox/share"

        // Everything a paste of a picture does, so a paste that misbehaves on
        // a tablet can be read back with `adb logcat -s JeanshPaste`.
        const val PASTE = "JeanshPaste"

        // Ours alone among the request codes plugins pass through here.
        const val SAVE_AS = 0x5a5e

        // The MainActivity that got past onCreate's check, until it is
        // destroyed. Every copy lives in this one process, so this sees them all.
        var live: WeakReference<MainActivity>? = null
    }
}

// Serves cache/clip — the one image Copy image last put on the clipboard — to
// whichever app pastes it; see MainActivity.copyImage and res/xml/file_paths.
//
// A subclass of our own rather than androidx's FileProvider straight, because
// the manifest merger keys providers on their class name: a plugin that
// declared androidx's would collide with ours and fail the build.
class ClipFileProvider : FileProvider()
