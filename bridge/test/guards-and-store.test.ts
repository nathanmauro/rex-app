import { afterEach, describe, expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { assertAllowedAction } from '../src/actions.ts';
import {
  assertAllowedNamedKey,
  buildAtomicSendParts,
  detectPromptFromScreen,
  inspectDraftColorAware,
  prepareSendPayload,
  promptAnswerParts,
  verifyAndAnswerPrompt,
} from '../src/guard.ts';
import { BridgeStore } from '../src/store.ts';
import { BridgeError, type PromptCard } from '../src/types.ts';
import {
  PICKER_REVIEW,
  PICKER_SINGLE,
  PICKER_MULTI_FIRST,
  PICKER_MULTI_ON_TEXT_ROW,
  PICKER_MULTI_REPLIED,
  PICKER_MULTI_TWO_TICKED,
  PICKER_STEP_ONE,
  PICKER_STEP_ONE_CURSOR_MOVED,
  PICKER_STEP_TWO,
} from './helpers/picker-screens.ts';

const tempDirs: string[] = [];

function makeTempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'rex-bridge-test-'));

  tempDirs.push(dir);

  return dir;
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

describe('BridgeStore disk persistence (meta + idempotency)', () => {
  test('persists meta and idempotency claims across store restarts with full UUIDv7 keys', () => {
    const dir = makeTempDir();
    const idA = 'block:019af8a0-2001-7000-8000-000000000001';
    const idB = 'block:019af8a0-2002-7000-8000-000000000002';

    const store1 = new BridgeStore(dir);

    store1.patchMeta(idA, { pinned: true, unread: true, unreadCount: 3 });
    store1.patchMeta(idB, { muted: true });

    const claim = store1.checkIdempotency<{ status: string; bytesWritten: number }>(
      'send',
      'idem-1',
      { blockId: idA, text: 'hello', submit: true }
    );

    expect(claim.hit).toBe(false);
    store1.saveIdempotency('send', 'idem-1', claim.digest, { status: 'sent', bytesWritten: 6 });

    // Re-open fresh instance simulating daemon restart.
    const store2 = new BridgeStore(dir);

    expect(store2.getMeta(idA)).toMatchObject({
      pinned: true,
      muted: false,
      unread: true,
      unreadCount: 3,
    });
    expect(store2.getMeta(idB)).toMatchObject({
      pinned: false,
      muted: true,
      unread: false,
      unreadCount: 0,
    });

    const cleared = store2.patchMeta(idA, { unread: false });

    expect(cleared.unread).toBe(false);
    expect(cleared.unreadCount).toBe(0);
    expect(cleared.lastReadAt).not.toBeNull();

    // Same payload -> deduped cache hit.
    const replay = store2.checkIdempotency<{ status: string; bytesWritten: number }>(
      'send',
      'idem-1',
      { submit: true, text: 'hello', blockId: idA }
    );

    expect(replay.hit).toBe(true);

    // Different payload -> 409 duplicate_idempotency_key.
    try {
      store2.checkIdempotency('send', 'idem-1', { blockId: idA, text: 'DIFFERENT', submit: true });
      throw new Error('Expected duplicate_idempotency_key');
    } catch (err) {
      expect(err).toBeInstanceOf(BridgeError);
      expect((err as BridgeError).status).toBe(409);
      expect((err as BridgeError).code).toBe('duplicate_idempotency_key');
    }
  });
});

describe('DEC 2004 guard, atomic send, and color-aware draft check', () => {
  test('enforces mode_2004_off on multi-line text and allows flatten/override', () => {
    expect(() => prepareSendPayload('line1\nline2', false, {})).toThrow(BridgeError);

    try {
      prepareSendPayload('line1\nline2', false, {});
    } catch (err) {
      expect((err as BridgeError).code).toBe('mode_2004_off');
      expect((err as BridgeError).status).toBe(409);
    }

    expect(prepareSendPayload('line1\nline2\r\nline3', false, { flattenNewlines: true })).toBe(
      'line1 line2 line3'
    );
    expect(prepareSendPayload('line1\nline2', false, { allowUnsafeNewlines: true })).toBe(
      'line1\nline2'
    );
    expect(prepareSendPayload('line1\nline2', true, {})).toBe('line1\nline2');
    expect(prepareSendPayload('single line', false, {})).toBe('single line');
  });

  test('buildAtomicSendParts always uses enter (never return)', () => {
    const parts = buildAtomicSendParts('bun test', true);

    expect(parts).toEqual([{ paste: 'bun test' }, { key: 'enter' }]);
    expect(JSON.stringify(parts)).not.toContain('return');
  });

  test('color-aware draft check ignores dim/grey placeholders and catches bright typed text', () => {
    // Dim SGR 2 placeholder
    expect(inspectDraftColorAware('header\n\x1b[2m> Ask a follow-up…\x1b[0m')).toEqual({
      busy: false,
      draftPreview: null,
    });
    // 256-color grey placeholder
    expect(inspectDraftColorAware('❯ \x1b[38;5;242mReply or press 1–3…\x1b[0m')).toEqual({
      busy: false,
      draftPreview: null,
    });
    // Neutral RGB grey placeholder
    expect(inspectDraftColorAware('> \x1b[38;2;128;128;128mType a message\x1b[0m')).toEqual({
      busy: false,
      draftPreview: null,
    });
    // Empty shell prompt
    expect(inspectDraftColorAware('\x1b[36mdev@my-mac\x1b[0m rex-app % ')).toEqual({
      busy: false,
      draftPreview: null,
    });

    // Bright/default typed text in agent composer
    expect(inspectDraftColorAware('> bun test --fi')).toEqual({
      busy: true,
      draftPreview: 'bun test --fi',
    });

    // Typed text containing secret gets redacted
    const secretDraft = inspectDraftColorAware('> curl -H "Bearer topsecret_token_999999"');

    expect(secretDraft.busy).toBe(true);
    expect(secretDraft.draftPreview).not.toContain('topsecret_token_999999');

    // Typed text at zsh prompt
    expect(inspectDraftColorAware('\x1b[36mdev@my-mac\x1b[0m rex-app % git comm')).toEqual({
      busy: true,
      draftPreview: 'git comm',
    });
  });

  test('strict key and action allowlists fail closed', () => {
    expect(assertAllowedNamedKey('enter')).toBe('enter');
    expect(() => assertAllowedNamedKey('return')).toThrow(BridgeError);
    expect(() => assertAllowedNamedKey('rm -rf /')).toThrow(BridgeError);

    expect(() => assertAllowedAction('shell.exec')).toThrow(BridgeError);

    try {
      assertAllowedAction('pane.close', { blockId: 'block:1', confirmed: false });
      throw new Error('Expected confirm_required');
    } catch (err) {
      expect((err as BridgeError).code).toBe('confirm_required');
    }

    expect(assertAllowedAction('pane.close', { blockId: 'block:1', confirmed: true }).name).toBe(
      'pane.close'
    );
  });
});

describe('prompt detection & 300 ms arming verifier', () => {
  const sampleCard = (paintedAt: string): PromptCard => ({
    promptId: 'prompt:1',
    blockId: 'block:019af8a0-2001-7000-8000-000000000001',
    kind: 'permission',
    title: 'Permission required',
    question: 'Run bun test?',
    commandPreview: 'bun test',
    fingerprint: 'fp_abc123',
    paintedAt,
    armDelayMs: 300,
    allowCustomText: true,
    options: [
      {
        optionId: 'opt_allow_once',
        label: 'Allow once',
        shortLabel: 'Allow once',
        description: null,
        isDefault: true,
        style: 'primary',
        requiresConfirm: false,
        confirmLabel: null,
        inlineVisible: true,
      },
      {
        optionId: 'opt_allow_always',
        label: 'Always allow in session',
        shortLabel: 'Always allow',
        description: null,
        isDefault: false,
        style: 'warning',
        requiresConfirm: true,
        confirmLabel: 'Confirm allow',
        inlineVisible: true,
      },
    ],
  });

  test('rejects mismatched fingerprint and unconfirmed widening option', async () => {
    const card = sampleCard('2026-12-08T00:00:00.000Z');

    await expect(
      verifyAndAnswerPrompt({
        prompt: card,
        promptId: card.promptId,
        optionId: 'opt_allow_once',
        fingerprint: 'fp_wrong',
        readCurrentFingerprint: async () => 'fp_abc123',
        sendAnswer: async () => {},
      })
    ).rejects.toMatchObject({ code: 'prompt_changed', status: 409 });

    await expect(
      verifyAndAnswerPrompt({
        prompt: card,
        promptId: card.promptId,
        optionId: 'opt_allow_always',
        fingerprint: 'fp_abc123',
        confirmed: false,
        readCurrentFingerprint: async () => 'fp_abc123',
        sendAnswer: async () => {},
      })
    ).rejects.toMatchObject({ code: 'confirm_required', status: 409 });
  });

  test('enforces 300 ms Claude key-drop arming wait and detects prompt clearing during wait', async () => {
    let clock = 1_000;
    const slept: number[] = [];
    const paintedAt = new Date(clock - 50).toISOString(); // 50ms elapsed -> need 250ms wait
    let fp: string | null = 'fp_abc123';
    let sent = false;

    const res = await verifyAndAnswerPrompt({
      prompt: sampleCard(paintedAt),
      promptId: 'prompt:1',
      optionId: 'opt_allow_once',
      fingerprint: 'fp_abc123',
      now: () => clock,
      sleep: async (ms) => {
        slept.push(ms);
        clock += ms;
      },
      readCurrentFingerprint: async () => fp,
      sendAnswer: async () => {
        sent = true;
        fp = null;
      },
    });

    expect(sent).toBe(true);
    expect(slept).toEqual([250]);
    expect(res).toEqual({ verified: true, waitMs: 250 });

    // If prompt disappears during the 300ms wait -> 409 prompt_unarmed and NEVER writes key.
    let clock2 = 2_000;
    let reads = 0;
    let sent2 = false;

    await expect(
      verifyAndAnswerPrompt({
        prompt: sampleCard(new Date(clock2).toISOString()),
        promptId: 'prompt:1',
        optionId: 'opt_allow_once',
        fingerprint: 'fp_abc123',
        now: () => clock2,
        sleep: async (ms) => {
          clock2 += ms;
        },
        readCurrentFingerprint: async () => {
          reads += 1;

          return reads === 1 ? 'fp_abc123' : null;
        },
        sendAnswer: async () => {
          sent2 = true;
        },
      })
    ).rejects.toMatchObject({ code: 'prompt_unarmed', status: 409 });
    expect(sent2).toBe(false);
  });

  test('returns 504 prompt_verify_failed when screen stays stuck after writing key', async () => {
    let clock = 5_000;

    await expect(
      verifyAndAnswerPrompt({
        prompt: sampleCard(new Date(clock - 500).toISOString()),
        promptId: 'prompt:1',
        optionId: 'opt_allow_once',
        fingerprint: 'fp_abc123',
        now: () => clock,
        sleep: async (ms) => {
          clock += ms;
        },
        verifyTimeoutMs: 300,
        verifyPollMs: 100,
        readCurrentFingerprint: async () => 'fp_abc123',
        sendAnswer: async () => {},
      })
    ).rejects.toMatchObject({ code: 'prompt_verify_failed', status: 504 });
  });

  test('detectPromptFromScreen builds opaque optionIds and marks widening option requiresConfirm', () => {
    const screen = [
      '╭─ Permission required ─────────╮',
      '│ Bash command                  │',
      '│   bun test bridge/            │',
      '│ ❯ 1. Allow once               │',
      '│   2. Always allow in session  │',
      '│   3. Deny                     │',
      '╰───────────────────────────────╯',
    ].join('\n');

    const detected = detectPromptFromScreen('block:1', screen, 'blocked', 'permission');

    expect(detected).not.toBeNull();
    expect(detected!.card.options).toHaveLength(3);
    expect(detected!.card.options[0]!.optionId).not.toBe('1');
    expect(detected!.card.options[0]!.requiresConfirm).toBe(false);
    expect(detected!.card.options[1]!.requiresConfirm).toBe(true);
    expect(detected!.card.options[2]!.style).toBe('danger');
    expect(detected!.keyMap.get(detected!.card.options[0]!.optionId)).toEqual([{ text: '1' }]);
  });

  // Nathan, 2026-12-10, on a three-question picker: "I wasn't able to choose anything.. when I
  // clicked one it didn't do anything.. not sure if that was due to me starting the chooser on
  // the Mac". The card also showed the tab strip where the question belongs.
  test('a multi-question picker yields the real question, not its tab strip', () => {
    const detected = detectPromptFromScreen('herdr:t1', PICKER_STEP_ONE, 'blocked', 'question')!;

    expect(detected.card.title).toBe('Question · 0 of 3 answered');
    expect(detected.card.question).toBe(
      'Which fruit should the test pick, given that this question text is deliberately long ' +
        'enough to wrap onto a second line of the terminal picker?'
    );
    expect(detected.card.options.map((opt) => opt.label)).toEqual([
      'Apple (Recommended)',
      'Banana',
      'Cherry',
    ]);
    expect(detected.card.options[1]!.description).toBe('Soft, yellow, and easy to peel.');
    expect(detected.card.options.every((opt) => !opt.requiresConfirm)).toBe(true);
  });

  test('moving the selection on the Mac keeps the same prompt', () => {
    const before = detectPromptFromScreen('herdr:t1', PICKER_STEP_ONE, 'blocked', 'question')!;
    const after = detectPromptFromScreen(
      'herdr:t1',
      PICKER_STEP_ONE_CURSOR_MOVED,
      'blocked',
      'question',
      before.card
    )!;

    expect(after.card.fingerprint).toBe(before.card.fingerprint);
    expect(after.card.promptId).toBe(before.card.promptId);
    expect(after.card.options.map((opt) => opt.optionId)).toEqual(
      before.card.options.map((opt) => opt.optionId)
    );
  });

  test('each picker step is its own prompt, down to the review step', () => {
    const one = detectPromptFromScreen('herdr:t1', PICKER_STEP_ONE, 'blocked', 'question')!;
    const two = detectPromptFromScreen('herdr:t1', PICKER_STEP_TWO, 'blocked', 'question')!;
    const review = detectPromptFromScreen('herdr:t1', PICKER_REVIEW, 'blocked', 'question')!;

    expect(two.card.promptId).not.toBe(one.card.promptId);
    expect(two.card.title).toBe('Question · 1 of 3 answered');
    expect(two.card.question).toBe('Which color?');
    expect(two.card.options.map((opt) => opt.label)).toEqual(['Red', 'Green']);

    expect(review.card.title).toBe('Review answers');
    expect(review.card.question).toBe('Fruit:  Banana\nColor:  hi\nSize:   Small');
    expect(review.card.options.map((opt) => opt.label)).toEqual(['Submit answers', 'Cancel']);
    expect(review.card.allowCustomText).toBe(false);
  });

  test('a single-question picker drops its header chip from the question', () => {
    const detected = detectPromptFromScreen('herdr:t1', PICKER_SINGLE, 'blocked', 'question')!;

    expect(detected.card.title).toBe('Question');
    expect(detected.card.question).toBe('Run it again?');
    expect(detected.card.options.map((opt) => opt.label)).toEqual(['Yes', 'No']);
  });

  test('a typed reply goes to the free-text row of a question, never to a choice', () => {
    const step = detectPromptFromScreen('herdr:t1', PICKER_STEP_ONE, 'blocked', 'question')!;
    const first = step.card.options[0]!;

    expect(step.card.allowCustomText).toBe(true);
    expect(promptAnswerParts(step, first)).toEqual([{ text: '1' }]);
    expect(promptAnswerParts(step, first, '  a pear  ')).toEqual([
      { text: '4' },
      { paste: 'a pear' },
      { key: 'enter' },
    ]);

    // The review step has no input: a reply must not ride along with "Submit answers".
    const review = detectPromptFromScreen('herdr:t1', PICKER_REVIEW, 'blocked', 'question')!;

    expect(promptAnswerParts(review, review.card.options[0]!, 'a pear')).toEqual([{ text: '1' }]);
  });

  // Nathan, 2026-12-11, after a three-question picker whose last question was multi-select:
  // "I missed that picker I think.. and I need to answer. I'm pretty sure it had a dismiss
  // button where the next was and I couldn't". The card had no Next, so Dismiss was all there was.
  test('a multi-select question offers its rows as toggles and Next as a button', () => {
    const detected = detectPromptFromScreen('herdr:t1', PICKER_MULTI_FIRST, 'blocked', 'question')!;
    const options = detected.card.options;

    expect(detected.card.question).toBe('Which fruits do you like?');
    expect(options.map((opt) => opt.label)).toEqual(['☐ Apple', '☐ Banana', '☐ Cherry', 'Next']);
    expect(options[1]!.description).toBe('Soft, easy to grab, and high in potassium');
    expect(options.map((opt) => opt.style)).toEqual(['default', 'default', 'default', 'primary']);
    expect(options[3]!.inlineVisible).toBe(true);

    // A digit toggles its row; Next is four Downs from the first row, then Enter.
    expect(promptAnswerParts(detected, options[2]!)).toEqual([{ text: '3' }]);
    expect(promptAnswerParts(detected, options[3]!)).toEqual([
      { key: 'down' },
      { key: 'down' },
      { key: 'down' },
      { key: 'down' },
      { key: 'enter' },
    ]);
  });

  test('ticking a box repaints the card with the box ticked', () => {
    const before = detectPromptFromScreen('herdr:t1', PICKER_MULTI_FIRST, 'blocked', 'question')!;
    const after = detectPromptFromScreen(
      'herdr:t1',
      PICKER_MULTI_TWO_TICKED,
      'blocked',
      'question',
      before.card
    )!;

    expect(after.card.fingerprint).not.toBe(before.card.fingerprint);
    expect(after.card.title).toBe('Question · 1 of 2 answered');
    expect(after.card.options.map((opt) => opt.label)).toEqual([
      '☑ Apple',
      '☐ Banana',
      '☑ Cherry',
      'Next',
    ]);

    // Seen live: a ticked box marks the last tab answered while its question is still up, and
    // the card called that "Review answers".
    const lastQuestion = detectPromptFromScreen(
      'herdr:t1',
      PICKER_MULTI_TWO_TICKED.replace('Color   Submit', 'Color ✔   Submit'),
      'blocked',
      'question'
    )!;

    expect(lastQuestion.card.title).toBe('Question · 2 of 2 answered');
  });

  test('a digit is never typed into the free-text row of a multi-select question', () => {
    const detected = detectPromptFromScreen(
      'herdr:t1',
      PICKER_MULTI_ON_TEXT_ROW,
      'blocked',
      'question'
    )!;
    const options = detected.card.options;

    expect(options.map((opt) => opt.label)).toEqual([
      '☐ Cheese',
      '☑ Mushroom',
      '☐ Olive',
      'Submit',
    ]);

    // The cursor leaves the input before the digit, and Submit is one Down away.
    expect(promptAnswerParts(detected, options[0]!)).toEqual([{ key: 'up' }, { text: '1' }]);
    expect(promptAnswerParts(detected, options[3]!)).toEqual([{ key: 'down' }, { key: 'enter' }]);

    // A typed reply is already on its row: clear what is there, then type.
    expect(promptAnswerParts(detected, options[0]!, 'a pear')).toEqual([
      { key: 'ctrl+u' },
      { paste: 'a pear' },
      { key: 'enter' },
    ]);
  });

  test('a typed reply to a multi-select question becomes a row that can be unticked', () => {
    const first = detectPromptFromScreen('herdr:t1', PICKER_MULTI_FIRST, 'blocked', 'question')!;

    expect(first.card.allowCustomText).toBe(true);
    expect(promptAnswerParts(first, first.card.options[0]!, 'a pear')).toEqual([
      { key: 'down' },
      { key: 'down' },
      { key: 'down' },
      { key: 'ctrl+u' },
      { paste: 'a pear' },
      { key: 'enter' },
    ]);

    const replied = detectPromptFromScreen(
      'herdr:t1',
      PICKER_MULTI_REPLIED,
      'blocked',
      'question'
    )!;
    const options = replied.card.options;

    expect(options.map((opt) => opt.label)).toEqual([
      '☐ Cheese',
      '☑ Mushroom',
      '☐ Olive',
      '☑ pear',
      'Submit',
    ]);

    // The cursor is on Submit: Enter alone confirms, and a new reply goes one row up. Submit
    // ignores digits, so a toggle first climbs past the input to a choice.
    expect(promptAnswerParts(replied, options[4]!)).toEqual([{ key: 'enter' }]);
    expect(promptAnswerParts(replied, options[1]!)).toEqual([
      { key: 'up' },
      { key: 'up' },
      { text: '2' },
    ]);
    expect(promptAnswerParts(replied, options[0]!, 'a plum')).toEqual([
      { key: 'up' },
      { key: 'ctrl+u' },
      { paste: 'a plum' },
      { key: 'enter' },
    ]);
  });

  test('a Claude Code permission prompt reads as tool, purpose, command and ask', () => {
    // Seen 2026-12-11 on a phone notification: the question was the dashed rule itself and
    // the command preview said "Do you want to proceed?".
    const screen = [
      '⏺ I will create the file.',
      '',
      '──────────────────────────────────────────────────────────│',
      ' Bash command                                             │',
      ' Create empty probe-one.txt in the working directory      │',
      '                                                          │',
      '╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌│',
      ' touch probe-one.txt                                      │',
      '╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌│',
      '                                                          │',
      ' Do you want to proceed?                                  │',
      ' ❯ 1. Yes                                                 │',
      '   2. Yes, and always allow access to /tmp/probe from this project',
      '   3. Yes, and switch to auto mode · auto mode handles these prompts for you',
      '   4. No                                                  │',
      '                                                          │',
      ' tab to amend · ctrl+x r to report unwanted prompt · esc to cancel',
    ].join('\n');
    const { card } = detectPromptFromScreen('block:1', screen, 'blocked', 'permission')!;

    expect(card.title).toBe('Bash command');
    expect(card.question).toBe(
      'Create empty probe-one.txt in the working directory\nDo you want to proceed?'
    );
    expect(card.commandPreview).toBe('touch probe-one.txt');
    expect(card.options.map((opt) => opt.label)).toEqual([
      'Yes',
      'Yes, and always allow access to /tmp/probe from this project',
      'Yes, and switch to auto mode · auto mode handles these prompts for you',
      'No',
    ]);
  });

  test('a long diff between the rules is cut to its first lines', () => {
    const diff = Array.from({ length: 9 }, (_, i) => ` ${i + 1} + line ${i + 1}`);
    const screen = [
      '────────────────────────────────',
      ' Edit file',
      ' notes.md',
      '╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌',
      ...diff,
      '╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌',
      ' Do you want to make this edit to notes.md?',
      ' ❯ 1. Yes',
      '   2. No',
    ].join('\n');
    const { card } = detectPromptFromScreen('block:1', screen, 'blocked', 'permission')!;

    expect(card.title).toBe('Edit file');
    expect(card.question).toBe('notes.md\nDo you want to make this edit to notes.md?');
    expect(card.commandPreview).toBe(
      ['1 + line 1', '2 + line 2', '3 + line 3', '4 + line 4', '…'].join('\n')
    );
  });

  test('a dashed rule is never the question, even without its pair on screen', () => {
    const screen = [
      ' touch probe-one.txt',
      '╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌',
      ' Do you want to proceed?',
      ' ❯ 1. Yes',
      '   2. No',
    ].join('\n');
    const { card } = detectPromptFromScreen('block:1', screen, 'blocked', 'permission')!;

    expect(card.question).toBe('touch probe-one.txt');
    expect(card.commandPreview).toBe('Do you want to proceed?');
  });

  test('a typed reply to a permission prompt still follows the chosen option', () => {
    const screen = ['Do you want to proceed?', '❯ 1. Yes', '  2. No, and tell Claude why'].join(
      '\n'
    );
    const detected = detectPromptFromScreen('block:1', screen, 'blocked', 'permission')!;

    expect(promptAnswerParts(detected, detected.card.options[1]!, 'use bun')).toEqual([
      { text: '2' },
      { paste: 'use bun' },
      { key: 'enter' },
    ]);
  });
});
