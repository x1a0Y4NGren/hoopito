package io.github.x1a0y4ngren.hooptrace

import android.view.KeyEvent

internal data class DuelMediaPress(
    val key: Int,
    val deviceId: Int,
    val downTime: Long,
    val eventTime: Long,
    val receivedAt: Long,
) {
    fun isDuplicateOf(previous: DuelMediaPress?): Boolean {
        if (previous == null || key != previous.key || deviceId != previous.deviceId ||
            downTime != previous.downTime || eventTime != previous.eventTime
        ) return false

        // AVRCP can construct KeyEvents with both times zero, so identical
        // payloads are only duplicates within a short delivery window.
        return downTime > 0 || eventTime > 0 || receivedAt - previous.receivedAt in 0L until 80L
    }
}

internal object DuelHeadsetPolicy {
    private val gestureKeys = setOf(
        KeyEvent.KEYCODE_HEADSETHOOK,
        KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
        KeyEvent.KEYCODE_MEDIA_NEXT,
        KeyEvent.KEYCODE_MEDIA_PREVIOUS,
    )

    private val sharedPairTransportKeys = setOf(
        KeyEvent.KEYCODE_MEDIA_PLAY,
        KeyEvent.KEYCODE_MEDIA_PAUSE,
        KeyEvent.KEYCODE_MEDIA_STOP,
        KeyEvent.KEYCODE_MEDIA_FAST_FORWARD,
        KeyEvent.KEYCODE_MEDIA_REWIND,
        KeyEvent.KEYCODE_MEDIA_SKIP_FORWARD,
        KeyEvent.KEYCODE_MEDIA_SKIP_BACKWARD,
        KeyEvent.KEYCODE_MEDIA_STEP_FORWARD,
        KeyEvent.KEYCODE_MEDIA_STEP_BACKWARD,
    )

    private val otherMediaKeys = setOf(
        KeyEvent.KEYCODE_MEDIA_RECORD,
        KeyEvent.KEYCODE_MEDIA_AUDIO_TRACK,
        KeyEvent.KEYCODE_MEDIA_TOP_MENU,
        KeyEvent.KEYCODE_MEDIA_EJECT,
    )

    private val volumeKeys = setOf(
        KeyEvent.KEYCODE_VOLUME_UP,
        KeyEvent.KEYCODE_VOLUME_DOWN,
        KeyEvent.KEYCODE_VOLUME_MUTE,
    )

    fun consumesVolumeKey(keyCode: Int, sharedPair: Boolean, external: Boolean, virtual: Boolean): Boolean =
        sharedPair && external && !virtual && keyCode in volumeKeys

    fun systemDiagnosticReason(keyCode: Int): String? = when (keyCode) {
        in volumeKeys -> "volume"
        KeyEvent.KEYCODE_ASSIST, KeyEvent.KEYCODE_VOICE_ASSIST -> "system"
        else -> null
    }

    fun consumes(keyCode: Int): Boolean =
        keyCode in gestureKeys || keyCode in sharedPairTransportKeys || keyCode in otherMediaKeys

    fun scoringKey(
        keyCode: Int,
        action: Int,
        repeat: Int,
        canceled: Boolean,
        sharedPair: Boolean = false,
    ): Int? {
        if (action != KeyEvent.ACTION_DOWN || repeat != 0 || canceled) return null
        if (keyCode in gestureKeys) return keyCode
        if (!sharedPair || keyCode !in sharedPairTransportKeys) return null
        return when (keyCode) {
            KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.KEYCODE_MEDIA_PAUSE -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
            else -> keyCode
        }
    }

    fun heldGestureKey(keyCode: Int, action: Int, repeat: Int, longPress: Boolean): Int? {
        if (action != KeyEvent.ACTION_DOWN || (!longPress && repeat == 0)) return null
        return scoringKey(keyCode, action, 0, false, sharedPair = true)
    }

    fun acceptsCapture(verified: Boolean, debuggable: Boolean, diagnostic: Boolean): Boolean =
        if (diagnostic) debuggable else verified

    fun phrase(language: String, side: String, points: Int): String? {
        val chinese = language.substringBefore('-').substringBefore('_') == "zh"
        if (points == -1) return if (chinese) "语音播报测试。" else "Score announcement test."
        if (points == 0) return if (chinese) "已撤销上一笔。" else "Last score undone."
        if (points !in 1..3 || side !in setOf("red", "blue")) return null
        if (chinese) {
            val team = if (side == "red") "红方" else "蓝方"
            return "${team}加${listOf("一", "两", "三")[points - 1]}分。"
        }
        val team = if (side == "red") "Red team" else "Blue team"
        return "$team scores ${listOf("one point", "two points", "three points")[points - 1]}."
    }
}
