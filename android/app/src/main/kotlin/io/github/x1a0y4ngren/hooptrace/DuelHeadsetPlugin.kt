package io.github.x1a0y4ngren.hooptrace

import android.content.Intent
import android.content.pm.ApplicationInfo
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.session.MediaController
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.KeyEvent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Foreground-only media-key capture for the optional duel input adapter. */
internal class DuelHeadsetPlugin(
    private val activity: FlutterActivity,
    messenger: BinaryMessenger,
) : AutoCloseable {
    private data class Capture(
        val session: MediaSession,
        val routeId: Int,
        val sharedPair: Boolean,
        val diagnostic: Boolean,
        val previousController: MediaController?,
    )

    private data class Focus(
        val id: Long,
        val kind: Int,
        val listener: AudioManager.OnAudioFocusChangeListener,
        val request: AudioFocusRequest?,
    )

    private data class VerifiedHeadset(val buildFingerprint: String, val routeType: Int, val productName: String)

    private val main = Handler(Looper.getMainLooper())
    private val manager = activity.getSystemService(AudioManager::class.java)
    private val channel = MethodChannel(messenger, "io.github.x1a0y4ngren.hooptrace/duel_headset")
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private val debuggable = activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
    private var resumed = false
    private var duelVisible = false
    private var addedKeepScreenOn = false
    private var watchingDevices = false
    private var closed = false
    private var language = "en-US"
    private var capture: Capture? = null
    private var focus: Focus? = null
    private var nextFocusId = 0L
    private var lastPress: DuelMediaPress? = null
    private var lastRejectedPress: DuelMediaPress? = null
    private var lastRouteId: Int? = null
    private val speech = DuelSpeech(activity, main, attributes, ::headphone, ::publishStatus, ::setPlaying) {
        if (capture == null) releaseFocus()
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> {
                    call.argument<String>("language")?.let { language = speechLocale(it) }
                    speech.prepare()
                    result.success(status())
                }
                "keepScreenOn" -> {
                    keepScreenOn(call.argument<Boolean>("enabled") == true)
                    result.success(null)
                }
                "capture" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    if (enabled) {
                        result.success(startCapture(
                            diagnostic = call.argument<Boolean>("diagnostic") == true,
                            sharedPair = call.argument<Boolean>("sharedPair") == true,
                        ))
                    } else {
                        stopCapture()
                        result.success(null)
                    }
                }
                "sharedVolumeLevel" -> result.success(sharedVolumeLevel())
                "announce" -> {
                    val requestedLocale = call.argument<String>("language") ?: language
                    val side = call.argument<String>("side").orEmpty()
                    val points = call.argument<Int>("points")
                    if (points != null) announce(requestedLocale, side, points)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun onResume() {
        resumed = true
        watchDevices()
        publishStatus()
    }

    fun onPause() {
        resumed = false
        interrupt("background")
        watchDevices()
    }

    fun onWindowFocusChanged(hasFocus: Boolean) {
        if (!hasFocus) interrupt("windowFocus")
        else devicesChanged()
    }

    private fun keepScreenOn(enabled: Boolean) {
        duelVisible = enabled
        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
        if (enabled && activity.window.attributes.flags and flag == 0) {
            activity.window.addFlags(flag)
            addedKeepScreenOn = true
        } else if (!enabled && addedKeepScreenOn) {
            activity.window.clearFlags(flag)
            addedKeepScreenOn = false
        }
        if (!enabled) interrupt(null)
        watchDevices()
    }

    private fun headphone(): AudioDeviceInfo? {
        val devices = if (Build.VERSION.SDK_INT >= 33) {
            manager.getAudioDevicesForAttributes(attributes)
        } else {
            manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).filter(::isBluetoothHeadphone)
        }
        // Requiring exactly one media output also rejects routes mirrored to the speaker.
        return devices.singleOrNull()?.takeIf(::isBluetoothHeadphone)
    }

    private fun isBluetoothHeadphone(device: AudioDeviceInfo): Boolean =
        device.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP || device.type == AudioDeviceInfo.TYPE_BLE_HEADSET

    private fun verified(device: AudioDeviceInfo?, profiles: List<VerifiedHeadset>): Boolean =
        device != null && profiles.any {
            it.buildFingerprint == Build.FINGERPRINT && it.routeType == device.type &&
                it.productName == device.productName.toString()
        }

    private fun status(): Map<String, Boolean> {
        val route = headphone()
        return mapOf(
            "supported" to verified(route, verifiedHeadsets),
            "sharedPairSupported" to verified(route, verifiedSharedPairs),
            "headphone" to (route != null),
            "voiceReady" to speech.ready(language),
            "diagnostics" to debuggable,
        )
    }

    private fun publishStatus() {
        if (!closed && duelVisible) channel.invokeMethod("statusChanged", status())
    }

    private val devices = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = devicesChanged()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = devicesChanged()
    }

    private fun devicesChanged() {
        if (!watchingDevices) return
        val routeId = headphone()?.id
        if (lastRouteId != routeId) interrupt("headphoneRoute")
        lastRouteId = routeId
        publishStatus()
    }

    // Changing the selected output can leave the set of connected devices intact.
    private val checkSharedRoute = object : Runnable {
        override fun run() {
            val scoped = capture?.takeIf { it.sharedPair } ?: return
            val routeId = headphone()?.id
            if (routeId == scoped.routeId) {
                main.postDelayed(this, 1_000)
            } else {
                lastRouteId = routeId
                interrupt("headphoneRoute")
                publishStatus()
            }
        }
    }

    private fun watchDevices() {
        val watch = !closed && resumed && duelVisible
        if (watch == watchingDevices) return
        watchingDevices = watch
        if (watch) {
            lastRouteId = headphone()?.id
            manager.registerAudioDeviceCallback(devices, main)
        } else {
            manager.unregisterAudioDeviceCallback(devices)
            lastRouteId = null
        }
    }

    private fun acceptsInput(): Boolean = !closed && resumed && duelVisible && activity.hasWindowFocus()

    private fun acceptsCaptureInput(scoped: Capture): Boolean =
        acceptsInput() && headphone()?.id == scoped.routeId

    private fun sharedVolumeLevel(): Int? {
        val scoped = capture?.takeIf { it.sharedPair } ?: return null
        if (!acceptsCaptureInput(scoped)) return null
        return manager.getStreamVolume(AudioManager.STREAM_MUSIC)
    }

    private fun consumesVolumeKey(event: KeyEvent, sharedPair: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val device = event.device ?: return false
        return DuelHeadsetPolicy.consumesVolumeKey(event.keyCode, sharedPair, device.isExternal, device.isVirtual)
    }

    private fun startCapture(diagnostic: Boolean, sharedPair: Boolean): Boolean {
        val route = headphone()
        val profiles = if (sharedPair) verifiedSharedPairs else verifiedHeadsets
        if (!acceptsInput() || route == null ||
            !DuelHeadsetPolicy.acceptsCapture(verified(route, profiles), debuggable, diagnostic)
        ) {
            stopCapture()
            return false
        }
        val active = capture
        if (active != null && active.routeId == route.id &&
            active.sharedPair == sharedPair && active.diagnostic == diagnostic
        ) return true
        stopCapture()
        if (!requestFocus(AudioManager.AUDIOFOCUS_GAIN)) return false
        val session = MediaSession(activity, "HoopitoDuel")
        val scoped = Capture(session, route.id, sharedPair, diagnostic, activity.mediaController)
        capture = scoped
        session.setCallback(object : MediaSession.Callback() {
            override fun onMediaButtonEvent(mediaButtonIntent: Intent): Boolean {
                if (capture !== scoped) return false
                val event = if (Build.VERSION.SDK_INT >= 33) {
                    mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    mediaButtonIntent.getParcelableExtra<KeyEvent>(Intent.EXTRA_KEY_EVENT)
                }
                // Bypass default playback translation for captured media keys.
                return event != null && dispatchKeyEvent(event, "MediaSession")
            }

            override fun onPlay() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_PLAY)
            override fun onPause() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_PAUSE)
            override fun onSkipToNext() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_NEXT)
            override fun onSkipToPrevious() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_PREVIOUS)
            override fun onStop() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_STOP)
            override fun onFastForward() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_FAST_FORWARD)
            override fun onRewind() = reportDirectCommand(scoped, KeyEvent.KEYCODE_MEDIA_REWIND)
        }, main)
        setPlaying(false)
        activity.mediaController = session.controller
        session.isActive = true
        if (sharedPair && Build.VERSION.SDK_INT >= 33) main.postDelayed(checkSharedRoute, 1_000)
        return true
    }

    fun dispatchKeyEvent(event: KeyEvent): Boolean = dispatchKeyEvent(event, "Activity")

    private fun dispatchKeyEvent(event: KeyEvent, source: String): Boolean {
        val scoped = capture ?: return false
        val mediaKey = DuelHeadsetPolicy.consumes(event.keyCode)
        val handled = mediaKey || consumesVolumeKey(event, scoped.sharedPair)
        val diagnostic = isSharedDiagnostic(scoped)
        val systemReason = if (diagnostic && !mediaKey) {
            DuelHeadsetPolicy.systemDiagnosticReason(event.keyCode)
        } else null
        if (!handled && systemReason == null) return false
        if (!acceptsCaptureInput(scoped)) {
            if (handled) interrupt("headphoneRoute")
            return false
        }
        val scoringKey = DuelHeadsetPolicy.scoringKey(
            event.keyCode, event.action, event.repeatCount, event.isCanceled || event.isLongPress,
            sharedPair = scoped.sharedPair,
        )
        val press = DuelMediaPress(
            event.keyCode, event.deviceId, event.downTime, event.eventTime, SystemClock.uptimeMillis(),
        )
        val held = mediaKey && (event.isLongPress || event.repeatCount > 0)
        val reason = systemReason ?: if (held) "held" else "filtered"
        val duplicate = press.isDuplicateOf(if (scoringKey == null) lastRejectedPress else lastPress)
        if (diagnostic) {
            logKeyDiagnostic(event, source, scoringKey, press, duplicate, reason, handled)
        }
        if (event.action != KeyEvent.ACTION_DOWN || duplicate) return handled
        if (scoringKey != null) {
            lastPress = press
            channel.invokeMethod("mediaKey", scoringKey)
        } else {
            val gestureKey = if (scoped.sharedPair && held) {
                DuelHeadsetPolicy.heldGestureKey(event.keyCode, event.action, event.repeatCount, event.isLongPress)
            } else null
            if (diagnostic || gestureKey != null) {
                lastRejectedPress = press
                reportUnbindableSignal(event.keyCode, reason, gestureKey)
            }
        }
        return handled
    }

    private fun isSharedDiagnostic(scoped: Capture): Boolean =
        debuggable && scoped.sharedPair && scoped.diagnostic

    private fun logKeyDiagnostic(
        event: KeyEvent,
        source: String,
        scoringKey: Int?,
        press: DuelMediaPress,
        duplicate: Boolean,
        reason: String,
        handled: Boolean,
    ) {
        val down = event.action == KeyEvent.ACTION_DOWN
        val action = when (event.action) {
            KeyEvent.ACTION_DOWN -> "down"
            KeyEvent.ACTION_UP -> "up"
            else -> event.action.toString()
        }
        val classification = when {
            !down -> "ignored"
            duplicate -> "duplicate"
            scoringKey == null -> reason
            else -> "bindable (${KeyEvent.keyCodeToString(scoringKey)})"
        }
        Log.d(
            diagnosticLogTag,
            "source=$source key=${KeyEvent.keyCodeToString(event.keyCode)} " +
                "action=$action repeat=${event.repeatCount} " +
                "long=${event.isLongPress} canceled=${event.isCanceled} " +
                "timed=${press.downTime > 0 || press.eventTime > 0} handled=$handled classification=$classification",
        )
    }

    private fun reportDirectCommand(scoped: Capture, keyCode: Int) {
        if (capture !== scoped || !isSharedDiagnostic(scoped) || !acceptsCaptureInput(scoped)) return
        Log.d(diagnosticLogTag, "source=MediaSession key=${KeyEvent.keyCodeToString(keyCode)} classification=transportCallback")
        reportUnbindableSignal(keyCode, "mediaController")
    }

    private fun reportUnbindableSignal(keyCode: Int, reason: String, gestureKey: Int? = null) {
        channel.invokeMethod("diagnosticSignal", buildMap {
            put("key", keyCode)
            put("bindable", false)
            put("reason", reason)
            if (gestureKey != null) put("gestureKey", gestureKey)
        })
    }

    private fun setPlaying(playing: Boolean) {
        val scoped = capture ?: return
        val state = if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
        var actions = PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_SKIP_TO_NEXT or PlaybackState.ACTION_SKIP_TO_PREVIOUS
        if (scoped.sharedPair) {
            actions = actions or PlaybackState.ACTION_STOP or
                PlaybackState.ACTION_FAST_FORWARD or PlaybackState.ACTION_REWIND
        }
        scoped.session.setPlaybackState(PlaybackState.Builder().setActions(actions).setState(
            state, PlaybackState.PLAYBACK_POSITION_UNKNOWN, if (playing) 1f else 0f,
        ).build())
    }

    private fun stopCapture() {
        val scoped = capture ?: return
        capture = null
        main.removeCallbacks(checkSharedRoute)
        lastPress = null
        lastRejectedPress = null
        if (activity.mediaController?.sessionToken == scoped.session.sessionToken) {
            activity.mediaController = scoped.previousController
        }
        scoped.session.isActive = false
        scoped.session.release()
        speech.clear()
        releaseFocus()
    }

    private fun requestFocus(kind: Int): Boolean {
        if (focus?.kind == kind || focus?.kind == AudioManager.AUDIOFOCUS_GAIN) return true
        releaseFocus()
        val id = nextFocusId++
        val listener = AudioManager.OnAudioFocusChangeListener { change ->
            if (change < 0) main.post { if (focus?.id == id) interrupt("audioFocus") }
        }
        val request = if (Build.VERSION.SDK_INT >= 26) {
            AudioFocusRequest.Builder(kind).setAudioAttributes(attributes).setWillPauseWhenDucked(true)
                .setOnAudioFocusChangeListener(listener, main).build()
        } else null
        val result = if (Build.VERSION.SDK_INT >= 26 && request != null) {
            manager.requestAudioFocus(request)
        } else {
            @Suppress("DEPRECATION")
            manager.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, kind)
        }
        if (result != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return false
        focus = Focus(id, kind, listener, request)
        return true
    }

    private fun releaseFocus() {
        val owned = focus ?: return
        focus = null
        if (Build.VERSION.SDK_INT >= 26 && owned.request != null) {
            manager.abandonAudioFocusRequest(owned.request)
        } else {
            @Suppress("DEPRECATION")
            manager.abandonAudioFocus(owned.listener)
        }
    }

    private fun interrupt(reason: String?) {
        val wasCapturing = capture != null
        stopCapture()
        speech.clear()
        releaseFocus()
        if (!closed && wasCapturing && reason != null) channel.invokeMethod("interrupted", reason)
    }

    private fun speechLocale(requested: String): String = if (
        requested.substringBefore('-').substringBefore('_') == "zh"
    ) "zh-CN" else "en-US"

    private fun announce(requested: String, side: String, points: Int) {
        val locale = speechLocale(requested)
        val phrase = DuelHeadsetPolicy.phrase(locale, side, points) ?: return
        if (!acceptsInput() || headphone() == null || !speech.ready(locale)) return
        if (!requestFocus(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)) return
        if (!speech.enqueue(locale, phrase) && capture == null && !speech.busy) releaseFocus()
    }

    override fun close() {
        closed = true
        keepScreenOn(false)
        speech.close()
        channel.setMethodCallHandler(null)
    }

    private companion object {
        const val diagnosticLogTag = "HoopitoDuelHeadset"

        // Admission requires a documented physical phone, OS build and headset verification.
        val verifiedHeadsets = emptyList<VerifiedHeadset>()

        // Shared pairs need their own physical verification of stable gesture keys and swipe behavior.
        val verifiedSharedPairs = emptyList<VerifiedHeadset>()
    }
}
