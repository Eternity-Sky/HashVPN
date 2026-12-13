package dev.hashvpn.hashvpn

import android.app.DownloadManager
import android.content.Context
import android.os.Environment
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File

/**
 * MethodChannel "hashvpn/download" — system DownloadManager backed
 * update downloads. Survives process death: the download lives in the
 * system service, shows its own notification with progress, and the
 * pending record in filesDir lets a restarted app resume the flow.
 */
class UpdateDownloadPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler {

    companion object {
        private const val CHANNEL = "hashvpn/download"
        private const val PENDING_FILE = "update_download.json"
        private const val STALE_MS = 24L * 60 * 60 * 1000
    }

    private lateinit var channel: MethodChannel
    private var ctx: Context? = null

    private val dm: DownloadManager?
        get() = ctx?.getSystemService(Context.DOWNLOAD_SERVICE)
            as? DownloadManager

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        ctx = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        ctx = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val c = ctx ?: run { result.error("no_context", null, null); return }
        when (call.method) {
            "enqueue" -> {
                val url = call.argument<String>("url")
                val fileName = call.argument<String>("fileName")
                if (url.isNullOrEmpty() || fileName.isNullOrEmpty()) {
                    result.error("bad_args", "url and fileName required", null)
                    return
                }
                try {
                    val id = dm?.enqueue(
                        DownloadManager.Request(android.net.Uri.parse(url))
                            .setTitle("HashVPN 更新")
                            .setDescription(fileName)
                            .setNotificationVisibility(
                                DownloadManager.Request.VISIBILITY_VISIBLE)
                            .setDestinationInExternalFilesDir(
                                c, Environment.DIRECTORY_DOWNLOADS, fileName)
                            .setAllowedOverMetered(true)
                    ) ?: throw IllegalStateException("DownloadManager unavailable")
                    savePending(JSONObject()
                        .put("id", id).put("fileName", fileName).toString())
                    result.success(id.toString())
                } catch (e: Exception) {
                    result.error("enqueue_failed", e.message, null)
                }
            }
            "status" -> {
                val id = call.argument<String>("id")?.toLongOrNull()
                if (id == null) {
                    result.error("bad_args", "id required", null)
                    return
                }
                result.success(queryStatus(c, id))
            }
            "pending" -> result.success(loadPending()?.toString())
            // Path of the installed base APK — the bsdiff patch's
            // "old" file when applying delta updates.
            "apkPath" -> result.success(c.applicationInfo.sourceDir)
            "clearPending" -> {
                pendingFile(c).delete()
                result.success(null)
            }
            "cancel" -> {
                val id = call.argument<String>("id")?.toLongOrNull()
                if (id != null) dm?.remove(id)
                result.success(null)
            }
            "cleanup" -> {
                try {
                    // Staged APKs older than 24h are dead weight — a user
                    // who waits longer than that to install can just
                    // re-download (files are ~65MB).
                    val dirs = listOf(
                        c.cacheDir,
                        c.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS),
                    )
                    val cutoff = System.currentTimeMillis() - STALE_MS
                    for (dir in dirs) {
                        dir?.listFiles { f ->
                            f.isFile && f.extension == "apk" &&
                                f.lastModified() < cutoff
                        }?.forEach { it.delete() }
                    }
                } catch (_: Exception) {}
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun pendingFile(c: Context) = File(c.filesDir, PENDING_FILE)

    private fun savePending(json: String) {
        try {
            pendingFile(ctx!!).writeText(json)
        } catch (_: Exception) {}
    }

    private fun loadPending(): JSONObject? {
        val f = pendingFile(ctx ?: return null)
        if (!f.exists()) return null
        return try {
            JSONObject(f.readText())
        } catch (_: Exception) {
            null
        }
    }

    /// Live status for [id]; mirrors DownloadManager columns. On
    /// STATUS_SUCCESSFUL also resolves the absolute staged path.
    private fun queryStatus(c: Context, id: Long): Map<String, Any?> {
        val d = dm ?: return mapOf("status" to -1)
        val query = DownloadManager.Query().setFilterById(id)
        d.query(query)?.use { cursor ->
                if (!cursor.moveToFirst()) return mapOf("status" to -1)
                fun col(name: String) =
                    cursor.getColumnIndex(name).let {
                        if (it >= 0) cursor.getLong(it) else -1L
                    }
                val status = col(DownloadManager.COLUMN_STATUS).toInt()
                val fileName = pendingFileNameFor(c, id)
                val path = if (status == DownloadManager.STATUS_SUCCESSFUL &&
                    fileName != null
                ) {
                    File(c.getExternalFilesDir(
                        Environment.DIRECTORY_DOWNLOADS), fileName)
                        .absolutePath
                } else null
                return mapOf(
                    "status" to status,
                    "received" to col(
                        DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR),
                    "total" to col(DownloadManager.COLUMN_TOTAL_SIZE_BYTES),
                    "path" to path,
                )
            }
        return mapOf("status" to -1)
    }

    private fun pendingFileNameFor(c: Context, id: Long): String? {
        val p = loadPending() ?: return null
        return if (p.optLong("id", -1) == id) p.optString("fileName") else null
    }
}
