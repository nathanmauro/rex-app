package dev.nathan.rex.voice

import android.content.Context
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.twilio.audioswitch.AudioDevice
import io.livekit.android.audio.AudioHandler
import io.livekit.android.audio.AudioSwitchHandler
import java.util.concurrent.Executor

/**
 * Single persistent [AudioSwitchHandler] owned by [RexVoiceService] across all LiveKit [Room]
 * reconnects (parity with `bosun/android/CallAudio.kt`).
 *
 * Passing [roomHandler] (a no-op) to each [Room] guarantees reconnect retries never drop Bluetooth
 * SCO, audio focus, or `MODE_IN_COMMUNICATION`. Main thread only.
 */
class RexCallAudio(private val context: Context) {
    /** Handed to every Room so Room teardown never stops the persistent call audio session. */
    val roomHandler: AudioHandler =
        object : AudioHandler {
            override fun start() = Unit

            override fun stop() = Unit
        }

    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val mainHandler = Handler(Looper.getMainLooper())

    private var switchHandler: AudioSwitchHandler? = null
    private var focusLost = false
    private var focusLostForGood = false
    private var retaking = false
    private var modeListener: AudioManager.OnModeChangedListener? = null

    var running: Boolean = false
        private set

    var roomLive: Boolean = false
        set(value) {
            field = value
            if (value) {
                restoreMode()
            }
        }

    var selectedRoute: AudioRouteKind = AudioRouteKind.NONE
        private set

    var availableRoutes: List<AudioRouteKind> = emptyList()
        private set

    /** Only retake permanent audio focus when this phone is actually the active talker. */
    var wantsFocus: () -> Boolean = { false }

    var onChange: (() -> Unit)? = null

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                focusLost = true
                focusLostForGood = change == AudioManager.AUDIOFOCUS_LOSS
            }

            AudioManager.AUDIOFOCUS_GAIN -> {
                val wasLost = focusLost
                focusLost = false
                focusLostForGood = false
                if (wasLost) {
                    restoreMode()
                }
            }
        }
        onChange?.invoke()
    }

    private val routeListener: (List<AudioDevice>, AudioDevice?) -> Unit = { devices, selected ->
        val nextSelected = selected?.let(::toRouteKind) ?: AudioRouteKind.NONE
        val nextAvailable = devices.map(::toRouteKind).distinct()
        if (nextSelected != selectedRoute || nextAvailable != availableRoutes) {
            selectedRoute = nextSelected
            availableRoutes = nextAvailable
            onChange?.invoke()
        }
    }

    fun start() {
        if (running) return
        val handler = AudioSwitchHandler(context)
        handler.audioMode = AudioManager.MODE_IN_COMMUNICATION
        handler.audioStreamType = AudioManager.STREAM_VOICE_CALL
        handler.preferredDeviceList =
            listOf(
                AudioDevice.BluetoothHeadset::class.java,
                AudioDevice.WiredHeadset::class.java,
                AudioDevice.Speakerphone::class.java,
                AudioDevice.Earpiece::class.java,
            )
        handler.registerOnAudioFocusChangeListener(focusListener)
        handler.registerAudioDeviceChangeListener(routeListener)
        handler.start()

        switchHandler = handler
        focusLost = false
        focusLostForGood = false
        running = true
        watchMode()
        onChange?.invoke()
    }

    fun stop() {
        val handler = switchHandler ?: return
        switchHandler = null
        running = false
        roomLive = false
        selectedRoute = AudioRouteKind.NONE
        availableRoutes = emptyList()
        unwatchMode()

        handler.unregisterOnAudioFocusChangeListener(focusListener)
        handler.unregisterAudioDeviceChangeListener(routeListener)
        handler.stop()
        runCatching { audioManager.mode = AudioManager.MODE_NORMAL }
        onChange?.invoke()
    }

    /**
     * Called every 1 s while connected to keep MODE_IN_COMMUNICATION alive after Android ~6 s idle
     * drop.
     */
    fun tick() {
        val handler = switchHandler ?: return
        if (inPhoneCall()) return
        if (focusLostForGood) {
            if (wantsFocus() && !retaking) {
                retakeFocus(handler)
            }
            return
        }
        restoreMode()
    }

    fun inPhoneCall(): Boolean {
        val mode = audioManager.mode
        return mode == AudioManager.MODE_IN_CALL ||
            mode == AudioManager.MODE_RINGTONE ||
            mode == MODE_CALL_SCREENING ||
            mode == MODE_CALL_REDIRECT
    }

    private fun retakeFocus(handler: AudioSwitchHandler) {
        retaking = true
        handler.stop()
        // AudioSwitchHandler.stop() executes async; wait 300 ms before restarting.
        mainHandler.postDelayed(
            {
                retaking = false
                if (switchHandler !== handler || !running) return@postDelayed
                focusLost = false
                focusLostForGood = false
                handler.start()
                restoreMode()
                onChange?.invoke()
            },
            RESTART_GAP_MS,
        )
    }

    private fun restoreMode() {
        if (!running || !roomLive || inPhoneCall()) return
        if (audioManager.mode != AudioManager.MODE_IN_COMMUNICATION) {
            runCatching { audioManager.mode = AudioManager.MODE_IN_COMMUNICATION }
        }
    }

    private fun watchMode() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        val listener = AudioManager.OnModeChangedListener { onChange?.invoke() }
        val mainExecutor = Executor { cmd -> mainHandler.post(cmd) }
        audioManager.addOnModeChangedListener(mainExecutor, listener)
        modeListener = listener
    }

    private fun unwatchMode() {
        val listener = modeListener ?: return
        modeListener = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audioManager.removeOnModeChangedListener(listener)
        }
    }

    private fun toRouteKind(device: AudioDevice): AudioRouteKind =
        when (device) {
            is AudioDevice.BluetoothHeadset -> AudioRouteKind.BLUETOOTH
            is AudioDevice.WiredHeadset -> AudioRouteKind.WIRED
            is AudioDevice.Speakerphone -> AudioRouteKind.SPEAKER
            is AudioDevice.Earpiece -> AudioRouteKind.EARPIECE
        }

    private companion object {
        const val MODE_CALL_SCREENING = 4
        const val MODE_CALL_REDIRECT = 5
        const val RESTART_GAP_MS = 300L
    }
}
