package com.oquno.respeaker_clip_transcriber.localtranscriber

import org.junit.Assert.assertEquals
import org.junit.Test

class TinyAsrEngineTest {

    @Test
    fun normalizeLangCode_extractsPrimaryCode() {
        assertEquals("ja", TinyAsrEngine.normalizeLangCode("ja-JP"))
        assertEquals("ja", TinyAsrEngine.normalizeLangCode("ja"))
        assertEquals("en", TinyAsrEngine.normalizeLangCode("en_US"))
        assertEquals("ja", TinyAsrEngine.normalizeLangCode("  "))
    }

    @Test
    fun appendWordsJson_handlesJapaneseJoinAndParagraphBreaks() {
        val sb = StringBuilder()
        TinyAsrEngine.appendWordsJson(
            sb,
            """[{"text":"今日は","start":0.00,"end":0.40,"join":true},{"text":"いい天気です。","start":0.40,"end":1.10,"join":true},{"text":"\n\n","join":true},{"text":"Hello","join":false},{"text":"\"world\"","join":false}]"""
        )
        assertEquals("今日はいい天気です。\n\nHello \"world\"", sb.toString())
    }
}
