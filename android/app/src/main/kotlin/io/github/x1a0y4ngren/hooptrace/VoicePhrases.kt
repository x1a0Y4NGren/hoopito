package io.github.x1a0y4ngren.hooptrace

import java.io.ByteArrayOutputStream

/** Offline Mandarin score announcements for devices without a usable local TTS voice. */
internal class VoicePhrases private constructor(private val clips: Map<String, ByteArray>) {
    fun render(text: String): ByteArray? {
        val tokens = tokens(text) ?: return null
        val output = ByteArrayOutputStream()
        for (token in tokens) {
            if (output.size() > 0 && token in breaks) output.write(gap)
            output.write(clips.getValue(token))
        }
        return output.toByteArray()
    }

    companion object {
        private val actions = mapOf(
            "红方加一分" to "red1", "红方加两分" to "red2", "红方加三分" to "red3",
            "蓝方加一分" to "blue1", "蓝方加两分" to "blue2", "蓝方加三分" to "blue3",
            "已撤销" to "undo", "已识别撤销口令" to "trialUndo",
        )
        private val breaks = setOf("score", "red", "blue")
        private val gap = ByteArray(voiceRate / 10 * Short.SIZE_BYTES)
        private const val amount = "([0-9]+|[零一二三四五六七八九])"
        private val report = Regex("当前比分，红方$amount，蓝方$amount")

        /** Load only the fixed vocabulary. A partial pack can never announce a partial score. */
        fun load(read: (String) -> ByteArray): VoicePhrases? {
            val names = actions.values + breaks + (0..10).map { it.toString() } + listOf("100", "1000")
            val clips = names.associateWith { name ->
                val bytes = read("hoopito_voice/phrases/$name.pcm")
                if (bytes.isEmpty() || bytes.size % Short.SIZE_BYTES != 0) return null
                bytes
            }
            return VoicePhrases(clips)
        }

        internal fun tokens(text: String): List<String>? {
            val parts = text.removeSuffix("。").split('。')
            val action = actions[parts.first()]
            if (action != null && parts.size == 1) return listOf(action)
            if (parts.size != (if (action == null) 1 else 2)) return null
            val match = report.matchEntire(parts.last()) ?: return null
            return buildList {
                if (action != null) add(action)
                add("score")
                add("red")
                addAll(number(match.groupValues[1]))
                add("blue")
                addAll(number(match.groupValues[2]))
            }
        }

        private fun number(raw: String): List<String> {
            val digit = "零一二三四五六七八九".indexOf(raw)
            if (digit >= 0) return listOf(digit.toString())
            if (raw.length > 4) return raw.map { it.toString() }
            val value = raw.toInt()
            if (value == 0) return listOf("0")
            val result = mutableListOf<String>()
            var missing = false
            for (place in listOf(1000, 100, 10, 1)) {
                val current = value / place % 10
                if (current == 0) {
                    if (result.isNotEmpty()) missing = true
                    continue
                }
                if (missing) result.add("0")
                missing = false
                // 十一, but 一百一十一 and 一千零一十.
                if (place != 10 || current != 1 || result.isNotEmpty()) result.add(current.toString())
                if (place > 1) result.add(place.toString())
            }
            return result
        }
    }
}
