package dev.nathan.rex

import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptKind
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PromptOptionStyle
import dev.nathan.rex.model.StateCounts
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.transport.ConnectionPhase
import dev.nathan.rex.transport.ConnectionStatus
import dev.nathan.rex.transport.TransportEvent
import dev.nathan.rex.watch.AgentTally
import dev.nathan.rex.watch.NoticeAction
import dev.nathan.rex.watch.PromptNoticePlanner
import dev.nathan.rex.watch.PromptWatchBoard
import dev.nathan.rex.watch.PromptWatchBoard.Tap
import dev.nathan.rex.watch.WatchStatus
import dev.nathan.rex.watch.watchKey
import dev.nathan.rex.watch.watchStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Nathan, 2026-12-11: "make the boatswain actions actionable from a widget or something", and of
 * the options offered he picked prompts in a notification. These pin what such a notification
 * carries and when it makes a sound, with no phone involved.
 */
class PromptWatchBoardTest {
    private val yes = option("yes", "Yes", PromptOptionStyle.PRIMARY)
    private val always = option("always", "Yes, always", PromptOptionStyle.WARNING, confirm = true)
    private val no = option("no", "No", PromptOptionStyle.DANGER)

    private fun option(
        id: String,
        label: String = id,
        style: PromptOptionStyle = PromptOptionStyle.DEFAULT,
        confirm: Boolean = false,
    ) =
        PromptOption(
            optionId = id,
            label = label,
            shortLabel = label,
            style = style,
            requiresConfirm = confirm,
            confirmLabel = if (confirm) "Confirm allow" else null,
        )

    private fun permission(fingerprint: String = "f1", question: String = "Run rm -rf build?") =
        PromptCard(
            promptId = "p-$fingerprint",
            blockId = "herdr:t1",
            kind = PromptKind.PERMISSION,
            title = "Bash",
            question = question,
            commandPreview = "rm -rf build",
            fingerprint = fingerprint,
            allowCustomText = true,
            options = listOf(yes, always, no),
        )

    private fun question(
        options: List<PromptOption>,
        allowCustomText: Boolean = true,
        fingerprint: String = "q1",
    ) =
        PromptCard(
            promptId = "p-$fingerprint",
            blockId = "herdr:t1",
            kind = PromptKind.QUESTION,
            title = "Scope",
            question = "Which one first?",
            fingerprint = fingerprint,
            allowCustomText = allowCustomText,
            options = options,
        )

    private fun block(
        prompt: PromptCard?,
        muted: Boolean = false,
        id: String = "herdr:t1",
        state: BlockState = BlockState.IDLE,
        lastWords: String = "",
    ) =
        BlockSummary(
            blockId = id,
            sessionId = "s1",
            windowId = "w1",
            sessionLabel = "rex-app",
            windowLabel = "watch-service",
            prompt = prompt?.copy(blockId = id),
            muted = muted,
            state = state,
            lastWords = lastWords,
        )

    /** Blocked with nothing parsed to answer from, the way a folder-trust menu arrives. */
    private fun cardless(lastWords: String = "") =
        block(prompt = null, state = BlockState.BLOCKED, lastWords = lastWords)

    private fun snapshot(vararg blocks: BlockSummary) =
        TransportEvent.Snapshot(StateSnapshot(blocks = blocks.toList()))

    private fun upsert(block: BlockSummary) =
        TransportEvent.BlockUpsert(
            revision = 1,
            block = block,
            attentionCount = 0,
            counts = StateCounts(),
        )

    private fun boardWith(prompt: PromptCard): PromptWatchBoard {
        val board = PromptWatchBoard()

        board.apply(snapshot(block(prompt)))
        board.sync(appVisible = false)

        return board
    }

    // What the notification carries.

    @Test
    fun aPermissionKeepsYesAndNoAndTheReplyWhenThreeButtonsAreAllThereIs() {
        val notice = PromptNoticePlanner.plan(block(permission()), permission())

        assertEquals(
            listOf(
                NoticeAction.Answer("yes", "Yes"),
                NoticeAction.Answer("no", "No"),
                NoticeAction.Reply("Say no and tell the agent what to do…"),
            ),
            notice.actions,
        )
        assertEquals("rex-app · watch-service", notice.title)
        assertEquals("Bash", notice.header)
        assertEquals("Run rm -rf build?", notice.text)
        assertEquals("Run rm -rf build?\nrm -rf build\nAlso in Rex: Yes, always", notice.detail)
    }

    @Test
    fun aQuestionWithoutAFreeTextRowUsesAllThreeButtonsInMenuOrder() {
        val options = listOf(option("a"), option("b"), option("c"))
        val prompt = question(options, allowCustomText = false)
        val notice = PromptNoticePlanner.plan(block(prompt), prompt)

        assertEquals(
            listOf(
                NoticeAction.Answer("a", "a"),
                NoticeAction.Answer("b", "b"),
                NoticeAction.Answer("c", "c"),
            ),
            notice.actions,
        )
        assertEquals("Which one first?", notice.detail)
    }

    @Test
    fun aLongQuestionSaysHowManyOptionsOnlyRexShows() {
        val prompt = question(listOf(option("a"), option("b"), option("c"), option("d")))
        val notice = PromptNoticePlanner.plan(block(prompt), prompt)

        assertEquals(
            listOf(
                NoticeAction.Answer("a", "a"),
                NoticeAction.Answer("b", "b"),
                NoticeAction.Reply("Type your own answer…"),
            ),
            notice.actions,
        )
        assertTrue(notice.detail.endsWith("Also in Rex: c · d"))
    }

    @Test
    fun aMultiSelectPickerOffersNoButtons() {
        val prompt = question(listOf(option("a", "☐ Tests"), option("b", "☑ Docs"), option("n")))
        val notice = PromptNoticePlanner.plan(block(prompt), prompt)

        assertEquals(emptyList<NoticeAction>(), notice.actions)
        assertTrue(notice.detail.endsWith("Pick several: open Rex."))
    }

    @Test
    fun theTitleIsTheSpaceAndTheSessionNameAsTheSessionScreenShowsThem() {
        val named = block(permission()).copy(title = "Rex-app voice input polish")
        val long =
            option("x", "Yes, and always allow access to /private/tmp/probe from this project")
        val prompt = question(listOf(option("a"), option("b"), long))

        assertEquals(
            "rex-app · Rex-app voice input polish",
            PromptNoticePlanner.plan(named, permission()).title,
        )
        assertTrue(
            PromptNoticePlanner.plan(named, prompt)
                .detail
                .endsWith("Also in Rex: Yes, and always allow access to /private…"),
        )
    }

    // When it makes a sound.

    @Test
    fun aNewPromptAlertsOnceAndARepaintOfItDoesNot() {
        val board = PromptWatchBoard()

        board.apply(snapshot(block(permission("f1"))))

        val first = board.sync(appVisible = false)

        assertEquals(listOf(true), first.post.map { it.alert })
        assertEquals(
            emptyList<String>(),
            board.sync(appVisible = false).post.map { it.notice.text },
        )

        // Same question, new screen fingerprint: the buttons change, the phone stays quiet.
        board.apply(upsert(block(permission("f2"))))

        val repaint = board.sync(appVisible = false)

        assertEquals(listOf(false), repaint.post.map { it.alert })
        assertEquals(listOf(true), repaint.post.map { it.loud })
        assertEquals(permission("f2").watchKey(), repaint.post.single().notice.promptKey)
    }

    @Test
    fun aPromptThatArrivesWhileRexIsOnScreenIsPostedQuietly() {
        val board = PromptWatchBoard()

        board.apply(snapshot(block(permission())))

        val posting = board.sync(appVisible = true).post.single()

        assertFalse(posting.alert)
        assertFalse(posting.loud)

        // Leaving Rex does not announce what was already seen there.
        assertTrue(board.sync(appVisible = false).post.isEmpty())
    }

    @Test
    fun aDifferentQuestionOnTheSameBlockAlertsAgain() {
        val board = boardWith(permission("f1"))

        board.apply(upsert(block(permission("f2", question = "Push to main?"))))

        assertEquals(listOf(true), board.sync(appVisible = false).post.map { it.alert })
    }

    @Test
    fun aMutedBlockIsLeftAloneUntilItIsUnmuted() {
        val board = PromptWatchBoard()

        board.apply(snapshot(block(permission(), muted = true)))
        assertTrue(board.sync(appVisible = false).post.isEmpty())

        board.apply(TransportEvent.MetaUpdated(2, "herdr:t1", BlockMeta(muted = false)))
        assertEquals(1, board.sync(appVisible = false).post.size)
    }

    @Test
    fun anAnsweredOrRemovedPromptTakesItsNotificationDown() {
        val board = boardWith(permission())

        board.apply(upsert(block(prompt = null)))
        assertEquals(listOf("herdr:t1"), board.sync(appVisible = false).cancel)

        board.apply(upsert(block(permission())))
        board.sync(appVisible = false)
        board.apply(TransportEvent.BlockRemoved(3, "herdr:t1", "s1", "w1", 0, StateCounts()))
        assertEquals(listOf("herdr:t1"), board.sync(appVisible = false).cancel)
        assertEquals(0, board.waitingCount)
    }

    // What a tap means.

    @Test
    fun aPlainOptionIsSentAndItsNotificationGoesAwayBeforeTheBridgeCatchesUp() {
        val prompt = permission()
        val board = boardWith(prompt)
        val tap = board.onAnswerTapped("herdr:t1", prompt.watchKey(), "yes")

        assertEquals(Tap.Send(prompt, yes, confirmed = false), tap)
        assertEquals(Tap.Ignored, board.onAnswerTapped("herdr:t1", prompt.watchKey(), "no"))

        board.onAnswerSent(prompt)
        assertEquals(listOf("herdr:t1"), board.sync(appVisible = false).cancel)

        // The same command asked again after that answer is a new ask.
        board.apply(upsert(block(permission("f2"))))
        assertEquals(listOf(true), board.sync(appVisible = false).post.map { it.alert })
    }

    @Test
    fun aWideningOptionAsksAgainInPlaceBeforeItIsSent() {
        val prompt = permission()
        val board = boardWith(prompt)
        val key = prompt.watchKey()

        assertEquals(Tap.Rerender, board.onAnswerTapped("herdr:t1", key, "always"))

        val confirming = board.sync(appVisible = false).post.single()

        assertFalse(confirming.alert)
        assertEquals("Yes, always?", confirming.notice.text)
        assertEquals(
            listOf(NoticeAction.Confirm("always", "Confirm allow"), NoticeAction.CancelConfirm),
            confirming.notice.actions,
        )

        assertEquals(Tap.Rerender, board.onCancelConfirm(key))
        assertEquals("Run rm -rf build?", board.sync(appVisible = false).post.single().notice.text)

        board.onAnswerTapped("herdr:t1", key, "always")
        assertEquals(
            Tap.Send(prompt, always, confirmed = true),
            board.onConfirmTapped("herdr:t1", key),
        )
    }

    @Test
    fun anInlineReplyRidesOnTheRefusalAndAnEmptyOneSendsNothing() {
        val prompt = permission()
        val board = boardWith(prompt)
        val key = prompt.watchKey()

        assertEquals(Tap.Rerender, board.onReply("herdr:t1", key, "   "))
        assertEquals(
            Tap.Send(prompt, no, confirmed = true, customText = "use trash instead"),
            board.onReply("herdr:t1", key, " use trash instead "),
        )
    }

    @Test
    fun aTapOnAPromptThatWasRepaintedIsStale() {
        val board = boardWith(permission("f1"))

        board.apply(upsert(block(permission("f2"))))

        assertEquals(
            Tap.Stale,
            board.onAnswerTapped("herdr:t1", permission("f1").watchKey(), "yes"),
        )
        assertEquals(Tap.Stale, board.onReply("herdr:t1", permission("f1").watchKey(), "hi"))
        assertEquals(Tap.Stale, board.onAnswerTapped("herdr:gone", "k", "yes"))
    }

    @Test
    fun aFailedAnswerSaysSoOnTheNotificationAndCanBeTriedAgain() {
        val prompt = permission()
        val board = boardWith(prompt)
        val key = prompt.watchKey()

        board.onAnswerTapped("herdr:t1", key, "yes")
        board.onAnswerFailed(prompt, yes, code = null, message = "timeout")

        val notice = board.sync(appVisible = false).post.single().notice

        assertEquals("timeout", notice.text)
        assertTrue(notice.detail.startsWith("timeout\nRun rm -rf build?"))
        assertEquals(
            Tap.Send(prompt, yes, confirmed = false),
            board.onAnswerTapped("herdr:t1", key, "yes"),
        )
    }

    @Test
    fun aBridgeThatWantsAConfirmGetsTheConfirmStep() {
        val prompt = permission()
        val board = boardWith(prompt)

        board.onAnswerTapped("herdr:t1", prompt.watchKey(), "yes")
        board.onAnswerFailed(prompt, yes, code = "confirm_required", message = "confirm")

        val actions = board.sync(appVisible = false).post.single().notice.actions

        assertEquals(NoticeAction.Confirm("yes", "Confirm"), actions.first())
    }

    @Test
    fun aSwipedPromptStaysAwayUntilTheBlockAsksSomethingElse() {
        val board = boardWith(permission("f1"))

        board.onSwipedAway("herdr:t1", permission("f1").watchKey())
        assertTrue(board.sync(appVisible = false).post.isEmpty())

        board.apply(upsert(block(permission("f2"))))
        assertTrue(board.sync(appVisible = false).post.isEmpty())

        board.apply(upsert(block(permission("f3", question = "Push to main?"))))
        assertEquals(listOf(true), board.sync(appVisible = false).post.map { it.alert })
    }

    @Test
    fun aTapBeforeTheFirstSnapshotCannotBeJudgedYet() {
        val board = PromptWatchBoard()

        assertFalse(board.hasRoster)

        board.apply(snapshot())
        assertTrue(board.hasRoster)
    }

    // The status notification and its Live Update chip.

    private fun agent(id: String, state: BlockState, muted: Boolean = false) =
        BlockSummary(
            blockId = id,
            sessionId = "s1",
            windowId = "w1",
            title = id,
            state = state,
            muted = muted,
        )

    private val up = ConnectionStatus(phase = ConnectionPhase.CONNECTED, hostName = "my-mac")

    @Test
    fun waitingBeatsWorkingOnTheChipAndMutedSessionsDoNotCount() {
        val board = PromptWatchBoard()

        board.apply(
            snapshot(
                agent("jamf", BlockState.BLOCKED),
                agent("intel", BlockState.WORKING),
                agent("noisy", BlockState.BLOCKED, muted = true),
                agent("idle", BlockState.IDLE),
            ),
        )

        val status = watchStatus(up, board.tally(nowMs = 0), liveChip = true)

        assertEquals(WatchStatus("1 agent waiting on you", "jamf", chip = "1 wait"), status)
    }

    @Test
    fun busyAgentsAreCountedAndNamedUpToThree() {
        val board = PromptWatchBoard()
        val names = listOf("a", "b", "c", "d", "e")

        board.apply(snapshot(*names.map { agent(it, BlockState.WORKING) }.toTypedArray()))

        val status = watchStatus(up, board.tally(nowMs = 0), liveChip = true)

        assertEquals(WatchStatus("5 agents working", "a, b, c, +2", chip = "5 busy"), status)
    }

    @Test
    fun doneIsAMomentAfterTheLastBusyAgentFinishes() {
        val board = PromptWatchBoard()

        board.apply(snapshot(agent("a", BlockState.WORKING)))
        board.tally(nowMs = 1_000)
        board.apply(upsert(agent("a", BlockState.DONE)))

        val done = watchStatus(up, board.tally(nowMs = 5_000), liveChip = true)

        assertEquals(WatchStatus("All agents done", "Watching my-mac", chip = "Done"), done)
        assertEquals(5_000 + PromptWatchBoard.DONE_LINGER_MS, board.doneUntilMs)

        val later = board.tally(nowMs = 5_000 + PromptWatchBoard.DONE_LINGER_MS)

        assertEquals(
            WatchStatus("Rex prompt watch", "Watching my-mac", chip = null),
            watchStatus(up, later, liveChip = true),
        )
    }

    @Test
    fun aWatchThatHasSeenNoWorkNeverSaysDone() {
        val board = PromptWatchBoard()

        board.apply(snapshot(agent("a", BlockState.DONE), agent("b", BlockState.IDLE)))

        assertFalse(board.tally(nowMs = 0).justFinished)
    }

    @Test
    fun noChipWhenItIsSwitchedOffOrTheBridgeIsOutOfReach() {
        val tally = AgentTally(waiting = listOf("jamf"))
        val down = up.copy(phase = ConnectionPhase.UNREACHABLE)

        assertEquals(
            WatchStatus("1 agent waiting on you", "jamf", chip = null),
            watchStatus(up, tally, liveChip = false),
        )
        assertEquals(
            WatchStatus("Rex prompt watch", "Can't reach my-mac. Is Tailscale on?", chip = null),
            watchStatus(down, tally, liveChip = true),
        )
        assertEquals(
            "Connecting to my-mac…",
            watchStatus(up.copy(phase = ConnectionPhase.RECONNECTING), tally, true).text,
        )
    }

    // A wait with no card: Claude Code's folder-trust menu blocks a session and parses as nothing.

    private val grace = PromptWatchBoard.CARDLESS_GRACE_MS

    @Test
    fun `a session blocked with no card is announced once the grace is over`() {
        val board = PromptWatchBoard()

        board.apply(snapshot(cardless(lastWords = "Do you trust this folder?")))

        assertTrue(board.sync(appVisible = false, nowMs = 1_000).post.isEmpty())
        assertEquals(1_000 + grace, board.cardlessDueAtMs)

        val posting = board.sync(appVisible = false, nowMs = 1_000 + grace).post.single()

        assertTrue(posting.alert)
        assertEquals("Waiting on you in the terminal", posting.notice.text)
        assertTrue(posting.notice.detail.endsWith("Do you trust this folder?"))
        assertTrue(posting.notice.actions.isEmpty())
        assertTrue(posting.notice.opensTerminal)
        assertEquals(null, board.cardlessDueAtMs)
    }

    @Test
    fun `a card that is read within the grace is the only thing announced`() {
        val board = PromptWatchBoard()

        board.apply(snapshot(cardless()))
        board.sync(appVisible = false, nowMs = 0)

        board.apply(upsert(block(permission(), state = BlockState.BLOCKED)))

        val posting = board.sync(appVisible = false, nowMs = 900).post.single()

        assertTrue(posting.alert)
        assertEquals("Run rm -rf build?", posting.notice.text)
        assertFalse(posting.notice.opensTerminal)
        assertEquals(null, board.cardlessDueAtMs)
    }

    @Test
    fun `a card that stops parsing mid-wait and comes back does not make a sound`() {
        val board = PromptWatchBoard()

        board.apply(snapshot(block(permission(), state = BlockState.BLOCKED)))
        assertTrue(board.sync(appVisible = false, nowMs = 0).post.single().alert)

        board.apply(upsert(cardless()))
        board.sync(appVisible = false, nowMs = 1_000)

        val plain = board.sync(appVisible = false, nowMs = 1_000 + grace).post.single()

        assertFalse(plain.alert)
        assertTrue(plain.notice.opensTerminal)

        board.apply(upsert(block(permission(), state = BlockState.BLOCKED)))

        assertFalse(board.sync(appVisible = false, nowMs = 9_000).post.single().alert)
    }

    @Test
    fun `a cardless wait is cancelled when the session moves on and is new the next time`() {
        val board = PromptWatchBoard()

        board.apply(snapshot(cardless()))
        board.sync(appVisible = false, nowMs = 0)
        board.sync(appVisible = false, nowMs = grace)

        board.apply(upsert(block(prompt = null, state = BlockState.WORKING)))

        assertEquals(listOf("herdr:t1"), board.sync(appVisible = false, nowMs = grace + 500).cancel)

        board.apply(upsert(cardless()))
        board.sync(appVisible = false, nowMs = 20_000)

        assertTrue(board.sync(appVisible = false, nowMs = 20_000 + grace).post.single().alert)
    }

    @Test
    fun `a swiped cardless wait stays quiet and a muted one is never posted`() {
        val board = PromptWatchBoard()

        board.apply(snapshot(cardless()))
        board.sync(appVisible = false, nowMs = 0)

        val notice = board.sync(appVisible = false, nowMs = grace).post.single().notice

        board.onSwipedAway(notice.blockId, notice.promptKey)
        board.apply(upsert(cardless(lastWords = "repainted")))

        assertTrue(board.sync(appVisible = false, nowMs = grace + 5_000).post.isEmpty())

        val muted = PromptWatchBoard()

        muted.apply(snapshot(cardless().copy(muted = true)))
        muted.sync(appVisible = false, nowMs = 0)

        assertTrue(muted.sync(appVisible = false, nowMs = grace).post.isEmpty())
    }
}
