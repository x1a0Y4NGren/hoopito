package io.github.x1a0y4ngren.hooptrace

import android.content.res.AssetManager
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build
import android.os.SystemClock
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.sqrt

internal const val voiceRate = 16_000
internal const val voiceFrame = 512

internal fun inputKind(type: Int): String? = when (type) {
    AudioDeviceInfo.TYPE_BUILTIN_MIC -> "phone"
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLE_HEADSET,
    AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_USB_HEADSET -> "headset"
    else -> null
}

/** Legacy startBluetoothSco accepts mono 8 kHz input. The recognizer always needs 16 kHz. */
internal class VoiceInputBuffer(deviceType: Int?, sdk: Int) {
    private val legacySco = sdk < 31 && deviceType == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
    val rate = if (legacySco) voiceRate / 2 else voiceRate
    val samples = ShortArray(if (legacySco) voiceFrame / 2 else voiceFrame)
    private var previous: Float? = null

    fun reset() {
        previous = null
    }

    fun frame(): FloatArray {
        if (!legacySco) return FloatArray(voiceFrame) { samples[it] / 32768f }
        // Interpolate across read boundaries without retaining audio across a gate reset.
        val output = FloatArray(voiceFrame)
        var last = previous ?: (samples[0] / 32768f)
        for (i in samples.indices) {
            val current = samples[i] / 32768f
            output[2 * i] = (last + current) * 0.5f
            output[2 * i + 1] = current
            last = current
        }
        previous = last
        return output
    }
}

/** Model inference runs on the recording worker. Only consecutive empty reads count as starvation. */
internal class VoiceReadWatchdog {
    private var emptySince = -1L

    fun failed(read: Int, now: Long): Boolean {
        if (read < 0) return true
        if (read > 0) {
            emptySince = -1L
            return false
        }
        if (emptySince < 0) emptySince = now
        return now - emptySince > 2_000
    }
}

/** The main thread invalidates in-flight recognition on playback, manual input, or teardown. */
internal class VoiceGate {
    private val generation = AtomicLong(0)
    @Volatile private var blockedUntil = 0L

    fun ticket() = generation.get()

    fun reset(until: Long) {
        blockedUntil = until
        generation.incrementAndGet()
    }

    fun accepts(ticket: Long, now: Long) = ticket == generation.get() && now >= blockedUntil
}

/** One short-lived recording session. Only the dedicated serial worker touches audio or model data. */
internal class VoiceRecording(
    private val manager: AudioManager,
    private val assets: AssetManager,
    private val headset: AudioDeviceInfo?,
    private val onReady: (input: String, headset: AudioDeviceInfo?) -> Unit,
    private val onLevel: ((Double) -> Unit)?,
    private val onSignal: (Long, String) -> Unit,
    private val onFailure: (String) -> Unit,
) : Runnable {
    val gate = VoiceGate()
    @Volatile private var cancelled = false
    private var bluetoothRequested = false
    private var changedMode = false
    private val bluetooth = headset?.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
        headset?.type == AudioDeviceInfo.TYPE_BLE_HEADSET
    private val input = VoiceInputBuffer(headset?.type, Build.VERSION.SDK_INT)

    fun stop() {
        cancelled = true
        gate.reset(Long.MAX_VALUE)
    }

    override fun run() {
        if (cancelled) return
        try {
            VoiceRecognizer(assets).use { recognizer ->
                if (cancelled) return
                if (bluetooth && !connectHeadset()) {
                    if (!cancelled) onFailure("route")
                    return
                }
                if (cancelled) return
                val recorder = openRecorder()
                try {
                    if (!cancelled) record(recorder, recognizer)
                } finally {
                    runCatching { recorder.stop() }
                    recorder.release()
                }
            }
        } catch (_: SecurityException) {
            onFailure("permission")
        } catch (_: LinkageError) {
            onFailure("unavailable")
        } catch (_: Exception) {
            onFailure("unavailable")
        } finally {
            disconnectHeadset()
        }
    }

    @Suppress("DEPRECATION")
    private fun connectHeadset(): Boolean {
        if (manager.mode == AudioManager.MODE_NORMAL) {
            manager.mode = AudioManager.MODE_IN_COMMUNICATION
            changedMode = true
        }
        if (Build.VERSION.SDK_INT >= 31) {
            bluetoothRequested = manager.setCommunicationDevice(checkNotNull(headset))
            if (!bluetoothRequested) return false
            val deadline = SystemClock.elapsedRealtime() + 5_000
            while (!cancelled && manager.communicationDevice?.id != headset.id) {
                if (SystemClock.elapsedRealtime() >= deadline) return false
                Thread.sleep(50)
            }
        } else {
            manager.startBluetoothSco()
            bluetoothRequested = true
        }
        return !cancelled
    }

    @Suppress("DEPRECATION")
    private fun disconnectHeadset() {
        if (bluetoothRequested) runCatching {
            if (Build.VERSION.SDK_INT >= 31) manager.clearCommunicationDevice()
            else manager.stopBluetoothSco()
        }
        if (changedMode) runCatching { manager.mode = AudioManager.MODE_NORMAL }
    }

    private fun openRecorder(): AudioRecord {
        val mask = AudioFormat.CHANNEL_IN_MONO
        val pcm = AudioFormat.ENCODING_PCM_16BIT
        val minBytes = AudioRecord.getMinBufferSize(input.rate, mask, pcm)
        check(minBytes > 0)
        val format = AudioFormat.Builder().setSampleRate(input.rate)
            .setChannelMask(mask).setEncoding(pcm).build()
        return AudioRecord.Builder()
            .setAudioSource(if (bluetooth) MediaRecorder.AudioSource.VOICE_COMMUNICATION else MediaRecorder.AudioSource.VOICE_RECOGNITION)
            .setAudioFormat(format)
            .setBufferSizeInBytes(maxOf(minBytes, input.samples.size * Short.SIZE_BYTES * 8))
            .build()
    }

    private fun record(recorder: AudioRecord, recognizer: VoiceRecognizer) {
        val wanted = if (headset == null) "phone" else "headset"
        // A requested route need not be honored. Do not feed audio to inference before
        // AudioRecord itself confirms the input, including on older SCO implementations.
        if (!bluetooth || Build.VERSION.SDK_INT < 31) {
            manager.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull {
                inputKind(it.type) == wanted && (headset == null || it.type == headset.type)
            }?.let { recorder.setPreferredDevice(it) }
        }
        if (cancelled) return
        recorder.startRecording()
        check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING)
        val samples = input.samples
        val deadline = SystemClock.elapsedRealtime() + if (bluetooth) 6_000 else 2_000
        var sourceId: Int? = null
        var previousLevel = 0L
        var nextHealthCheck = 0L
        val watchdog = VoiceReadWatchdog()
        var ticket = gate.ticket()
        var used = 0
        var draining = true
        while (!cancelled) {
            val now = SystemClock.elapsedRealtime()
            if (now >= nextHealthCheck) {
                if (manager.isMicrophoneMute ||
                    (Build.VERSION.SDK_INT >= 29 && recorder.activeRecordingConfiguration?.isClientSilenced == true)
                ) return onFailure("unavailable")
                nextHealthCheck = now + 500
            }
            if (ticket != gate.ticket()) {
                ticket = gate.ticket()
                recognizer.reset()
                input.reset()
                draining = true
                used = 0
            }
            val read = recorder.read(samples, used, samples.size - used, AudioRecord.READ_NON_BLOCKING)
            // An asynchronous SCO connection can stay silent until the first routed frame.
            if (sourceId == null && read == 0) {
                if (now >= deadline) return onFailure("route")
            } else if (watchdog.failed(read, now)) return onFailure("unavailable")
            if (read == 0) {
                if (sourceId != null && gate.accepts(ticket, now)) draining = false
                Thread.sleep(10)
                continue
            }
            val source = recorder.routedDevice
            if (sourceId == null) {
                if (source == null || inputKind(source.type) != wanted ||
                    (headset != null && source.type != headset.type)
                ) {
                    if (now >= deadline) return onFailure("route")
                    continue
                }
                sourceId = source.id
                onReady(wanted, headset)
                continue
            }
            if (source?.id != sourceId) return onFailure("route")
            if (draining || !gate.accepts(ticket, now)) continue
            used += read
            if (used != samples.size) continue
            used = 0
            val frame = input.frame()
            if (onLevel != null && now - previousLevel >= 80) {
                val rms = sqrt(frame.sumOf { it.toDouble() * it } / frame.size)
                onLevel((rms * 12).coerceIn(0.0, 1.0))
                previousLevel = now
            }
            val command = recognizer.accept(frame)
            if (command != null && gate.accepts(ticket, now)) onSignal(ticket, command)
        }
    }
}
