package com.oquno.respeaker_clip_transcriber.localtranscriber

/**
 * Ported from oquno/local-transcriber.
 * Evaluates stall and post-EOF inactivity timeouts for a streaming recognition session.
 */
internal object TimeoutPolicy {
    const val INITIAL_STALL_TIMEOUT_MS = 30_000L
    const val STREAMING_STALL_TIMEOUT_MS = 60_000L
    const val EOF_INACTIVITY_TIMEOUT_MS = 60_000L
    const val EOF_MIN_MAX_WAIT_MS = 30 * 60_000L
    const val EOF_MAX_WAIT_CAP_MS = 4 * 60 * 60_000L

    data class Snapshot(
        val nowMs: Long,
        val recognizeStartedMs: Long,
        val sentBytes: Long,
        val lastWriteMs: Long,
        val eofAtMs: Long,
        val lastRecognitionActivityMs: Long,
        val audioDurationMs: Long
    )

    sealed class Decision {
        data object Continue : Decision()
        data class Timeout(val reason: String) : Decision()
    }

    fun maxPostEofWaitMs(audioDurationMs: Long): Long =
        audioDurationMs.coerceIn(EOF_MIN_MAX_WAIT_MS, EOF_MAX_WAIT_CAP_MS)

    fun evaluate(s: Snapshot): Decision {
        if (s.eofAtMs > 0L) {
            val lastActivity = maxOf(s.eofAtMs, s.lastRecognitionActivityMs)
            val inactiveMs = s.nowMs - lastActivity
            if (inactiveMs > EOF_INACTIVITY_TIMEOUT_MS) {
                val sec = EOF_INACTIVITY_TIMEOUT_MS / 1000
                return Decision.Timeout("EOF後、最後の認識進捗から${sec}秒間無活動（終了通知なし）")
            }
            val maxWaitMs = maxPostEofWaitMs(s.audioDurationMs)
            if (s.nowMs - s.eofAtMs > maxWaitMs) {
                val min = maxWaitMs / 60_000
                return Decision.Timeout("EOF後の最大待機上限（${min}分）に到達")
            }
            return Decision.Continue
        }

        if (s.sentBytes == 0L && s.lastRecognitionActivityMs <= s.recognizeStartedMs) {
            if (s.nowMs - s.recognizeStartedMs > INITIAL_STALL_TIMEOUT_MS) {
                return Decision.Timeout("PCM送信が30秒停止（外部音声入力非対応の可能性）")
            }
            return Decision.Continue
        }

        val lastActivity = maxOf(s.recognizeStartedMs, s.lastWriteMs, s.lastRecognitionActivityMs)
        if (s.nowMs - lastActivity > STREAMING_STALL_TIMEOUT_MS) {
            return Decision.Timeout("PCM送信・認識進捗が60秒間停止")
        }
        return Decision.Continue
    }
}
