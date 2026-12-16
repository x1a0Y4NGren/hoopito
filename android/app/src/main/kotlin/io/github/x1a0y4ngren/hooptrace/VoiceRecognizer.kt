package io.github.x1a0y4ngren.hooptrace

import android.content.res.AssetManager
import com.k2fsa.sherpa.onnx.KeywordSpotter
import com.k2fsa.sherpa.onnx.KeywordSpotterConfig
import com.k2fsa.sherpa.onnx.OnlineModelConfig
import com.k2fsa.sherpa.onnx.OnlineRecognizer
import com.k2fsa.sherpa.onnx.OnlineRecognizerConfig
import com.k2fsa.sherpa.onnx.OnlineTransducerModelConfig
import com.k2fsa.sherpa.onnx.SileroVadModelConfig
import com.k2fsa.sherpa.onnx.Vad
import com.k2fsa.sherpa.onnx.VadModelConfig

private const val SAMPLE_RATE = 16_000
private const val ASSET = "hoopito_voice"
private const val REJECTED = "rejected"

/** Owned by one audio worker. No audio or transcript crosses the platform channel. */
internal class VoiceRecognizer(assets: AssetManager) : AutoCloseable {
    private val vad = Vad(
        assets,
        VadModelConfig(
            sileroVadModelConfig = SileroVadModelConfig(
                model = "$ASSET/silero_vad.onnx",
                minSilenceDuration = 0.57f,
                minSpeechDuration = 0.22f,
            ),
            sampleRate = SAMPLE_RATE,
        ),
    )
    private val spotter = try {
        KeywordSpotter(
            assets,
            KeywordSpotterConfig(
                modelConfig = OnlineModelConfig(
                    transducer = OnlineTransducerModelConfig(
                        encoder = "$ASSET/encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx",
                        decoder = "$ASSET/decoder-epoch-13-avg-2-chunk-16-left-64.onnx",
                        joiner = "$ASSET/joiner-epoch-13-avg-2-chunk-16-left-64.int8.onnx",
                    ),
                    tokens = "$ASSET/tokens.txt",
                    modelType = "zipformer2",
                ),
                keywordsFile = "$ASSET/keywords.txt",
                keywordsScore = 0.90f,
                keywordsThreshold = 0.42f,
                maxActivePaths = 6,
                numTrailingBlanks = 3,
            ),
        )
    } catch (error: Throwable) {
        vad.release()
        throw error
    }
    // Reuse the packaged weights without keyword bias to catch inserted or omitted
    // syllables. The second pass runs only for a single plausible command.
    private val verifier = try {
        OnlineRecognizer(
            assets,
            OnlineRecognizerConfig(
                modelConfig = spotter.config.modelConfig,
                decodingMethod = "modified_beam_search",
                enableEndpoint = false,
            ),
        )
    } catch (error: Throwable) {
        spotter.release()
        vad.release()
        throw error
    }

    private val padding = FloatArray(11_200)
    private var speechSamples = 0
    private var quietSamples = 0
    private var discarding = false
    private var closed = false

    /** Feed short blocks of 16 kHz mono PCM. A detected substring alone never scores. */
    fun accept(samples: FloatArray): String? {
        check(!closed)
        vad.acceptWaveform(samples)
        if (vad.isSpeechDetected()) {
            quietSamples = 0
            speechSamples += samples.size
            // Bound native buffering during prolonged conversation or loud noise.
            if (speechSamples > 5 * SAMPLE_RATE) {
                vad.reset()
                speechSamples = 0
                discarding = true
            }
            return null
        }
        speechSamples = 0
        if (vad.empty()) {
            if (discarding) {
                quietSamples += samples.size
                if (quietSamples >= SAMPLE_RATE) {
                    discarding = false
                    return REJECTED
                }
            }
            return null
        }
        val segment = vad.front().samples
        vad.pop()
        if (discarding || segment.size !in SAMPLE_RATE / 2..4 * SAMPLE_RATE) {
            discarding = false
            return REJECTED
        }
        return decode(segment)
    }

    private fun decode(samples: FloatArray): String {
        // A fresh stream keeps words from separate conversations from joining up.
        val stream = spotter.createStream()
        try {
            stream.acceptWaveform(samples, SAMPLE_RATE)
            // Flush the model's lookahead only, never include padding in the duration.
            stream.acceptWaveform(padding, SAMPLE_RATE)
            stream.inputFinished()
            val phrase = VoicePhrase(samples.size)
            while (spotter.isReady(stream)) {
                spotter.decode(stream)
                val hit = spotter.getResult(stream)
                if (hit.keyword.isEmpty()) continue
                phrase.record(hit.keyword, hit.timestamps)
                spotter.reset(stream)
            }
            if (phrase.result() == REJECTED) return REJECTED
            val check = verifier.createStream()
            try {
                check.acceptWaveform(samples, SAMPLE_RATE)
                check.acceptWaveform(padding, SAMPLE_RATE)
                check.inputFinished()
                while (verifier.isReady(check)) verifier.decode(check)
                return phrase.verify(verifier.getResult(check).tokens)
            } finally {
                check.release()
            }
        } finally {
            stream.release()
        }
    }

    fun reset() {
        check(!closed)
        vad.reset()
        speechSamples = 0
        quietSamples = 0
        discarding = false
    }

    override fun close() {
        if (closed) return
        closed = true
        verifier.release()
        spotter.release()
        vad.release()
    }
}

/** The first and last phonemes must cover the VAD segment, with no second hit. */
internal class VoicePhrase(sampleCount: Int) {
    private val duration = sampleCount.toFloat() / SAMPLE_RATE
    private var command: String? = null
    private var tokenCount = 0

    fun record(label: String, times: FloatArray) {
        val expected = when (label) {
            "undo" -> 8..8
            "report" -> 10..10
            "red2", "blue2" -> 13..14 // 二 is one token, 两 is two.
            "red1", "blue1", "red3", "blue3", "redBall", "blueBall" -> 14..14
            else -> IntRange.EMPTY
        }
        command = if (
            command == null &&
            times.size in expected &&
            times.first() in 0f..0.16f &&
            duration - times.last() in 0f..0.30f &&
            (1 until times.size).all { times[it] - times[it - 1] in 0f..0.68f }
        ) label else REJECTED
        tokenCount = times.size
    }

    fun result(): String = command ?: REJECTED

    fun verify(tokens: Array<String>): String {
        val label = result()
        if (label == REJECTED || tokens.size != tokenCount) return REJECTED
        // Compare the initials of the team and number as well as the full length.
        // Tone changes in connected Mandarin (especially 一) are common.
        val agrees = when (label) {
            "undo" -> tokens[4] == "ch" && tokens[6] == "x"
            "report" -> tokens[4] == "b" && tokens[6] == "b"
            else -> {
                val team = if (label.startsWith("red")) "h" else "l"
                val points = when {
                    label.endsWith("2") -> if (tokenCount == 13) "èr" else "l"
                    label.endsWith("3") -> "s"
                    else -> "y"
                }
                val unit = if (label.endsWith("Ball")) "q" else "f"
                tokens[4] == team && tokens[8] == "j" && tokens[10] == points &&
                    tokens[tokens.size - 2] == unit
            }
        }
        return if (agrees) label else REJECTED
    }
}
