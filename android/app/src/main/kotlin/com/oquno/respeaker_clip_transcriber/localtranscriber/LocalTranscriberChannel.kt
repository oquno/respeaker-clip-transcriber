package com.oquno.respeaker_clip_transcriber.localtranscriber

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.SpeechRecognizer
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Flutter MethodChannel bridge for the embedded oquno/local-transcriber engine.
 * Serializes transcription requests FIFO on the main looper.
 */
class LocalTranscriberChannel(
    private val context: Context,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    private data class PendingRequest(
        val file: File,
        val language: String,
        val paced: Boolean,
        val result: MethodChannel.Result
    )

    private data class ActiveRequest(
        val request: PendingRequest,
        val writer: TranscriptStore.SessionWriter,
        val diagnostics: DiagnosticsLogger
    )

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val queue = ArrayDeque<PendingRequest>()

    private var engineApi33: Any? = null
    private var active: ActiveRequest? = null
    private var supportRecognizer: SpeechRecognizer? = null
    private var disposed = false
    private var lastProgressPushAtMs = 0L
    private var lastProgressPercent = -1
    private var lastProgressSegments = -1

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "transcribe" -> handleTranscribe(call, result)
            "checkSupport" -> handleCheckSupport(call, result)
            "cancel" -> {
                cancelActive("キャンセルされました")
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleTranscribe(call: MethodCall, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.error(
                "UNSUPPORTED_OS",
                "ローカル文字起こしには Android 13 (API 33) 以上が必要です（現在 API ${Build.VERSION.SDK_INT}）",
                null
            )
            return
        }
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
        val language = call.argument<String>("language")?.takeIf { it.isNotBlank() }
            ?: TranscriptionEngine.DEFAULT_LANGUAGE
        val paced = call.argument<Boolean>("paced") ?: false

        queue.addLast(PendingRequest(file = file, language = language, paced = paced, result = result))
        processNext()
    }

    private fun processNext() {
        if (disposed || active != null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val next = queue.removeFirstOrNull() ?: return
        startApi33(next)
    }

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun startApi33(req: PendingRequest) {
        if (!SpeechRecognizer.isOnDeviceRecognitionAvailable(context)) {
            req.result.error(
                "UNAVAILABLE",
                "端末内オンデバイス音声認識サービスが利用できません（クラウドへのフォールバックはしません）",
                null
            )
            mainHandler.post { processNext() }
            return
        }
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            req.result.error(
                "PERMISSION_DENIED",
                "RECORD_AUDIO（マイク）権限が必要です。権限を許可してください。",
                null
            )
            mainHandler.post { processNext() }
            return
        }

        val writer = try {
            TranscriptStore.startSession(context.filesDir, req.file.nameWithoutExtension)
        } catch (e: Exception) {
            req.result.error("IO_ERROR", "一時文字起こしファイルの作成に失敗しました: ${e.message}", null)
            mainHandler.post { processNext() }
            return
        }
        val diagnostics = DiagnosticsLogger()
        val current = ActiveRequest(request = req, writer = writer, diagnostics = diagnostics)
        active = current
        lastProgressPushAtMs = 0L
        lastProgressPercent = -1
        lastProgressSegments = -1

        val engine = getOrCreateEngineApi33()
        val started = engine.start(
            TranscriptionEngine.Config(
                audioUri = Uri.fromFile(req.file),
                language = req.language,
                paced = req.paced,
                transcriptWriter = writer,
                diagnostics = diagnostics
            )
        )
        if (!started) {
            active = null
            req.result.error("BUSY", "文字起こしエンジンの起動に失敗しました", null)
            mainHandler.post { processNext() }
        }
    }

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun getOrCreateEngineApi33(): TranscriptionEngine {
        val existing = engineApi33 as? TranscriptionEngine
        if (existing != null) return existing
        val created = TranscriptionEngine(
            context = context,
            listener = object : TranscriptionEngine.Listener {
                override fun onProgress(snapshot: TranscriptionEngine.ProgressSnapshot) {
                    if (disposed || active == null) return
                    val now = android.os.SystemClock.elapsedRealtime()
                    val changed = snapshot.progressPercent != lastProgressPercent ||
                        snapshot.segmentCount != lastProgressSegments
                    if (!changed && now - lastProgressPushAtMs < 1_000L) return
                    lastProgressPushAtMs = now
                    lastProgressPercent = snapshot.progressPercent
                    lastProgressSegments = snapshot.segmentCount
                    val statusText = buildString {
                        append(snapshot.statusText)
                        if (snapshot.confirmedChars > 0) {
                            append(" (${snapshot.confirmedChars}文字)")
                        }
                    }
                    runCatching {
                        channel.invokeMethod(
                            "onProgress",
                            mapOf(
                                "statusText" to statusText,
                                "progressPercent" to snapshot.progressPercent,
                                "segmentCount" to snapshot.segmentCount,
                                "confirmedChars" to snapshot.confirmedChars,
                                "eofSent" to snapshot.eofSent
                            )
                        )
                    }
                }

                override fun onFinished(outcome: TranscriptionEngine.Outcome) {
                    val finished = active ?: return
                    active = null
                    TranscriptStore.pruneOld(context.filesDir)

                    val text = runCatching { finished.writer.readAll().trim() }.getOrDefault("")
                    val diag = finished.diagnostics.fullText()
                    if (outcome.cancelled) {
                        finished.request.result.error("CANCELLED", outcome.reason, diag)
                    } else if (text.isNotEmpty()) {
                        finished.request.result.success(
                            mapOf(
                                "text" to text,
                                "complete" to outcome.complete,
                                "reason" to outcome.reason,
                                "segmentCount" to outcome.segmentCount,
                                "diagnostics" to diag
                            )
                        )
                    } else {
                        finished.request.result.error("TRANSCRIPTION_FAILED", outcome.reason, diag)
                    }
                    mainHandler.post { processNext() }
                }
            }
        )
        engineApi33 = created
        return created
    }

    private fun handleCheckSupport(call: MethodCall, result: MethodChannel.Result) {
        val hasMic = context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(
                mapOf(
                    "sdkInt" to Build.VERSION.SDK_INT,
                    "supportedApi" to false,
                    "available" to false,
                    "hasRecordAudioPermission" to hasMic,
                    "installedLanguages" to emptyList<String>(),
                    "supportedLanguages" to emptyList<String>(),
                    "pendingLanguages" to emptyList<String>(),
                    "message" to "Android 13 (API 33) 以上が必要です（現在 API ${Build.VERSION.SDK_INT}）"
                )
            )
            return
        }
        val language = call.argument<String>("language")?.takeIf { it.isNotBlank() }
            ?: TranscriptionEngine.DEFAULT_LANGUAGE
        checkSupportApi33(language, hasMic, result)
    }

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun checkSupportApi33(language: String, hasMic: Boolean, result: MethodChannel.Result) {
        val available = SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
        if (!available) {
            result.success(
                mapOf(
                    "sdkInt" to Build.VERSION.SDK_INT,
                    "supportedApi" to true,
                    "available" to false,
                    "hasRecordAudioPermission" to hasMic,
                    "installedLanguages" to emptyList<String>(),
                    "supportedLanguages" to emptyList<String>(),
                    "pendingLanguages" to emptyList<String>(),
                    "message" to "端末内オンデバイス音声認識サービスが見つかりません"
                )
            )
            return
        }
        if (supportRecognizer != null) {
            result.error("BUSY", "対応状態の確認が実行中です", null)
            return
        }
        try {
            val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
            supportRecognizer = recognizer
            var replied = false

            fun finish(payload: Map<String, Any?>) {
                if (replied) return
                replied = true
                if (supportRecognizer === recognizer) {
                    supportRecognizer = null
                }
                runCatching { recognizer.destroy() }
                if (!disposed) {
                    result.success(payload)
                }
            }

            recognizer.checkRecognitionSupport(
                TranscriptionEngine.buildRecognitionIntent(language),
                context.mainExecutor,
                object : RecognitionSupportCallback {
                    override fun onSupportResult(s: RecognitionSupport) {
                        val installed = s.installedOnDeviceLanguages
                        val supported = s.supportedOnDeviceLanguages
                        val pending = s.pendingOnDeviceLanguages
                        val hasLang = installed.any { it.equals(language, ignoreCase = true) }
                        val summary = buildString {
                            append(if (hasLang) "$language 導入済み" else "$language 未導入")
                            append(" / マイク権限: ${if (hasMic) "許可済み" else "未許可"}")
                            append(" (installed=${installed.joinToString(",")})")
                        }
                        finish(
                            mapOf(
                                "sdkInt" to Build.VERSION.SDK_INT,
                                "supportedApi" to true,
                                "available" to true,
                                "hasRecordAudioPermission" to hasMic,
                                "installedLanguages" to installed,
                                "supportedLanguages" to supported,
                                "pendingLanguages" to pending,
                                "message" to summary
                            )
                        )
                    }

                    override fun onError(error: Int) {
                        finish(
                            mapOf(
                                "sdkInt" to Build.VERSION.SDK_INT,
                                "supportedApi" to true,
                                "available" to true,
                                "hasRecordAudioPermission" to hasMic,
                                "installedLanguages" to emptyList<String>(),
                                "supportedLanguages" to emptyList<String>(),
                                "pendingLanguages" to emptyList<String>(),
                                "message" to "対応確認エラー: ${TranscriptionEngine.errorName(error)} ($error)"
                            )
                        )
                    }
                }
            )
            mainHandler.postDelayed(
                {
                    finish(
                        mapOf(
                            "sdkInt" to Build.VERSION.SDK_INT,
                            "supportedApi" to true,
                            "available" to true,
                            "hasRecordAudioPermission" to hasMic,
                            "installedLanguages" to emptyList<String>(),
                            "supportedLanguages" to emptyList<String>(),
                            "pendingLanguages" to emptyList<String>(),
                            "message" to "対応確認: タイムアウト"
                        )
                    )
                },
                15_000L
            )
        } catch (e: Exception) {
            runCatching { supportRecognizer?.destroy() }
            supportRecognizer = null
            result.error("CHECK_FAILED", "対応確認に失敗しました: ${e.message}", null)
        }
    }

    private fun cancelActive(reason: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            (engineApi33 as? TranscriptionEngine)?.cancel(reason)
        }
    }

    fun dispose() {
        disposed = true
        cancelActive("Activity終了")
        while (queue.isNotEmpty()) {
            val pending = queue.removeFirst()
            pending.result.error("CANCELLED", "Activity終了", null)
        }
        runCatching { supportRecognizer?.destroy() }
        supportRecognizer = null
        mainHandler.removeCallbacksAndMessages(null)
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL_NAME = "com.oquno.respeaker_clip_transcriber/local_transcriber"
    }
}
