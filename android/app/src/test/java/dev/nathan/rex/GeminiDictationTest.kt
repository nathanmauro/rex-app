package dev.nathan.rex

import dev.nathan.rex.voice.GeminiDictation
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 2026-12-11: what the ML Kit speech model really streams, recorded on a Pixel 10 Pro XL by
 * GeminiDictationDeviceTest (a 20 s clip fed at mic pace) and replayed here. A partial is the
 * segment still being spoken and rewrites itself; a final is that one segment, with a leading space
 * after the first. The transcript must say everything once.
 */
class GeminiDictationTest {
    @Test
    fun aRecordedPressBecomesOneTranscript() {
        val heard = GeminiDictation.Heard()
        val shown = mutableListOf<String>()

        for ((kind, text) in RECORDED_PRESS) {
            if (kind == PARTIAL) heard.onPartial(text) else heard.onFinal(text)
            shown += heard.text
        }

        assertEquals(
            "Okay, here is what I want. First look at the composer and figure out why the carrot " +
                "jumps when I paste. Then check whether the key bar is still shows the skate " +
                "key in landscape. After that, write a test for it, commit, and push. Oh, and " +
                "don't touch the iOS side yet.",
            heard.text,
        )

        // The composer preview never shrinks back to an earlier segment or repeats one.
        assertEquals(
            "Okay, here is what I want. First look at the composer and figure out why the carrot " +
                "jumps when I paste. Then check whether we",
            shown[7],
        )
    }

    @Test
    fun aReleaseMidSegmentKeepsTheUnsettledTail() {
        val heard = GeminiDictation.Heard()

        heard.onFinal("Run the tests.")
        heard.onPartial(" Then pu")

        assertEquals("Run the tests. Then pu", heard.text)
    }

    @Test
    fun aSegmentThatRepeatsTheTranscriptIsStillNewSpeech() {
        // The first prototype guessed finals might be cumulative and dropped this repeat.
        val heard = GeminiDictation.Heard()

        heard.onFinal("No.")
        heard.onFinal(" No. Not that one.")

        assertEquals("No. No. Not that one.", heard.text)
    }

    @Test
    fun anEmptySegmentChangesNothing() {
        assertEquals("run the tests", GeminiDictation.joinSegments("run the tests", "  "))
        assertEquals("then pu", GeminiDictation.joinSegments("", " then pu"))
    }

    private companion object {
        const val PARTIAL = "partial"
        const val FINAL = "final"

        val RECORDED_PRESS =
            listOf(
                PARTIAL to "Okay, here is what",
                PARTIAL to "Okay, here is what I want.",
                PARTIAL to "Okay, here is what I want. First look at the computer",
                PARTIAL to "Okay, here is what I want. First look at the composer and figure out",
                PARTIAL to
                    "Okay, here is what I want. First look at the composer and figure out why " +
                        "the carrot",
                PARTIAL to
                    "Okay, here is what I want. First look at the composer and figure out why " +
                        "the carrot jumps when I pay.",
                FINAL to
                    "Okay, here is what I want. First look at the composer and figure out why " +
                        "the carrot jumps when I paste.",
                PARTIAL to " Then check whether we",
                PARTIAL to " Then check whether the key bar is still there.",
                PARTIAL to " Then check whether the key bar is still shows the skate",
                PARTIAL to
                    " Then check whether the key bar is still shows the skate key in landscape.",
                FINAL to
                    " Then check whether the key bar is still shows the skate key in landscape.",
                PARTIAL to " After that,",
                PARTIAL to " After that, write a test for",
                PARTIAL to " After that, write a test for it, commit.",
                PARTIAL to " After that, write a test for it, commit, and push.",
                FINAL to " After that, write a test for it, commit, and push.",
                PARTIAL to " Oh, and",
                PARTIAL to " Oh, and don't touch the ISO",
                FINAL to " Oh, and don't touch the iOS side yet.",
            )
    }
}
