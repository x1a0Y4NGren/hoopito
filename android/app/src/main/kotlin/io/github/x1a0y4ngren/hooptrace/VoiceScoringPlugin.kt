package io.github.x1a0y4ngren.hooptrace

import android.Manifest
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors

/** One foreground owner. Only explicit preparation can prompt for permission. */
internal class VoiceScoringPlugin(
    private val activity: FlutterActivity,
    messenger: BinaryMessenger,
) : AutoCloseable {
    private val channel = MethodChannel(messenger, "hoopito/voice_scoring")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val manager = activity.getSystemService(AudioManager::class.java)
    private var resumed = false
    private var closed = false
    private var screenFlagAdded = false
    private var preparation: MethodChannel.Result? = null
    private var awaitingFocus = false
    private var speech: DuelSpeech? = null
    private var session: Session? = null
    private var utterance: MethodChannel.Result? = null

    private class Session(val id: Long, var start: MethodChannel.Result?) {
        lateinit var recorder: VoiceRecording
        var output: AudioDeviceInfo? = null
        var lastSignal = 0L
    }

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "recognizeSamples") {
            if (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) result.notImplemented()
            else recognizeSamples(call.arguments as? List<*>, result)
            return
        }
        val id = call.argument<Number>("session")?.toLong()
        val current = session?.takeIf { it.id == id }
        when (call.method) {
            "prepare" -> prepare(result)
            "settings" -> {
                runCatching {
                    activity.startActivity(Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + activity.packageName),
                    ))
                }
                result.success(null)
            }
            "start" -> start(id, call.argument<String>("input"), call.argument<Boolean>("test") == true, result)
            "stop" -> {
                if (current != null) stop(null)
                result.success(null)
            }
            "reset" -> {
                if (utterance == null) current?.recorder?.gate?.reset(SystemClock.elapsedRealtime())
                result.success(null)
            }
            "speak" -> speak(current, call.argument<String>("text").orEmpty(), result)
            else -> result.notImplemented()
        }
    }

    fun onResume() {
        resumed = true
        if (awaitingFocus && foreground()) finishPreparation(null)
    }

    fun onPause() {
        resumed = false
        stop("inactive")
    }

    fun onWindowFocusChanged(hasFocus: Boolean) {
        if (!hasFocus) stop("inactive")
        else if (awaitingFocus && resumed) finishPreparation(null)
    }

    private fun foreground() = resumed && !closed && activity.hasWindowFocus()
    private fun hasPermission() =
        activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private fun prepare(result: MethodChannel.Result) {
        if (preparation != null || closed) return result.success(mapOf("error" to "unavailable"))
        preparation = result
        if (hasPermission()) return checkSpeech()
        runCatching {
            activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), permissionCode)
        }.onFailure { finishPreparation("permission") }
    }

    fun permissionResult(code: Int): Boolean {
        if (code != permissionCode) return false
        if (preparation != null) {
            if (hasPermission()) checkSpeech() else finishPreparation("permission")
        }
        return true
    }

    private fun checkSpeech() {
        if (speech?.phrases != null || speech?.loadVoice(mandarin) == true) return finishPreparation(null)
        val pending = preparation ?: return
        worker.execute {
            val pack = runCatching {
                VoicePhrases.load { path -> activity.assets.open(path).use { it.readBytes() } }
            }.getOrNull()
            main.post {
                if (preparation === pending && !closed) prepareSpeaker(pack)
            }
        }
    }

    private fun prepareSpeaker(pack: VoicePhrases?) {
        val pending = preparation ?: return
        speech?.close()
        val speaker = DuelSpeech(
            activity, main, attributes(false), { session?.output },
            {
                if (preparation === pending) {
                    finishPreparation(if (speech?.loadVoice(mandarin) == true || pack != null) null else "speech")
                }
            },
            {}, ::played,
        )
        speech = speaker
        speaker.phrases = pack
        speaker.prepare()
        main.postDelayed({
            if (preparation === pending && !awaitingFocus) {
                finishPreparation(if (pack != null) null else "speech")
            }
        }, if (pack != null) 1_500 else 5_000)
    }

    private fun finishPreparation(error: String?) {
        val pending = preparation ?: return
        // A runtime permission result can arrive before the activity regains focus.
        // Returning success early would make the very first trial race the dialog.
        if (error == null && !foreground()) {
            if (!awaitingFocus) {
                awaitingFocus = true
                main.postDelayed({
                    if (preparation === pending) finishPreparation("unavailable")
                }, 2_500)
            }
            return
        }
        awaitingFocus = false
        preparation = null
        pending.success(mapOf("error" to error, "headset" to (headset() != null)))
    }

    private fun headset(): AudioDeviceInfo? = runCatching {
        val outputs = if (Build.VERSION.SDK_INT >= 31) manager.availableCommunicationDevices
            else manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).toList()
        outputs.firstOrNull { inputKind(it.type) == "headset" }
    }.getOrNull()

    private fun attributes(communication: Boolean) = AudioAttributes.Builder()
        .setUsage(if (communication) AudioAttributes.USAGE_VOICE_COMMUNICATION else AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()

    private fun mediaOutput(): AudioDeviceInfo? = runCatching {
        val routed = if (Build.VERSION.SDK_INT >= 33) manager.getAudioDevicesForAttributes(attributes(false))
            else emptyList()
        val outputs = routed.ifEmpty { manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).toList() }
        // A paired SCO device is not a media output when recording through the phone.
        outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
            it.type == AudioDeviceInfo.TYPE_BLE_HEADSET || it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET || it.type == AudioDeviceInfo.TYPE_USB_HEADSET }
            ?: outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
    }.getOrNull()

    private fun start(id: Long?, input: String?, test: Boolean, result: MethodChannel.Result) {
        if (id == null || input !in listOf("auto", "phone", "headset") || !foreground()) {
            return result.success(mapOf("error" to "unavailable"))
        }
        if (!hasPermission()) return result.success(mapOf("error" to "permission"))
        if (speech?.ready(mandarin) != true) return result.success(mapOf("error" to "speech"))
        val device = if (input == "phone") null else headset()
        if (input == "headset" && device == null) return result.success(mapOf("error" to "route"))
        stop(null)
        val current = Session(id, result)
        current.recorder = VoiceRecording(
            manager, activity.assets, device,
            onReady = { actual, output -> main.post {
                if (current === session) ready(current, actual, output, test)
            } },
            onLevel = if (!test) null else { level -> main.post {
                if (current === session && current.start == null && utterance == null) {
                    channel.invokeMethod("level", mapOf("session" to id, "level" to level))
                }
            } },
            onSignal = { ticket, command -> main.post {
                if (current === session && current.start == null && foreground() &&
                    current.recorder.gate.accepts(ticket, SystemClock.elapsedRealtime())
                ) {
                    channel.invokeMethod("signal", mapOf(
                        "session" to id, "id" to ++current.lastSignal, "command" to command,
                    ))
                }
            } },
            onFailure = { error -> main.post { if (current === session) stop(error) } },
        )
        session = current
        worker.execute(current.recorder)
    }

    private fun ready(current: Session, actual: String, headset: AudioDeviceInfo?, test: Boolean) {
        if (!foreground()) return stop("inactive")
        val output = headset ?: mediaOutput() ?: return stop("route")
        current.output = output
        speech?.attributes = attributes(headset != null &&
            (headset.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || headset.type == AudioDeviceInfo.TYPE_BLE_HEADSET))
        manager.registerAudioDeviceCallback(devices, main)
        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
        if (!test && activity.window.attributes.flags and flag == 0) {
            activity.window.addFlags(flag)
            screenFlagAdded = true
        }
        current.start?.success(mapOf("input" to actual))
        current.start = null
    }

    private val devices = object : AudioDeviceCallback() {
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            val output = session?.output ?: return
            if (removedDevices.any { it.id == output.id }) stop("route")
        }
    }

    private fun speak(current: Session?, text: String, result: MethodChannel.Result) {
        if (current == null || current.start != null || !foreground() || utterance != null ||
            text.isBlank() || text.length > 120
        ) return result.success(false)
        if (!requestFocus()) {
            stop("unavailable")
            return result.success(false)
        }
        current.recorder.gate.reset(Long.MAX_VALUE)
        utterance = result
        if (runCatching { speech?.enqueue(mandarin, text) }.getOrNull() != true && utterance === result) {
            utterance = null
            result.success(false)
            stop("speech")
        }
    }

    private fun played() {
        val pending = utterance ?: return
        val current = session ?: return
        releaseFocus()
        val success = speech?.played == true
        // Stay in "speaking" until the microphone can accept a full new wake word.
        main.postDelayed({
            if (current === session && utterance === pending) {
                current.recorder.gate.reset(SystemClock.elapsedRealtime())
                utterance = null
                pending.success(success)
            }
        }, if (success) 400L else 0L)
    }

    private var focus: AudioManager.OnAudioFocusChangeListener? = null

    @Suppress("DEPRECATION")
    private fun requestFocus(): Boolean {
        val stream = if (speech?.attributes?.usage == AudioAttributes.USAGE_VOICE_COMMUNICATION)
            AudioManager.STREAM_VOICE_CALL else AudioManager.STREAM_MUSIC
        val listener = object : AudioManager.OnAudioFocusChangeListener {
            override fun onAudioFocusChange(change: Int) {
                if (focus === this && change < 0) stop("unavailable")
            }
        }
        val granted = runCatching {
            manager.requestAudioFocus(listener, stream, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
        }.getOrNull() == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        if (granted) focus = listener
        return granted
    }

    @Suppress("DEPRECATION")
    private fun releaseFocus() {
        val listener = focus ?: return
        focus = null
        runCatching { manager.abandonAudioFocus(listener) }
    }

    private fun stop(reason: String?) {
        val current = session ?: return
        session = null
        current.recorder.stop()
        if (current.output != null) manager.unregisterAudioDeviceCallback(devices)
        if (screenFlagAdded) activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        screenFlagAdded = false
        if (reason != null && current.start == null && !closed) {
            channel.invokeMethod("interrupted", mapOf("session" to current.id, "error" to reason))
        }
        current.start?.success(mapOf("error" to (reason ?: "inactive")))
        utterance?.success(false)
        utterance = null
        speech?.clear()
        releaseFocus()
    }

    /** Debug-only offline model test. Never delivers signals to any scoring or trial session. */
    private fun recognizeSamples(samples: List<*>?, result: MethodChannel.Result) {
        if (session != null || samples == null || samples.size !in 1..32 ||
            samples.any { it !is ByteArray || it.isEmpty() || it.size % 2 != 0 } ||
            samples.sumOf { (it as ByteArray).size.toLong() } > voiceRate * 2 * 120
        ) {
            return result.error("sample", "Expected up to 120 seconds of mono 16 kHz PCM16.", null)
        }
        worker.execute {
            val output = runCatching {
                VoiceRecognizer(activity.assets).use { recognizer ->
                    samples.map { bytes ->
                        recognizer.reset()
                        val pcm = ByteBuffer.wrap(bytes as ByteArray).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
                        val commands = mutableListOf<String>()
                        repeat((pcm.remaining() + voiceRate + voiceFrame - 1) / voiceFrame) {
                            val block = FloatArray(voiceFrame) { if (pcm.hasRemaining()) pcm.get() / 32768f else 0f }
                            recognizer.accept(block)?.let(commands::add)
                        }
                        commands
                    }
                }
            }
            main.post {
                output.fold(result::success) { result.error("recognizer", it.javaClass.simpleName, null) }
            }
        }
    }

    override fun close() {
        closed = true
        stop(null)
        finishPreparation("unavailable")
        speech?.close()
        speech = null
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    private companion object {
        const val permissionCode = 0x70A
        const val mandarin = "zh-CN"
    }
}
