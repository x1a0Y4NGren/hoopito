package io.github.x1a0y4ngren.hooptrace

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioRouting
import android.media.AudioTrack
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale

/** A generic Chinese locale can be Cantonese. Prefer the bundled Mandarin clips in that case. */
internal fun matchesSpeechLocale(requested: Locale, candidate: Locale): Boolean {
    if (requested.language == "zh" && requested.country == "CN") {
        return candidate.language == "cmn" || (candidate.language == "zh" && candidate.country == "CN")
    }
    return candidate.language == requested.language
}

/** Synthesizes fixed phrases offline and plays them only on the caller's checked output route. */
internal class DuelSpeech(
    private val context: Context,
    private val main: Handler,
    var attributes: AudioAttributes,
    private val output: () -> AudioDeviceInfo?,
    private val onReadyChanged: () -> Unit,
    private val onPlayingChanged: (Boolean) -> Unit,
    private val onIdle: () -> Unit,
) : AutoCloseable {
    private data class Utterance(val language: String, val text: String)

    private data class Synthesis(
        val id: String,
        val text: String,
        val output: File,
        val audio: ByteArrayOutputStream = ByteArrayOutputStream(),
        var sampleRate: Int = 0,
        var format: Int = 0,
        var channels: Int = 0,
    )

    private data class Playback(
        val track: AudioTrack,
        val deviceId: Int,
        val silentFrames: Int,
        var audible: Boolean = false,
    )

    private val queue = ArrayDeque<Utterance>()
    private var engine: TextToSpeech? = null
    private var engineReady = false
    private var synthesis: Synthesis? = null
    private var playback: Playback? = null
    private var nextUtterance = 0L
    private var closed = false

    val busy: Boolean get() = synthesis != null || playback != null || queue.isNotEmpty()
    var played: Boolean = false
        private set
    // Opted in only by Mandarin voice scoring. Legacy headset diagnostics still check real TTS.
    var phrases: VoicePhrases? = null

    fun prepare() {
        if (closed || engine != null) return
        engine = runCatching {
            TextToSpeech(context.applicationContext) { status ->
                main.post {
                    if (closed) return@post
                    engineReady = status == TextToSpeech.SUCCESS
                    if (engineReady) engine?.setOnUtteranceProgressListener(listener)
                    onReadyChanged()
                }
            }
        }.getOrNull()
    }

    fun ready(language: String): Boolean = (language == "zh-CN" && phrases != null) || voice(language) != null

    /** Listing a voice alone doesn't prove that the offline engine can load it. */
    fun loadVoice(language: String): Boolean {
        val selected = voice(language) ?: return false
        return runCatching { engine?.setVoice(selected) }.getOrNull() == TextToSpeech.SUCCESS
    }

    private fun voice(language: String): Voice? {
        if (!engineReady) return null
        val locale = Locale.forLanguageTag(language.replace('_', '-'))
        val voices = runCatching { engine?.voices }.getOrNull().orEmpty().filter {
            matchesSpeechLocale(locale, it.locale) && !it.isNetworkConnectionRequired &&
                TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in it.features.orEmpty()
        }
        return voices.maxWithOrNull(compareBy<Voice>({ it.locale == locale }, { it.quality }, { -it.latency }))
    }

    fun enqueue(language: String, text: String): Boolean {
        if (closed || !ready(language) || output() == null || queue.size >= 16) return false
        queue.addLast(Utterance(language, text))
        next()
        return true
    }

    private fun next() {
        if (closed || synthesis != null || playback != null) return
        val request = queue.removeFirstOrNull()
        if (request == null) {
            onIdle()
            return
        }
        played = false
        val speaker = engine
        if (speaker == null || !loadVoice(request.language)) return usePhrases(request.text)
        val output = runCatching { File.createTempFile("duel-voice-", ".wav", context.cacheDir) }.getOrNull()
        if (output == null) return usePhrases(request.text)
        val job = Synthesis("duel-${nextUtterance++}", request.text, output)
        synthesis = job
        val requestStatus = runCatching {
            speaker.synthesizeToFile(request.text, Bundle(), output, job.id)
        }.getOrNull()
        if (requestStatus != TextToSpeech.SUCCESS) {
            completeSynthesis(job.id, failed = true)
            return
        }
        main.postDelayed({ if (synthesis === job) completeSynthesis(job.id, failed = true) }, 5_000)
    }

    private val listener = object : UtteranceProgressListener() {
        override fun onStart(utteranceId: String) = Unit

        override fun onBeginSynthesis(id: String, sampleRateInHz: Int, audioFormat: Int, channelCount: Int) {
            main.post {
                synthesis?.takeIf { it.id == id }?.let {
                    it.sampleRate = sampleRateInHz
                    it.format = audioFormat
                    it.channels = channelCount
                }
            }
        }

        override fun onAudioAvailable(id: String, audio: ByteArray) {
            main.post {
                val job = synthesis?.takeIf { it.id == id } ?: return@post
                if (audio.size > maxPcmBytes - job.audio.size()) completeSynthesis(id, failed = true)
                else job.audio.write(audio)
            }
        }

        override fun onDone(utteranceId: String) {
            main.post { completeSynthesis(utteranceId, failed = false) }
        }

        @Deprecated("Android invokes this on older engines")
        override fun onError(utteranceId: String) {
            main.post { completeSynthesis(utteranceId, failed = true) }
        }

        override fun onError(utteranceId: String, errorCode: Int) {
            main.post { completeSynthesis(utteranceId, failed = true) }
        }
    }

    private fun completeSynthesis(id: String, failed: Boolean) {
        val job = synthesis?.takeIf { it.id == id } ?: return
        synthesis = null
        if (failed) engine?.stop()
        job.output.delete()
        if (failed || job.audio.size() == 0) return usePhrases(job.text)
        val rate = if (output()?.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO) voiceRate else job.sampleRate
        val pcm = announcementPcm(
            job.audio.toByteArray(), job.format, job.channels, job.sampleRate, rate, rate / 2,
        ) ?: return usePhrases(job.text)
        play(pcm, rate)
    }

    private fun usePhrases(text: String) {
        val bytes = phrases?.render(text) ?: return next()
        val pcm = announcementPcm(
            bytes, AudioFormat.ENCODING_PCM_16BIT, 1, voiceRate, voiceRate, voiceRate / 2,
        ) ?: return next()
        play(pcm, voiceRate)
    }

    private fun play(pcm: ShortArray, rate: Int) {
        val device = output() ?: return next()
        val silentFrames = rate / 2
        val format = AudioFormat.Builder()
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .build()
        val track = runCatching {
            AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setBufferSizeInBytes(pcm.size * Short.SIZE_BYTES)
                .setTransferMode(AudioTrack.MODE_STATIC)
                .build()
        }.getOrNull() ?: return next()
        // Static tracks stay in STATE_NO_STATIC_DATA until the first write.
        if (track.state == AudioTrack.STATE_UNINITIALIZED ||
            track.write(pcm, 0, pcm.size) != pcm.size || track.state != AudioTrack.STATE_INITIALIZED ||
            !track.setPreferredDevice(device) || track.setVolume(0f) != AudioTrack.SUCCESS
        ) {
            track.release()
            return next()
        }
        val owned = Playback(track, device.id, silentFrames)
        playback = owned
        track.addOnRoutingChangedListener(routeListener, main)
        val frames = pcm.size
        track.notificationMarkerPosition = frames - 1
        track.setPlaybackPositionUpdateListener(object : AudioTrack.OnPlaybackPositionUpdateListener {
            override fun onMarkerReached(track: AudioTrack) = finish(owned, completed = true)
            override fun onPeriodicNotification(track: AudioTrack) = Unit
        }, main)
        if (runCatching { track.play() }.isFailure) {
            releasePlayback()
            return next()
        }
        onPlayingChanged(true)
        verifyRoute(owned)
        val millisecondDuration = (frames.toLong() * 1_000L) / rate
        main.postDelayed({
            if (playback === owned) finish(owned, completed = track.playbackHeadPosition >= frames - 1)
        }, millisecondDuration + 1_000)
    }

    private fun routedToOutput(playing: Playback): Boolean {
        val audio = playing.track
        return if (Build.VERSION.SDK_INT >= 36) {
            audio.routedDevices.singleOrNull()?.id == playing.deviceId
        } else {
            audio.routedDevice?.id == playing.deviceId
        }
    }

    private fun verifyRoute(playing: Playback) {
        if (playback !== playing) return
        // No audible samples are written to another route during initial selection.
        if (playing.track.playbackHeadPosition >= playing.silentFrames) {
            finish(playing)
        } else if (routedToOutput(playing) && output()?.id == playing.deviceId) {
            playing.audible = playing.track.setVolume(1f) == AudioTrack.SUCCESS
            if (!playing.audible) finish(playing)
        } else {
            main.postDelayed({ verifyRoute(playing) }, 20)
        }
    }

    private val routeListener = AudioRouting.OnRoutingChangedListener { router ->
        playback?.takeIf { it.track === router && it.audible && !routedToOutput(it) }?.let { finish(it) }
    }

    private fun finish(playing: Playback, completed: Boolean = false) {
        if (playback !== playing) return
        played = completed && playing.audible
        releasePlayback()
        next()
    }

    private fun releasePlayback() {
        val track = playback?.track ?: return
        playback = null
        track.setVolume(0f)
        track.removeOnRoutingChangedListener(routeListener)
        runCatching { track.stop() }
        track.release()
        onPlayingChanged(false)
    }

    fun clear() {
        queue.clear()
        val pending = synthesis
        synthesis = null
        if (pending != null) {
            engine?.stop()
            pending.output.delete()
        }
        releasePlayback()
        onIdle()
    }

    override fun close() {
        closed = true
        clear()
        engine?.shutdown()
        engine = null
    }

    private companion object {
        const val maxPcmBytes = 2 * 1_024 * 1_024
    }
}

/** Keep both ears centered. Classic Bluetooth's communication route needs mono at 8 or 16 kHz. */
internal fun announcementPcm(
    bytes: ByteArray,
    encoding: Int,
    channels: Int,
    inputRate: Int,
    outputRate: Int,
    padding: Int,
): ShortArray? {
    val width = when (encoding) {
        AudioFormat.ENCODING_PCM_8BIT -> 1
        AudioFormat.ENCODING_PCM_16BIT -> 2
        AudioFormat.ENCODING_PCM_FLOAT -> 4
        else -> return null
    }
    if (channels !in 1..2 || inputRate !in 8_000..96_000 || outputRate !in 8_000..96_000 ||
        bytes.isEmpty() || bytes.size % (width * channels) != 0
    ) return null
    val frames = bytes.size / (width * channels)
    if (frames > inputRate * 20) return null
    val source = ByteBuffer.wrap(bytes).order(ByteOrder.nativeOrder())
    if (channels == 2 && width != 4) centerDuelStereoPcm(bytes, 0, encoding)
    fun sample(frame: Int): Int {
        val offset = frame * width * channels
        return when (width) {
            1 -> (bytes[offset].toUByte().toInt() - 128) * 256
            2 -> source.getShort(offset).toInt()
            else -> {
                val first = source.getFloat(offset)
                val value = if (channels == 1) first else (first + source.getFloat(offset + 4)) * 0.5f
                (value * 32768f).toInt().coerceIn(-32768, 32767)
            }
        }
    }
    val count = (frames.toLong() * outputRate / inputRate).toInt()
    if (count == 0) return null
    val pcm = ShortArray(count + padding)
    if (inputRate == outputRate && channels == 1 && width == 2) {
        source.asShortBuffer().get(pcm, padding, count)
    } else {
        for (frame in 0 until count) {
            val start = (frame.toLong() * inputRate / outputRate).toInt()
            val end = maxOf(start + 1, ((frame + 1L) * inputRate / outputRate).toInt())
            var value = 0
            for (i in start until end) value += sample(i)
            pcm[padding + frame] = (value / (end - start)).toShort()
        }
    }
    return pcm
}

/** Places the same synthesized voice in both channels of an interleaved PCM track. */
internal fun centerDuelStereoPcm(pcm: ByteArray, offset: Int, encoding: Int) {
    when (encoding) {
        AudioFormat.ENCODING_PCM_8BIT -> {
            for (left in offset until pcm.size step 2) {
                val right = left + 1
                val center = ((pcm[left].toUByte().toInt() + pcm[right].toUByte().toInt()) / 2).toByte()
                pcm[left] = center
                pcm[right] = center
            }
        }
        AudioFormat.ENCODING_PCM_16BIT -> {
            val samples = ByteBuffer.wrap(pcm).order(ByteOrder.nativeOrder())
            for (left in offset until pcm.size step (Short.SIZE_BYTES * 2)) {
                val right = left + Short.SIZE_BYTES
                val center = ((samples.getShort(left).toInt() + samples.getShort(right).toInt()) / 2).toShort()
                samples.putShort(left, center)
                samples.putShort(right, center)
            }
        }
    }
}
