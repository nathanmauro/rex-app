package dev.nathan.rex

import androidx.compose.ui.unit.dp
import dev.nathan.rex.ui.voiceCapsuleBottomInset
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 2026-12-10, Pixel 7 Pro: a draft holding an uploaded path wrapped to three lines under a chip
 * row, the composer pushed the quick-key rail up, and the voice capsule sat on the -> and ^C keys.
 */
class VoiceCapsuleInsetTest {
    @Test
    fun capsuleRidesAboveAGrownDock() {
        val oneLine =
            voiceCapsuleBottomInset(
                dockVisible = true,
                measuredDock = 64.dp,
                quickKeysShown = false,
            )
        val chipAndThreeLines =
            voiceCapsuleBottomInset(
                dockVisible = true,
                measuredDock = 196.dp,
                quickKeysShown = true,
            )

        assertEquals(74.dp, oneLine)
        assertEquals(206.dp, chipAndThreeLines)
    }

    @Test
    fun fixedInsetsCoverTheFrameBeforeTheFirstMeasurement() {
        val stream =
            voiceCapsuleBottomInset(
                dockVisible = true,
                measuredDock = 0.dp,
                quickKeysShown = false,
            )
        val terminal =
            voiceCapsuleBottomInset(
                dockVisible = true,
                measuredDock = 0.dp,
                quickKeysShown = true,
            )

        assertEquals(74.dp, stream)
        assertEquals(122.dp, terminal)
    }

    @Test
    fun noDockMeansTheCornerInsetEvenWithAStaleMeasurement() {
        val inspect =
            voiceCapsuleBottomInset(
                dockVisible = false,
                measuredDock = 196.dp,
                quickKeysShown = true,
            )

        assertEquals(14.dp, inspect)
    }
}
