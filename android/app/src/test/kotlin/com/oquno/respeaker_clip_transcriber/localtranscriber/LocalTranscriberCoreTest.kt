package com.oquno.respeaker_clip_transcriber.localtranscriber

import android.media.AudioFormat
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.io.path.createTempDirectory

class LocalTranscriberCoreTest {

    @Test
    fun boundedPcmQueue_streamsWithBackpressureAndExactBytes() {
        val queue = BoundedPcmQueue(capacity = 64)
        val total = ByteArray(4096) { (it * 31 + 7).toByte() }
        val received = ByteArrayOutputStream()

        val producer = Thread {
            var pos = 0
            while (pos < total.size) {
                val len = minOf(37, total.size - pos)
                assertTrue(queue.write(total, pos, len))
                pos += len
            }
            queue.finish()
        }
        val consumer = Thread {
            val buf = ByteArray(29)
            while (true) {
                val n = queue.read(buf, 0, buf.size)
                if (n < 0) break
                received.write(buf, 0, n)
                Thread.sleep(1)
            }
        }

        producer.start()
        consumer.start()
        producer.join(5000)
        consumer.join(5000)

        assertFalse(producer.isAlive)
        assertFalse(consumer.isAlive)
        assertArrayEquals(total, received.toByteArray())
        assertTrue(queue.peakBufferedBytes() <= 64L)
        assertEquals(total.size.toLong(), queue.totalWrittenBytes())
        assertEquals(total.size.toLong(), queue.totalReadBytes())
    }

    @Test
    fun boundedPcmQueue_cancelUnblocksBlockedProducerAndConsumer() {
        val queue = BoundedPcmQueue(capacity = 16)
        assertTrue(queue.write(ByteArray(16)))
        val writerEntered = CountDownLatch(1)
        val writerDone = CountDownLatch(1)
        var writeResult = true

        Thread {
            writerEntered.countDown()
            writeResult = queue.write(ByteArray(16))
            writerDone.countDown()
        }.start()

        assertTrue(writerEntered.await(1, TimeUnit.SECONDS))
        Thread.sleep(30)
        queue.cancel()
        assertTrue(writerDone.await(2, TimeUnit.SECONDS))
        assertFalse(writeResult)
        assertEquals(-1, queue.read(ByteArray(8)))
    }

    @Test
    fun boundedPcmQueue_propagatesProducerFailureAfterDraining() {
        val queue = BoundedPcmQueue(capacity = 32)
        val payload = byteArrayOf(1, 2, 3, 4)
        assertTrue(queue.write(payload))
        queue.fail(IllegalStateException("decode boom"))

        val buf = ByteArray(8)
        assertEquals(4, queue.read(buf))
        assertArrayEquals(payload, buf.copyOf(4))

        try {
            queue.read(buf)
            fail("Expected failure to propagate")
        } catch (e: IllegalStateException) {
            assertEquals("decode boom", e.message)
        }
    }

    @Test
    fun timeoutPolicy_evaluatesInitialStallAndPostEofInactivity() {
        val initialStall = TimeoutPolicy.evaluate(
            TimeoutPolicy.Snapshot(
                nowMs = 31_000L,
                recognizeStartedMs = 0L,
                sentBytes = 0L,
                lastWriteMs = 0L,
                eofAtMs = 0L,
                lastRecognitionActivityMs = 0L,
                audioDurationMs = 120_000L
            )
        )
        assertTrue(initialStall is TimeoutPolicy.Decision.Timeout)

        val postEofContinue = TimeoutPolicy.evaluate(
            TimeoutPolicy.Snapshot(
                nowMs = 290_000L,
                recognizeStartedMs = 0L,
                sentBytes = 3_200_000L,
                lastWriteMs = 100_000L,
                eofAtMs = 100_000L,
                lastRecognitionActivityMs = 250_000L,
                audioDurationMs = 6_780_000L
            )
        )
        assertTrue(postEofContinue is TimeoutPolicy.Decision.Continue)

        val postEofTimeout = TimeoutPolicy.evaluate(
            TimeoutPolicy.Snapshot(
                nowMs = 311_000L,
                recognizeStartedMs = 0L,
                sentBytes = 3_200_000L,
                lastWriteMs = 100_000L,
                eofAtMs = 100_000L,
                lastRecognitionActivityMs = 250_000L,
                audioDurationMs = 6_780_000L
            )
        )
        assertTrue(postEofTimeout is TimeoutPolicy.Decision.Timeout)
    }

    @Test
    fun diagnosticsLogger_aggregatesHighFrequencyEvents() {
        val logger = DiagnosticsLogger(maxDisplayLines = 5, timeProvider = { "12:00:00" })
        logger.resetSessionCounters()
        repeat(50) {
            logger.recordSpeechStart()
            logger.recordSpeechEnd(it * 1000L, 50_000L)
            logger.recordPartial()
            logger.recordEvent(7)
        }
        assertEquals(3, logger.lineCount())
        assertTrue(logger.hasPendingAggregates())

        logger.flushSummary("定期集約")
        assertFalse(logger.hasPendingAggregates())
        assertEquals(4, logger.lineCount())
        val totals = logger.sessionTotalsLine()
        assertTrue(totals.contains("speechStart=50"))
        assertTrue(totals.contains("partials=50"))
        assertTrue(totals.contains("7x50"))
    }

    @Test
    fun transcriptStore_persistsAndPrunes() {
        val tempDir = createTempDirectory("transcript-store-test").toFile()
        try {
            val writer = TranscriptStore.startSession(tempDir, "clip_01")
            assertTrue(writer.appendSegment("こんにちは"))
            assertTrue(writer.appendSegment("今日の予定は"))
            assertEquals("こんにちは\n今日の予定は\n", writer.readAll())

            val emptyWriter = TranscriptStore.startSession(tempDir, "empty")
            emptyWriter.deleteIfEmpty()
            assertFalse(emptyWriter.file.exists())
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun pcmConverter_passthroughDownsampleAnd24Bit() {
        val passthroughOut = ByteArrayOutputStream()
        val passConverter = PcmDecoder.Converter(
            rate = 16_000,
            channels = 1,
            encoding = AudioFormat.ENCODING_PCM_16BIT,
            sink = { data, off, len -> passthroughOut.write(data, off, len); true }
        )
        val raw = ByteArray(100) { it.toByte() }
        assertTrue(passConverter.consume(ByteBuffer.wrap(raw)))
        assertTrue(passConverter.flush())
        assertArrayEquals(raw, passthroughOut.toByteArray())

        val downOut = ByteArrayOutputStream()
        val downConverter = PcmDecoder.Converter(
            rate = 48_000,
            channels = 2,
            encoding = AudioFormat.ENCODING_PCM_16BIT,
            sink = { data, off, len -> downOut.write(data, off, len); true }
        )
        val bb = ByteBuffer.allocate(6 * 2 * 2).order(ByteOrder.LITTLE_ENDIAN)
        repeat(3) { bb.putShort(1000); bb.putShort(3000) }
        repeat(3) { bb.putShort(-4000); bb.putShort(-2000) }
        bb.flip()
        assertTrue(downConverter.consume(bb))
        assertTrue(downConverter.flush())

        val outBuf = ByteBuffer.wrap(downOut.toByteArray()).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(4, outBuf.remaining())
        assertEquals(2000.toShort(), outBuf.short)
        assertEquals((-3000).toShort(), outBuf.short)
    }
}
