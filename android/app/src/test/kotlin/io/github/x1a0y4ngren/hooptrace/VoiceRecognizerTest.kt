package io.github.x1a0y4ngren.hooptrace

import org.junit.Assert.assertEquals
import org.junit.Test

class VoiceRecognizerTest {
    private fun hit(label: String, count: Int = 14) = VoicePhrase(24_000).apply {
        record(label, FloatArray(count) { 0.08f + it * (1.28f / (count - 1)) })
    }

    @Test fun recognizesEveryWholePhraseIncludingBothFormsOfTwo() {
        for (color in listOf("red", "blue")) {
            for (points in listOf("1", "2", "3", "Ball")) {
                assertEquals(color + points, hit(color + points).result())
            }
            assertEquals(color + "2", hit(color + "2", 13).result())
        }
        assertEquals("undo", hit("undo", 8).result())
        assertEquals("report", hit("report", 10).result())
    }

    @Test fun ignoresSilenceUnknownLabelsAndPartialTokens() {
        assertEquals("rejected", VoicePhrase(24_000).result())
        assertEquals("rejected", hit("rejected").result())
        assertEquals("rejected", hit("red4").result())
        assertEquals("rejected", hit("red1", 10).result())
        assertEquals("rejected", hit("blue2", 12).result())
        assertEquals("rejected", hit("report", 9).result())
    }

    @Test fun discardsTheEntireSegmentOnAmbiguityOrRepetition() {
        for (first in listOf("red1", "blue2", "rejected")) {
            val phrase = hit(first)
            phrase.record("red1", FloatArray(14) { 0.08f + it * 0.10f })
            assertEquals("rejected", phrase.result())
        }
    }

    @Test fun verifiesUnbiasedPhonemesBeforeScoring() {
        fun tokens(text: String) = text.split(" ").toTypedArray()
        val red = hit("red2")
        assertEquals("red2", red.verify(tokens("q iú d òu h óng f āng j iā l iǎng f ēn")))
        assertEquals("red2", hit("red2", 13).verify(tokens("q iú d òu h óng f āng j iā èr f ēn")))
        assertEquals("rejected", red.verify(tokens("q iú d òu l án f āng j iā l iǎng f ēn")))
        assertEquals("rejected", red.verify(tokens("q iú d òu h óng f āng j iā s ān f ēn")))
        assertEquals("rejected", red.verify(tokens("q iú d òu h óng f āng j iā l e l iǎng f ēn")))
        assertEquals("rejected", red.verify(tokens("q iú d òu h óng f āng j iā l iǎng f ēn m a")))
        assertEquals("blueBall", hit("blueBall").verify(tokens("q iú d òu l án f āng j iā y ì q iú")))
        assertEquals("undo", hit("undo", 8).verify(tokens("q iú d òu ch è x iāo")))
        assertEquals("report", hit("report", 10).verify(tokens("q iú d òu b ào b ǐ f ēn")))
    }

    @Test fun rejectsCommandsEmbeddedInConversationOrWithBrokenTiming() {
        fun check(times: FloatArray) {
            val phrase = VoicePhrase(24_000)
            phrase.record("red1", times)
            assertEquals("rejected", phrase.result())
        }
        check(FloatArray(14) { 0.30f + it * 0.08f }) // speech before the wake word
        check(FloatArray(14) { 0.04f + it * 0.08f }) // speech after the command
        check(FloatArray(14) { it * 0.05f + if (it < 4) 0f else 0.74f })
        check(FloatArray(14) { 0.08f + it * 0.1f }.apply { this[5] = Float.NaN })
        check(FloatArray(14) { 0.08f + it * 0.1f }.apply { this[5] = 0.05f })
    }
}
