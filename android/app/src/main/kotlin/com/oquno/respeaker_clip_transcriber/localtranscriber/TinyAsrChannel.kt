package com.oquno.respeaker_clip_transcriber.localtranscriber

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/**
 * Flutter MethodChannel bridge for TinyASR (Apache-2.0) on-device transcription
 * and on-demand model download.
 */
class TinyAsrChannel(
    context: Context,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "tinyasr-worker").apply { isDaemon = true }
    }
    private val engine = TinyAsrEngine(context.applicationContext)
    @Volatile
    private var disposed = false

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> {
                executor.execute {
                    val st = engine.status()
                    postSuccess(result, statusMap(st))
                }
            }

            "downloadModels" -> {
                executor.execute {
                    try {
                        val st = engine.downloadModels { text, frac ->
                            if (!disposed) {
                                mainHandler.post {
                                    if (!disposed) {
                                        runCatching {
                                            channel.invokeMethod(
                                                "onDownloadProgress",
                                                mapOf("statusText" to text, "fraction" to frac)
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        postSuccess(result, statusMap(st))
                    } catch (e: Exception) {
                        postError(result, "DOWNLOAD_FAILED", e.message ?: "モデルダウンロード失敗")
                    }
                }
            }

            "deleteModels" -> {
                executor.execute {
                    try {
                        val st = engine.deleteModels()
                        postSuccess(result, statusMap(st))
                    } catch (e: Exception) {
                        postError(result, "DELETE_FAILED", e.message ?: "モデル削除失敗")
                    }
                }
            }

            "transcribe" -> {
                val path = call.argument<String>("path")?.trim().orEmpty()
                if (path.isEmpty()) {
                    result.error("INVALID_ARGS", "音声ファイルパスが空です", null)
                    return
                }
                val file = File(path)
                if (!file.isFile || file.length() <= 0L) {
                    result.error("FILE_NOT_FOUND", "音声ファイルが見つかりません: $path", null)
                    return
                }
                val language = call.argument<String>("language")?.takeIf { it.isNotBlank() } ?: "ja"
                executor.execute {
                    try {
                        val res = engine.transcribe(file, language) { statusText, pct, chars ->
                            if (!disposed) {
                                mainHandler.post {
                                    if (!disposed) {
                                        runCatching {
                                            channel.invokeMethod(
                                                "onProgress",
                                                mapOf(
                                                    "statusText" to statusText,
                                                    "progressPercent" to pct,
                                                    "confirmedChars" to chars
                                                )
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        postSuccess(
                            result,
                            mapOf(
                                "text" to res.text,
                                "elapsedSec" to res.elapsedSec
                            )
                        )
                    } catch (e: Exception) {
                        postError(result, "TRANSCRIPTION_FAILED", e.message ?: "TinyASR 文字起こし失敗")
                    }
                }
            }

            "cancel" -> {
                engine.cancel()
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    private fun statusMap(st: TinyAsrEngine.Status): Map<String, Any?> = mapOf(
        "nativeAvailable" to st.nativeAvailable,
        "nativeVersion" to st.nativeVersion,
        "modelsInstalled" to st.modelsInstalled,
        "paraInstalled" to st.paraInstalled,
        "totalBytes" to st.totalBytes,
        "message" to st.message
    )

    private fun postSuccess(result: MethodChannel.Result, payload: Any?) {
        mainHandler.post {
            if (!disposed) result.success(payload)
        }
    }

    private fun postError(result: MethodChannel.Result, code: String, message: String) {
        mainHandler.post {
            if (!disposed) result.error(code, message, null)
        }
    }

    fun dispose() {
        disposed = true
        engine.cancel()
        executor.execute { engine.releaseModel() }
        executor.shutdown()
        mainHandler.removeCallbacksAndMessages(null)
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL_NAME = "com.oquno.respeaker_clip_transcriber/tinyasr"
    }
}
