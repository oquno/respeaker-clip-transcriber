package com.oquno.respeaker_clip_transcriber.localtranscriber

import android.content.Context
import android.content.Intent
import android.media.AudioFormat
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import androidx.annotation.RequiresApi
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Ported from oquno/local-transcriber.
 * Streaming on-device transcription engine using Android 13+ SpeechRecognizer
 * with EXTRA_AUDIO_SOURCE and EXTRA_SEGMENTED_SESSION.
 *
 * All public methods and [Listener] callbacks run on the Android main looper because
 * [SpeechRecognizer] requires main-thread ownership.
 */
@RequiresApi(Build.VERSION_CODES.TIRAMISU)
internal class TranscriptionEngine(
    private val context: Context,
    private val listener: Listener
) {
    interface Listener {
        fun onProgress(snapshot: ProgressSnapshot) {}
        fun onSegment(text: String, segmentCount: Int, confirmedChars: Int, afterEof: Boolean) {}
        fun onPartial(text: String) {}
        fun onLogUpdated() {}
        fun onFinished(outcome: Outcome)
    }

    data class Config(
        val audioUri: Uri,
        val language: String = DEFAULT_LANGUAGE,
        val paced: Boolean = false,
        val transcriptWriter: TranscriptStore.SessionWriter,
        val diagnostics: DiagnosticsLogger
    )

    data class ProgressSnapshot(
        val statusText: String,
        val progressPercent: Int,
        val decodedBytes: Long,
        val sentBytes: Long,
        val totalEstimatedBytes: Long,
        val segmentCount: Int,
        val afterEofSegmentCount: Int,
        val confirmedChars: Int,
        val eofSent: Boolean
    )

    data class Outcome(
        val complete: Boolean,
        val cancelled: Boolean,
        val segmentedEnd: Boolean,
        val reason: String,
        val segmentCount: Int,
        val afterEofSegmentCount: Int,
        val confirmedChars: Int,
        val totalBytes: Long,
        val sentBytes: Long,
        val eofSent: Boolean,
        val totalTimeSec: Double
    )

    private class Run(val config: Config) {
        val cancelled = AtomicBoolean(false)
        val userCancelled = AtomicBoolean(false)
        val decodeFailed = AtomicBoolean(false)
        val queue = BoundedPcmQueue()
        val started = SystemClock.elapsedRealtime()
        @Volatile var decodeStarted = 0L
        @Volatile var decodeFinishedAt = 0L
        @Volatile var recognizeStarted = 0L
        @Volatile var durationUs = 0L
        @Volatile var estimatedPcmBytes = 0L
        @Volatile var decodedBytes = 0L
        @Volatile var decodedMediaUs = 0L
        @Volatile var totalDecodedBytes = 0L
        @Volatile var sent = 0L
        @Volatile var lastWrite = started
        @Volatile var eofAt = 0L
        @Volatile var lastRecognitionActivityAt = started
        var lastSummaryAt = started
        var lastPartialText = ""
        var reader: ParcelFileDescriptor? = null
        var recognizer: SpeechRecognizer? = null
        var segmentCount = 0
        var afterEofSegmentCount = 0
        var confirmedChars = 0
        var ready = false

        fun effectiveTotalBytes(): Long = when {
            decodeFinishedAt > 0L -> totalDecodedBytes
            estimatedPcmBytes > 0L -> maxOf(estimatedPcmBytes, decodedBytes, sent)
            else -> maxOf(decodedBytes, sent)
        }

        fun audioDurationMs(): Long = when {
            totalDecodedBytes > 0L -> (totalDecodedBytes * 1000L) / PcmDecoder.BYTES_PER_SECOND
            durationUs > 0L -> durationUs / 1000L
            decodedBytes > 0L -> (decodedBytes * 1000L) / PcmDecoder.BYTES_PER_SECOND
            else -> 0L
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var active: Run? = null
    private var pendingTick: Runnable? = null

    val isRunning: Boolean
        get() = active != null

    fun start(config: Config): Boolean {
        if (active != null) return false
        val run = Run(config)
        active = run
        config.diagnostics.resetSessionCounters()

        log(run, "----- 開始 (ストリーミング): ${if (config.paced) "実時間相当" else "最速送信"} / 言語=${config.language} -----")
        listener.onProgress(
            ProgressSnapshot(
                statusText = "音声ファイルを解析中...",
                progressPercent = 0,
                decodedBytes = 0L,
                sentBytes = 0L,
                totalEstimatedBytes = 0L,
                segmentCount = 0,
                afterEofSegmentCount = 0,
                confirmedChars = 0,
                eofSent = false
            )
        )

        Thread({
            try {
                val info = PcmDecoder.probe(context, config.audioUri)
                if (run.cancelled.get()) return@Thread
                run.durationUs = info.durationUs
                run.estimatedPcmBytes = info.estimatedPcmBytes
                handler.post {
                    if (active === run) {
                        val durStr = if (info.durationUs > 0L) formatDuration(info.durationUs / 1_000_000.0) else "不明"
                        log(run, "解析完了: ${info.mime}, 推定音声長=$durStr (推定PCM=${formatBytes(info.estimatedPcmBytes)})")
                        startStreamingRecognition(run)
                    }
                }
            } catch (e: Exception) {
                handler.post {
                    if (active === run) finishRun(run, "音声解析失敗: ${e.message}", segmentedEnd = false)
                }
            }
        }, "pcm-probe").start()
        return true
    }

    fun cancel(reason: String = "ユーザーによる中断") {
        val run = active ?: return
        run.userCancelled.set(true)
        finishRun(run, reason, segmentedEnd = false)
    }

    private fun startStreamingRecognition(run: Run) {
        var writer: ParcelFileDescriptor? = null
        try {
            val pipe = ParcelFileDescriptor.createPipe()
            run.reader = pipe[0]
            val writeEnd = pipe[1]
            writer = writeEnd

            val r = SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
            run.recognizer = r
            r.setRecognitionListener(recognitionListener(run))
            val request = buildRecognitionIntent(run.config.language).apply {
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, pipe[0])
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
                putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, PcmDecoder.RATE)
                putExtra(RecognizerIntent.EXTRA_SEGMENTED_SESSION, RecognizerIntent.EXTRA_AUDIO_SOURCE)
            }
            val now = SystemClock.elapsedRealtime()
            run.recognizeStarted = now
            run.decodeStarted = now
            run.lastWrite = now
            run.lastRecognitionActivityAt = now
            run.lastSummaryAt = now
            r.startListening(request)
            log(run, "startListening: on-device / EXTRA_AUDIO_SOURCE / EXTRA_SEGMENTED_SESSION")

            Thread({ decodeToQueue(run) }, "pcm-decoder").start()
            Thread({ feedFromQueue(run, writeEnd) }, "pcm-pipe").start()
            writer = null
            tick(run)
        } catch (e: Exception) {
            runCatching { writer?.close() }
            run.queue.cancel()
            finishRun(run, "認識開始失敗: ${e.message}", segmentedEnd = false)
        }
    }

    private fun decodeToQueue(run: Run) {
        try {
            val decoded = PcmDecoder.decodeStream(
                context = context,
                uri = run.config.audioUri,
                sink = { data, offset, length ->
                    if (run.cancelled.get()) false else run.queue.write(data, offset, length)
                },
                cancelled = { run.cancelled.get() },
                onProgress = { progress ->
                    run.decodedBytes = progress.decodedBytes
                    if (progress.mediaPositionUs > run.decodedMediaUs) {
                        run.decodedMediaUs = progress.mediaPositionUs
                    }
                },
                log = { message -> handler.post { if (active === run) log(run, message) } }
            )
            run.decodedBytes = decoded.bytes
            run.totalDecodedBytes = decoded.bytes
            run.decodeFinishedAt = SystemClock.elapsedRealtime()
            run.queue.finish()

            val decodeSec = elapsed(run.decodeStarted)
            handler.post {
                if (active === run) {
                    log(
                        run,
                        "PCM変換完了: ${decoded.bytes} bytes (${seconds(decoded.bytes)} 秒) / " +
                            "変換 $decodeSec 秒 / キュー最大 ${formatBytes(run.queue.peakBufferedBytes())}"
                    )
                }
            }
        } catch (e: Exception) {
            run.decodeFailed.set(true)
            run.queue.fail(e)
            if (!run.cancelled.get()) {
                handler.post {
                    if (active === run) finishRun(run, "PCM変換失敗: ${e.message}", segmentedEnd = false)
                }
            }
        }
    }

    private fun feedFromQueue(run: Run, fd: ParcelFileDescriptor) {
        try {
            fd.use { writeEnd ->
                val raw = writeEnd.fileDescriptor
                val flags = Os.fcntlInt(raw, OsConstants.F_GETFL, 0)
                Os.fcntlInt(raw, OsConstants.F_SETFL, flags or OsConstants.O_NONBLOCK)
                val buffer = ByteArray(3200) // 100 ms PCM.
                while (!run.cancelled.get()) {
                    val n = run.queue.read(buffer, 0, buffer.size)
                    if (n < 0) break
                    var offset = 0
                    while (offset < n && !run.cancelled.get()) {
                        if (run.config.paced) {
                            val due = run.recognizeStarted + run.sent * 1000 / PcmDecoder.BYTES_PER_SECOND
                            val wait = due - SystemClock.elapsedRealtime()
                            if (wait > 0) Thread.sleep(minOf(wait, 100))
                            if (SystemClock.elapsedRealtime() < due) continue
                        }
                        try {
                            val written = Os.write(raw, buffer, offset, n - offset)
                            if (written > 0) {
                                offset += written
                                run.sent += written
                                run.lastWrite = SystemClock.elapsedRealtime()
                            } else {
                                Thread.sleep(20)
                            }
                        } catch (e: ErrnoException) {
                            if (e.errno == OsConstants.EAGAIN || e.errno == OsConstants.EINTR) {
                                Thread.sleep(20)
                            } else {
                                throw e
                            }
                        }
                    }
                }
                if (!run.cancelled.get() && run.decodeFinishedAt > 0L && run.sent == run.totalDecodedBytes) {
                    run.eofAt = SystemClock.elapsedRealtime()
                }
            }
            if (!run.cancelled.get() && run.eofAt > 0L) {
                handler.post {
                    if (active === run) {
                        run.config.diagnostics.flushSummary("EOF前集約", extra = "PCM転送=${seconds(run.sent)}秒")
                        log(run, "PCM送信完了・EOF: ${run.sent}/${run.totalDecodedBytes} bytes")
                    }
                }
            }
        } catch (e: Exception) {
            run.queue.cancel()
            if (!run.cancelled.get() && !run.decodeFailed.get()) {
                handler.post {
                    if (active === run) finishRun(run, "PCM送信失敗: ${e.message}", segmentedEnd = false)
                }
            }
        }
    }

    private fun tick(run: Run) {
        if (active !== run) return
        val now = SystemClock.elapsedRealtime()

        if (now - run.lastSummaryAt >= SUMMARY_INTERVAL_MS && run.config.diagnostics.hasPendingAggregates()) {
            run.lastSummaryAt = now
            val phase = if (run.eofAt > 0L) "認識継続中(EOF後)" else "転送・認識中"
            run.config.diagnostics.flushSummary(
                "定期集約($phase)",
                extra = "PCM変換=${seconds(run.decodedBytes)}秒, 転送=${seconds(run.sent)}秒"
            )
            listener.onLogUpdated()
        }

        listener.onProgress(buildSnapshot(run, now))

        val decision = TimeoutPolicy.evaluate(
            TimeoutPolicy.Snapshot(
                nowMs = now,
                recognizeStartedMs = run.recognizeStarted,
                sentBytes = run.sent,
                lastWriteMs = run.lastWrite,
                eofAtMs = run.eofAt,
                lastRecognitionActivityMs = run.lastRecognitionActivityAt,
                audioDurationMs = run.audioDurationMs()
            )
        )
        when (decision) {
            is TimeoutPolicy.Decision.Timeout -> finishRun(run, decision.reason, segmentedEnd = false)
            TimeoutPolicy.Decision.Continue -> {
                val next = Runnable { tick(run) }
                pendingTick = next
                handler.postDelayed(next, 500)
            }
        }
    }

    private fun buildSnapshot(run: Run, now: Long): ProgressSnapshot {
        val effectiveTotal = run.effectiveTotalBytes()
        val transferPct = if (run.eofAt > 0L) {
            100
        } else if (effectiveTotal > 0L) {
            ((100.0 * run.sent) / effectiveTotal).toInt().coerceIn(0, 99)
        } else {
            0
        }
        val progressPercent = if (run.eofAt > 0L) 99 else (transferPct * 95 / 100).coerceIn(0, 95)
        val statusText = when {
            run.eofAt > 0L -> "端末内で文字起こし中…（確定 ${run.segmentCount} 件）"
            else -> "端末内で文字起こし中… ($transferPct%)"
        }
        return ProgressSnapshot(
            statusText = statusText,
            progressPercent = progressPercent,
            decodedBytes = run.decodedBytes,
            sentBytes = run.sent,
            totalEstimatedBytes = effectiveTotal,
            segmentCount = run.segmentCount,
            afterEofSegmentCount = run.afterEofSegmentCount,
            confirmedChars = run.confirmedChars,
            eofSent = run.eofAt > 0L
        )
    }

    private fun recognitionListener(run: Run) = object : RecognitionListener {
        private fun current() = active === run
        private fun markActivity() {
            run.lastRecognitionActivityAt = SystemClock.elapsedRealtime()
        }

        override fun onReadyForSpeech(params: Bundle?) {
            if (!current()) return
            run.ready = true
            markActivity()
            log(run, "onReadyForSpeech")
        }

        override fun onBeginningOfSpeech() {
            if (!current()) return
            markActivity()
            run.config.diagnostics.recordSpeechStart()
            listener.onLogUpdated()
        }

        override fun onRmsChanged(rmsdB: Float) {}
        override fun onBufferReceived(buffer: ByteArray?) {}

        override fun onEndOfSpeech() {
            if (!current()) return
            markActivity()
            run.config.diagnostics.recordSpeechEnd(run.sent, run.effectiveTotalBytes())
            listener.onLogUpdated()
        }

        override fun onError(error: Int) {
            if (current()) finishRun(run, "onError: ${errorName(error)} ($error)", segmentedEnd = false)
        }

        override fun onPartialResults(partialResults: Bundle?) {
            if (!current()) return
            val text = best(partialResults)
            run.config.diagnostics.recordPartial()
            if (text.isNotBlank() && text != run.lastPartialText) {
                run.lastPartialText = text
                markActivity()
            }
            listener.onPartial(text)
        }

        override fun onResults(results: Bundle?) {
            if (!current()) return
            markActivity()
            val text = best(results)
            if (run.segmentCount == 0) {
                appendResult(run, text, afterEof = run.eofAt > 0L)
            } else {
                log(run, "onResults（重複防止のため追加せず）: ${text.take(80)}")
            }
            finishRun(run, "onResults: 通常終了", segmentedEnd = false)
        }

        override fun onSegmentResults(segmentResults: Bundle) {
            if (!current()) return
            markActivity()
            run.segmentCount++
            run.lastPartialText = ""
            val afterEof = run.eofAt > 0L
            if (afterEof) run.afterEofSegmentCount++
            val text = best(segmentResults)
            appendResult(run, text, afterEof)
            listener.onPartial("")
            run.config.diagnostics.recordSegment(run.segmentCount, seconds(run.sent), afterEof, text.trim().length)
            listener.onLogUpdated()
        }

        override fun onEndOfSegmentedSession() {
            if (current()) finishRun(run, "onEndOfSegmentedSession", segmentedEnd = true)
        }

        override fun onEvent(eventType: Int, params: Bundle?) {
            if (!current()) return
            run.config.diagnostics.recordEvent(eventType)
            listener.onLogUpdated()
        }
    }

    private fun best(bundle: Bundle?) =
        bundle?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()

    private fun appendResult(run: Run, s: String, afterEof: Boolean) {
        val trimmed = s.trim()
        if (trimmed.isEmpty()) return
        run.confirmedChars += trimmed.length
        runCatching {
            run.config.transcriptWriter.appendSegment(trimmed)
        }.onFailure { e ->
            log(run, "逐次保存失敗: ${e.message}")
        }
        listener.onSegment(trimmed, run.segmentCount, run.confirmedChars, afterEof)
    }

    private fun finishRun(run: Run, reason: String, segmentedEnd: Boolean) {
        if (active !== run) return
        val totalBytes = if (run.decodeFinishedAt > 0L) run.totalDecodedBytes else run.decodedBytes
        val complete = segmentedEnd && run.decodeFinishedAt > 0L && run.sent == run.totalDecodedBytes &&
            run.eofAt > 0L && run.confirmedChars > 0
        active = null
        pendingTick?.let { handler.removeCallbacks(it) }
        pendingTick = null
        run.cancelled.set(true)
        run.queue.cancel()
        runCatching { run.recognizer?.cancel() }
        runCatching { run.recognizer?.destroy() }
        runCatching { run.reader?.close() }
        run.config.transcriptWriter.deleteIfEmpty()
        listener.onPartial("")

        val now = SystemClock.elapsedRealtime()
        val diagnostics = run.config.diagnostics
        diagnostics.flushSummary("終了前集約")
        val totalTimeSec = (now - run.started).coerceAtLeast(1L) / 1000.0

        log(run, "終了理由: $reason")
        log(run, "送信 ${run.sent}/$totalBytes bytes; EOF=${run.eofAt > 0L}; segments=${run.segmentCount}")
        log(run, diagnostics.sessionTotalsLine())

        listener.onFinished(
            Outcome(
                complete = complete,
                cancelled = run.userCancelled.get(),
                segmentedEnd = segmentedEnd,
                reason = reason,
                segmentCount = run.segmentCount,
                afterEofSegmentCount = run.afterEofSegmentCount,
                confirmedChars = run.confirmedChars,
                totalBytes = totalBytes,
                sentBytes = run.sent,
                eofSent = run.eofAt > 0L,
                totalTimeSec = totalTimeSec
            )
        )
    }

    private fun log(run: Run, message: String) {
        run.config.diagnostics.log(message)
        listener.onLogUpdated()
    }

    companion object {
        const val DEFAULT_LANGUAGE = "ja-JP"
        private const val SUMMARY_INTERVAL_MS = 30_000L

        fun buildRecognitionIntent(language: String = DEFAULT_LANGUAGE) =
            Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, language.ifBlank { DEFAULT_LANGUAGE })
                putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
                putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            }

        fun seconds(bytes: Long): String =
            String.format(Locale.US, "%.2f", bytes / PcmDecoder.BYTES_PER_SECOND.toDouble())

        fun elapsed(start: Long): String =
            String.format(Locale.US, "%.2f", (SystemClock.elapsedRealtime() - start) / 1000.0)

        fun formatDuration(totalSeconds: Double): String {
            val sec = totalSeconds.toLong().coerceAtLeast(0L)
            val h = sec / 3600
            val m = (sec % 3600) / 60
            val s = sec % 60
            return if (h > 0) String.format(Locale.US, "%d:%02d:%02d", h, m, s)
            else String.format(Locale.US, "%02d:%02d", m, s)
        }

        fun formatBytes(bytes: Long): String = when {
            bytes >= 1024L * 1024L -> String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0))
            bytes >= 1024L -> String.format(Locale.US, "%.1f KB", bytes / 1024.0)
            else -> "$bytes B"
        }

        fun errorName(code: Int): String = when (code) {
            1 -> "NETWORK_TIMEOUT"; 2 -> "NETWORK"; 3 -> "AUDIO"; 4 -> "SERVER"
            5 -> "CLIENT"; 6 -> "SPEECH_TIMEOUT"; 7 -> "NO_MATCH"; 8 -> "RECOGNIZER_BUSY"
            9 -> "INSUFFICIENT_PERMISSIONS"; 10 -> "TOO_MANY_REQUESTS"; 11 -> "SERVER_DISCONNECTED"
            12 -> "LANGUAGE_NOT_SUPPORTED"; 13 -> "LANGUAGE_UNAVAILABLE"; 14 -> "CANNOT_CHECK_SUPPORT"
            15 -> "CANNOT_LISTEN_TO_DOWNLOAD_EVENTS"; else -> "UNKNOWN"
        }
    }
}
