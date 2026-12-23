package dev.nathan.rex.vt

import dev.nathan.rex.transport.TerminalSink
import dev.nathan.rex.transport.TerminalStreamEvent
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.Job
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.yield

/**
 * One terminal stream: lossless byte intake on the transport thread, parsing on the single `rex-vt`
 * worker, and a windowed [VtSnapshot] published as its own `StateFlow` so PTY output recomposes the
 * terminal view only.
 *
 * Bytes are applied in order or the stream is reseeded: when more than [overflowBytes] are queued
 * the queue is discarded and [onResubscribe] asks the transport for a `reset:true` reseed, so the
 * screen is always exact or fresh, never silently corrupted.
 */
class VtSession(
    val blockId: String,
    val streamId: Int,
    scope: CoroutineScope,
    dispatcher: CoroutineDispatcher = VtWorker.dispatcher,
    private val onResubscribe: (history: Int?) -> Unit = {},
    private val onError: (String) -> Unit = {},
    private val clock: () -> Long = System::nanoTime,
    private val overflowBytes: Long = OVERFLOW_BYTES,
    initialHistory: Int? = null,
) : TerminalSink {
    private sealed interface VtOp {
        class Bytes(val gen: Int, val data: ByteArray, val offset: Int, val length: Int) : VtOp

        class Ready(val event: TerminalStreamEvent.Ready) : VtOp

        class Meta(val event: TerminalStreamEvent.Meta) : VtOp

        /** [lines] < 0 widens by one scroll step; [atLeast] never shrinks the window. */
        class Window(val lines: Int, val atLeast: Boolean = false) : VtOp

        class HoldNextSeed(val enabled: Boolean) : VtOp
    }

    private val channel = Channel<VtOp>(Channel.UNLIMITED)
    private val engine = VtEngine()
    private val queuedOps = AtomicInteger(0)
    private val pendingBytes = AtomicLong(0)

    // Producer-side state (transport reader thread).
    @Volatile private var closed = false
    @Volatile private var generation = 0
    @Volatile private var awaitingReseed = false
    @Volatile private var seenReady = false
    private var preReadyTruncated = false
    private var lastOverflowNs = LONG_AGO
    private var consecutiveOverflows = 0
    private val preReady = ArrayList<ByteArray>()
    private var preReadyBytes = 0

    // Worker-side state (rex-vt thread only).
    private var windowLines = FOLLOW_WINDOW_LINES
    private var historyLines: Int? = null
    private var hasMoreHistory = false
    private var hold = Hold.NONE
    private var holdSinceNs = 0L
    private var lastApplyNs = 0L
    private var lastPublishNs = LONG_AGO

    private val _snapshot = MutableStateFlow(VtSnapshot())
    val snapshot: StateFlow<VtSnapshot> = _snapshot.asStateFlow()

    /** Seed depth currently requested (200, 800, 2000) on tiered bridges. */
    @Volatile
    var historyTier: Int? = initialHistory
        private set

    /** Overflow reseeds triggered so far (diagnostics and tests). */
    val overflowResets = AtomicInteger(0)

    /** Snapshots published so far (coalescing diagnostics and tests). */
    val publishCount = AtomicInteger(0)

    private val job: Job = scope.launch(dispatcher) { runWorker() }

    init {
        job.invokeOnCompletion {
            closed = true
            channel.cancel()
        }
    }

    // TerminalSink, called on the transport reader thread in wire order.

    override fun onTerminalBytes(bytes: ByteArray, offset: Int, length: Int) {
        if (closed || length <= 0 || awaitingReseed) {
            return
        }
        if (!seenReady) {
            bufferPreReady(bytes.copyOfRange(offset, offset + length))
            return
        }
        // Transports hand over freshly allocated frames, so no defensive copy here.
        enqueueBytes(bytes, offset, length)
    }

    override fun onTerminalControl(event: TerminalStreamEvent) {
        if (closed) {
            return
        }
        when (event) {
            is TerminalStreamEvent.Ready -> {
                if (awaitingReseed && !event.reset) {
                    return
                }
                if (event.reset) {
                    awaitingReseed = false
                    consecutiveOverflows = 0
                }
                enqueue(VtOp.Ready(event))
                if (!seenReady) {
                    seenReady = true
                    // Bytes that raced ahead of a reseeding Ready predate the seed (the legacy
                    // engine wiped them on reset); if truncated before a non-reset Ready, reseed.
                    val wasTruncated = flushPreReady(replay = !event.reset)
                    if (wasTruncated && !event.reset) {
                        triggerOverflowReseed()
                    }
                }
            }
            is TerminalStreamEvent.Meta -> enqueue(VtOp.Meta(event))
            is TerminalStreamEvent.Error -> onError(event.message)
            is TerminalStreamEvent.Data -> onTerminalBytes(event.bytes, 0, event.bytes.size)
        }
    }

    /** Widens the published window by [VT_SCROLL_WINDOW_STEP] when the user scrolls up. */
    fun expandWindow() {
        enqueue(VtOp.Window(-1))
    }

    /** Back to the trailing follow window once the user returns to the bottom. */
    fun resetWindow() {
        enqueue(VtOp.Window(FOLLOW_WINDOW_LINES))
    }

    /**
     * "Load earlier": resubscribe one tier deeper (200 -> 800 -> 2000), holding the current
     * snapshot until the new seed has drained quiet so the view never flashes empty.
     */
    fun loadEarlierHistory(): Boolean {
        if (closed) return false
        val next = nextHistoryTier(historyTier) ?: return false
        historyTier = next
        enqueue(VtOp.HoldNextSeed(true))
        enqueue(VtOp.Window(next, atLeast = true))
        onResubscribe(next)
        return true
    }

    fun close() {
        closed = true
        pendingBytes.set(0)
        synchronized(preReady) {
            preReady.clear()
            preReadyBytes = 0
            preReadyTruncated = false
        }
        channel.cancel()
        job.cancel()
    }

    private fun bufferPreReady(copy: ByteArray) {
        synchronized(preReady) {
            if (preReadyBytes + copy.size > PRE_READY_MAX_BYTES) {
                // A stream that never readies cannot grow without bound; Ready must reset it.
                preReady.clear()
                preReadyBytes = 0
                preReadyTruncated = true
            }
            preReady.add(copy)
            preReadyBytes += copy.size
        }
    }

    private fun flushPreReady(replay: Boolean): Boolean {
        val (pending, truncated) =
            synchronized(preReady) {
                val list = ArrayList(preReady)
                val wasTruncated = preReadyTruncated
                preReady.clear()
                preReadyBytes = 0
                preReadyTruncated = false
                list to wasTruncated
            }
        if (replay && !truncated) {
            pending.forEach { enqueueBytes(it, 0, it.size) }
        }
        return truncated
    }

    private fun enqueueBytes(data: ByteArray, offset: Int, length: Int) {
        if (closed) return
        val queued = pendingBytes.addAndGet(length.toLong())
        // Allow a single oversized frame into an empty queue so a >2 MiB seed cannot loop forever.
        if (queued - length > 0 && queued > overflowBytes) {
            triggerOverflowReseed()
            return
        }
        enqueue(VtOp.Bytes(generation, data, offset, length))
    }

    private fun triggerOverflowReseed() {
        if (closed) return
        val now = clock()
        val backoffNs = (250_000_000L shl consecutiveOverflows.coerceAtMost(3))
        if (lastOverflowNs != LONG_AGO && now - lastOverflowNs < backoffNs) {
            awaitingReseed = true
            return
        }
        lastOverflowNs = now
        consecutiveOverflows++
        if (consecutiveOverflows >= 2) {
            historyTier =
                when (val tier = historyTier) {
                    null -> null
                    in 801..Int.MAX_VALUE -> 800
                    in 201..800 -> 200
                    else -> tier
                }
        }
        // Everything queued under the old generation is discarded by the worker.
        generation++
        pendingBytes.set(0)
        awaitingReseed = true
        overflowResets.incrementAndGet()
        onResubscribe(historyTier)
    }

    private fun enqueue(op: VtOp) {
        if (closed) return
        queuedOps.incrementAndGet()
        if (channel.trySend(op).isFailure) {
            queuedOps.decrementAndGet()
        }
    }

    // Worker, confined to rex-vt.

    private suspend fun CoroutineScope.runWorker() {
        var needsPublish = false
        while (isActive) {
            val op =
                channel.tryReceive().getOrNull()
                    ?: if (needsPublish) {
                        val waitNs = nanosUntilPublish(clock())
                        if (waitNs <= 0) {
                            null
                        } else {
                            withTimeoutOrNull(((waitNs + 999_999) / 1_000_000).coerceAtLeast(1)) {
                                channel.receiveCatching().getOrNull()
                            }
                        }
                    } else {
                        channel.receiveCatching().getOrNull() ?: return
                    }
            if (op != null) {
                needsPublish = apply(op) or needsPublish
                needsPublish = drain() or needsPublish
                lastApplyNs = clock()
                // Fair scheduling when multiple sessions share the single `rex-vt` thread.
                yield()
            }
            if (needsPublish && nanosUntilPublish(clock()) <= 0) {
                publish()
                needsPublish = false
            }
        }
    }

    /** Drains whatever is already queued, up to [DRAIN_BUDGET_BYTES] of VT per pass. */
    private fun drain(): Boolean {
        var changed = false
        var budget = DRAIN_BUDGET_BYTES
        while (budget > 0) {
            val next = channel.tryReceive().getOrNull() ?: break
            if (next is VtOp.Bytes) {
                budget -= next.length
            }
            changed = apply(next) or changed
        }
        return changed
    }

    private fun apply(op: VtOp): Boolean {
        queuedOps.decrementAndGet()
        return when (op) {
            is VtOp.Bytes -> {
                if (op.gen != generation) {
                    false
                } else {
                    pendingBytes.updateAndGet { (it - op.length.toLong()).coerceAtLeast(0L) }
                    engine.feedNoSnapshot(op.data, op.offset, op.length)
                    true
                }
            }
            is VtOp.Ready -> {
                val e = op.event
                if (e.reset) {
                    engine.resetNoSnapshot(
                        cols = e.cols,
                        rows = e.rows,
                        mode2004 = e.mode2004,
                        altScreen = e.altScreen,
                    )
                    if (hold == Hold.AWAITING_READY) {
                        hold = Hold.SEEDING
                        holdSinceNs = clock()
                    }
                } else {
                    engine.updateMetaNoSnapshot(
                        cols = e.cols,
                        rows = e.rows,
                        mode2004 = e.mode2004,
                        altScreen = e.altScreen,
                    )
                }
                historyLines = e.historyLines
                hasMoreHistory = e.hasMoreHistory == true && !e.altScreen
                true
            }
            is VtOp.Meta -> {
                val e = op.event
                engine.updateMetaNoSnapshot(
                    cols = e.cols,
                    rows = e.rows,
                    mode2004 = e.mode2004,
                    altScreen = e.altScreen,
                )
                if (e.altScreen == true) {
                    hasMoreHistory = false
                }
                true
            }
            is VtOp.Window -> {
                windowLines =
                    when {
                        op.lines < 0 ->
                            (windowLines + SCROLL_WINDOW_STEP).coerceAtMost(
                                VtEngine.DEFAULT_MAX_LINES,
                            )
                        op.atLeast -> maxOf(windowLines, op.lines)
                        else -> op.lines
                    }
                // Window changes are user-driven: publish on the next turn, no flood gap.
                lastPublishNs = LONG_AGO
                true
            }
            is VtOp.HoldNextSeed -> {
                hold = if (op.enabled) Hold.AWAITING_READY else Hold.NONE
                holdSinceNs = clock()
                false
            }
        }
    }

    private fun nanosUntilPublish(now: Long): Long =
        when (hold) {
            Hold.SEEDING -> {
                // Keep the previous snapshot until the new seed drains quiet (cap 150 ms).
                val quietLeft = lastApplyNs + HOLD_QUIET_NS - now
                val capLeft = holdSinceNs + HOLD_CAP_NS - now
                val quiet = queuedOps.get() == 0 && quietLeft <= 0
                if (quiet || capLeft <= 0) 0 else minOf(quietLeft.coerceAtLeast(1), capLeft)
            }
            // Waiting for the reseed's Ready; never hang on a bridge that ignores it.
            Hold.AWAITING_READY -> holdSinceNs + HOLD_READY_TIMEOUT_NS - now
            Hold.NONE -> {
                val gap = if (queuedOps.get() > 0) FLOOD_GAP_NS else MIN_GAP_NS
                lastPublishNs + gap - now
            }
        }

    private fun publish() {
        hold = Hold.NONE
        val snap = engine.snapshot(windowLines)
        _snapshot.value = snap.copy(historyLines = historyLines, hasMoreHistory = hasMoreHistory)
        lastPublishNs = clock()
        publishCount.incrementAndGet()
    }

    private enum class Hold {
        NONE,
        AWAITING_READY,
        SEEDING,
    }

    companion object {
        const val FOLLOW_WINDOW_LINES = 200
        const val SCROLL_WINDOW_STEP = 400
        const val OVERFLOW_BYTES = 2L * 1024 * 1024
        const val DRAIN_BUDGET_BYTES = 256 * 1024
        const val MIN_GAP_NS = 8_000_000L
        const val FLOOD_GAP_NS = 33_000_000L
        const val HOLD_QUIET_NS = 30_000_000L
        const val HOLD_CAP_NS = 150_000_000L
        const val HOLD_READY_TIMEOUT_NS = 1_500_000_000L
        private const val LONG_AGO = Long.MIN_VALUE / 4
        const val PRE_READY_MAX_BYTES = 512 * 1024

        val HISTORY_TIERS = intArrayOf(200, 800, 2_000)

        fun nextHistoryTier(current: Int?): Int? {
            val cur = current ?: return null
            return HISTORY_TIERS.firstOrNull { it > cur }
        }
    }
}

/** The single `rex-vt` thread every [VtEngine] mutation is confined to. */
object VtWorker {
    val dispatcher: ExecutorCoroutineDispatcher by lazy {
        Executors.newSingleThreadScheduledExecutor { runnable ->
                Thread(runnable, "rex-vt").apply {
                    isDaemon = true
                    priority = Thread.NORM_PRIORITY + 1
                }
            }
            .asCoroutineDispatcher()
    }
}
