package dev.nathan.rex

import dev.nathan.rex.data.InMemoryDraftStore
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptKind
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PromptOptionStyle
import dev.nathan.rex.state.PromptConfirmState
import dev.nathan.rex.voice.BosunVoiceRules
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DraftAndPromptStateTest {
    @Test
    fun draftsUseFullUuidV7WithoutCollisionAndStayUnsent() {
        val store = InMemoryDraftStore()
        val id1 = "block:019af8a0-2001-7000-8000-000000000001"
        val id2 = "block:019af8a0-2002-7000-8000-000000000002"

        store.saveDraft(id1, "First unsent draft")
        store.saveDraft(id2, "Second unsent draft")

        assertEquals("First unsent draft", store.getDraft(id1))
        assertEquals("Second unsent draft", store.getDraft(id2))
        assertEquals(2, store.allDrafts().size)

        store.clearDraft(id1)
        assertEquals("", store.getDraft(id1))
        assertEquals("Second unsent draft", store.getDraft(id2))
    }

    @Test
    fun promptConfirmMachineEnforces300msGuardInPlaceSwapAndFingerprintDrift() {
        val allowOnce =
            PromptOption(
                optionId = "opt_allow_once",
                label = "Allow once",
                shortLabel = "Allow once",
                style = PromptOptionStyle.PRIMARY,
                requiresConfirm = false,
                inlineVisible = true,
            )
        val allowSession =
            PromptOption(
                optionId = "opt_allow_session",
                label = "Always allow",
                shortLabel = "Always allow",
                style = PromptOptionStyle.WARNING,
                requiresConfirm = true,
                confirmLabel = "Confirm allow",
                inlineVisible = true,
            )
        val prompt =
            PromptCard(
                promptId = "prompt:1",
                blockId = "block:019af8a0-2001-7000-8000-000000000001",
                kind = PromptKind.PERMISSION,
                fingerprint = "fp_aaa",
                armDelayMs = 300,
                options = listOf(allowOnce, allowSession),
            )

        var state = PromptConfirmState().noteSeen(prompt, nowMs = 1_000L)

        // Before 300 ms arming delay: ignored!
        assertFalse(state.isArmed(prompt, nowMs = 1_150L))
        assertEquals(
            PromptConfirmState.Decision.IgnoredUnarmed,
            state.onOptionTapped(prompt, allowOnce, nowMs = 1_299L),
        )

        // At 300 ms: armed! Tapping requiresConfirm swaps in-place instead of submitting.
        assertTrue(state.isArmed(prompt, nowMs = 1_300L))
        val d1 = state.onOptionTapped(prompt, allowSession, nowMs = 1_300L)
        assertTrue(d1 is PromptConfirmState.Decision.ShowInlineConfirm)
        state = (d1 as PromptConfirmState.Decision.ShowInlineConfirm).next
        assertEquals("opt_allow_session", state.pendingOptionId(prompt))

        // Fingerprint drift automatically clears pending confirmation!
        val drifted = prompt.copy(fingerprint = "fp_bbb")
        assertNull(state.pendingOptionId(drifted))

        // Cancel clears pending confirm cleanly.
        state = state.onCancelConfirm(prompt)
        assertNull(state.pendingOptionId(prompt))

        // Re-arm and confirm submits with confirmed = true.
        state =
            (state.onOptionTapped(prompt, allowSession, nowMs = 1_400L)
                    as PromptConfirmState.Decision.ShowInlineConfirm)
                .next
        val submit =
            state.onConfirmTapped(prompt, nowMs = 1_450L) as PromptConfirmState.Decision.Submit
        assertTrue(submit.confirmed)
        assertEquals("opt_allow_session", submit.option.optionId)
        assertTrue(submit.next.isSubmitting(prompt))
    }

    @Test
    fun bosunVoiceRulesMatchArbitrationReconnectAndWatchdogTimings() {
        val self = BosunVoiceRules.DEFAULT_DEVICE
        assertTrue(
            BosunVoiceRules.micLive(
                self,
                self,
                userMuted = false,
                pushToTalk = false,
                pttHeld = false,
            ),
        )
        assertFalse(
            BosunVoiceRules.micLive(
                self,
                "ipad-app",
                userMuted = false,
                pushToTalk = false,
                pttHeld = false,
            ),
        )
        assertFalse(
            BosunVoiceRules.micLive(
                self,
                self,
                userMuted = true,
                pushToTalk = false,
                pttHeld = false,
            ),
        )
        assertFalse(
            BosunVoiceRules.micLive(
                self,
                self,
                userMuted = false,
                pushToTalk = true,
                pttHeld = false,
            ),
        )
        assertTrue(
            BosunVoiceRules.micLive(
                self,
                self,
                userMuted = false,
                pushToTalk = true,
                pttHeld = true,
            ),
        )

        // Speaker-only barge-in zeroes volume without altering active identity.
        assertEquals(
            1.0,
            BosunVoiceRules.volumeFor(self, self, speakerSilenced = false, inPhoneCall = false),
            0.0,
        )
        assertEquals(
            0.0,
            BosunVoiceRules.volumeFor(self, self, speakerSilenced = true, inPhoneCall = false),
            0.0,
        )
        assertEquals(
            0.0,
            BosunVoiceRules.volumeFor(
                self,
                "ipad-app",
                speakerSilenced = false,
                inPhoneCall = false,
            ),
            0.0,
        )

        // Inner LiveKit reconnect policy: 0 ms first, 250 ms online, 1000 ms offline, null past 60
        // s.
        assertEquals(0L, BosunVoiceRules.reconnectDelayMs(0, 0L, networkUp = true))
        assertEquals(250L, BosunVoiceRules.reconnectDelayMs(1, 500L, networkUp = true))
        assertEquals(1_000L, BosunVoiceRules.reconnectDelayMs(1, 500L, networkUp = false))
        assertNull(BosunVoiceRules.reconnectDelayMs(5, 61_000L, networkUp = true))

        // Media stall watchdog: 8 s initial, 3 s steady, 2 s post-handover.
        assertFalse(
            BosunVoiceRules.stalled(
                nowMs = 7_999L,
                watchedSinceMs = 0L,
                lastMediaMs = 0L,
                netChangedAtMs = 0L,
                networkUp = true,
            ),
        )
        assertFalse(
            BosunVoiceRules.stalled(
                nowMs = 8_999L,
                watchedSinceMs = 1_000L,
                lastMediaMs = 0L,
                netChangedAtMs = 0L,
                networkUp = true,
            ),
        )
        assertTrue(
            BosunVoiceRules.stalled(
                nowMs = 9_000L,
                watchedSinceMs = 1_000L,
                lastMediaMs = 0L,
                netChangedAtMs = 0L,
                networkUp = true,
            ),
        )
        assertFalse(
            BosunVoiceRules.stalled(
                nowMs = 12_999L,
                watchedSinceMs = 1_000L,
                lastMediaMs = 10_000L,
                netChangedAtMs = 0L,
                networkUp = true,
            ),
        )
        assertTrue(
            BosunVoiceRules.stalled(
                nowMs = 13_000L,
                watchedSinceMs = 1_000L,
                lastMediaMs = 10_000L,
                netChangedAtMs = 0L,
                networkUp = true,
            ),
        )
        assertTrue(
            BosunVoiceRules.stalled(
                nowMs = 12_500L,
                watchedSinceMs = 1_000L,
                lastMediaMs = 10_000L,
                netChangedAtMs = 10_500L,
                networkUp = true,
            ),
        )
    }
}
