package io.github.x1a0y4ngren.hooptrace

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DuelHeadsetPolicyTest {
    @Test fun repeatedBluetoothGesturesWithoutTimestampsReachCalibration() {
        val key = KeyEvent.KEYCODE_MEDIA_NEXT
        val first = DuelMediaPress(key, deviceId = -1, downTime = 0, eventTime = 0, receivedAt = 10_000)

        assertTrue(first.copy(receivedAt = 10_015).isDuplicateOf(first))
        val second = first.copy(receivedAt = 11_200)
        assertFalse(second.isDuplicateOf(first))
        assertFalse(second.copy(receivedAt = 12_400).isDuplicateOf(second))
    }

    @Test fun retainsTimestampedDuplicateFilteringWithoutMergingDifferentPresses() {
        val first = DuelMediaPress(KeyEvent.KEYCODE_MEDIA_NEXT, 4, 9_990, 9_990, 10_000)

        assertTrue(first.copy(receivedAt = 10_120).isDuplicateOf(first))
        assertFalse(first.copy(downTime = 10_100, eventTime = 10_100, receivedAt = 10_102).isDuplicateOf(first))
        assertFalse(first.copy(key = KeyEvent.KEYCODE_MEDIA_PREVIOUS).isDuplicateOf(first))
        assertFalse(first.copy(deviceId = 5).isDuplicateOf(first))
        assertFalse(first.isDuplicateOf(null))
    }

    @Test fun consumesMediaWithoutScoringOnAutomaticPlayOrPause() {
        for (key in listOf(KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.KEYCODE_MEDIA_PAUSE)) {
            assertTrue(DuelHeadsetPolicy.consumes(key))
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false))
        }
        assertFalse(DuelHeadsetPolicy.consumes(KeyEvent.KEYCODE_VOLUME_UP))
    }

    @Test fun reportsOnlyFreshScoringPresses() {
        val key = KeyEvent.KEYCODE_MEDIA_NEXT
        assertEquals(key, DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false))
        assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_UP, 0, false))
        assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 1, false))
        assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, true))
    }

    @Test fun sharedPairCanCalibrateDistinctTransportKeys() {
        val keys = listOf(
            KeyEvent.KEYCODE_HEADSETHOOK,
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            KeyEvent.KEYCODE_MEDIA_NEXT,
            KeyEvent.KEYCODE_MEDIA_PREVIOUS,
            KeyEvent.KEYCODE_MEDIA_STOP,
            KeyEvent.KEYCODE_MEDIA_FAST_FORWARD,
            KeyEvent.KEYCODE_MEDIA_REWIND,
        )
        assertEquals(keys.size, keys.toSet().size)
        for (key in keys) {
            assertTrue(DuelHeadsetPolicy.consumes(key))
            assertEquals(key, DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false, sharedPair = true))
        }
    }

    @Test fun sharedPairResolvesPlayAndPauseToTheSameBinding() {
        for (key in listOf(KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.KEYCODE_MEDIA_PAUSE)) {
            assertTrue(DuelHeadsetPolicy.consumes(key))
            assertEquals(
                KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false, sharedPair = true),
            )
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false))
        }
    }

    @Test fun sharedPairConsumesUnbindableMediaKeys() {
        for (key in listOf(KeyEvent.KEYCODE_MEDIA_RECORD, KeyEvent.KEYCODE_MEDIA_EJECT)) {
            assertTrue(DuelHeadsetPolicy.consumes(key))
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false, sharedPair = true))
        }
    }

    @Test fun sharedPairAcceptsDistinctSkipAndStepCommandsFromFreshPresses() {
        for (key in listOf(
            KeyEvent.KEYCODE_MEDIA_SKIP_FORWARD,
            KeyEvent.KEYCODE_MEDIA_SKIP_BACKWARD,
            KeyEvent.KEYCODE_MEDIA_STEP_FORWARD,
            KeyEvent.KEYCODE_MEDIA_STEP_BACKWARD,
        )) {
            assertTrue(DuelHeadsetPolicy.consumes(key))
            assertEquals(key, DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false, sharedPair = true))
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 1, false, sharedPair = true))
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false))
        }
    }

    @Test fun diagnosticDistinguishesVolumeAndAssistantWithoutMakingThemScorable() {
        assertEquals("volume", DuelHeadsetPolicy.systemDiagnosticReason(KeyEvent.KEYCODE_VOLUME_UP))
        assertEquals("system", DuelHeadsetPolicy.systemDiagnosticReason(KeyEvent.KEYCODE_VOICE_ASSIST))
        assertEquals("system", DuelHeadsetPolicy.systemDiagnosticReason(KeyEvent.KEYCODE_ASSIST))
        assertNull(DuelHeadsetPolicy.systemDiagnosticReason(KeyEvent.KEYCODE_SEARCH))
        assertNull(DuelHeadsetPolicy.systemDiagnosticReason(KeyEvent.KEYCODE_MEDIA_NEXT))
        assertFalse(DuelHeadsetPolicy.consumes(KeyEvent.KEYCODE_ASSIST))
    }

    @Test fun heldMediaDiagnosticsPreserveCanonicalGestureKey() {
        assertEquals(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, DuelHeadsetPolicy.heldGestureKey(
            KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.ACTION_DOWN, 1, longPress = true,
        ))
        assertEquals(KeyEvent.KEYCODE_MEDIA_NEXT, DuelHeadsetPolicy.heldGestureKey(
            KeyEvent.KEYCODE_MEDIA_NEXT, KeyEvent.ACTION_DOWN, 1, longPress = false,
        ))
        assertNull(DuelHeadsetPolicy.heldGestureKey(
            KeyEvent.KEYCODE_MEDIA_NEXT, KeyEvent.ACTION_UP, 0, longPress = true,
        ))
        assertNull(DuelHeadsetPolicy.heldGestureKey(
            KeyEvent.KEYCODE_MEDIA_NEXT, KeyEvent.ACTION_DOWN, 0, longPress = false,
        ))
        assertNull(DuelHeadsetPolicy.heldGestureKey(
            KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.ACTION_DOWN, 1, longPress = true,
        ))
    }

    @Test fun sharedPairRejectsVoiceVolumeAndNonFreshTransportKeys() {
        for (key in listOf(KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOICE_ASSIST)) {
            assertFalse(DuelHeadsetPolicy.consumes(key))
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false, sharedPair = true))
        }
        val key = KeyEvent.KEYCODE_MEDIA_PLAY
        assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_UP, 0, false, sharedPair = true))
        assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 1, false, sharedPair = true))
        assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, true, sharedPair = true))
    }

    @Test fun sharedPairConsumesExternalVolumeKeysWithoutScoring() {
        for (key in listOf(KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOLUME_DOWN, KeyEvent.KEYCODE_VOLUME_MUTE)) {
            assertFalse(DuelHeadsetPolicy.consumes(key))
            assertTrue(DuelHeadsetPolicy.consumesVolumeKey(key, sharedPair = true, external = true, virtual = false))
            assertFalse(DuelHeadsetPolicy.consumesVolumeKey(key, sharedPair = false, external = true, virtual = false))
            assertFalse(DuelHeadsetPolicy.consumesVolumeKey(key, sharedPair = true, external = false, virtual = false))
            assertFalse(DuelHeadsetPolicy.consumesVolumeKey(key, sharedPair = true, external = true, virtual = true))
            assertNull(DuelHeadsetPolicy.scoringKey(key, KeyEvent.ACTION_DOWN, 0, false, sharedPair = true))
        }
    }

    @Test fun volumePolicyLeavesOtherKeysAlone() {
        for (key in listOf(KeyEvent.KEYCODE_MUTE, KeyEvent.KEYCODE_VOICE_ASSIST, KeyEvent.KEYCODE_MEDIA_NEXT)) {
            assertFalse(DuelHeadsetPolicy.consumesVolumeKey(key, sharedPair = true, external = true, virtual = false))
        }
    }

    @Test fun announcesOnlySupportedScoresAndFixedTeamNames() {
        assertEquals("蓝方加两分。", DuelHeadsetPolicy.phrase("zh", "blue", 2))
        assertEquals("Red team scores one point.", DuelHeadsetPolicy.phrase("en", "red", 1))
        assertEquals("Last score undone.", DuelHeadsetPolicy.phrase("en", "", 0))
        assertEquals("语音播报测试。", DuelHeadsetPolicy.phrase("zh", "", -1))
        assertNull(DuelHeadsetPolicy.phrase("en", "unknown", 2))
        assertNull(DuelHeadsetPolicy.phrase("en", "red", 4))
    }

    @Test fun unverifiedHardwareCanOnlyBeProbedInDebugMode() {
        assertFalse(DuelHeadsetPolicy.acceptsCapture(false, false, true))
        assertFalse(DuelHeadsetPolicy.acceptsCapture(false, true, false))
        assertTrue(DuelHeadsetPolicy.acceptsCapture(false, true, true))
        assertTrue(DuelHeadsetPolicy.acceptsCapture(true, false, false))
    }
}
