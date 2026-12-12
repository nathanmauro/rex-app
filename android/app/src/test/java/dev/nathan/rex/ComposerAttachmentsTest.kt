package dev.nathan.rex

import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.state.AttachmentPhase
import dev.nathan.rex.state.ComposerAttachment
import dev.nathan.rex.state.ComposerAttachments
import dev.nathan.rex.transport.ConnectionStatus
import java.io.File
import java.time.LocalDateTime
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ComposerAttachmentsTest {
    private val path = "/Users/dev/.local/state/herdr-core/default/files/t3d0/IMG_0012.png"
    private val other = "/Users/dev/.local/state/herdr-core/default/files/t3d0/notes.txt"

    // Draft insert.

    @Test
    fun appendIntoEmptyDraftHasNoLeadingSpace() {
        assertEquals("$path ", ComposerAttachments.appendPath("", path))
    }

    @Test
    fun appendAddsASeparatorOnlyWhenNeeded() {
        assertEquals("look at $path ", ComposerAttachments.appendPath("look at", path))
        assertEquals("look at $path ", ComposerAttachments.appendPath("look at ", path))
        assertEquals("first line\n$path ", ComposerAttachments.appendPath("first line\n", path))
    }

    @Test
    fun twoUploadsLandInPickOrder() {
        val once = ComposerAttachments.appendPath("compare", path)
        val twice = ComposerAttachments.appendPath(once, other)

        assertEquals("compare $path $other ", twice)
    }

    // Draft token.

    /** iOS reads the same cases, so the two composers cannot drift apart again. */
    @Test
    fun draftTokenMatchesSharedVectors() {
        val vectors =
            Json.parseToJsonElement(sharedVectorFile("draft-path-token.json").readText())
                .jsonObject
                .getValue("vectors")
                .jsonArray
        assertEquals(8, vectors.size)

        for (vector in vectors) {
            val case = vector.jsonObject
            val name = case.getValue("name").jsonPrimitive.content
            val rawPath = case.getValue("path").jsonPrimitive.content
            val token = case.getValue("token").jsonPrimitive.content

            assertEquals(name, token, ComposerAttachments.draftToken(rawPath))
        }
    }

    @Test
    fun removeUndoesAnAppendOfAnEscapedPath() {
        val token = ComposerAttachments.draftToken("/p/My File (1).png")
        val draft = ComposerAttachments.appendPath("see", token)

        assertEquals("see /p/My\\ File\\ \\(1\\).png ", draft)
        assertEquals("see ", ComposerAttachments.removePath(draft, token))
    }

    /** Gradle runs unit tests from `android/app`; walk up to the repo's `shared/wire-vectors`. */
    private fun sharedVectorFile(name: String): File {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            val candidate = File(dir, "shared/wire-vectors/$name")
            if (candidate.isFile) {
                return candidate
            }
            dir = dir.parentFile
        }
        error("shared/wire-vectors/$name not found above ${System.getProperty("user.dir")}")
    }

    // Draft remove.

    @Test
    fun removeUndoesAnAppendIntoAnEmptyDraft() {
        val draft = ComposerAttachments.appendPath("", path)

        assertEquals("", ComposerAttachments.removePath(draft, path))
    }

    @Test
    fun removeKeepsTheWordsAroundThePath() {
        val draft = "look at $path and fix the crash"

        assertEquals("look at and fix the crash", ComposerAttachments.removePath(draft, path))
    }

    @Test
    fun removeAtTheEndTakesTheLeadingSpace() {
        assertEquals("look at", ComposerAttachments.removePath("look at $path", path))
    }

    @Test
    fun removeLeavesOtherPathsAlone() {
        val draft = "compare $path $other "

        assertEquals("compare $other ", ComposerAttachments.removePath(draft, path))
    }

    @Test
    fun removeIgnoresAPathTheUserEditedOrThatIsPartOfALongerToken() {
        val edited = "look at /Users/dev/IMG_0012.png"
        val longer = "see $path.bak please"

        assertEquals(edited, ComposerAttachments.removePath(edited, path))
        assertEquals(longer, ComposerAttachments.removePath(longer, path))
    }

    @Test
    fun removeFindsTheTokenAfterAnEarlierPartialMatch() {
        val draft = "$path.bak $path "

        assertEquals("$path.bak ", ComposerAttachments.removePath(draft, path))
    }

    // Capability gating.

    private val herdrLive = BlockSummary(blockId = "herdr:t3d0", sessionId = "s", windowId = "w")

    @Test
    fun bridgeNeedsTheBlockFilesCapability() {
        val older = ConnectionStatus(blockFiles = false)
        val upgraded = ConnectionStatus(blockFiles = true)

        assertFalse(ComposerAttachments.canAttach(TransportMode.BRIDGE, older, herdrLive))
        assertTrue(ComposerAttachments.canAttach(TransportMode.BRIDGE, upgraded, herdrLive))
    }

    @Test
    fun demoAlwaysAllowsAndDirectNeverDoes() {
        val none = ConnectionStatus()
        val flagged = ConnectionStatus(blockFiles = true)

        assertTrue(ComposerAttachments.canAttach(TransportMode.DEMO, none, herdrLive))
        assertFalse(ComposerAttachments.canAttach(TransportMode.DIRECT, flagged, herdrLive))
    }

    @Test
    fun aPaneThatTakesNoInputHidesTheButton() {
        val ready = ConnectionStatus(blockFiles = true)
        val dead = herdrLive.copy(supportsGuestTyping = false)
        val unknown = herdrLive.copy(supportsGuestTyping = null)

        assertFalse(ComposerAttachments.canAttach(TransportMode.BRIDGE, ready, dead))
        assertTrue(ComposerAttachments.canAttach(TransportMode.BRIDGE, ready, unknown))
    }

    // Names.

    private val now = LocalDateTime.of(2026, 12, 10, 9, 30, 5)

    @Test
    fun providerNameWinsWhenPresent() {
        val name = ComposerAttachments.displayNameOrFallback(" IMG_0012.png ", "image/png", now)

        assertEquals("IMG_0012.png", name)
    }

    @Test
    fun missingNameFallsBackToATimestampedPhotoName() {
        val jpeg = ComposerAttachments.displayNameOrFallback(null, "image/jpeg", now)
        val png = ComposerAttachments.displayNameOrFallback("  ", "image/png", now)
        val unknown = ComposerAttachments.displayNameOrFallback(null, null, now)
        val video = ComposerAttachments.displayNameOrFallback(null, "video/mp4", now)

        assertEquals("photo-20261210-093005.jpg", jpeg)
        assertEquals("photo-20261210-093005.png", png)
        assertEquals("photo-20261210-093005.jpg", unknown)
        assertEquals("video-20261210-093005.mp4", video)
    }

    @Test
    fun photoPickerRowNumbersFallBackToATimestampedName() {
        val png = ComposerAttachments.displayNameOrFallback("34.png", "image/png", now)
        val bare = ComposerAttachments.displayNameOrFallback("1000012345", "image/jpeg", now)
        val avif = ComposerAttachments.displayNameOrFallback("7.avif", "image/avif", now)
        val video = ComposerAttachments.displayNameOrFallback("52.mp4", "video/mp4", now)

        assertEquals("photo-20261210-093005.png", png)
        assertEquals("photo-20261210-093005.jpg", bare)
        assertEquals("photo-20261210-093005.avif", avif)
        assertEquals("video-20261210-093005.mp4", video)
    }

    @Test
    fun numbersInARealNameAreKept() {
        val camera = ComposerAttachments.displayNameOrFallback("IMG_0012.png", "image/png", now)
        val taxForm = ComposerAttachments.displayNameOrFallback("1099.pdf", "application/pdf", now)
        val untyped = ComposerAttachments.displayNameOrFallback("2026", null, now)
        val hidden = ComposerAttachments.displayNameOrFallback(".png", "image/png", now)

        assertEquals("IMG_0012.png", camera)
        assertEquals("1099.pdf", taxForm)
        assertEquals("2026", untyped)
        assertEquals(".png", hidden)
    }

    // Chip state.

    private fun chip(id: String, phase: AttachmentPhase = AttachmentPhase.QUEUED) =
        ComposerAttachment(
            id = id,
            blockId = "b1",
            uri = "content://picker/$id",
            displayName = "$id.png",
            mimeType = "image/png",
            sizeBytes = 1_000L,
            phase = phase,
        )

    @Test
    fun progressNeedsAKnownSize() {
        val half = chip("a").copy(phase = AttachmentPhase.UPLOADING, bytesSent = 500L)
        val unknown = half.copy(sizeBytes = null)

        assertEquals(0.5f, half.progress!!, 0.0001f)
        assertNull(unknown.progress)
    }

    @Test
    fun updateRemoveAndClearOnlyTouchTheirBlock() {
        val start =
            mapOf(
                "b1" to listOf(chip("a", AttachmentPhase.DONE), chip("b")),
                "b2" to listOf(chip("c", AttachmentPhase.DONE)),
            )

        val updated =
            ComposerAttachments.updateIn(start, "b1", "b") {
                it.copy(phase = AttachmentPhase.UPLOADING)
            }
        assertEquals(AttachmentPhase.UPLOADING, updated.getValue("b1")[1].phase)
        assertEquals(start["b2"], updated["b2"])

        val cleared = ComposerAttachments.clearFinished(updated, "b1")
        assertEquals(listOf("b"), cleared.getValue("b1").map { it.id })
        assertEquals(1, cleared.getValue("b2").size)

        val removed = ComposerAttachments.removeFrom(cleared, "b1", "b")
        assertFalse("b1" in removed)
    }
}
