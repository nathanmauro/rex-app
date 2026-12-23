package dev.nathan.rex.watch

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.SystemClock
import android.util.Log
import dev.nathan.rex.MainActivity
import dev.nathan.rex.R
import dev.nathan.rex.data.RexPreferences
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.transport.BridgeTransport
import dev.nathan.rex.transport.ConnectionStatus
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

/** Whether Rex's own screen is up. The watch stays quiet about prompts the app is showing. */
object RexOnScreen {
    private val _visible = MutableStateFlow(false)
    val visible: StateFlow<Boolean> = _visible

    fun set(visible: Boolean) {
        _visible.value = visible
    }
}

/**
 * Holds a bridge socket with Rex closed and puts every waiting prompt in a notification that can
 * answer it: option buttons, a confirm step for the widening ones, and an inline reply.
 *
 * Nathan, 2026-12-11: "make the boatswain actions actionable from a widget or something". The view
 * model owns the app's transport and dies with the activity, so this keeps its own, built from the
 * saved bridge URL. Bridge mode only: Direct Rex has no server prompts.
 */
class PromptWatchService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val board = PromptWatchBoard()

    // Taps that arrived before the first snapshot, e.g. on a notification from a dead process.
    private val earlyTaps = ArrayList<Intent>()

    private var transport: BridgeTransport? = null
    private var transportUrl: String? = null
    private var transportJobs: List<Job> = emptyList()
    private var connection = ConnectionStatus()
    private var status: WatchStatus? = null
    private var liveChip = true
    private var doneRefresh: Job? = null
    private var cardlessRefresh: Job? = null
    private var sweptLeftovers = false
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createChannels()
        watchNetwork()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Every start comes through startForegroundService, which demands this within seconds.
        if (!enterForeground()) {
            stopSelf()
            return START_NOT_STICKY
        }

        val prefs = RexPreferences(this)

        if (intent?.action == ACTION_TURN_OFF) {
            prefs.promptWatchEnabled = false
        }

        if (!shouldRun(this, prefs)) {
            shutDown()
            return START_NOT_STICKY
        }

        liveChip = prefs.liveChipEnabled
        updateStatus()

        connectTo(prefs.bridgeUrl)

        if (intent != null && intent.action in TAP_ACTIONS) {
            onTap(intent)
        }

        return START_STICKY
    }

    override fun onDestroy() {
        unwatchNetwork()
        closeTransport()
        notifications().cancelAllPrompts()
        scope.cancel()
        super.onDestroy()
    }

    private fun shutDown() {
        closeTransport()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    // Bridge socket.

    private fun connectTo(url: String) {
        val live = transport

        if (live != null && url == transportUrl) {
            // Same bridge: nudge a socket that may have died while the phone slept.
            live.onAppForeground()
            return
        }

        closeTransport()

        val next = BridgeTransport(rawBaseUrl = url)

        transport = next
        transportUrl = url

        transportJobs =
            listOf(
                scope.launch {
                    next.events.collect { event ->
                        if (board.apply(event)) {
                            render()
                            drainEarlyTaps()
                        }
                    }
                },
                scope.launch {
                    next.connectionStatus.collect { status ->
                        connection = status
                        updateStatus()
                    }
                },
            )

        next.start()
    }

    private fun closeTransport() {
        transportJobs.forEach { it.cancel() }
        transportJobs = emptyList()
        transport?.stop()
        transport = null
        transportUrl = null
    }

    private fun watchNetwork() {
        val cb =
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    scope.launch { transport?.onAppForeground() }
                }
            }

        runCatching {
            getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(cb)
            networkCallback = cb
        }
    }

    private fun unwatchNetwork() {
        val cb = networkCallback ?: return

        networkCallback = null
        runCatching {
            getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(cb)
        }
    }

    // Taps.

    private fun onTap(intent: Intent) {
        val data = intent.data ?: return
        val blockId = data.getQueryParameter(PARAM_BLOCK) ?: return
        val promptKey = data.getQueryParameter(PARAM_KEY) ?: return
        val optionId = data.getQueryParameter(PARAM_OPTION).orEmpty()

        if (!board.hasRoster) {
            earlyTaps += intent
            return
        }

        val tap =
            when (intent.action) {
                ACTION_ANSWER -> board.onAnswerTapped(blockId, promptKey, optionId)
                ACTION_CONFIRM -> board.onConfirmTapped(blockId, promptKey)
                ACTION_CANCEL_CONFIRM -> board.onCancelConfirm(promptKey)
                ACTION_REPLY -> board.onReply(blockId, promptKey, replyText(intent))
                ACTION_SWIPED -> {
                    board.onSwipedAway(blockId, promptKey)
                    PromptWatchBoard.Tap.Ignored
                }
                else -> PromptWatchBoard.Tap.Ignored
            }

        if (intent.action == ACTION_REPLY && tap !is PromptWatchBoard.Tap.Send) {
            // An inline reply spins until its notification is posted again.
            board.forceRepost(blockId)
        }

        when (tap) {
            is PromptWatchBoard.Tap.Send -> send(tap)
            PromptWatchBoard.Tap.Ignored -> Unit
            PromptWatchBoard.Tap.Rerender -> Unit
            PromptWatchBoard.Tap.Stale -> Log.i(TAG, "Tap on a prompt that is gone: $blockId")
        }

        render()

        if (tap == PromptWatchBoard.Tap.Stale && !board.isPosted(blockId)) {
            notifications().cancel(blockId, PROMPT_NOTIF_ID)
        }
    }

    private fun drainEarlyTaps() {
        if (earlyTaps.isEmpty() || !board.hasRoster) {
            return
        }

        val taps = ArrayList(earlyTaps)

        earlyTaps.clear()
        taps.forEach(::onTap)
    }

    private fun replyText(intent: Intent): String =
        RemoteInput.getResultsFromIntent(intent)?.getCharSequence(KEY_REPLY)?.toString().orEmpty()

    private fun send(tap: PromptWatchBoard.Tap.Send) {
        val bridge = transport ?: return
        val prompt = tap.prompt

        val request =
            PromptAnswerRequest(
                promptId = prompt.promptId,
                optionId = tap.option.optionId,
                fingerprint = prompt.fingerprint,
                confirmed = tap.confirmed,
                customText = tap.customText,
                idempotencyKey = UUID.randomUUID().toString(),
            )

        scope.launch {
            bridge
                .answerPrompt(prompt.blockId, request)
                .onSuccess { board.onAnswerSent(prompt) }
                .onFailure { err ->
                    val code = (err as? RexApiException)?.code

                    Log.w(TAG, "Answer failed (${code ?: "network"})", err)
                    board.onAnswerFailed(prompt, tap.option, code, err.message)
                    board.forceRepost(prompt.blockId)
                }

            render()
        }
    }

    // Notifications.

    private fun render() {
        val nm = notifications()
        val now = SystemClock.elapsedRealtime()
        val sync = board.sync(appVisible = RexOnScreen.visible.value, nowMs = now)

        scheduleCardlessCheck(now)

        for (blockId in sync.cancel) {
            nm.cancel(blockId, PROMPT_NOTIF_ID)
        }

        for (posting in sync.post) {
            if (posting.alert) {
                // A fresh post, so the heads-up shows again and the channel can change.
                nm.cancel(posting.notice.blockId, PROMPT_NOTIF_ID)
            }

            runCatching {
                nm.notify(posting.notice.blockId, PROMPT_NOTIF_ID, buildPromptNotification(posting))
            }
        }

        if (!sweptLeftovers && board.hasRoster) {
            sweptLeftovers = true
            sweepLeftovers(nm)
        }

        updateStatus()
    }

    /** A session blocked with no card is only announced after a grace; come back when it ends. */
    private fun scheduleCardlessCheck(now: Long) {
        cardlessRefresh?.cancel()

        val dueAt = board.cardlessDueAtMs ?: return

        cardlessRefresh = scope.launch {
            delay(dueAt - now + 50)
            render()
        }
    }

    /** Notifications a previous process left behind for prompts that were answered meanwhile. */
    private fun sweepLeftovers(nm: NotificationManager) {
        runCatching {
            nm.activeNotifications
                .filter { it.id == PROMPT_NOTIF_ID }
                .mapNotNull { it.tag }
                .filterNot(board::isPosted)
                .forEach { nm.cancel(it, PROMPT_NOTIF_ID) }
        }
    }

    private fun NotificationManager.cancelAllPrompts() {
        runCatching {
            activeNotifications
                .filter { it.id == PROMPT_NOTIF_ID }
                .forEach { cancel(it.tag, PROMPT_NOTIF_ID) }
        }
    }

    private fun buildPromptNotification(posting: PromptWatchBoard.Posting): Notification {
        val notice = posting.notice
        val channel = if (posting.loud) CHANNEL_PROMPTS else CHANNEL_PROMPTS_QUIET

        val builder =
            Notification.Builder(this, channel)
                .setSmallIcon(R.drawable.ic_stat_rex_prompt)
                .setContentTitle(notice.title)
                .setSubText(notice.header)
                .setContentText(notice.text)
                .setStyle(Notification.BigTextStyle().bigText(notice.detail))
                .setCategory(Notification.CATEGORY_MESSAGE)
                .setOnlyAlertOnce(!posting.alert)
                .setContentIntent(openBlockIntent(notice.blockId, notice.opensTerminal))
                .setDeleteIntent(tapIntent(ACTION_SWIPED, notice))

        for (action in notice.actions) {
            builder.addAction(buildAction(notice, action))
        }

        return builder.build()
    }

    private fun buildAction(notice: PromptNotice, action: NoticeAction): Notification.Action {
        val built =
            when (action) {
                is NoticeAction.Answer ->
                    Notification.Action.Builder(
                        null,
                        action.label,
                        tapIntent(ACTION_ANSWER, notice, action.optionId),
                    )

                is NoticeAction.Confirm ->
                    Notification.Action.Builder(
                        null,
                        action.label,
                        tapIntent(ACTION_CONFIRM, notice, action.optionId),
                    )

                NoticeAction.CancelConfirm ->
                    Notification.Action.Builder(
                        null,
                        "Cancel",
                        tapIntent(ACTION_CANCEL_CONFIRM, notice),
                    )

                is NoticeAction.Reply ->
                    Notification.Action.Builder(
                            null,
                            "Reply",
                            tapIntent(ACTION_REPLY, notice, mutable = true),
                        )
                        .addRemoteInput(
                            RemoteInput.Builder(KEY_REPLY).setLabel(action.hint).build(),
                        )
                        .setAllowGeneratedReplies(false)
            }

        // An answer drives an agent on the Mac, so a locked phone asks for the unlock first.
        if (
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && action != NoticeAction.CancelConfirm
        ) {
            built.setAuthenticationRequired(true)
        }

        return built.build()
    }

    /** The data URI carries the tap, and makes each button its own PendingIntent. */
    private fun tapIntent(
        action: String,
        notice: PromptNotice,
        optionId: String = "",
        mutable: Boolean = false,
    ): PendingIntent {
        val data =
            Uri.Builder()
                .scheme(TAP_SCHEME)
                .authority(action.substringAfterLast('.'))
                .appendQueryParameter(PARAM_BLOCK, notice.blockId)
                .appendQueryParameter(PARAM_KEY, notice.promptKey)
                .appendQueryParameter(PARAM_OPTION, optionId)
                .build()

        val intent = Intent(this, PromptWatchService::class.java).setAction(action).setData(data)

        // A reply's text is filled into the intent, so that one cannot be immutable.
        val mutability =
            if (mutable && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                PendingIntent.FLAG_MUTABLE
            } else if (mutable) {
                0
            } else {
                PendingIntent.FLAG_IMMUTABLE
            }

        return PendingIntent.getForegroundService(
            this,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or mutability,
        )
    }

    private fun openBlockIntent(blockId: String, onTerminal: Boolean): PendingIntent {
        val tab = if (onTerminal) "?tab=terminal" else ""
        val link = Uri.parse("rexapp://session/${Uri.encode(blockId)}$tab")

        val intent =
            Intent(Intent.ACTION_VIEW, link, this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }

        return PendingIntent.getActivity(
            this,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    // The always-there notification that keeps the service alive.

    private fun enterForeground(): Boolean = runCatching {
        val current = status ?: currentStatus().also { status = it }
        val notification = buildStatusNotification(current)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                STATUS_NOTIF_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(STATUS_NOTIF_ID, notification)
        }

        true
    }
        .onFailure { err -> Log.w(TAG, "Could not enter the foreground", err) }
        .getOrDefault(false)

    private fun currentStatus(): WatchStatus {
        val now = SystemClock.elapsedRealtime()
        val tally = board.tally(now)

        if (tally.justFinished && doneRefresh?.isActive != true) {
            // "Done" is a moment, not a state: come back when it is over.
            doneRefresh = scope.launch {
                delay(board.doneUntilMs - now + 250)
                updateStatus()
            }
        }

        return watchStatus(connection, tally, liveChip)
    }

    private fun updateStatus() {
        val next = currentStatus()

        // The connection reports a round-trip time on every pong; only a new status is posted.
        if (next == status) {
            return
        }

        status = next
        runCatching { notifications().notify(STATUS_NOTIF_ID, buildStatusNotification(next)) }
    }

    private fun buildStatusNotification(status: WatchStatus): Notification {
        val openRex =
            PendingIntent.getActivity(
                this,
                1,
                Intent(this, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        val turnOff =
            PendingIntent.getForegroundService(
                this,
                2,
                Intent(this, PromptWatchService::class.java).setAction(ACTION_TURN_OFF),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        val builder =
            Notification.Builder(this, CHANNEL_STATUS)
                .setSmallIcon(R.drawable.ic_stat_rex_prompt)
                .setContentTitle(status.title)
                .setContentText(status.text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setGroup(GROUP_STATUS)
                .setContentIntent(openRex)
                .addAction(Notification.Action.Builder(null, "Turn off", turnOff).build())

        val chip = status.chip

        if (chip != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
            // Android 16 Live Update: the chip beside the clock. Android decides whether to show
            // it; the user can switch it off per app.
            builder.setShortCriticalText(chip)
            builder.addExtras(Bundle().apply { putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, true) })
        }

        return builder.build()
    }

    private fun createChannels() {
        val nm = notifications()

        val prompts =
            NotificationChannel(
                    CHANNEL_PROMPTS,
                    getString(R.string.watch_prompts_channel_name),
                    NotificationManager.IMPORTANCE_HIGH,
                )
                .apply { description = getString(R.string.watch_prompts_channel_desc) }

        val quiet =
            NotificationChannel(
                    CHANNEL_PROMPTS_QUIET,
                    getString(R.string.watch_quiet_channel_name),
                    NotificationManager.IMPORTANCE_LOW,
                )
                .apply { description = getString(R.string.watch_quiet_channel_desc) }

        val status =
            NotificationChannel(
                    CHANNEL_STATUS,
                    getString(R.string.watch_status_channel_name),
                    NotificationManager.IMPORTANCE_LOW,
                )
                .apply {
                    description = getString(R.string.watch_status_channel_desc)
                    setShowBadge(false)
                }

        nm.createNotificationChannels(listOf(prompts, quiet, status))
    }

    private fun notifications(): NotificationManager =
        getSystemService(NotificationManager::class.java)

    companion object {
        private const val TAG = "RexPromptWatch"

        const val ACTION_SYNC = "dev.nathan.rex.watch.SYNC"
        const val ACTION_TURN_OFF = "dev.nathan.rex.watch.TURN_OFF"
        const val ACTION_ANSWER = "dev.nathan.rex.watch.ANSWER"
        const val ACTION_CONFIRM = "dev.nathan.rex.watch.CONFIRM"
        const val ACTION_CANCEL_CONFIRM = "dev.nathan.rex.watch.CANCEL_CONFIRM"
        const val ACTION_REPLY = "dev.nathan.rex.watch.REPLY"
        const val ACTION_SWIPED = "dev.nathan.rex.watch.SWIPED"

        private val TAP_ACTIONS =
            setOf(ACTION_ANSWER, ACTION_CONFIRM, ACTION_CANCEL_CONFIRM, ACTION_REPLY, ACTION_SWIPED)

        private const val TAP_SCHEME = "rexwatch"
        private const val PARAM_BLOCK = "block"
        private const val PARAM_KEY = "key"
        private const val PARAM_OPTION = "option"
        private const val KEY_REPLY = "rex_prompt_reply"

        // Notification.EXTRA_REQUEST_PROMOTED_ONGOING, public from API 36.1; compileSdk is 36.
        private const val EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"

        private const val CHANNEL_PROMPTS = "rex_prompts"
        private const val CHANNEL_PROMPTS_QUIET = "rex_prompts_quiet"
        private const val CHANNEL_STATUS = "rex_prompt_watch"
        private const val GROUP_STATUS = "rex_prompt_watch_status"

        // One id for every prompt, told apart by tag (the block id). 7496 is the voice call's.
        private const val PROMPT_NOTIF_ID = 7497
        private const val STATUS_NOTIF_ID = 7498

        fun canPostNotifications(context: Context): Boolean =
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                    PackageManager.PERMISSION_GRANTED

        /** On, in bridge mode, and allowed to show what it finds. */
        fun shouldRun(context: Context, prefs: RexPreferences): Boolean =
            prefs.promptWatchEnabled &&
                prefs.transportMode == TransportMode.BRIDGE &&
                canPostNotifications(context)

        /**
         * Starts, re-aims or stops the watch to match the saved settings. Safe to call often: from
         * the activity coming up, a settings change, boot.
         */
        fun sync(context: Context) {
            val app = context.applicationContext
            val intent = Intent(app, PromptWatchService::class.java).setAction(ACTION_SYNC)

            if (shouldRun(app, RexPreferences(app))) {
                runCatching { app.startForegroundService(intent) }
                    .onFailure { err -> Log.w(TAG, "Could not start the prompt watch", err) }
            } else {
                app.stopService(intent)
            }
        }
    }
}
