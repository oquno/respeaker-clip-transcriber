package com.oquno.respeaker_clip_transcriber.export

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Flutter MethodChannel for sharing text/files, saving documents via SAF
 * (including Google Drive), and auto-saving to a persisted SAF folder tree.
 */
class ExportChannel(
    private val activity: Activity,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    private data class PendingSave(
        val text: String,
        val result: MethodChannel.Result
    )

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingSave: PendingSave? = null
    private var pendingPickFolder: MethodChannel.Result? = null
    private var disposed = false

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "shareText" -> handleShareText(call, result)
            "shareFile" -> handleShareFile(call, result)
            "saveDocument" -> handleSaveDocument(call, result)
            "pickFolder" -> handlePickFolder(result)
            "saveToFolder" -> handleSaveToFolder(call, result)
            else -> result.notImplemented()
        }
    }

    private fun handleShareText(call: MethodCall, result: MethodChannel.Result) {
        val text = call.argument<String>("text").orEmpty()
        if (text.isEmpty()) {
            result.error("INVALID_ARGS", "共有するテキストが空です", null)
            return
        }
        val subject = call.argument<String>("subject")
        try {
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
                if (!subject.isNullOrBlank()) {
                    putExtra(Intent.EXTRA_SUBJECT, subject)
                }
            }
            activity.startActivity(Intent.createChooser(intent, "文字起こしを共有"))
            result.success(true)
        } catch (e: Exception) {
            result.error("SHARE_FAILED", "共有に失敗しました: ${e.message}", null)
        }
    }

    private fun handleShareFile(call: MethodCall, result: MethodChannel.Result) {
        val text = call.argument<String>("text").orEmpty()
        if (text.isEmpty()) {
            result.error("INVALID_ARGS", "共有するテキストが空です", null)
            return
        }
        val rawName = call.argument<String>("fileName").orEmpty()
        val mimeType = call.argument<String>("mimeType")?.takeIf { it.isNotBlank() } ?: "text/plain"
        val targetPackage = call.argument<String>("targetPackage")?.takeIf { it.isNotBlank() }
        val safeName = sanitizeFileName(rawName, defaultExt = if (mimeType == "text/markdown") "md" else "txt")

        try {
            val dir = TranscriptExportProvider.shareDir(activity.applicationContext)
            val file = File(dir, safeName)
            file.writeText(text, Charsets.UTF_8)
            pruneSharedCache(dir)

            val uri = TranscriptExportProvider.uriFor(activity.applicationContext, safeName)
            val baseIntent = Intent(Intent.ACTION_SEND).apply {
                type = mimeType
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_SUBJECT, safeName)
                clipData = ClipData.newRawUri(safeName, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }

            if (targetPackage != null) {
                val targeted = Intent(baseIntent).setPackage(targetPackage)
                if (activity.packageManager.resolveActivity(targeted, 0) != null) {
                    activity.grantUriPermission(
                        targetPackage,
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                    activity.startActivity(targeted)
                    result.success(true)
                    return
                }
            }

            activity.startActivity(Intent.createChooser(baseIntent, "ファイルを共有"))
            result.success(true)
        } catch (e: Exception) {
            result.error("SHARE_FILE_FAILED", "ファイル共有に失敗しました: ${e.message}", null)
        }
    }

    @Suppress("DEPRECATION")
    private fun handleSaveDocument(call: MethodCall, result: MethodChannel.Result) {
        if (pendingSave != null) {
            result.error("BUSY", "ファイル保存ダイアログが開いています", null)
            return
        }
        val text = call.argument<String>("text").orEmpty()
        val suggestedName = call.argument<String>("suggestedName")?.takeIf { it.isNotBlank() }
            ?: "transcript.txt"
        val mimeType = call.argument<String>("mimeType")?.takeIf { it.isNotBlank() } ?: "text/plain"

        try {
            pendingSave = PendingSave(text = text, result = result)
            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = mimeType
                putExtra(Intent.EXTRA_TITLE, suggestedName)
            }
            activity.startActivityForResult(intent, REQ_CREATE_DOCUMENT)
        } catch (e: Exception) {
            pendingSave = null
            result.error("SAVE_FAILED", "保存画面を開けませんでした: ${e.message}", null)
        }
    }

    @Suppress("DEPRECATION")
    private fun handlePickFolder(result: MethodChannel.Result) {
        if (pendingPickFolder != null) {
            result.error("BUSY", "フォルダ選択ダイアログが開いています", null)
            return
        }
        try {
            pendingPickFolder = result
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                )
            }
            activity.startActivityForResult(intent, REQ_PICK_FOLDER)
        } catch (e: Exception) {
            pendingPickFolder = null
            result.error("PICK_FOLDER_FAILED", "フォルダ選択を開けませんでした: ${e.message}", null)
        }
    }

    private fun handleSaveToFolder(call: MethodCall, result: MethodChannel.Result) {
        val treeUriString = call.argument<String>("treeUri")?.trim().orEmpty()
        val fileName = call.argument<String>("fileName")?.trim().orEmpty()
        val text = call.argument<String>("text").orEmpty()
        val mimeType = call.argument<String>("mimeType")?.takeIf { it.isNotBlank() } ?: "text/plain"

        if (treeUriString.isEmpty() || fileName.isEmpty()) {
            result.error("INVALID_ARGS", "保存先フォルダまたはファイル名が空です", null)
            return
        }

        val appContext = activity.applicationContext
        Thread({
            try {
                val treeUri = Uri.parse(treeUriString)
                val parentDocId = DocumentsContract.getTreeDocumentId(treeUri)
                val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
                val created = DocumentsContract.createDocument(
                    appContext.contentResolver,
                    parentDocUri,
                    mimeType,
                    fileName
                ) ?: error("ファイルを作成できませんでした")
                appContext.contentResolver.openOutputStream(created, "wt")?.use { out ->
                    out.write(text.toByteArray(Charsets.UTF_8))
                    out.flush()
                } ?: error("出力ストリームを開けませんでした")
                mainHandler.post {
                    if (!disposed) result.success(created.toString())
                }
            } catch (e: Exception) {
                mainHandler.post {
                    if (!disposed) result.error("AUTO_SAVE_FAILED", "自動保存失敗: ${e.message}", null)
                }
            }
        }, "saf-auto-save").start()
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQ_CREATE_DOCUMENT -> {
                val pending = pendingSave ?: return false
                pendingSave = null
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null) {
                    pending.result.success(null)
                    return true
                }
                val appContext = activity.applicationContext
                Thread({
                    try {
                        appContext.contentResolver.openOutputStream(uri, "wt")?.use { out ->
                            out.write(pending.text.toByteArray(Charsets.UTF_8))
                            out.flush()
                        } ?: error("出力先を開けません")
                        mainHandler.post {
                            if (!disposed) pending.result.success(uri.toString())
                        }
                    } catch (e: Exception) {
                        mainHandler.post {
                            if (!disposed) pending.result.error("SAVE_FAILED", "保存に失敗しました: ${e.message}", null)
                        }
                    }
                }, "saf-save-doc").start()
                return true
            }

            REQ_PICK_FOLDER -> {
                val pending = pendingPickFolder ?: return false
                pendingPickFolder = null
                val treeUri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (treeUri == null) {
                    pending.success(null)
                    return true
                }
                try {
                    val flags = (data?.flags ?: 0) and
                        (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                    val persistFlags = if (flags != 0) flags else {
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    }
                    activity.contentResolver.takePersistableUriPermission(treeUri, persistFlags)
                    val label = runCatching { DocumentsContract.getTreeDocumentId(treeUri) }
                        .getOrDefault(treeUri.lastPathSegment ?: treeUri.toString())
                    pending.success(mapOf("uri" to treeUri.toString(), "label" to label))
                } catch (e: Exception) {
                    pending.error("PICK_FOLDER_FAILED", "フォルダ権限の取得に失敗しました: ${e.message}", null)
                }
                return true
            }

            else -> return false
        }
    }

    fun dispose() {
        disposed = true
        pendingSave?.result?.error("CANCELLED", "Activity終了", null)
        pendingSave = null
        pendingPickFolder?.error("CANCELLED", "Activity終了", null)
        pendingPickFolder = null
        mainHandler.removeCallbacksAndMessages(null)
        channel.setMethodCallHandler(null)
    }

    private fun pruneSharedCache(dir: File, keepCount: Int = 30) {
        val files = dir.listFiles { f -> f.isFile }?.sortedByDescending { it.lastModified() } ?: return
        files.drop(keepCount).forEach { runCatching { it.delete() } }
    }

    companion object {
        const val CHANNEL_NAME = "com.oquno.respeaker_clip_transcriber/export"
        private const val REQ_CREATE_DOCUMENT = 4101
        private const val REQ_PICK_FOLDER = 4102

        internal fun sanitizeFileName(raw: String, defaultExt: String = "txt"): String {
            val cleaned = raw.replace(Regex("[^A-Za-z0-9._\\-]"), "_").trim('_', '.')
            val base = cleaned.ifBlank { "transcript.$defaultExt" }
            val withExt = if (base.contains('.')) base else "$base.$defaultExt"
            return withExt.take(120)
        }
    }
}
