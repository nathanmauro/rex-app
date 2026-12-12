package dev.nathan.rex

import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.HostInfo
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.state.RosterStore
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class RosterStoreTest {
    private fun block(
        n: Int,
        state: BlockState = BlockState.IDLE,
        title: String = "pane $n",
        updatedAt: String = "2026-12-09T05:00:%02dZ".format(n % 60),
        pinned: Boolean = false,
    ) =
        BlockSummary(
            blockId = "herdr:t$n",
            sessionId = "herdr-space:sp1",
            windowId = "herdr-win:tab1",
            title = title,
            state = state,
            updatedAt = updatedAt,
            pinned = pinned,
            backend = "herdr",
        )

    private fun TestScope.seeded(count: Int = 48): RosterStore {
        val store = RosterStore(this)
        store.replace(
            StateSnapshot(
                revision = 1,
                host = HostInfo(hostName = "my-mac", herdrConnected = true),
                sessions = listOf(SessionGroup("herdr-space:sp1", "sp1", backend = "herdr")),
                blocks = (0 until count).map { block(it) },
            ),
        )
        return store
    }

    private fun TestScope.passWindow() {
        advanceTimeBy(RosterStore.BATCH_WINDOW_MS + 1)
        runCurrent()
    }

    @Test
    fun batchesUpsertsInsideTheFiftyMillisecondWindow() = runTest {
        val store = seeded()
        val publishes = store.publishCount
        repeat(10) { i ->
            store.upsert(2L + i, block(i, state = BlockState.WORKING))
            advanceTimeBy(4)
        }
        assertEquals(publishes, store.publishCount)
        passWindow()
        assertEquals(publishes + 1, store.publishCount)
        assertEquals(11L, store.snapshot.value.revision)
        assertEquals(10, store.counts.value.working)
    }

    @Test
    fun dropsNoOpUpsertsAndKeepsEveryInstance() = runTest {
        val store = seeded()
        val snap = store.snapshot.value
        val publishes = store.publishCount
        // Same object, and an equal copy (a spinner tick the bridge normalized away).
        store.upsert(2, snap.blocks[3])
        store.upsert(3, snap.blocks[5].copy())
        store.updateMeta(4, snap.blocks[7].blockId, BlockMeta())
        passWindow()
        assertEquals(publishes, store.publishCount)
        assertSame(snap, store.snapshot.value)
        assertSame(snap.sessions, store.sessions.value)
        assertSame(snap.host, store.host.value)
    }

    @Test
    fun titleChangeWithSameSortKeyReplacesInPlaceWithoutResort() = runTest {
        val store = seeded()
        val before = store.snapshot.value
        val resorts = store.resortCount
        val target = before.blocks[10]
        store.upsert(2, target.copy(title = "renamed", lastWords = "new words"))
        passWindow()

        val after = store.snapshot.value
        assertEquals(resorts, store.resortCount)
        assertEquals(before.blocks.map { it.blockId }, after.blocks.map { it.blockId })
        assertEquals("renamed", after.blocks[10].title)
        // Untouched neighbours, sessions, host and counts keep their exact instances.
        assertSame(before.blocks[9], after.blocks[9])
        assertSame(before.sessions, after.sessions)
        assertSame(before.host, after.host)
        assertSame(before.counts, after.counts)
    }

    @Test
    fun sortKeyOrMembershipChangeResorts() = runTest {
        val store = seeded()
        val resorts = store.resortCount
        val target = store.snapshot.value.blocks.last()
        store.upsert(2, target.copy(state = BlockState.BLOCKED))
        passWindow()
        assertEquals(resorts + 1, store.resortCount)
        assertEquals(target.blockId, store.snapshot.value.blocks.first().blockId)
        assertEquals(1, store.snapshot.value.attentionCount)

        val orderBefore = store.order.value
        store.remove(3, "herdr:t0")
        store.upsert(4, block(99, state = BlockState.ERROR))
        passWindow()
        assertEquals(resorts + 2, store.resortCount)
        assertNotSame(orderBefore, store.order.value)
        assertTrue("herdr:t99" in store.byId.value)
        assertTrue("herdr:t0" !in store.byId.value)
        assertEquals(48, store.snapshot.value.blocks.size)
    }

    @Test
    fun sessionsReplacementKeepsReferenceWhenEqual() = runTest {
        val store = seeded()
        val sessions = store.sessions.value
        store.replaceSessions(5, sessions.map { it.copy() })
        assertSame(sessions, store.sessions.value)
        store.replaceSessions(6, sessions + SessionGroup("herdr-space:~fleet~m2", "m2"))
        assertEquals(2, store.sessions.value.size)
    }

    @Test
    fun fullSnapshotSupersedesPendingBatch() = runTest {
        val store = seeded()
        store.upsert(2, block(1, state = BlockState.WORKING))
        store.replace(store.snapshot.value.copy(revision = 9))
        passWindow()
        assertEquals(9L, store.snapshot.value.revision)
        assertEquals(0, store.counts.value.working)
    }
}
