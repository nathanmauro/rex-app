package dev.nathan.rex.state

import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.HostInfo
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateCounts
import dev.nathan.rex.model.StateSnapshot
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * Single-writer roster: coalesces `block_upsert` / `block_removed` / `meta_updated` bursts over a
 * [batchWindowMs] window and publishes focused `StateFlow` slices.
 *
 * - Upserts equal to the stored block are dropped, so spinner-title ticks that normalize to the
 *   same summary cost nothing downstream.
 * - The list is re-sorted only when a block's canonical key (pinned, urgency, updatedAt, blockId)
 *   or membership changed; a title-only change replaces the item in place.
 * - Unchanged `sessions`, `host`, `counts` keep their exact instances, so `StateFlow` equality
 *   suppresses emissions and Compose skips the readers.
 *
 * All calls must come from the same thread as [scope] (Main in the app, the test dispatcher in
 * tests).
 */
class RosterStore(
    private val scope: CoroutineScope,
    private val batchWindowMs: Long = BATCH_WINDOW_MS,
) {
    private sealed interface Op {
        data class Upsert(val block: BlockSummary) : Op

        data class Remove(val blockId: String) : Op

        data class Meta(val blockId: String, val meta: BlockMeta) : Op
    }

    private val pending = ArrayList<Op>()
    private var pendingRevision: Long? = null
    private var flushJob: Job? = null

    private val _snapshot = MutableStateFlow(StateSnapshot())
    val snapshot: StateFlow<StateSnapshot> = _snapshot.asStateFlow()

    private val _order = MutableStateFlow<List<String>>(emptyList())
    val order: StateFlow<List<String>> = _order.asStateFlow()

    private val _byId = MutableStateFlow<Map<String, BlockSummary>>(emptyMap())
    val byId: StateFlow<Map<String, BlockSummary>> = _byId.asStateFlow()

    private val _counts = MutableStateFlow(StateCounts())
    val counts: StateFlow<StateCounts> = _counts.asStateFlow()

    private val _sessions = MutableStateFlow<List<SessionGroup>>(emptyList())
    val sessions: StateFlow<List<SessionGroup>> = _sessions.asStateFlow()

    private val _host = MutableStateFlow(HostInfo())
    val host: StateFlow<HostInfo> = _host.asStateFlow()

    /** Number of full canonical re-sorts performed (perf diagnostics and tests). */
    var resortCount: Int = 0
        private set

    /** Number of snapshot publications (perf diagnostics and tests). */
    var publishCount: Int = 0
        private set

    /** Full snapshot: applied immediately and supersedes anything still batched. */
    fun replace(state: StateSnapshot) {
        pending.clear()
        pendingRevision = null
        flushJob?.cancel()
        flushJob = null

        val prev = _snapshot.value
        val sorted = PulseRules.sortCanonical(state.blocks)
        resortCount++
        val blocks = if (sorted == prev.blocks) prev.blocks else sorted
        publish(
            state.copy(
                blocks = blocks,
                sessions = if (state.sessions == prev.sessions) prev.sessions else state.sessions,
                host = if (state.host == prev.host) prev.host else state.host,
                attentionCount = PulseRules.attentionCount(blocks),
                counts = reuse(PulseRules.computeCounts(blocks), prev.counts),
            ),
        )
    }

    fun upsert(revision: Long, block: BlockSummary) = enqueue(revision, Op.Upsert(block))

    fun remove(revision: Long, blockId: String) = enqueue(revision, Op.Remove(blockId))

    fun updateMeta(revision: Long?, blockId: String, meta: BlockMeta) =
        enqueue(revision, Op.Meta(blockId, meta))

    fun replaceSessions(revision: Long, sessions: List<SessionGroup>) {
        val prev = _snapshot.value
        if (sessions == prev.sessions) {
            return
        }
        publish(prev.copy(revision = maxOf(prev.revision, revision), sessions = sessions))
    }

    /** Applies everything batched right now (tests, and before reading for navigation). */
    fun flushNow() {
        flushJob?.cancel()
        flushJob = null
        flush()
    }

    private fun enqueue(revision: Long?, op: Op) {
        pending += op
        if (revision != null) {
            pendingRevision = maxOf(pendingRevision ?: revision, revision)
        }
        if (flushJob == null) {
            flushJob = scope.launch {
                delay(batchWindowMs)
                flushJob = null
                flush()
            }
        }
    }

    private fun flush() {
        if (pending.isEmpty()) {
            return
        }
        val ops = ArrayList(pending)
        pending.clear()
        val revision = pendingRevision
        pendingRevision = null

        val prev = _snapshot.value
        val byId = LinkedHashMap<String, BlockSummary>(prev.blocks.size * 2)
        for (b in prev.blocks) {
            byId[b.blockId] = b
        }

        var changed = false
        var resort = false
        for (op in ops) {
            when (op) {
                is Op.Upsert -> {
                    val old = byId[op.block.blockId]
                    if (old == op.block) {
                        continue
                    }
                    byId[op.block.blockId] = op.block
                    changed = true
                    if (old == null || sortKeyChanged(old, op.block)) {
                        resort = true
                    }
                }
                is Op.Remove -> {
                    if (byId.remove(op.blockId) != null) {
                        changed = true
                        resort = true
                    }
                }
                is Op.Meta -> {
                    val old = byId[op.blockId] ?: continue
                    val next = old.withMeta(op.meta)
                    if (next == old) {
                        continue
                    }
                    byId[op.blockId] = next
                    changed = true
                    if (sortKeyChanged(old, next)) {
                        resort = true
                    }
                }
            }
        }

        if (!changed) {
            // Revision-only ticks never wake readers.
            return
        }

        val blocks =
            if (resort) {
                resortCount++
                PulseRules.sortCanonical(byId.values.toList())
            } else {
                // Same membership and order: swap changed instances in place.
                prev.blocks.map { byId.getValue(it.blockId) }
            }

        publish(
            prev.copy(
                revision = maxOf(prev.revision, revision ?: prev.revision),
                blocks = blocks,
                attentionCount = PulseRules.attentionCount(blocks),
                counts = reuse(PulseRules.computeCounts(blocks), prev.counts),
            ),
        )
    }

    private fun publish(next: StateSnapshot) {
        publishCount++
        _snapshot.value = next

        val ids = next.blocks.map { it.blockId }
        if (ids != _order.value) {
            _order.value = ids
        }
        _byId.value = next.blocks.associateBy { it.blockId }
        _counts.value = next.counts
        _sessions.value = next.sessions
        _host.value = next.host
    }

    private fun <T> reuse(fresh: T, prev: T): T = if (fresh == prev) prev else fresh

    companion object {
        const val BATCH_WINDOW_MS = 50L

        /** True when (pinned, urgency, updatedAt, blockId) differ, i.e. order may change. */
        fun sortKeyChanged(a: BlockSummary, b: BlockSummary): Boolean =
            a.pinned != b.pinned ||
                a.state.urgency != b.state.urgency ||
                a.updatedAt != b.updatedAt ||
                a.blockId != b.blockId
    }
}
