package io.github.x1a0y4ngren.hooptrace

import android.media.AudioDeviceInfo
import android.media.AudioFormat
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale

class VoiceRecordingTest {
    @Test fun onlyLegacyScoUsesEightKhzCapture() {
        val legacy = VoiceInputBuffer(AudioDeviceInfo.TYPE_BLUETOOTH_SCO, 30)
        assertEquals(8_000, legacy.rate)
        assertEquals(voiceFrame / 2, legacy.samples.size)
        for (input in listOf(
            VoiceInputBuffer(null, 24),
            VoiceInputBuffer(AudioDeviceInfo.TYPE_WIRED_HEADSET, 30),
            VoiceInputBuffer(AudioDeviceInfo.TYPE_BLUETOOTH_SCO, 31),
            VoiceInputBuffer(AudioDeviceInfo.TYPE_BLE_HEADSET, 33),
        )) {
            assertEquals(16_000, input.rate)
            assertEquals(voiceFrame, input.samples.size)
            input.samples[0] = Short.MIN_VALUE
            input.samples[1] = Short.MAX_VALUE
            assertArrayEquals(floatArrayOf(-1f, 32767f / 32768f), input.frame().copyOf(2), 0f)
        }
    }

    @Test fun legacyScoInterpolatesAcrossFramesButNeverAcrossResets() {
        val input = VoiceInputBuffer(AudioDeviceInfo.TYPE_BLUETOOTH_SCO, 24)
        input.samples.fill(16_384)
        input.samples[0] = Short.MIN_VALUE
        val first = input.frame()
        assertEquals(voiceFrame, first.size)
        assertArrayEquals(floatArrayOf(-1f, -1f, -0.25f, 0.5f), first.copyOf(4), 0f)
        input.samples.fill(-16_384)
        assertArrayEquals(floatArrayOf(0f, -0.5f), input.frame().copyOf(2), 0f)
        input.reset()
        input.samples.fill(0)
        assertArrayEquals(FloatArray(voiceFrame), input.frame(), 0f)
    }

    @Test fun longInferenceDoesNotCountAsStarvationAndAReadRestartsTheTimeout() {
        val watchdog = VoiceReadWatchdog()
        assertFalse(watchdog.failed(512, 0))
        assertFalse(watchdog.failed(512, 4_000))
        assertFalse(watchdog.failed(0, 8_000))
        assertFalse(watchdog.failed(0, 9_999))
        assertFalse(watchdog.failed(32, 10_001))
        assertFalse(watchdog.failed(0, 10_002))
        assertFalse(watchdog.failed(0, 12_002))
        assertTrue(watchdog.failed(0, 12_003))
        assertTrue(VoiceReadWatchdog().failed(-1, 0))
    }

    @Test fun mandarinRequiresAnExplicitLocaleAndPreservesEnglishFallback() {
        for (tag in listOf("zh-CN", "zh-Hans-CN", "cmn", "cmn-Hans-CN")) {
            assertTrue(matchesSpeechLocale(Locale.CHINA, Locale.forLanguageTag(tag)))
        }
        for (tag in listOf("zh", "zh-HK", "zh-Hant-MO", "yue-CN", "en-US")) {
            assertFalse(matchesSpeechLocale(Locale.CHINA, Locale.forLanguageTag(tag)))
        }
        assertTrue(matchesSpeechLocale(Locale.US, Locale.UK))
    }

    @Test fun fixedAnnouncementsUseOnlyAllowedPhrases() {
        assertEquals(
            listOf("red2", "score", "red", "10", "2", "blue", "0"),
            VoicePhrases.tokens("红方加两分。当前比分，红方12，蓝方0。"),
        )
        assertEquals(
            listOf("undo", "score", "red", "2", "blue", "0"),
            VoicePhrases.tokens("已撤销。当前比分，红方二，蓝方零。"),
        )
        assertEquals(listOf("blue1"), VoicePhrases.tokens("蓝方加一分"))
        assertEquals(listOf("trialUndo"), VoicePhrases.tokens("已识别撤销口令。"))
        assertEquals(listOf("undo"), VoicePhrases.tokens("已撤销。"))
        assertNull(VoicePhrases.tokens("红方加两分。蓝方加一分"))
        assertNull(VoicePhrases.tokens("当前比分，红方-1，蓝方零。"))
        assertNull(VoicePhrases.tokens("../0"))
    }

    @Test fun mandarinNumbersKeepInternalZerosAndSpeakLongScoresDigitByDigit() {
        assertEquals(
            listOf("score", "red", "1", "1000", "0", "1", "10", "blue", "1", "100", "0", "8"),
            VoicePhrases.tokens("当前比分，红方1010，蓝方108。"),
        )
        assertEquals(
            listOf("score", "red", "9", "1000", "9", "100", "9", "10", "9", "blue", "1", "0", "0", "0", "1"),
            VoicePhrases.tokens("当前比分，红方9999，蓝方10001。"),
        )
    }

    @Test fun incompletePackFailsClosedAndSuccessfulPlaybackHasPausesBetweenPhrases() {
        assertNull(VoicePhrases.load { ByteArray(3) })
        assertNull(VoicePhrases.load { if (it.endsWith("red1.pcm")) ByteArray(0) else ByteArray(2) })
        val pack = checkNotNull(VoicePhrases.load { byteArrayOf(42, 0) })
        val bytes = checkNotNull(pack.render("当前比分，红方零，蓝方零。"))
        assertEquals(5 * 2 + 2 * 3_200, bytes.size)
        assertNull(pack.render("随意说一句"))
    }

    @Test fun normalSpeechRetainsExactPcmAndStartsWithMutedRouteCheck() {
        val bytes = ByteBuffer.allocate(6).order(ByteOrder.nativeOrder())
            .putShort(32000).putShort(-32768).putShort(-1).array()
        assertArrayEquals(
            shortArrayOf(0, 0, 32000, -32768, -1),
            announcementPcm(bytes, AudioFormat.ENCODING_PCM_16BIT, 1, 22050, 22050, 2),
        )
        assertNull(announcementPcm(bytes, AudioFormat.ENCODING_PCM_16BIT, 2, 22050, 22050, 2))
    }

    @Test fun bluetoothVoiceUsesCenteredMonoAndDownsamplesFromStereo() {
        val bytes = ByteBuffer.allocate(24).order(ByteOrder.nativeOrder())
        for (sample in listOf(100, 300, 200, 400, 300, 500, 900, 1100, 1000, 1200, 1100, 1300)) {
            bytes.putShort(sample.toShort())
        }
        assertArrayEquals(
            shortArrayOf(0, 300, 1100),
            announcementPcm(bytes.array(), AudioFormat.ENCODING_PCM_16BIT, 2, 48000, 16000, 1),
        )
    }

    @Test fun supportsFloatAndUnsignedEightBitSynthesis() {
        val bytes = ByteBuffer.allocate(16).order(ByteOrder.nativeOrder())
            .putFloat(0.25f).putFloat(-0.5f).putFloat(1f).putFloat(1f).array()
        assertArrayEquals(
            shortArrayOf(-4096, 32767),
            announcementPcm(bytes, AudioFormat.ENCODING_PCM_FLOAT, 2, 16000, 16000, 0),
        )
        assertArrayEquals(
            shortArrayOf(0, -32768, 0, 32512),
            announcementPcm(byteArrayOf(0, -128, -1), AudioFormat.ENCODING_PCM_8BIT, 1, 16000, 16000, 1),
        )
    }

    @Test fun onlyRealInputDeviceTypesCanBeShownAsMicrophones() {
        assertEquals("phone", inputKind(AudioDeviceInfo.TYPE_BUILTIN_MIC))
        assertEquals("headset", inputKind(AudioDeviceInfo.TYPE_BLUETOOTH_SCO))
        assertEquals("headset", inputKind(AudioDeviceInfo.TYPE_BLE_HEADSET))
        assertEquals("headset", inputKind(AudioDeviceInfo.TYPE_WIRED_HEADSET))
        assertEquals("headset", inputKind(AudioDeviceInfo.TYPE_USB_HEADSET))
        assertNull(inputKind(AudioDeviceInfo.TYPE_WIRED_HEADPHONES))
        assertNull(inputKind(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP))
        assertNull(inputKind(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER))
        assertNull(inputKind(AudioDeviceInfo.TYPE_UNKNOWN))
    }

    @Test fun speechAndItsTailCannotTriggerScoringOrResurrectQueuedDetections() {
        val gate = VoiceGate()
        val before = gate.ticket()
        assertTrue(gate.accepts(before, 10))
        gate.reset(Long.MAX_VALUE)
        val speech = gate.ticket()
        assertFalse(gate.accepts(before, 11))
        assertFalse(gate.accepts(speech, 1_999))
        gate.reset(2_000 + 400)
        assertFalse(gate.accepts(gate.ticket(), 2_399))
        assertTrue(gate.accepts(gate.ticket(), 2_400))
        assertFalse(gate.accepts(before, 2_401))
        assertFalse(gate.accepts(speech, 2_401))
    }

    @Test fun manualActionAndTeardownInvalidatePendingResults() {
        val gate = VoiceGate()
        val inFlight = gate.ticket()
        gate.reset(50)
        val fresh = gate.ticket()
        assertFalse(gate.accepts(inFlight, 51))
        assertTrue(gate.accepts(fresh, 51))
        gate.reset(Long.MAX_VALUE)
        assertFalse(gate.accepts(fresh, 52))
        assertFalse(gate.accepts(gate.ticket(), 52))
    }
}
