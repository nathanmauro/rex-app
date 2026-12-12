package dev.nathan.rex.voice

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import dev.nathan.rex.MainActivity
import dev.nathan.rex.R
import io.livekit.android.AudioOptions
import io.livekit.android.LiveKit
import io.livekit.android.LiveKitOverrides
import io.livekit.android.RoomOptions
import io.livekit.android.events.DisconnectReason
import io.livekit.android.events.RoomEvent
import io.livekit.android.room.Room
import io.livekit.android.room.network.ReconnectContext
import io.livekit.android.room.network.ReconnectPolicy
import io.livekit.android.room.participant.AudioTrackPublishOptions
import io.livekit.android.room.participant.Participant
import io.livekit.android.room.track.LocalAudioTrack
import io.livekit.android.room.track.LocalAudioTrackOptions
import io.livekit.android.room.track.LocalTrackPublication
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.Track
import java.util.concurrent.Executors
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import livekit.org.webrtc.AudioTrackSink
import livekit.org.webrtc.RTCStatsReport

/**
 * ForegroundService hosting Bosun LiveKit v2 (`io.livekit:livekit-android:2.31.0`).
 *
 * Parity with `bosun/android/CallService.kt`:
 * - Typed `microphone|mediaPlayback` with `PARTIAL_WAKE_LOCK` + low-latency `WifiLock`
 * - `START_NOT_STICKY` (Android 14+ blocks background mic restarts)
 * - Single persistent [RexCallAudio] (`AudioSwitchHandler`) across all Room reconnects
 * - Lock-screen notification with explicit `Talk here`, `Mute`, and `Stop` actions
 * - 1 s tick polling `bosun.active` + restoring `MODE_IN_COMMUNICATION`
 * - Fast reconnect policy (0 ms, then 250 ms online / 1 s offline for 60 s)
 * - Per-direction media stall watchdog (8 s initial / 3 s steady / 2 s post-handover)
 * - Explicit republish of muted `mic` track after full SDK reconnect
 * - NEVER auto-claims `bosun.active` with `tap`; `tap` fires ONLY on explicit user press!
 */
class RexVoiceService : Service() {
    data class LiveSnapshot(
        val connected: Boolean = false,
        val connecting: Boolean = false,
        val reconnecting: Boolean = false,
        val helperPresent: Boolean = false,
        val selfIdentity: String = BosunVoiceRules.DEFAULT_DEVICE,
        val activeIdentity: String = "",
        val callState: String = "closed",
        val userMuted: Boolean = false,
        val pushToTalk: Boolean = false,
        val pttHeld: Boolean = false,
        val speakerSilenced: Boolean = false,
        val audioRoute: AudioRouteKind = AudioRouteKind.NONE,
        val availableRoutes: List<AudioRouteKind> = emptyList(),
        val amplitude: Float = 0f,
        val speakingRemote: Boolean = false,
        val networkPath: String = "",
        val reconnectCount: Int = 0,
        val error: String? = null,
    )

    private class MediaWatch {
        var watched = false
        var sinceMs = 0L
        var lastMediaMs = 0L
        var lastValue = -1L
        var hadMedia = false

        fun start(nowMs: Long) {
            watched = true
            sinceMs = nowMs
            lastMediaMs = 0L
            lastValue = -1L
            hadMedia = false
        }

        fun stop() {
            watched = false
            sinceMs = 0L
            lastMediaMs = 0L
            lastValue = -1L
            hadMedia = false
        }

        /** Returns true on the very first advancing sample. */
        fun sample(nowMs: Long, value: Long): Boolean {
            if (!watched) return false
            if (lastValue >= 0L && value > lastValue) {
                lastValue = value
                lastMediaMs = nowMs
                if (!hadMedia) {
                    hadMedia = true
                    return true
                }
                return false
            }
            if (lastValue < 0L) {
                lastValue = value
                if (value > 0L) {
                    lastMediaMs = nowMs
                    hadMedia = true
                    return true
                }
            }
            return false
        }
    }

    private sealed interface RoomEnd {
        data object Cancelled : RoomEnd

        data object Replaced : RoomEnd

        data class Lost(val why: String) : RoomEnd

        data class Stalled(val handover: Boolean) : RoomEnd
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val networkSignal = Channel<Unit>(Channel.CONFLATED)

    private lateinit var audio: RexCallAudio
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    private var callJob: Job? = null
    private var healthyJob: Job? = null
    private var room: Room? = null
    private var micTrack: LocalAudioTrack? = null
    private var voiceTrack: RemoteAudioTrack? = null
    private var roomEnded: CompletableDeferred<RoomEnd>? = null

    private var selfIdentity = BosunVoiceRules.DEFAULT_DEVICE

    // Set by a join that was itself a press to talk (the Quick Settings tile): claim the
    // conversation as soon as the room and Bosun's helper are both there.
    private var talkOnceInRoom = false
    private var activeBeforeHelperLeft: String? = null
    private var startedCallAtMs: Long? = null
    private var retryAttempt = 0
    private var stallStreak = 0
    private var inPhoneCall = false

    @Volatile private var hasNetwork = true
    @Volatile private var lastRemoteLevel = 0f
    @Volatile private var lastRemoteSpeechMs = 0L
    private var defaultNetwork: Network? = null
    private var lastTransportTag: String? = null
    private var netChangedAtMs = 0L
    private val downlink = MediaWatch()
    private val uplink = MediaWatch()

    private val reconnectPolicy =
        object : ReconnectPolicy {
            override fun getNextRetryDelay(context: ReconnectContext): Duration? {
                val ms =
                    BosunVoiceRules.reconnectDelayMs(
                        retry = context.retryCount,
                        elapsedMs = context.elapsedTime.inWholeMilliseconds,
                        networkUp = hasNetwork,
                    )
                return ms?.milliseconds
            }
        }

    private val voiceSink = AudioTrackSink { audioData, bitsPerSample, _, channels, frames, _ ->
        if (bitsPerSample == 16) {
            val level = BosunVoiceRules.normalizedLevel16Bit(audioData, frames * channels)
            lastRemoteLevel = level
            if (level > 0.04f) {
                lastRemoteSpeechMs = SystemClock.elapsedRealtime()
            }
        }
    }

    private val tickRunnable =
        object : Runnable {
            override fun run() {
                onTick()
                mainHandler.postDelayed(this, TICK_MS)
            }
        }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        audio = RexCallAudio(this)
        audio.onChange = { syncAudioToState() }
        audio.wantsFocus = { _snapshot.value.activeIdentity == selfIdentity }
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        val starts = action == ACTION_JOIN

        if (starts && !enterForeground()) {
            _snapshot.update {
                it.copy(
                    connected = false,
                    connecting = false,
                    error = "Android refused microphone foreground service.",
                )
            }
            stopSelf()
            return START_NOT_STICKY
        }

        if (!starts && callJob == null && room == null) {
            stopSelf()
            return START_NOT_STICKY
        }

        when (action) {
            ACTION_JOIN -> {
                selfIdentity =
                    intent.getStringExtra(EXTRA_IDENTITY)?.takeIf { it.isNotBlank() }
                        ?: BosunVoiceRules.DEFAULT_DEVICE
                val ptt = intent.getBooleanExtra(EXTRA_PTT, false)
                talkOnceInRoom = intent.getBooleanExtra(EXTRA_TALK, false)
                beginSession(ptt)
            }

            ACTION_STOP -> stopSession()
            ACTION_TALK_HERE -> talkHere()
            ACTION_TOGGLE_MUTE -> toggleMute()
            ACTION_SET_PTT -> {
                val enabled = intent.getBooleanExtra(EXTRA_PTT, false)
                _snapshot.update { it.copy(pushToTalk = enabled, pttHeld = false) }
                room?.let(::applyActive)
                updateNotification()
            }

            ACTION_SET_PTT_HELD -> {
                val held = intent.getBooleanExtra(EXTRA_PTT_HELD, false)
                _snapshot.update {
                    it.copy(
                        pttHeld = held,
                        // Pressing PTT re-enables speaker after a previous barge-in silence.
                        speakerSilenced = if (held) false else it.speakerSilenced,
                    )
                }
                room?.let(::applyActive)
            }

            ACTION_BARGE_IN -> {
                // Speaker-only mute: never interrupts the running agent!
                _snapshot.update { it.copy(speakerSilenced = !it.speakerSilenced) }
                room?.let(::applyActive)
                updateNotification()
            }

            ACTION_WAKE -> wakeCall()
        }

        return START_NOT_STICKY
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        teardownRoom()
        scope.cancel()
        audio.stop()
        releaseLocks()
        unwatchNetwork()
        _snapshot.value = LiveSnapshot(selfIdentity = selfIdentity)
        super.onDestroy()
    }

    private fun beginSession(pttDefault: Boolean) {
        if (callJob?.isActive == true) {
            return
        }
        retryAttempt = 0
        stallStreak = 0
        startedCallAtMs = null
        _snapshot.update {
            LiveSnapshot(
                connecting = true,
                selfIdentity = selfIdentity,
                pushToTalk = pttDefault,
            )
        }
        audio.start()
        acquireLocks()
        watchNetwork()
        mainHandler.removeCallbacks(tickRunnable)
        mainHandler.postDelayed(tickRunnable, TICK_MS)
        updateNotification()

        callJob = scope.launch { runOuterCallLoop() }
    }

    private fun stopSession() {
        talkOnceInRoom = false
        mainHandler.removeCallbacks(tickRunnable)
        callJob?.cancel()
        callJob = null
        roomEnded?.complete(RoomEnd.Cancelled)
        teardownRoom()
        audio.stop()
        releaseLocks()
        unwatchNetwork()
        _snapshot.value = LiveSnapshot(selfIdentity = selfIdentity)
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private suspend fun runOuterCallLoop() {
        while (scope.isActive) {
            val fetcher = tokenProvider
            if (fetcher == null) {
                _snapshot.update {
                    it.copy(
                        connecting = false,
                        connected = false,
                        error = "No active transport available for Bosun token.",
                    )
                }
                return
            }

            _snapshot.update {
                it.copy(
                    connecting = retryAttempt == 0,
                    reconnecting = retryAttempt > 0,
                    error = null,
                )
            }
            updateNotification()

            val creds = runCatching { fetcher(selfIdentity) }.getOrNull()
            if (creds == null || creds.first.isBlank() || creds.second.isBlank()) {
                val waitMs = BosunVoiceRules.outerRetryDelayMs(retryAttempt++)
                _snapshot.update {
                    it.copy(
                        connecting = false,
                        connected = false,
                        reconnecting = true,
                        error = "Token fetch failed — retrying…",
                    )
                }
                waitForRetryOrNetwork(waitMs)
                continue
            }

            val end = runSingleRoom(creds.first, creds.second)
            when (end) {
                RoomEnd.Cancelled -> return
                RoomEnd.Replaced -> {
                    _snapshot.update {
                        it.copy(
                            connected = false,
                            connecting = false,
                            reconnecting = false,
                            error =
                                "Disconnected: duplicate identity '$selfIdentity'. " +
                                    "Set a test-* ID in Settings for parallel devices.",
                        )
                    }
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                    return
                }

                is RoomEnd.Stalled -> {
                    val waitMs =
                        if (end.handover) {
                            0L
                        } else {
                            BosunVoiceRules.stallBackoffMs(stallStreak++)
                        }
                    _snapshot.update {
                        it.copy(
                            connected = false,
                            reconnecting = true,
                            reconnectCount = it.reconnectCount + 1,
                        )
                    }
                    if (waitMs > 0L) waitForRetryOrNetwork(waitMs)
                }

                is RoomEnd.Lost -> {
                    val waitMs = BosunVoiceRules.outerRetryDelayMs(retryAttempt++)
                    _snapshot.update {
                        it.copy(
                            connected = false,
                            connecting = false,
                            reconnecting = true,
                            error = end.why,
                        )
                    }
                    waitForRetryOrNetwork(waitMs)
                }
            }
        }
    }

    private suspend fun waitForRetryOrNetwork(waitMs: Long) {
        if (waitMs <= 0L) return
        val start = SystemClock.elapsedRealtime()
        while (scope.isActive && SystemClock.elapsedRealtime() - start < waitMs) {
            if (networkSignal.tryReceive().isSuccess && hasNetwork) {
                return
            }
            delay(150L)
        }
    }

    private suspend fun runSingleRoom(url: String, token: String): RoomEnd {
        val current =
            LiveKit.create(
                appContext = applicationContext,
                options = RoomOptions(reconnectPolicy = reconnectPolicy),
                overrides =
                    LiveKitOverrides(audioOptions = AudioOptions(audioHandler = audio.roomHandler)),
            )
        val ended = CompletableDeferred<RoomEnd>()
        room = current
        roomEnded = ended
        audio.roomLive = true

        val collector = scope.launch {
            current.events.events.collect { event ->
                onRoomEvent(current, event, ended)
            }
        }

        try {
            current.connect(url, token)
        } catch (ce: CancellationException) {
            collector.cancel()
            teardownRoom(current)
            throw ce
        } catch (t: Throwable) {
            collector.cancel()
            teardownRoom(current)
            return RoomEnd.Lost(t.message ?: "connect failed")
        }

        return try {
            onRoomConnected(current)
            ended.await()
        } finally {
            collector.cancel()
            healthyJob?.cancel()
            teardownRoom(current)
        }
    }

    private suspend fun onRoomConnected(current: Room) {
        _snapshot.update {
            it.copy(
                connected = true,
                connecting = false,
                reconnecting = false,
                error = null,
            )
        }
        updateNotification()

        healthyJob?.cancel()
        healthyJob = scope.launch {
            delay(BosunVoiceRules.HEALTHY_AFTER_MS)
            markHealthy(current)
        }

        readHelper(current)
        publishMic(current)
        if (current !== room) return
        // Contract: send `join` on connect/reconnect (wins ONLY if bosun.active is "" or self).
        sendClaimWithRetry(current, BosunVoiceRules.REASON_JOIN)
    }

    private suspend fun publishMic(current: Room) {
        if (
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
                PackageManager.PERMISSION_GRANTED
        ) {
            _snapshot.update { it.copy(error = "Microphone permission not granted.") }
            return
        }
        val track =
            current.localParticipant.createAudioTrack(
                BosunVoiceRules.TRACK_MIC,
                LocalAudioTrackOptions(),
            )
        micTrack = track
        current.localParticipant.publishAudioTrack(
            track,
            AudioTrackPublishOptions(
                name = BosunVoiceRules.TRACK_MIC,
                dtx = true,
                source = Track.Source.MICROPHONE,
            ),
        )
        applyActive(current)
    }

    private fun micPublication(current: Room): LocalTrackPublication? =
        current.localParticipant.trackPublications.values
            .filterIsInstance<LocalTrackPublication>()
            .firstOrNull { it.name == BosunVoiceRules.TRACK_MIC }

    /**
     * LiveKit Android skips republishing muted local audio tracks after full reconnect, so we check
     * after settle delay and republish explicitly.
     */
    private suspend fun ensureMicPublished(current: Room) {
        delay(BosunVoiceRules.REPUBLISH_SETTLE_MS)
        val track = micTrack ?: return
        if (current !== room || micPublication(current) != null) {
            applyActive(current)
            return
        }
        current.localParticipant.publishAudioTrack(
            track,
            AudioTrackPublishOptions(
                name = BosunVoiceRules.TRACK_MIC,
                dtx = true,
                source = Track.Source.MICROPHONE,
            ),
        )
        applyActive(current)
    }

    private fun onRoomEvent(current: Room, event: RoomEvent, ended: CompletableDeferred<RoomEnd>) {
        if (current !== room) return
        when (event) {
            is RoomEvent.Connected -> readHelper(current)
            is RoomEvent.Reconnecting -> {
                _snapshot.update { it.copy(reconnecting = true, connected = false) }
                updateNotification()
            }

            is RoomEvent.Reconnected -> {
                _snapshot.update {
                    it.copy(
                        reconnecting = false,
                        connected = true,
                        reconnectCount = it.reconnectCount + 1,
                    )
                }
                readHelper(current)
                scope.launch {
                    sendClaimWithRetry(current, BosunVoiceRules.REASON_JOIN)
                    ensureMicPublished(current)
                }
                updateNotification()
            }

            is RoomEvent.Disconnected -> {
                val end =
                    if (event.reason == DisconnectReason.DUPLICATE_IDENTITY) {
                        RoomEnd.Replaced
                    } else {
                        RoomEnd.Lost(event.reason.name)
                    }
                ended.complete(end)
            }

            is RoomEvent.ParticipantConnected -> {
                if (isHelper(event.participant)) {
                    val before = activeBeforeHelperLeft ?: _snapshot.value.activeIdentity
                    activeBeforeHelperLeft = null
                    val ago = startedCallAtMs?.let { SystemClock.elapsedRealtime() - it }
                    startedCallAtMs = null
                    val decision = BosunVoiceRules.helperJoinClaim(selfIdentity, before, ago)
                    readHelper(current)
                    scope.launch {
                        if (decision.delayMs > 0L) delay(decision.delayMs)
                        if (current === room) {
                            sendClaimWithRetry(current, decision.reason)
                        }
                    }
                }
            }

            is RoomEvent.ParticipantDisconnected -> {
                if (isHelper(event.participant)) {
                    activeBeforeHelperLeft = _snapshot.value.activeIdentity
                    dropVoice()
                    _snapshot.update {
                        it.copy(helperPresent = false, activeIdentity = "", callState = "closed")
                    }
                    applyActive(current)
                    updateNotification()
                }
            }

            is RoomEvent.ParticipantAttributesChanged -> {
                if (isHelper(event.participant)) {
                    updateHelperAttributes(current, event.participant.attributes)
                }
            }

            is RoomEvent.TrackSubscribed -> {
                val remote = event.track as? RemoteAudioTrack ?: return
                if (
                    event.publication.name == BosunVoiceRules.TRACK_VOICE ||
                        isHelper(event.participant)
                ) {
                    dropVoice()
                    voiceTrack = remote
                    remote.addSink(voiceSink)
                    downlink.start(SystemClock.elapsedRealtime())
                    applyActive(current)
                }
            }

            is RoomEvent.TrackUnsubscribed -> {
                if (event.track === voiceTrack) {
                    dropVoice()
                    applyActive(current)
                }
            }

            is RoomEvent.TrackPublished -> {
                if (event.participant === current.localParticipant) {
                    applyActive(current)
                }
            }

            else -> Unit
        }
    }

    private fun helperId(): Participant.Identity =
        Participant.Identity(BosunVoiceRules.HELPER_IDENTITY)

    private fun isHelper(participant: Participant): Boolean = participant.identity == helperId()

    private fun readHelper(current: Room) {
        val helper = current.remoteParticipants[helperId()]
        if (helper == null) {
            if (_snapshot.value.helperPresent) {
                activeBeforeHelperLeft = _snapshot.value.activeIdentity
            }
            _snapshot.update { it.copy(helperPresent = false, activeIdentity = "") }
            applyActive(current)
            return
        }
        _snapshot.update { it.copy(helperPresent = true) }
        updateHelperAttributes(current, helper.attributes)

        if (talkOnceInRoom && current.state == Room.State.CONNECTED) {
            talkOnceInRoom = false
            talkHere()
        }
    }

    private fun updateHelperAttributes(current: Room, attrs: Map<String, String>) {
        val active = attrs[BosunVoiceRules.ATTR_ACTIVE].orEmpty()
        val call = attrs[BosunVoiceRules.ATTR_CALL].orEmpty().ifBlank { "live" }
        _snapshot.update {
            it.copy(
                helperPresent = true,
                activeIdentity = active,
                callState = call,
            )
        }
        applyActive(current)
        updateNotification()
    }

    private fun applyActive(current: Room) {
        if (current !== room) return
        val s = _snapshot.value
        val live =
            BosunVoiceRules.micLive(
                selfIdentity = selfIdentity,
                active = s.activeIdentity,
                userMuted = s.userMuted,
                pushToTalk = s.pushToTalk,
                pttHeld = s.pttHeld,
            )
        val pub = micPublication(current)
        if (current.state != Room.State.RECONNECTING) {
            pub?.let { if (it.muted == live) it.muted = !live }
        }
        if (!live) {
            uplink.stop()
        } else if (!uplink.watched && pub != null) {
            uplink.start(SystemClock.elapsedRealtime())
        }

        val vol =
            BosunVoiceRules.volumeFor(
                selfIdentity = selfIdentity,
                active = s.activeIdentity,
                speakerSilenced = s.speakerSilenced,
                inPhoneCall = inPhoneCall,
            )
        voiceTrack?.setVolume(vol)
    }

    /** Explicit user "Talk here" action — the ONLY path sending `reason: "tap"`. */
    private fun talkHere() {
        val current = room
        _snapshot.update { it.copy(speakerSilenced = false) }
        if (current == null || current.state != Room.State.CONNECTED) {
            return
        }
        startedCallAtMs = SystemClock.elapsedRealtime()
        scope.launch {
            if (_snapshot.value.callState == BosunVoiceRules.CALL_ASLEEP) {
                callHelper(current, BosunVoiceRules.RPC_WAKE, "{}")
            }
            callHelper(
                current,
                BosunVoiceRules.RPC_CLAIM,
                BosunVoiceRules.claimPayload(BosunVoiceRules.REASON_TAP),
            )
            readHelper(current)
        }
    }

    private fun wakeCall() {
        val current = room ?: return
        scope.launch {
            callHelper(current, BosunVoiceRules.RPC_WAKE, "{}")
            readHelper(current)
        }
    }

    private fun toggleMute() {
        _snapshot.update { it.copy(userMuted = !it.userMuted) }
        room?.let(::applyActive)
        updateNotification()
    }

    private fun sendClaimWithRetry(current: Room, reason: String) {
        scope.launch {
            val reply =
                callHelper(current, BosunVoiceRules.RPC_CLAIM, BosunVoiceRules.claimPayload(reason))
            readHelper(current)
            if (reply != null || reason != BosunVoiceRules.REASON_JOIN) {
                return@launch
            }
            for (waitMs in BosunVoiceRules.CLAIM_RETRY_MS) {
                delay(waitMs)
                if (current !== room || _snapshot.value.activeIdentity.isNotEmpty()) {
                    return@launch
                }
                if (
                    callHelper(
                        current,
                        BosunVoiceRules.RPC_CLAIM,
                        BosunVoiceRules.claimPayload(reason),
                    ) != null
                ) {
                    readHelper(current)
                    return@launch
                }
            }
        }
    }

    private suspend fun callHelper(current: Room, method: String, payload: String): String? {
        repeat(20) {
            if (current !== room) return null
            if (current.state == Room.State.CONNECTED) return@repeat
            delay(100L)
        }
        if (current.state != Room.State.CONNECTED) return null
        val helper = helperId()
        if (current.remoteParticipants[helper] == null) return null
        return runCatching {
            current.localParticipant.performRpc(
                destinationIdentity = helper,
                method = method,
                payload = payload,
                responseTimeout = BosunVoiceRules.RPC_TIMEOUT_MS.milliseconds,
            )
        }
            .getOrNull()
    }

    private fun markHealthy(current: Room) {
        if (current !== room) return
        retryAttempt = 0
        stallStreak = 0
    }

    private fun onTick() {
        audio.tick()
        val now = SystemClock.elapsedRealtime()
        val speakingRemote = now - lastRemoteSpeechMs < 700L && !_snapshot.value.speakerSilenced
        _snapshot.update {
            it.copy(
                amplitude = if (speakingRemote) lastRemoteLevel else 0f,
                speakingRemote = speakingRemote,
            )
        }

        val current = room ?: return
        val phoneCall = audio.inPhoneCall()
        if (phoneCall != inPhoneCall) {
            inPhoneCall = phoneCall
            applyActive(current)
        }

        // Poll attributes every 1 s because LiveKit Android can drop early attribute diffs.
        if (current.state == Room.State.CONNECTED) {
            readHelper(current)
        }

        sampleMediaStats(current)
        mainHandler.postDelayed({ evaluateWatchdog(current) }, WATCH_EVAL_DELAY_MS)
    }

    private fun sampleMediaStats(current: Room) {
        if (current.state == Room.State.DISCONNECTED) return
        current.getSubscriberRTCStats { report ->
            val packets = inboundAudioPackets(report)
            mainHandler.post {
                if (current === room && downlink.sample(SystemClock.elapsedRealtime(), packets)) {
                    if (!uplink.watched || uplink.hadMedia) {
                        markHealthy(current)
                    }
                }
            }
        }
        current.getPublisherRTCStats { report ->
            val bytes = transportBytesReceived(report)
            mainHandler.post {
                if (current === room && uplink.sample(SystemClock.elapsedRealtime(), bytes)) {
                    if (downlink.hadMedia) {
                        markHealthy(current)
                    }
                }
            }
        }
    }

    private fun evaluateWatchdog(current: Room) {
        if (current !== room || roomEnded?.isCompleted != false) return
        if (current.state == Room.State.DISCONNECTED) return
        val now = SystemClock.elapsedRealtime()
        if (current.state == Room.State.RECONNECTING) {
            if (downlink.watched) downlink.start(now)
            if (uplink.watched) uplink.start(now)
            return
        }
        val downStalled =
            BosunVoiceRules.stalled(
                now,
                downlink.sinceMs,
                downlink.lastMediaMs,
                netChangedAtMs,
                hasNetwork,
            )
        val upStalled =
            BosunVoiceRules.stalled(
                now,
                uplink.sinceMs,
                uplink.lastMediaMs,
                netChangedAtMs,
                hasNetwork,
            )
        if (downStalled || upStalled) {
            downlink.stop()
            uplink.stop()
            roomEnded?.complete(RoomEnd.Stalled(handover = false))
        }
    }

    private fun inboundAudioPackets(report: RTCStatsReport): Long {
        var packets = 0L
        for (stat in report.statsMap.values) {
            if (stat.type == "inbound-rtp" && stat.members["kind"] == "audio") {
                packets += (stat.members["packetsReceived"] as? Number)?.toLong() ?: 0L
            }
        }
        return packets
    }

    private fun transportBytesReceived(report: RTCStatsReport): Long {
        var bytes = 0L
        for (stat in report.statsMap.values) {
            if (stat.type == "transport") {
                bytes += (stat.members["bytesReceived"] as? Number)?.toLong() ?: 0L
            }
        }
        return bytes
    }

    private fun dropVoice() {
        voiceTrack?.removeSink(voiceSink)
        voiceTrack = null
        downlink.stop()
        lastRemoteLevel = 0f
    }

    private fun teardownRoom(target: Room? = room) {
        if (target != null && target !== room) {
            target.disconnect()
            releaseRoomAsync(target)
            return
        }
        audio.roomLive = false
        dropVoice()
        uplink.stop()
        micTrack = null
        roomEnded = null
        val current = room ?: return
        room = null
        current.disconnect()
        releaseRoomAsync(current)
    }

    private fun syncAudioToState() {
        _snapshot.update {
            it.copy(audioRoute = audio.selectedRoute, availableRoutes = audio.availableRoutes)
        }
    }

    private fun acquireLocks() {
        if (wakeLock == null) {
            val pm = getSystemService(PowerManager::class.java)
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "rex:voice")
            wakeLock?.acquire(4 * 60 * 60 * 1_000L)
        }
        if (wifiLock == null) {
            val wm = getSystemService(WifiManager::class.java)
            val mode =
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION") WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
            wifiLock = wm.createWifiLock(mode, "rex:voice")
            wifiLock?.acquire()
        }
    }

    private fun releaseLocks() {
        wakeLock?.takeIf { it.isHeld }?.release()
        wakeLock = null
        wifiLock?.takeIf { it.isHeld }?.release()
        wifiLock = null
    }

    private fun watchNetwork() {
        if (networkCallback != null) return
        val cm = getSystemService(ConnectivityManager::class.java)
        val cb =
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    val had = hasNetwork
                    hasNetwork = true
                    if (defaultNetwork != null && defaultNetwork != network && had) {
                        netChangedAtMs = SystemClock.elapsedRealtime()
                    }
                    defaultNetwork = network
                    networkSignal.trySend(Unit)
                }

                override fun onLost(network: Network) {
                    hasNetwork = false
                    _snapshot.update { it.copy(networkPath = "Offline") }
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    caps: NetworkCapabilities,
                ) {
                    val tag = buildList {
                        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) add("Tailscale")
                        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) add("Wi-Fi")
                        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) add("Cell")
                    }
                        .joinToString(" · ")
                        .ifBlank { "Online" }
                    if (lastTransportTag != null && lastTransportTag != tag) {
                        netChangedAtMs = SystemClock.elapsedRealtime()
                    }
                    lastTransportTag = tag
                    _snapshot.update { it.copy(networkPath = tag) }
                }
            }
        runCatching { cm.registerDefaultNetworkCallback(cb, mainHandler) }
        networkCallback = cb
    }

    private fun unwatchNetwork() {
        val cb = networkCallback ?: return
        networkCallback = null
        runCatching {
            getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(cb)
        }
    }

    private fun enterForeground(): Boolean {
        val hasMic =
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
                PackageManager.PERMISSION_GRANTED
        val types =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                if (hasMic) {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                } else {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                }
            } else {
                0
            }
        return runCatching {
                val notif = buildNotification()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(NOTIF_ID, notif, types)
                } else {
                    startForeground(NOTIF_ID, notif)
                }
                true
            }
            .getOrDefault(false)
    }

    private fun createNotificationChannel() {
        val nm = getSystemService(NotificationManager::class.java)
        val channel =
            NotificationChannel(
                    CHANNEL_ID,
                    getString(R.string.voice_channel_name),
                    NotificationManager.IMPORTANCE_LOW,
                )
                .apply {
                    description = getString(R.string.voice_channel_desc)
                    setShowBadge(false)
                }
        nm.createNotificationChannel(channel)
    }

    private fun updateNotification() {
        runCatching {
            getSystemService(NotificationManager::class.java).notify(NOTIF_ID, buildNotification())
        }
    }

    private fun buildNotification(): Notification {
        val s = _snapshot.value
        val openIntent =
            PendingIntent.getActivity(
                this,
                0,
                Intent(this, MainActivity::class.java).apply {
                    putExtra("rex_voice_sheet", "open")
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val statusText =
            when {
                s.reconnecting -> "Reconnecting to Bosun…"
                s.connecting -> "Connecting to Bosun…"
                s.activeIdentity == selfIdentity && s.userMuted -> "Active here · Muted"
                s.activeIdentity == selfIdentity -> "Live · ${s.audioRoute.label}"
                s.activeIdentity.isNotBlank() -> "Active on ${s.activeIdentity}"
                else -> "Standby in room"
            }

        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_rex_voice)
            .setContentTitle("Rex Voice")
            .setContentText(statusText)
            .setOngoing(true)
            .setContentIntent(openIntent)
            .addAction(
                Notification.Action.Builder(
                        null,
                        "Talk",
                        serviceActionIntent(1, ACTION_TALK_HERE),
                    )
                    .build(),
            )
            .addAction(
                Notification.Action.Builder(
                        null,
                        if (s.userMuted) "Unmute" else "Mute",
                        serviceActionIntent(2, ACTION_TOGGLE_MUTE),
                    )
                    .build(),
            )
            .addAction(
                Notification.Action.Builder(
                        null,
                        "Stop",
                        serviceActionIntent(3, ACTION_STOP),
                    )
                    .build(),
            )
            .build()
    }

    private fun serviceActionIntent(requestCode: Int, action: String): PendingIntent =
        PendingIntent.getService(
            this,
            requestCode,
            Intent(this, RexVoiceService::class.java).setAction(action),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

    companion object {
        const val ACTION_JOIN = "dev.nathan.rex.voice.JOIN"
        const val ACTION_STOP = "dev.nathan.rex.voice.STOP"
        const val ACTION_TALK_HERE = "dev.nathan.rex.voice.TALK_HERE"
        const val ACTION_TOGGLE_MUTE = "dev.nathan.rex.voice.TOGGLE_MUTE"
        const val ACTION_SET_PTT = "dev.nathan.rex.voice.SET_PTT"
        const val ACTION_SET_PTT_HELD = "dev.nathan.rex.voice.SET_PTT_HELD"
        const val ACTION_BARGE_IN = "dev.nathan.rex.voice.BARGE_IN"
        const val ACTION_WAKE = "dev.nathan.rex.voice.WAKE"

        const val EXTRA_IDENTITY = "identity"
        const val EXTRA_PTT = "ptt"
        const val EXTRA_TALK = "talk"
        const val EXTRA_PTT_HELD = "ptt_held"

        private const val CHANNEL_ID = "rex_voice_channel"
        private const val NOTIF_ID = 7496
        private const val TICK_MS = 1_000L
        private const val WATCH_EVAL_DELAY_MS = 250L

        private val reaperExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "rex-room-reaper").apply { isDaemon = true }
        }

        private fun releaseRoomAsync(target: Room) {
            reaperExecutor.execute { runCatching { target.release() } }
        }

        @Volatile var tokenProvider: (suspend (String) -> Pair<String, String>?)? = null

        private val _snapshot = MutableStateFlow(LiveSnapshot())
        val snapshot: StateFlow<LiveSnapshot> = _snapshot.asStateFlow()

        fun dispatch(context: Context, action: String, extras: Intent.() -> Unit = {}) {
            val intent =
                Intent(context, RexVoiceService::class.java).setAction(action).apply(extras)
            if (action == ACTION_JOIN) {
                context.startForegroundService(intent)
            } else {
                runCatching { context.startService(intent) }
            }
        }
    }
}
