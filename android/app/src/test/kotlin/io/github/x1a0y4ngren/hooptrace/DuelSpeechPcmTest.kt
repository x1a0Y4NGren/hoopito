package io.github.x1a0y4ngren.hooptrace

import android.media.AudioFormat
import org.junit.Assert.assertArrayEquals
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class DuelSpeechPcmTest {
    @Test fun centersUnsignedEightBitSpeechAfterSilence() {
        val pcm = byteArrayOf(128.toByte(), 128.toByte(), 120, 200.toByte(), 255.toByte(), 1)
        centerDuelStereoPcm(pcm, offset = 2, encoding = AudioFormat.ENCODING_PCM_8BIT)
        assertArrayEquals(
            byteArrayOf(128.toByte(), 128.toByte(), 160.toByte(), 160.toByte(), 128.toByte(), 128.toByte()),
            pcm,
        )
    }

    @Test fun centersSignedSixteenBitSpeechWithoutClipping() {
        val source = shortArrayOf(0, 0, 12_000, 0, -30_000, -10_000, 32767, 32767)
        val pcm = ByteBuffer.allocate(source.size * Short.SIZE_BYTES).order(ByteOrder.nativeOrder())
        pcm.asShortBuffer().put(source)

        centerDuelStereoPcm(pcm.array(), offset = 4, encoding = AudioFormat.ENCODING_PCM_16BIT)
        val result = ShortArray(source.size)
        pcm.asShortBuffer().get(result)
        assertArrayEquals(shortArrayOf(0, 0, 6000, 6000, -20_000, -20_000, 32767, 32767), result)
    }
}
