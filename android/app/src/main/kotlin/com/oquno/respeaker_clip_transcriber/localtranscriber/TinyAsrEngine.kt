package com.oquno.respeaker_clip_transcriber.localtranscriber

import android.content.Context
import android.net.Uri
import android.os.SystemClock
import java.io.BufferedInputStream
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.GZIPInputStream

/**
 * Manages Telegram/dkaraush TinyASR models and runs streaming on-device file transcription
 * (MediaExtractor/MediaCodec -> 16 kHz mono PCM16 -> tinyasr_file_push/next/finish).
 */
internal class TinyAsrEngine(private val context: Context) {

    data class ModelSpec(
        val fileName: String,
        val url: String,
        val label: String,
        val required: Boolean = true
    )

    data class Status(
        val nativeAvailable: Boolean,
        val nativeVersion: Int,
        val modelsInstalled: Boolean,
        val paraInstalled: Boolean,
        val totalBytes: Long,
        val message: String
    )

    data class TranscriptionResult(
        val text: String,
        val elapsedSec: Double
    )

    private val modelLock = Any()
    private var cachedModelHandle: Long = 0L
    private val cancelled = AtomicBoolean(false)

    private fun modelsDir(): File = File(context.filesDir, "tinyasr_models")

    fun status(): Status {
        if (!TinyAsrNative.isAvailable) {
            return Status(
                nativeAvailable = false,
                nativeVersion = 0,
                modelsInstalled = false,
                paraInstalled = false,
                totalBytes = 0L,
                message = "TinyASR ネイティブライブラリ未対応: ${TinyAsrNative.unavailableReason ?: "unknown"}"
            )
        }
        val ver = runCatching { TinyAsrNative.nativeVersion() }.getOrDefault(0)
        val dir = modelsDir()
        val jaFile = File(dir, MODEL_JA.fileName)
        val vadFile = File(dir, MODEL_VAD.fileName)
        val paraFile = File(dir, MODEL_PARA.fileName)
        val installed = jaFile.isFile && jaFile.length() > 1024 * 1024 &&
            vadFile.isFile && vadFile.length() > 100 * 1024
        val paraInstalled = paraFile.isFile && paraFile.length() > 10 * 1024
        val totalBytes = listOf(jaFile, vadFile, paraFile)
            .filter { it.isFile }
            .sumOf { it.length() }
        val msg = if (installed) {
            val mb = String.format(Locale.US, "%.1f MB", totalBytes / (1024.0 * 1024.0))
            val paraNote = if (paraInstalled) "・段落整形あり" else ""
            "TinyASR v$ver 準備完了（日本語モデル導入済み・$mb$paraNote）"
        } else {
            "TinyASR v$ver 利用可能（日本語モデル未ダウンロード・約39MB）"
        }
        return Status(
            nativeAvailable = true,
            nativeVersion = ver,
            modelsInstalled = installed,
            paraInstalled = paraInstalled,
            totalBytes = totalBytes,
            message = msg
        )
    }

    fun downloadModels(onProgress: (statusText: String, fraction: Double?) -> Unit): Status {
        check(TinyAsrNative.isAvailable) {
            "TinyASR ネイティブライブラリが利用できません: ${TinyAsrNative.unavailableReason}"
        }
        val dir = modelsDir().apply { mkdirs() }
        val specs = listOf(MODEL_JA, MODEL_VAD, MODEL_PARA)
        for ((idx, spec) in specs.withIndex()) {
            val target = File(dir, spec.fileName)
            if (target.isFile && target.length() > 10_000) continue
            val stepLabel = "${idx + 1}/${specs.size}"
            try {
                downloadAndGunzip(
                    url = spec.url,
                    destFile = target,
                    onProgress = { readBytes, totalBytes ->
                        val frac = if (totalBytes > 0L) {
                            ((idx.toDouble() + (readBytes.toDouble() / totalBytes).coerceIn(0.0, 1.0)) / specs.size)
                                .coerceIn(0.0, 1.0)
                        } else {
                            null
                        }
                        val detail = if (totalBytes > 0L) {
                            val rMb = String.format(Locale.US, "%.1f", readBytes / (1024.0 * 1024.0))
                            val tMb = String.format(Locale.US, "%.1f", totalBytes / (1024.0 * 1024.0))
                            val pct = ((readBytes * 100.0) / totalBytes).toInt().coerceIn(0, 100)
                            "TinyASR モデル取得中 ($stepLabel: ${spec.label}) $rMb / $tMb MB ($pct%)"
                        } else {
                            "TinyASR モデル取得中 ($stepLabel: ${spec.label})…"
                        }
                        onProgress(detail, frac)
                    }
                )
            } catch (e: Exception) {
                if (spec.required) throw e
            }
        }
        // Reset cached model handle so newly downloaded para/asr models are picked up cleanly.
        releaseModel()
        onProgress("TinyASR モデルの準備が完了しました", 1.0)
        return status()
    }

    fun deleteModels(): Status {
        releaseModel()
        modelsDir().deleteRecursively()
        return status()
    }

    fun cancel() {
        cancelled.set(true)
    }

    fun releaseModel() {
        synchronized(modelLock) {
            if (cachedModelHandle != 0L) {
                TinyAsrNative.nativeFreeModel(cachedModelHandle)
                cachedModelHandle = 0L
            }
        }
    }

    private fun ensureModelLoaded(): Long {
        synchronized(modelLock) {
            if (cachedModelHandle != 0L) return cachedModelHandle
            check(TinyAsrNative.isAvailable) {
                "TinyASR ネイティブライブラリが利用できません: ${TinyAsrNative.unavailableReason}"
            }
            val dir = modelsDir()
            val jaFile = File(dir, MODEL_JA.fileName)
            val vadFile = File(dir, MODEL_VAD.fileName)
            check(jaFile.isFile && vadFile.isFile) {
                "TinyASR モデルが未ダウンロードです。設定画面からモデルをダウンロードしてください。"
            }
            val errOut = arrayOfNulls<String>(1)
            val handle = TinyAsrNative.nativeLoadFile(jaFile.absolutePath, vadFile.absolutePath, errOut)
            check(handle != 0L) {
                "TinyASR モデル読み込み失敗: ${errOut[0] ?: "unknown error"}"
            }
            val threads = Runtime.getRuntime().availableProcessors().coerceIn(2, 4)
            TinyAsrNative.nativeSetThreads(handle, threads)

            val paraFile = File(dir, MODEL_PARA.fileName)
            if (paraFile.isFile && paraFile.length() > 10_000) {
                val paraErr = arrayOfNulls<String>(1)
                TinyAsrNative.nativeSetParaFile(handle, paraFile.absolutePath, paraErr)
            }
            cachedModelHandle = handle
            return handle
        }
    }

    fun transcribe(
        audioFile: File,
        language: String = "ja",
        onProgress: (statusText: String, progressPercent: Int, chars: Int) -> Unit
    ): TranscriptionResult {
        cancelled.set(false)
        val startedMs = SystemClock.elapsedRealtime()
        onProgress("TinyASR モデルを読み込み中…", 1, 0)
        val modelHandle = ensureModelLoaded()
        val langCode = normalizeLangCode(language)

        val errOut = arrayOfNulls<String>(1)
        val fileHandle = TinyAsrNative.nativeFileNew(modelHandle, langCode, 0, errOut)
        check(fileHandle != 0L) {
            "TinyASR セッション開始失敗 ($langCode): ${errOut[0] ?: "unknown error"}"
        }

        val sb = StringBuilder()
        var lastEmitMs = 0L
        var lastPct = -1

        fun drainPieces() {
            while (!cancelled.get()) {
                val raw = TinyAsrNative.nativeFileNextBytes(fileHandle) ?: break
                val json = String(raw, Charsets.UTF_8)
                appendWordsJson(sb, json)
            }
        }

        fun emitProgress(decodedBytes: Long, estimatedBytes: Long, force: Boolean = false) {
            val now = SystemClock.elapsedRealtime()
            val decodeFrac = if (estimatedBytes > 0L) {
                (decodedBytes.toDouble() / estimatedBytes).coerceIn(0.0, 1.0)
            } else {
                0.0
            }
            val engineFrac = TinyAsrNative.nativeFileProgress(fileHandle).toDouble().coerceIn(0.0, 1.0)
            val combinedPct = if (estimatedBytes > 0L) {
                ((decodeFrac * engineFrac) * 98.0).toInt().coerceIn(1, 98)
            } else {
                (engineFrac * 95.0).toInt().coerceIn(1, 95)
            }
            if (!force && combinedPct == lastPct && now - lastEmitMs < 800L) return
            lastEmitMs = now
            lastPct = combinedPct
            val charSuffix = if (sb.isNotEmpty()) " (${sb.length}文字)" else ""
            onProgress("TinyASR で文字起こし中… ($combinedPct%)$charSuffix", combinedPct, sb.length)
        }

        try {
            val uri = Uri.fromFile(audioFile)
            val probe = runCatching { PcmDecoder.probe(context, uri) }.getOrNull()
            val estimatedBytes = probe?.estimatedPcmBytes ?: 0L
            onProgress("TinyASR で文字起こし中… (2%)", 2, 0)

            var totalPushed = 0L
            var pendingDrainBytes = 0L
            PcmDecoder.decodeStream(
                context = context,
                uri = uri,
                sink = { data, offset, length ->
                    if (cancelled.get()) return@decodeStream false
                    TinyAsrNative.nativeFilePushPcm16(fileHandle, data, offset, length)
                    totalPushed += length
                    pendingDrainBytes += length
                    // Drain every ~2 seconds of PCM16 (64 KB) to keep sliding window small and progress fresh.
                    if (pendingDrainBytes >= 64 * 1024) {
                        pendingDrainBytes = 0L
                        drainPieces()
                        emitProgress(totalPushed, estimatedBytes)
                    }
                    !cancelled.get()
                },
                cancelled = { cancelled.get() },
                log = {}
            )

            check(!cancelled.get()) { "キャンセルされました" }
            onProgress("TinyASR 最終処理中… (98%)", 98, sb.length)
            TinyAsrNative.nativeFileFinish(fileHandle)
            drainPieces()

            val elapsedSec = (SystemClock.elapsedRealtime() - startedMs).coerceAtLeast(1L) / 1000.0
            val finalText = sb.toString().trim()
            onProgress("TinyASR 完了 (${finalText.length}文字 / ${String.format(Locale.US, "%.1f", elapsedSec)}秒)", 100, finalText.length)
            return TranscriptionResult(text = finalText, elapsedSec = elapsedSec)
        } finally {
            TinyAsrNative.nativeFileFree(fileHandle)
        }
    }

    private fun downloadAndGunzip(
        url: String,
        destFile: File,
        onProgress: (readBytes: Long, totalBytes: Long) -> Unit
    ) {
        val conn = openFollowingRedirects(url)
        val tmpFile = File(destFile.parentFile, "${destFile.name}.tmp")
        try {
            val contentLength = conn.contentLengthLong
            var compressedRead = 0L
            var lastEmit = 0L
            val countingStream = object : BufferedInputStream(conn.inputStream, 32 * 1024) {
                override fun read(): Int {
                    val b = super.read()
                    if (b >= 0) compressedRead++
                    return b
                }

                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    val n = super.read(b, off, len)
                    if (n > 0) {
                        compressedRead += n
                        val now = SystemClock.elapsedRealtime()
                        if (now - lastEmit >= 350L) {
                            lastEmit = now
                            onProgress(compressedRead, contentLength)
                        }
                    }
                    return n
                }
            }
            GZIPInputStream(countingStream, 32 * 1024).use { gz ->
                FileOutputStream(tmpFile).use { out ->
                    val buf = ByteArray(32 * 1024)
                    while (true) {
                        val n = gz.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                    }
                    out.flush()
                }
            }
            onProgress(contentLength.takeIf { it > 0 } ?: compressedRead, contentLength)
            if (destFile.exists()) destFile.delete()
            check(tmpFile.renameTo(destFile)) { "モデルファイルの保存に失敗しました: ${destFile.name}" }
        } catch (e: Exception) {
            tmpFile.delete()
            throw e
        } finally {
            conn.disconnect()
        }
    }

    private fun openFollowingRedirects(initialUrl: String, maxRedirects: Int = 8): HttpURLConnection {
        var currentUrl = initialUrl
        repeat(maxRedirects) {
            val conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = 30_000
                readTimeout = 60_000
                requestMethod = "GET"
                setRequestProperty("User-Agent", "respeaker-clip-transcriber/0.2")
            }
            val code = conn.responseCode
            if (code in 300..399) {
                val loc = conn.getHeaderField("Location")
                conn.disconnect()
                check(!loc.isNullOrBlank()) { "リダイレクト先が空です (HTTP $code)" }
                currentUrl = URL(URL(currentUrl), loc).toString()
            } else {
                if (code !in 200..299) {
                    conn.disconnect()
                    error("モデルダウンロード失敗: HTTP $code ($currentUrl)")
                }
                return conn
            }
        }
        error("リダイレクト回数が上限を超えました: $initialUrl")
    }

    companion object {
        private const val HF_BASE =
            "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

        val MODEL_JA = ModelSpec(
            fileName = "ja.tzf",
            url = "$HF_BASE/ja.tzf.gz",
            label = "日本語音声モデル",
            required = true
        )
        val MODEL_VAD = ModelSpec(
            fileName = "silero_vad.onnx",
            url = "$HF_BASE/silero_vad.onnx.gz",
            label = "Silero VAD",
            required = true
        )
        val MODEL_PARA = ModelSpec(
            fileName = "tinypar.tpar",
            url = "$HF_BASE/tinypar.tpar.gz",
            label = "段落整形モデル",
            required = false
        )

        internal fun normalizeLangCode(raw: String): String {
            val cleaned = raw.trim().lowercase(Locale.US)
            if (cleaned.isEmpty()) return "ja"
            val primary = cleaned.split('-', '_').firstOrNull().orEmpty()
            return primary.ifEmpty { "ja" }
        }

        internal fun appendWordsJson(sb: StringBuilder, json: String) {
            // Pure-Kotlin parser for TinyASR's flat word array:
            // [{"text":"...","start":0.00,"end":0.50,"join":true}, ...]
            var i = 0
            val n = json.length
            fun skipWs() {
                while (i < n && json[i].isWhitespace()) i++
            }
            fun parseString(): String {
                if (i >= n || json[i] != '"') return ""
                i++ // opening quote
                val out = StringBuilder()
                while (i < n) {
                    val c = json[i++]
                    if (c == '"') break
                    if (c == '\\' && i < n) {
                        when (val esc = json[i++]) {
                            '"' -> out.append('"')
                            '\\' -> out.append('\\')
                            '/' -> out.append('/')
                            'b' -> out.append('\b')
                            'f' -> out.append('\u000C')
                            'n' -> out.append('\n')
                            'r' -> out.append('\r')
                            't' -> out.append('\t')
                            'u' -> if (i + 4 <= n) {
                                val hex = json.substring(i, i + 4)
                                hex.toIntOrNull(16)?.let { out.append(it.toChar()) }
                                i += 4
                            }
                            else -> out.append(esc)
                        }
                    } else {
                        out.append(c)
                    }
                }
                return out.toString()
            }
            fun skipPrimitive(): String {
                val start = i
                while (i < n && json[i] !in charArrayOf(',', '}', ']') && !json[i].isWhitespace()) {
                    i++
                }
                return json.substring(start, i)
            }

            while (i < n) {
                if (json[i] != '{') {
                    i++
                    continue
                }
                i++ // '{'
                var text = ""
                var join = false
                while (i < n) {
                    skipWs()
                    if (i >= n) break
                    if (json[i] == '}') {
                        i++
                        break
                    }
                    if (json[i] == ',') {
                        i++
                        continue
                    }
                    val key = if (json[i] == '"') parseString() else skipPrimitive()
                    skipWs()
                    if (i < n && json[i] == ':') i++
                    skipWs()
                    if (i >= n) break
                    when (key) {
                        "text" -> text = if (json[i] == '"') parseString() else skipPrimitive()
                        "join" -> join = (if (json[i] == '"') parseString() else skipPrimitive()) == "true"
                        else -> if (json[i] == '"') parseString() else skipPrimitive()
                    }
                }
                if (text.isEmpty()) continue
                if (join || sb.isEmpty() || sb.last().isWhitespace() || text.first().isWhitespace()) {
                    sb.append(text)
                } else {
                    sb.append(' ').append(text)
                }
            }
        }
    }
}
