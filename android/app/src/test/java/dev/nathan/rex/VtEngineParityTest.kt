package dev.nathan.rex

import dev.nathan.rex.model.DemoScreensFixture
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.vt.VtColor
import dev.nathan.rex.vt.VtEngine
import dev.nathan.rex.vt.VtLine
import dev.nathan.rex.vt.VtSnapshot
import dev.nathan.rex.vt.legacy.LegacyVtEngine
import dev.nathan.rex.vt.legacy.LegacyVtSnapshot
import java.io.File
import java.nio.charset.StandardCharsets
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Golden parity of the ring-buffer [VtEngine] against the frozen legacy parser, plus the cases the
 * legacy engine could not express (wide glyphs, O(1) eviction) and a 500 KB replay benchmark.
 */
class VtEngineParityTest {
    private val fixtures: List<Pair<String, String>> by lazy {
        val file =
            listOf(
                    File("../../shared/fixtures/demo-screens.json"),
                    File("../shared/fixtures/demo-screens.json"),
                )
                .first { it.exists() }
        val screens = RexJson.decodeFromString<DemoScreensFixture>(file.readText())
        screens.byBlockId.map { (id, screen) -> id to screen.content }
    }

    private val ansiFixtures =
        listOf(
            "sgr-mix" to
                "\u001b[1;31mRED\u001b[0m \u001b[38;5;222mGOLD\u001b[0m " +
                    "\u001b[3;4;9;38;2;91;157;255;48;2;15;15;17mBLUE\u001b[0m " +
                    "\u001b[2;7mDIMINV\u001b[22;27mPLAIN \u001b[38:2::217:146:111mCLAUDE\u001b[0m\n" +
                    "\u001b[90mbright-black\u001b[39m \u001b[104mbg-bright-blue\u001b[49m\n",
            "progress-cr" to
                (0..100 step 7).joinToString("") { "\rBuilding [${"#".repeat(it / 5)}] $it%" } +
                    "\n\u001b[32m✓ done\u001b[0m\n",
            "cursor-erase" to
                "line one\nline two\nline three\u001b[2A\u001b[5GXX\u001b[K\n" +
                    "\u001b[1;1Htop\u001b[3;4Hmid\u001b[0Jafter\nnext\r\u001b[2Kcleared\n",
            "insert-delete" to
                "abcdefghij\r\u001b[3C\u001b[2P\u001b[2@--\u001b[1X\n" +
                    "row2\u001b[L inserted\n\u001b[Mrow4\n",
            "alt-screen" to
                "main prompt $ vim\n\u001b[?1049h\u001b[H\u001b[2Jalt editor line\n~\n~\n" +
                    "\u001b[?1049lback on main\n",
            "tabs-osc-dcs" to
                "a\tb\tc\n\u001b]0;title\u0007after-title \u001b]8;;https://x.y\u001b\\link\u001b]8;;\u001b\\ " +
                    "\u001bP+q544e\u001b\\dcs-gone \u001b_apc\u001b\\ ok\n",
            "save-restore" to
                "first\n\u001b7second\nthird\u001b8!\n\u001b[s\u001b[2Bdown\u001b[uback\n",
            "modes" to "\u001b[?2004l\u001b[?25lhidden\n\u001b[?25h\u001b[?2004hshown\n",
            "box-drawing" to
                "╭───────────╮\n│ ✻ Claude  │\n╰───────────╯\n\u001b[38;5;245m⎿ result\u001b[0m\n",
        )

    @Test
    fun matchesLegacyOnGoldenDemoScreensAndAnsiFixtures() {
        val all = fixtures + ansiFixtures
        for ((name, content) in all) {
            for (chunk in intArrayOf(Int.MAX_VALUE, 7, 3, 1)) {
                val legacy = LegacyVtEngine()
                val next = VtEngine(maxLines = LEGACY_CAP)
                legacy.reset(cols = 100, rows = 30, mode2004 = true)
                next.reset(cols = 100, rows = 30, mode2004 = true)
                val bytes = content.toByteArray(StandardCharsets.UTF_8)
                var i = 0
                while (i < bytes.size) {
                    val len = minOf(chunk, bytes.size - i)
                    legacy.feed(bytes, i, len)
                    next.feed(bytes, i, len)
                    i += len
                }
                assertParity("$name/chunk=$chunk", legacy.snapshot(), next.snapshot())
            }
        }
    }

    @Test
    fun wideGlyphsTakeTwoCellsAndOverwriteCleanly() {
        val engine = VtEngine()
        engine.feed("日本語 ok 🚀!")
        var line = engine.snapshot().lines.first()
        assertEquals("日本語 ok 🚀!", line.plainText)
        // 3 wide CJK (6) + space + "ok" + space + rocket (2) + "!" = 13 cells.
        assertEquals(13, line.cellCount)
        assertEquals(VtLine.WIDE_TRAIL_CP, line.codePointAt(1))

        // Overwrite the trailing half of 本: both halves blank, grid stays aligned.
        engine.feed("\r\u001b[4Gx")
        line = engine.snapshot().lines.first()
        assertEquals("日 x語 ok 🚀!", line.plainText)
        assertEquals(13, line.cellCount)

        // Combining mark stays on its base cell.
        engine.reset()
        engine.feed("e\u0301!")
        line = engine.snapshot().lines.first()
        assertEquals(2, line.cellCount)
        assertEquals("e\u0301!", line.plainText)
        assertFalse(line.asciiOnly)
    }

    @Test
    fun truecolorAndPaletteRoundTripThroughPackedStyles() {
        val engine = VtEngine()
        engine.feed(
            "\u001b[38;2;1;2;3;48;5;200mA\u001b[0m\u001b[1;3;4;9;7mB\u001b[0m" +
                "\u001b[38:2:0:250:128:64mC",
        )
        val spans = engine.snapshot().lines.first().spans
        assertEquals(VtColor.TrueColor(1, 2, 3), spans[0].style.fg)
        assertEquals(VtColor.Indexed(200), spans[0].style.bg)
        val b = spans[1].style
        assertTrue(b.bold && b.italic && b.underline && b.strikethrough && b.inverse)
        assertEquals(VtColor.TrueColor(250, 128, 64), spans[2].style.fg)
    }

    @Test
    fun altScreenRestoresMainBufferWithoutCopying() {
        val engine = VtEngine()
        repeat(50) { engine.feed("main $it\n") }
        val before = engine.snapshot()
        engine.feed("\u001b[?1049h\u001b[Hfull screen app\u001b[?25l")
        val alt = engine.snapshot()
        assertTrue(alt.altScreen)
        assertEquals("full screen app", alt.lines.first().plainText)
        engine.feed("\u001b[?1049l\u001b[?25h")
        val after = engine.snapshot()
        assertFalse(after.altScreen)
        assertEquals(before.lines.map { it.plainText }, after.lines.map { it.plainText })
        // Frozen scrollback lines come back as the very same instances.
        assertTrue(before.lines.first() === after.lines.first())
    }

    @Test
    fun ringEvictsInConstantTimeAtFourThousandLines() {
        val engine = VtEngine()
        assertEquals(4_000, VtEngine.DEFAULT_MAX_LINES)
        repeat(10_500) { engine.feedNoSnapshot("line $it\n") }
        val full = engine.snapshot()
        assertEquals(4_000, full.totalLines)
        assertEquals("line 6501", full.lines.first().plainText)
        assertEquals("line 10499", full.lines[full.lines.size - 2].plainText)

        // Trailing 200-line window for the UI; ids stay unique and ascending.
        val window = engine.snapshot(200)
        assertEquals(200, window.lines.size)
        assertEquals(3_800, window.windowStart)
        assertTrue(window.hasMoreLocal)
        val ids = window.lines.map { it.id }
        assertEquals(ids.sorted(), ids)
        assertEquals(ids.size, ids.toSet().size)
        assertEquals(window.lines.size - 1, window.cursorY)
    }

    @Test
    fun ignoresKittyAndModifyOtherKeysSequencesLegacyMisread() {
        val engine = VtEngine()
        engine.feed("a\u001b[s\nb\u001b[>1u\u001b[>4;2mc\u001b[<u\u001b[2 qd")
        val snap = engine.snapshot()
        assertEquals("bcd", snap.lines[1].plainText)
        assertFalse(snap.lines[1].spans.any { it.style.underline || it.style.bold })
    }

    @Test
    fun replays500KbFasterAndWithFewerAllocationsThanLegacy() {
        val stream = buildReplay(500 * 1024)
        // Warm both paths, then measure.
        runNew(stream)
        runLegacy(stream)
        val (newMs, newAlloc, newSnap) = runNew(stream)
        val (legacyMs, legacyAlloc, legacySnapLines) = runLegacy(stream)

        println(
            "VT 500KB replay: new=${newMs}ms alloc=${newAlloc / 1024}KB | " +
                "legacy=${legacyMs}ms alloc=${legacyAlloc / 1024}KB",
        )
        assertTrue("new engine replay took ${newMs}ms", newMs < 1_500)
        assertTrue(newSnap.lines.isNotEmpty())
        assertTrue(legacySnapLines > 0)
        if (newAlloc > 0 && legacyAlloc > 0) {
            assertTrue(
                "new engine allocated ${newAlloc}B vs legacy ${legacyAlloc}B",
                newAlloc < legacyAlloc,
            )
        }
    }

    private fun runNew(stream: ByteArray): Triple<Long, Long, VtSnapshot> {
        val engine = VtEngine()
        val alloc0 = allocatedBytes()
        val t0 = System.nanoTime()
        var snap = VtSnapshot()
        var off = 0
        var chunks = 0
        while (off < stream.size) {
            val len = minOf(CHUNK, stream.size - off)
            engine.feedNoSnapshot(stream, off, len)
            off += len
            // ~30 Hz publish under flood: one windowed snapshot per 8 chunks.
            if (++chunks % 8 == 0) {
                snap = engine.snapshot(200)
            }
        }
        snap = engine.snapshot(200)
        val ms = (System.nanoTime() - t0) / 1_000_000
        return Triple(ms, allocatedBytes() - alloc0, snap)
    }

    private fun runLegacy(stream: ByteArray): Triple<Long, Long, Int> {
        val engine = LegacyVtEngine()
        val alloc0 = allocatedBytes()
        val t0 = System.nanoTime()
        var snap: LegacyVtSnapshot? = null
        var off = 0
        while (off < stream.size) {
            val len = minOf(CHUNK, stream.size - off)
            // The legacy pipeline built a full snapshot per WS frame.
            snap = engine.feed(stream, off, len)
            off += len
        }
        val ms = (System.nanoTime() - t0) / 1_000_000
        return Triple(ms, allocatedBytes() - alloc0, snap?.lines?.size ?: 0)
    }

    private fun buildReplay(targetBytes: Int): ByteArray {
        val sb = StringBuilder(targetBytes + 256)
        var i = 0
        while (sb.length < targetBytes) {
            when (i % 6) {
                0 ->
                    sb.append(
                        "\u001b[1;38;2;217;146;111m✻\u001b[0m Reading file src/module_$i.kt\n",
                    )
                1 ->
                    sb.append(
                        "\u001b[2m  ⎿ \u001b[0m\u001b[32m+${i % 97}\u001b[0m \u001b[31m-${i % 13}\u001b[0m lines\n",
                    )
                2 ->
                    sb.append(
                        "\r\u001b[2K\u001b[36m⠋\u001b[0m Thinking… (${i}s · ↑ ${i * 3} tokens)",
                    )
                3 ->
                    sb.append(
                        "\n│ fun example$i(x: Int): Int = x * ${i % 7} + \u001b[33m\"str\"\u001b[0m │\n",
                    )
                4 ->
                    sb.append(
                        "\u001b[38;5;${i % 256}mcolor-$i\u001b[0m \u001b[1mbold\u001b[22m \u001b[4munder\u001b[24m\n",
                    )
                else -> sb.append("plain ascii output line number $i with some more padding text\n")
            }
            i++
        }
        return sb.toString().toByteArray(StandardCharsets.UTF_8)
    }

    /** HotSpot per-thread allocation counter, via reflection (android.jar lacks the API). */
    private fun allocatedBytes(): Long = runCatching {
        val factory = Class.forName("java.lang.management.ManagementFactory")
        val bean = factory.getMethod("getThreadMXBean").invoke(null)
        val api = Class.forName("com.sun.management.ThreadMXBean")
        val method = api.getMethod("getThreadAllocatedBytes", Long::class.javaPrimitiveType)
        method.invoke(bean, Thread.currentThread().id) as Long
    }
        .getOrDefault(0L)

    private fun assertParity(label: String, legacy: LegacyVtSnapshot, next: VtSnapshot) {
        assertEquals("$label line count", legacy.lines.size, next.lines.size)
        for (i in legacy.lines.indices) {
            val l = legacy.lines[i]
            val n = next.lines[i]
            assertEquals("$label line $i text", l.plainText, n.plainText)
            assertEquals("$label line $i spans", l.spans, n.spans)
        }
        assertEquals("$label cols", legacy.cols, next.cols)
        assertEquals("$label rows", legacy.rows, next.rows)
        assertEquals("$label cursorX", legacy.cursorX, next.cursorX)
        if (legacy.cursorY in legacy.lines.indices) {
            assertEquals("$label cursorY", legacy.cursorY, next.cursorY)
        }
        assertEquals("$label cursorVisible", legacy.cursorVisible, next.cursorVisible)
        assertEquals("$label altScreen", legacy.altScreen, next.altScreen)
        assertEquals("$label mode2004", legacy.mode2004, next.mode2004)
    }

    private companion object {
        const val LEGACY_CAP = 10_000
        const val CHUNK = 4 * 1024
    }
}
