package com.oquno.respeaker_clip_transcriber.localtranscriber

import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.min

/**
 * Ported from oquno/local-transcriber.
 * Thread-safe bounded ring buffer for streaming PCM bytes from decoder to pipe writer
 * with backpressure, EOF propagation, error propagation, and deadlock-free cancellation.
 */
internal class BoundedPcmQueue(val capacity: Int = DEFAULT_CAPACITY) {
    init {
        require(capacity > 0) { "capacity must be positive" }
    }

    private val lock = Object()
    private val ring = ByteArray(capacity)
    private var head = 0
    private var tail = 0
    private var count = 0
    private var finished = false
    private var cancelled = false
    private var failure: Throwable? = null

    private val totalWritten = AtomicLong(0L)
    private val totalRead = AtomicLong(0L)
    private val peakBuffered = AtomicLong(0L)
    private val currentBuffered = AtomicLong(0L)
    private val writerBlocked = AtomicBoolean(false)

    fun totalWrittenBytes(): Long = totalWritten.get()
    fun totalReadBytes(): Long = totalRead.get()
    fun peakBufferedBytes(): Long = peakBuffered.get()
    fun currentBufferedBytes(): Long = currentBuffered.get()
    fun isWriterBlocked(): Boolean = writerBlocked.get()

    fun write(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): Boolean {
        if (length <= 0) return !isStopped()
        var pos = offset
        var remaining = length
        synchronized(lock) {
            while (remaining > 0) {
                while (count == capacity && !cancelled && !finished && failure == null) {
                    writerBlocked.set(true)
                    try {
                        lock.wait()
                    } catch (_: InterruptedException) {
                        cancelled = true
                        lock.notifyAll()
                        return false
                    } finally {
                        writerBlocked.set(false)
                    }
                }
                if (cancelled || finished || failure != null) return false

                val free = capacity - count
                val chunk = min(remaining, free)
                val firstPart = min(chunk, capacity - tail)
                System.arraycopy(data, pos, ring, tail, firstPart)
                tail = (tail + firstPart) % capacity
                val secondPart = chunk - firstPart
                if (secondPart > 0) {
                    System.arraycopy(data, pos + firstPart, ring, tail, secondPart)
                    tail = (tail + secondPart) % capacity
                }
                count += chunk
                pos += chunk
                remaining -= chunk

                totalWritten.addAndGet(chunk.toLong())
                currentBuffered.set(count.toLong())
                updatePeak(count.toLong())
                lock.notifyAll()
            }
        }
        return true
    }

    fun read(dest: ByteArray, offset: Int = 0, maxLength: Int = dest.size - offset): Int {
        if (maxLength <= 0) return 0
        synchronized(lock) {
            while (count == 0 && !finished && !cancelled && failure == null) {
                try {
                    lock.wait()
                } catch (_: InterruptedException) {
                    cancelled = true
                    lock.notifyAll()
                    return -1
                }
            }
            if (cancelled) return -1
            if (count == 0) {
                failure?.let { throw it }
                return -1
            }

            val chunk = min(maxLength, count)
            val firstPart = min(chunk, capacity - head)
            System.arraycopy(ring, head, dest, offset, firstPart)
            head = (head + firstPart) % capacity
            val secondPart = chunk - firstPart
            if (secondPart > 0) {
                System.arraycopy(ring, head, dest, offset + firstPart, secondPart)
                head = (head + secondPart) % capacity
            }
            count -= chunk
            totalRead.addAndGet(chunk.toLong())
            currentBuffered.set(count.toLong())
            lock.notifyAll()
            return chunk
        }
    }

    fun finish() {
        synchronized(lock) {
            finished = true
            lock.notifyAll()
        }
    }

    fun fail(error: Throwable) {
        synchronized(lock) {
            if (failure == null) failure = error
            finished = true
            lock.notifyAll()
        }
    }

    fun cancel() {
        synchronized(lock) {
            cancelled = true
            lock.notifyAll()
        }
    }

    private fun isStopped(): Boolean = synchronized(lock) { cancelled || finished || failure != null }

    private fun updatePeak(value: Long) {
        while (true) {
            val prev = peakBuffered.get()
            if (value <= prev || peakBuffered.compareAndSet(prev, value)) break
        }
    }

    companion object {
        // 2 MiB ≈ 65.5 seconds of 16 kHz mono PCM16.
        const val DEFAULT_CAPACITY = 2 * 1024 * 1024
    }
}
