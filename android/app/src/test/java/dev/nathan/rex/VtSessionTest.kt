package dev.nathan.rex

import dev.nathan.rex.transport.TerminalStreamEvent
import dev.nathan.rex.vt.VtSession
import java.nio.charset.StandardCharsets
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class VtSessionTest {
    private fun TestScope.newSession(
        onResubscribe: (Int?) -> Unit = {},
        overflowBytes: Long = VtSession.OVERFLOW_BYTES,
    ): VtSession {
        val dispatcher = StandardTestDispatcher(testScheduler)
        return VtSession(
            blockId = "herdr:m2~t7",
            streamId = 9,
            scope = backgroundScope,
            dispatcher = dispatcher,
            onResubscribe = onResubscribe,
            clock = { testScheduler.currentTime * 1_000_000L },
            overflowBytes = overflowBytes,
            initialHistory = 200,
        )
    }

    private fun ready(reset: Boolean = true, hasMore: Boolean? = null, alt: Boolean = false) =
        TerminalStreamEvent.Ready(
            blockId = "herdr:m2~t7",
            streamId = 9,
            cols = 100,
            rows = 30,
            mode2004 = true,
            altScreen = alt,
            ownerClientId = null,
            snapshotSeq = 1,
            reset = reset,
            historyLines = 200,
            hasMoreHistory = hasMore,
        )

    /** Background-scope work is not driven by advanceUntilIdle; step virtual time instead. */
    private fun TestScope.settle() {
        advanceTimeBy(500)
        runCurrent()
    }

    private fun VtSession.bytes(text: String) {
        val b = text.toByteArray(StandardCharsets.UTF_8)
        onTerminalBytes(b, 0, b.size)
    }

    @Test
    fun appliesEveryChunkInOrderWithoutLoss() = runTest {
        val session = newSession()
        session.onTerminalControl(ready())
        // Far more than the old 256-slot SharedFlow could hold in one burst.
        repeat(5_000) { session.bytes("row $it\n") }
        settle()

        val snap = session.snapshot.value
        // Ring cap 4,000; the published window is the trailing 200 lines, gap-free.
        assertEquals(4_000, snap.totalLines)
        assertEquals(200, snap.lines.size)
        assertEquals("row 4999", snap.lines[snap.lines.size - 2].plainText)
        assertEquals("row 4801", snap.lines.first().plainText)
        val rows = snap.lines.dropLast(1).map { it.plainText.removePrefix("row ").toInt() }
        assertEquals((4801..4999).toList(), rows)
        assertEquals(0, session.overflowResets.get())
    }

    @Test
    fun coalescesBurstsButPublishesAKeystrokeImmediately() = runTest {
        val session = newSession()
        session.onTerminalControl(ready())
        repeat(400) { session.bytes("burst $it\n") }
        advanceTimeBy(5)
        runCurrent()
        // The whole same-instant burst lands in a single publish.
        assertEquals(1, session.publishCount.get())
        assertEquals("burst 399", session.snapshot.value.lines.let { it[it.size - 2] }.plainText)

        // Quiet for a while, then one echoed keystroke: visible on the next turn (no 33 ms wait).
        advanceTimeBy(500)
        val before = session.publishCount.get()
        session.bytes("x")
        runCurrent()
        assertEquals(before + 1, session.publishCount.get())
        assertEquals("x", session.snapshot.value.lines.last().plainText)

        // A trailing chunk inside the 8 ms gap is deferred, then flushed by the trailing publish.
        session.bytes("y")
        runCurrent()
        assertEquals(before + 1, session.publishCount.get())
        advanceTimeBy(9)
        runCurrent()
        assertEquals(before + 2, session.publishCount.get())
        assertEquals("xy", session.snapshot.value.lines.last().plainText)
    }

    @Test
    fun overflowPastTwoMegabytesDropsQueueAndReseedsCleanly() = runTest {
        val resubscribes = mutableListOf<Int?>()
        val session = newSession(onResubscribe = { resubscribes += it })
        session.onTerminalControl(ready())
        session.bytes("stale prompt $ ")

        // 3 MiB arrives before the worker gets a turn: the queue would only grow, so reseed.
        val chunk = ByteArray(64 * 1024) { 'a'.code.toByte() }
        repeat(48) { session.onTerminalBytes(chunk, 0, chunk.size) }
        assertEquals(1, session.overflowResets.get())
        assertEquals(listOf<Int?>(200), resubscribes)

        // Bytes after the overflow but before the reseed's Ready are dropped too.
        session.bytes("still stale\n")
        session.onTerminalControl(ready(reset = true))
        session.bytes("fresh seed\n$ ")
        settle()

        val text = session.snapshot.value.lines.map { it.plainText }
        assertEquals(listOf("fresh seed", "$ "), text)
        assertFalse(text.any { it.contains("stale") || it.contains("aaaa") })
        assertEquals(1, resubscribes.size)
    }

    @Test
    fun preReadyBytesAreDroppedByAResetReadyAndKeptByANonResetOne() = runTest {
        val session = newSession()
        session.bytes("raced ahead\n")
        session.onTerminalControl(ready(reset = true))
        session.bytes("seed\n")
        settle()
        assertEquals("seed", session.snapshot.value.lines.first().plainText)

        val second = newSession()
        second.bytes("kept\n")
        second.onTerminalControl(ready(reset = false))
        settle()
        assertEquals("kept", second.snapshot.value.lines.first().plainText)
    }

    @Test
    fun loadEarlierWalksTiersAndHoldsOldSnapshotUntilSeedIsQuiet() = runTest {
        val tiers = mutableListOf<Int?>()
        val session = newSession(onResubscribe = { tiers += it })
        session.onTerminalControl(ready(hasMore = true))
        session.bytes("old screen\n")
        settle()
        assertTrue(session.snapshot.value.hasMoreHistory)
        val held = session.snapshot.value

        assertTrue(session.loadEarlierHistory())
        assertEquals(listOf<Int?>(800), tiers)
        session.onTerminalControl(ready(reset = true, hasMore = true))
        session.bytes("history 1\n")
        runCurrent()
        // Mid-seed: the old snapshot is still what the UI sees (no empty flash).
        assertTrue(session.snapshot.value === held)
        advanceTimeBy(40)
        runCurrent()
        assertEquals("history 1", session.snapshot.value.lines.first().plainText)

        assertTrue(session.loadEarlierHistory())
        assertEquals(listOf<Int?>(800, 2_000), tiers)
        // 2,000 is the deepest tier.
        assertFalse(session.loadEarlierHistory())
        assertEquals(2_000, session.historyTier)
    }

    @Test
    fun altScreenNeverAdvertisesMoreHistory() = runTest {
        val session = newSession()
        session.onTerminalControl(ready(hasMore = true, alt = true))
        session.bytes("claude tui\n")
        settle()
        assertFalse(session.snapshot.value.hasMoreHistory)
        assertNull(VtSession.nextHistoryTier(null))
        assertEquals(800, VtSession.nextHistoryTier(200))
        assertNull(VtSession.nextHistoryTier(2_000))
    }

    @Test
    fun singleOversizedSeedFrameDoesNotLoopAndCloseStopsResubscribes() = runTest {
        val resubscribes = mutableListOf<Int?>()
        val session = newSession(overflowBytes = 1024, onResubscribe = { resubscribes += it })
        session.onTerminalControl(ready())

        val big = ByteArray(2048) { 'x'.code.toByte() }
        session.onTerminalBytes(big, 0, big.size)
        assertEquals(0, session.overflowResets.get())
        assertTrue(resubscribes.isEmpty())

        session.close()
        repeat(5) { session.onTerminalBytes(big, 0, big.size) }
        assertFalse(session.loadEarlierHistory())
        assertEquals(0, session.overflowResets.get())
        assertTrue(resubscribes.isEmpty())
    }

    @Test
    fun nonResetReadyDoesNotClearAwaitingReseed() = runTest {
        val resubscribes = mutableListOf<Int?>()
        val session = newSession(overflowBytes = 1024, onResubscribe = { resubscribes += it })
        session.onTerminalControl(ready())
        val chunk = ByteArray(600) { 'a'.code.toByte() }
        session.onTerminalBytes(chunk, 0, chunk.size)
        session.onTerminalBytes(chunk, 0, chunk.size)
        assertEquals(1, session.overflowResets.get())

        // Non-reset Ready must not resume feeding into a discarded queue.
        session.onTerminalControl(ready(reset = false))
        session.bytes("corrupt tail\n")
        session.onTerminalControl(ready(reset = true))
        session.bytes("clean\n")
        settle()
        assertEquals(listOf("clean", ""), session.snapshot.value.lines.map { it.plainText })
    }
}
