package com.oquno.respeaker_clip_transcriber.localtranscriber

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.SystemClock
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.min

/**
 * Ported from oquno/local-transcriber.
 * Converts the first audio track to headerless signed PCM16 LE, 16 kHz mono.
 */
internal object PcmDecoder {
    const val RATE = 16_000
    const val BYTES_PER_SECOND = RATE * 2

    data class Result(val bytes: Long, val source: String)

    data class ProbeInfo(
        val mime: String,
        val durationUs: Long,
        val sampleRate: Int,
        val channelCount: Int,
        val formatDescription: String
    ) {
        val estimatedPcmBytes: Long
            get() = if (durationUs > 0L) (durationUs * BYTES_PER_SECOND) / 1_000_000L else 0L
    }

    data class Progress(
        val decodedBytes: Long,
        val mediaPositionUs: Long
    )

    fun interface PcmSink {
        /** Writes PCM bytes; returns false to abort decoding early (e.g. cancelled). */
        fun write(data: ByteArray, offset: Int, length: Int): Boolean
    }

    fun probe(context: Context, uri: Uri): ProbeInfo {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(context, uri, null)
            val track = findAudioTrack(extractor)
            val format = extractor.getTrackFormat(track)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: error("MIME 不明")
            val durationUs = if (format.containsKey(MediaFormat.KEY_DURATION)) {
                runCatching { format.getLong(MediaFormat.KEY_DURATION) }.getOrDefault(0L)
            } else 0L
            val sampleRate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                runCatching { format.getInteger(MediaFormat.KEY_SAMPLE_RATE) }.getOrDefault(0)
            } else 0
            val channels = if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                runCatching { format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) }.getOrDefault(0)
            } else 0
            return ProbeInfo(mime, durationUs, sampleRate, channels, format.toString())
        } finally {
            extractor.release()
        }
    }

    fun decodeStream(
        context: Context,
        uri: Uri,
        sink: PcmSink,
        cancelled: () -> Boolean,
        onProgress: (Progress) -> Unit = {},
        log: (String) -> Unit
    ): Result {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(context, uri, null)
            val track = findAudioTrack(extractor)
            extractor.selectTrack(track)
            val input = extractor.getTrackFormat(track)
            val mime = input.getString(MediaFormat.KEY_MIME) ?: error("MIME 不明")
            log("入力: $input")

            var totalBytes = 0L
            var lastReportedPosUs = 0L
            val countingSink = PcmSink { data, offset, length ->
                if (length <= 0) return@PcmSink !cancelled()
                val ok = sink.write(data, offset, length)
                if (ok) {
                    totalBytes += length
                    onProgress(Progress(totalBytes, lastReportedPosUs))
                }
                ok
            }

            var converter: Converter? = null
            if (mime == "audio/raw") {
                val rawConverter = Converter(input, countingSink)
                converter = rawConverter
                val rawBufSize = ((256 * 1024) / rawConverter.frameBytes).coerceAtLeast(1) * rawConverter.frameBytes
                val buffer = ByteBuffer.allocate(rawBufSize)
                while (!cancelled()) {
                    buffer.clear()
                    val n = extractor.readSampleData(buffer, 0)
                    if (n < 0) break
                    val sampleTime = extractor.sampleTime
                    if (sampleTime > lastReportedPosUs) lastReportedPosUs = sampleTime
                    buffer.position(0)
                    buffer.limit(n)
                    if (!rawConverter.consume(buffer)) break
                    extractor.advance()
                }
                if (!cancelled()) rawConverter.flush()
            } else {
                val decoder = MediaCodec.createDecoderByType(mime)
                codec = decoder
                decoder.configure(input, null, null, 0)
                decoder.start()
                var inputEnded = false
                var outputEnded = false
                val info = MediaCodec.BufferInfo()
                var lastProgress = SystemClock.elapsedRealtime()
                while (!outputEnded && !cancelled()) {
                    if (!inputEnded) {
                        val i = decoder.dequeueInputBuffer(10_000)
                        if (i >= 0) {
                            val buf = decoder.getInputBuffer(i) ?: error("入力バッファなし")
                            buf.clear()
                            val size = extractor.readSampleData(buf, 0)
                            if (size < 0) {
                                decoder.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inputEnded = true
                            } else {
                                val sampleTime = extractor.sampleTime.coerceAtLeast(0L)
                                decoder.queueInputBuffer(i, 0, size, sampleTime, 0)
                                extractor.advance()
                            }
                            lastProgress = SystemClock.elapsedRealtime()
                        }
                    }
                    when (val i = decoder.dequeueOutputBuffer(info, 10_000)) {
                        MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            converter?.flush()
                            val format = decoder.outputFormat
                            converter = Converter(format, countingSink)
                            log("デコード出力: $format")
                            lastProgress = SystemClock.elapsedRealtime()
                        }
                        else -> if (i >= 0) {
                            var sinkOk = true
                            try {
                                if (info.presentationTimeUs > lastReportedPosUs) {
                                    lastReportedPosUs = info.presentationTimeUs
                                }
                                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                                    val activeConverter = converter ?: Converter(input, countingSink).also { converter = it }
                                    val buf = decoder.getOutputBuffer(i) ?: error("出力バッファなし")
                                    buf.position(info.offset)
                                    buf.limit(info.offset + info.size)
                                    sinkOk = activeConverter.consume(buf.slice())
                                }
                                outputEnded = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                            } finally {
                                decoder.releaseOutputBuffer(i, false)
                            }
                            lastProgress = SystemClock.elapsedRealtime()
                            if (!sinkOk) break
                        }
                    }
                    check(SystemClock.elapsedRealtime() - lastProgress < 30_000) {
                        "PCM デコード: 30秒間進捗なし"
                    }
                }
                if (!cancelled()) converter?.flush()
            }
            check(!cancelled()) { "中断" }
            check(totalBytes > 0) { "PCMが空です" }
            return Result(totalBytes, mime)
        } finally {
            codec?.let {
                runCatching { it.stop() }
                runCatching { it.release() }
            }
            extractor.release()
        }
    }

    private fun findAudioTrack(extractor: MediaExtractor): Int =
        (0 until extractor.trackCount).firstOrNull {
            extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
        } ?: error("音声トラックが見つかりません")

    // Streaming channel averaging and box-filter resampling; fractional phase survives buffers.
    @SuppressLint("InlinedApi")
    internal class Converter(
        private val rate: Int,
        private val channels: Int,
        private val encoding: Int,
        private val sink: PcmSink
    ) {
        constructor(format: MediaFormat, out: OutputStream) : this(
            format,
            PcmSink { data, offset, length ->
                out.write(data, offset, length)
                true
            }
        )

        constructor(format: MediaFormat, sink: PcmSink) : this(
            rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE),
            channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT),
            encoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING))
                format.getInteger(MediaFormat.KEY_PCM_ENCODING) else AudioFormat.ENCODING_PCM_16BIT,
            sink = sink
        )

        private val sampleBytes = when (encoding) {
            AudioFormat.ENCODING_PCM_8BIT -> 1
            AudioFormat.ENCODING_PCM_16BIT -> 2
            AudioFormat.ENCODING_PCM_24BIT_PACKED -> 3
            AudioFormat.ENCODING_PCM_32BIT, AudioFormat.ENCODING_PCM_FLOAT -> 4
            else -> error("未対応PCM encoding=$encoding")
        }
        val frameBytes: Int = channels * sampleBytes
        private val isPassthrough = rate == RATE && channels == 1 && encoding == AudioFormat.ENCODING_PCM_16BIT
        private val outBuf = ByteArray(8192)
        private var outPos = 0
        private val carry = ByteArray(frameBytes)
        private var carryPos = 0
        private var phase = 0
        private var sum = 0.0

        init {
            require(rate in 1..384_000 && channels in 1..32) {
                "不正なオーディオ形式 rate=$rate channels=$channels"
            }
        }

        fun consume(data: ByteBuffer): Boolean {
            data.order(ByteOrder.LITTLE_ENDIAN)
            if (!data.hasRemaining()) return true

            if (carryPos > 0) {
                val need = frameBytes - carryPos
                val take = min(need, data.remaining())
                data.get(carry, carryPos, take)
                carryPos += take
                if (carryPos < frameBytes) return true
                carryPos = 0
                if (!consumeAligned(ByteBuffer.wrap(carry).order(ByteOrder.LITTLE_ENDIAN))) return false
            }

            val trailing = data.remaining() % frameBytes
            val alignedLen = data.remaining() - trailing
            if (alignedLen > 0) {
                val savedLimit = data.limit()
                data.limit(data.position() + alignedLen)
                val ok = consumeAligned(data)
                data.limit(savedLimit)
                if (!ok) return false
            }
            if (trailing > 0) {
                data.get(carry, 0, trailing)
                carryPos = trailing
            }
            return true
        }

        private fun consumeAligned(data: ByteBuffer): Boolean {
            if (isPassthrough) {
                while (data.hasRemaining()) {
                    val toCopy = min(data.remaining(), outBuf.size - outPos)
                    data.get(outBuf, outPos, toCopy)
                    outPos += toCopy
                    if (outPos == outBuf.size) {
                        if (!flush()) return false
                    }
                }
                return true
            }

            while (data.remaining() >= frameBytes) {
                var sample = 0.0
                repeat(channels) {
                    sample += when (encoding) {
                        AudioFormat.ENCODING_PCM_8BIT -> ((data.get().toInt() and 255) - 128) * 256.0
                        AudioFormat.ENCODING_PCM_16BIT -> data.short.toDouble()
                        AudioFormat.ENCODING_PCM_24BIT_PACKED ->
                            ((data.get().toInt() and 255) or
                                ((data.get().toInt() and 255) shl 8) or
                                (data.get().toInt() shl 16)) / 256.0
                        AudioFormat.ENCODING_PCM_32BIT -> data.int / 65536.0
                        else -> data.float.toDouble().let {
                            if (it.isFinite()) it.coerceIn(-1.0, 1.0) * 32768 else 0.0
                        }
                    }
                }
                sample /= channels
                var remaining = RATE
                while (remaining > 0) {
                    val take = min(remaining, rate - phase)
                    sum += sample * take
                    phase += take
                    remaining -= take
                    if (phase == rate) {
                        val s = (sum / rate).toInt().coerceIn(-32768, 32767)
                        outBuf[outPos++] = (s and 255).toByte()
                        outBuf[outPos++] = ((s shr 8) and 255).toByte()
                        phase = 0
                        sum = 0.0
                        if (outPos >= outBuf.size) {
                            if (!flush()) return false
                        }
                    }
                }
            }
            return true
        }

        fun flush(): Boolean {
            if (outPos <= 0) return true
            val len = outPos
            outPos = 0
            return sink.write(outBuf, 0, len)
        }
    }
}
