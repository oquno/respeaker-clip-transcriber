package com.oquno.respeaker_clip_transcriber.export

import org.junit.Assert.assertEquals
import org.junit.Test

class ExportChannelTest {

    @Test
    fun sanitizeFileName_stripsUnsafeCharsAndAddsExtension() {
        assertEquals("clip_01.txt", ExportChannel.sanitizeFileName("clip_01"))
        assertEquals("clip_01.md", ExportChannel.sanitizeFileName("clip_01", defaultExt = "md"))
        assertEquals("a_b_c.txt", ExportChannel.sanitizeFileName("../a/b:c.txt"))
        assertEquals("transcript.txt", ExportChannel.sanitizeFileName("///"))
    }
}
