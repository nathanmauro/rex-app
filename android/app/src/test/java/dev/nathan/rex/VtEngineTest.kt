package dev.nathan.rex

import dev.nathan.rex.model.DemoScreensFixture
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.theme.CharcoalColors
import dev.nathan.rex.vt.VtColor
import dev.nathan.rex.vt.VtEngine
import dev.nathan.rex.vt.VtPalette
import java.io.File
import java.nio.charset.StandardCharsets
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VtEngineTest {
    @Test
    fun parses16Color256ColorTruecolorAttributesAndReset() {
        val engine = VtEngine()
        engine.feed(
            "\u001b[1;31mRED\u001b[0m " +
                "\u001b[38;5;222mGOLD\u001b[0m " +
                "\u001b[3;4;9;38;2;91;157;255;48;2;15;15;17mBLUE\u001b[0m " +
                "\u001b[2;7mDIMINV\u001b[22;27mPLAIN",
        )
        val line = engine.snapshot().lines.first()
        assertEquals("RED GOLD BLUE DIMINVPLAIN", line.plainText)

        val red = line.spans.first { it.text == "RED" }.style
        assertTrue(red.bold)
        assertEquals(VtColor.Indexed(1), red.fg)

        val gold = line.spans.first { it.text == "GOLD" }.style
        assertEquals(VtColor.Indexed(222), gold.fg)
        assertFalse(gold.bold)

        val blue = line.spans.first { it.text == "BLUE" }.style
        assertTrue(blue.italic)
        assertTrue(blue.underline)
        assertTrue(blue.strikethrough)
        assertEquals(VtColor.TrueColor(91, 157, 255), blue.fg)
        assertEquals(VtColor.TrueColor(15, 15, 17), blue.bg)

        val dimInv = line.spans.first { it.text == "DIMINV" }.style
        assertTrue(dimInv.dim)
        assertTrue(dimInv.inverse)

        val plain = line.spans.first { it.text == "PLAIN" }.style
        assertFalse(plain.dim)
        assertFalse(plain.inverse)

        // Colon-delimited ISO-8613-6 truecolor subparameters.
        engine.reset()
        engine.feed("\u001b[38:2::217:146:111mCLAUDE\u001b[0m")
        val claude = engine.snapshot().lines.first().spans.first().style
        assertEquals(VtColor.TrueColor(217, 146, 111), claude.fg)
    }

    @Test
    fun resolves256PaletteCubeAndGrayscaleRamp() {
        val c0 = VtPalette.resolveIndexed(0, CharcoalColors, CharcoalColors.termFg)
        assertEquals(CharcoalColors.ansi16[0], c0)
        // Index 196 = 16 + 5*36 + 0*6 + 0 -> bright RGB red (255, 0, 0).
        val c196 = VtPalette.resolveIndexed(196, CharcoalColors, CharcoalColors.termFg)
        assertEquals(1f, c196.red, 0.01f)
        assertEquals(0f, c196.green, 0.01f)
        assertEquals(0f, c196.blue, 0.01f)
        // Index 232 -> gray 8/255.
        val c232 = VtPalette.resolveIndexed(232, CharcoalColors, CharcoalColors.termFg)
        assertEquals(8f / 255f, c232.red, 0.01f)
        assertEquals(c232.red, c232.green, 0.001f)
    }

    @Test
    fun handlesCarriageReturnOverwriteEraseAndOscStrippingAcrossChunks() {
        val engine = VtEngine()
        engine.feed("Progress 10%\rProgress 99%")
        assertEquals("Progress 99%", engine.snapshot().lines.first().plainText)

        // OSC 0 title + OSC 8 hyperlink split right across arbitrary chunk boundaries.
        val seq =
            "\n\u001b]0;Window Title\u0007Before " +
                "\u001b]8;;https://my-mac.example.ts.net:8460\u001b\\LinkText\u001b]8;;\u001b\\ After" +
                "\u001b_rex1;123;{\"type\":\"resize\"}\u001b\\"
        val bytes = seq.toByteArray(StandardCharsets.UTF_8)
        for (i in bytes.indices step 3) {
            val len = minOf(3, bytes.size - i)
            engine.feed(bytes, i, len)
        }
        val second = engine.snapshot().lines[1].plainText
        assertEquals("Before LinkText After", second)
        assertFalse(second.contains('\u001B'))
    }

    @Test
    fun decodesSplitUtf8AndDecPrivateModesAndResetToken() {
        val engine = VtEngine()
        val box = "╭─ ✻ Claude ─╮".toByteArray(StandardCharsets.UTF_8)
        for (b in box) {
            engine.feed(byteArrayOf(b))
        }
        assertEquals("╭─ ✻ Claude ─╮", engine.snapshot().lines.first().plainText)

        engine.feed("\u001b[?2004l\u001b[?25l")
        var snap = engine.snapshot()
        assertFalse(snap.mode2004)
        assertFalse(snap.cursorVisible)

        val beforeReset = snap.resetToken
        snap = engine.reset(cols = 100, rows = 30, mode2004 = true)
        assertEquals(beforeReset + 1, snap.resetToken)
        assertTrue(snap.mode2004)
        assertEquals(100, snap.cols)
        assertEquals(1, snap.lines.size)
        assertEquals("", snap.lines.first().plainText)
    }

    @Test
    fun rendersAllEightGoldenDemoScreensWithZeroRawEscapeNoise() {
        val file =
            listOf(
                    File("../../shared/fixtures/demo-screens.json"),
                    File("../shared/fixtures/demo-screens.json"),
                )
                .first { it.exists() }
        val screens = RexJson.decodeFromString<DemoScreensFixture>(file.readText())
        val engine = VtEngine()

        for ((blockId, screen) in screens.byBlockId) {
            engine.reset(cols = screen.cols, rows = screen.rows, mode2004 = screen.mode2004)
            val snap = engine.feed(screen.content)
            assertTrue("Expected non-empty lines for $blockId", snap.lines.isNotEmpty())
            for (line in snap.lines) {
                assertFalse(
                    "Raw ESC leaked into rendered line for $blockId: ${line.plainText}",
                    line.plainText.contains('\u001B'),
                )
                val annotated = VtPalette.toAnnotatedString(line, CharcoalColors)
                assertEquals(line.plainText, annotated.text)
            }
        }
    }
}
