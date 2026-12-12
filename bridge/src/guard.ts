// Guarded send helpers (DEC 2004, color-aware pre-write draft check, atomic terminal.input),
// strict NamedKey allowlist, and server-side prompt detection/verification (300 ms arming guard).

import { createHash } from 'node:crypto';
import type { RexTerminalInputPart } from './rex-client.ts';
import type { BlockState, NamedKey, PromptCard, PromptKind, PromptOption } from './types.ts';
import { BridgeError, MAX_SEND_TEXT_BYTES, redactSecrets, stripAnsi } from './types.ts';

export const DEFAULT_PROMPT_ARM_DELAY_MS = 300;
export const DEFAULT_PROMPT_VERIFY_TIMEOUT_MS = 1_500;
export const DEFAULT_PROMPT_VERIFY_POLL_MS = 100;

export const ALLOWED_NAMED_KEYS = new Set<NamedKey>([
  'enter',
  'escape',
  'tab',
  'shift+tab',
  'backspace',
  'up',
  'down',
  'left',
  'right',
  'home',
  'end',
  'pageup',
  'pagedown',
  'ctrl+c',
  'ctrl+d',
  'ctrl+z',
  'ctrl+l',
  'ctrl+a',
  'ctrl+e',
  'ctrl+u',
  'ctrl+w',
  'ctrl+r',
  'space',
  'y',
  'n',
]);

// Rex key names strictly use `enter` (never `return`).
const NAMED_KEY_TO_REX_PARTS: Record<NamedKey, RexTerminalInputPart[]> = {
  enter: [{ key: 'enter' }],
  escape: [{ key: 'escape' }],
  tab: [{ key: 'tab' }],
  'shift+tab': [{ key: 'shift+tab' }],
  backspace: [{ key: 'backspace' }],
  up: [{ key: 'up' }],
  down: [{ key: 'down' }],
  left: [{ key: 'left' }],
  right: [{ key: 'right' }],
  home: [{ key: 'home' }],
  end: [{ key: 'end' }],
  pageup: [{ key: 'pageup' }],
  pagedown: [{ key: 'pagedown' }],
  'ctrl+c': [{ key: 'ctrl+c' }],
  'ctrl+d': [{ key: 'ctrl+d' }],
  'ctrl+z': [{ key: 'ctrl+z' }],
  'ctrl+l': [{ key: 'ctrl+l' }],
  'ctrl+a': [{ key: 'ctrl+a' }],
  'ctrl+e': [{ key: 'ctrl+e' }],
  'ctrl+u': [{ key: 'ctrl+u' }],
  'ctrl+w': [{ key: 'ctrl+w' }],
  'ctrl+r': [{ key: 'ctrl+r' }],
  space: [{ text: ' ' }],
  y: [{ text: 'y' }],
  n: [{ text: 'n' }],
};

export function assertAllowedNamedKey(key: string): NamedKey {
  if (!ALLOWED_NAMED_KEYS.has(key as NamedKey)) {
    throw new BridgeError('verb_not_allowed', `Key "${key}" is not in the allowed key list.`);
  }

  return key as NamedKey;
}

export function namedKeyToRexParts(key: NamedKey): RexTerminalInputPart[] {
  return NAMED_KEY_TO_REX_PARTS[key];
}

export function assertSendPayloadSize(text: string): void {
  const bytes = Buffer.byteLength(text, 'utf8');

  if (bytes > MAX_SEND_TEXT_BYTES) {
    throw new BridgeError(
      'payload_too_large',
      `Send text exceeds ${MAX_SEND_TEXT_BYTES} byte limit.`
    );
  }
}

export function prepareSendPayload(
  text: string,
  mode2004: boolean,
  opts: { flattenNewlines?: boolean; allowUnsafeNewlines?: boolean }
): string {
  const hasNewline = /[\r\n]/.test(text);

  if (hasNewline && !mode2004) {
    if (opts.flattenNewlines) {
      return text.replace(/\r?\n+/g, ' ').replace(/\r+/g, ' ');
    }

    if (!opts.allowUnsafeNewlines) {
      throw new BridgeError(
        'mode_2004_off',
        'Multi-line paste refused because DEC bracketed paste mode 2004 is OFF. Flatten newlines or retry with allowUnsafeNewlines.'
      );
    }
  }

  if (opts.flattenNewlines) {
    return text.replace(/\r?\n+/g, ' ').replace(/\r+/g, ' ');
  }

  return text;
}

/** Builds a single atomic `com.superlogical.terminal.input` parts array (`enter`, never `return`). */
export function buildAtomicSendParts(payload: string, submit: boolean): RexTerminalInputPart[] {
  const parts: RexTerminalInputPart[] = [];

  if (payload.length > 0) {
    parts.push({ paste: payload });
  }

  if (submit) {
    parts.push({ key: 'enter' });
  }

  return parts;
}

interface StyledChar {
  ch: string;
  placeholderTone: boolean;
}

function isGreyRgb(r: number, g: number, b: number): boolean {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);

  // Neutral / near-neutral grey below bright-white threshold.
  return max - min <= 18 && max >= 55 && max <= 170;
}

function isPlaceholder256(code: number): boolean {
  // xterm 256-color greyscale ramp 236..249 + bright-black 8 + mid-grey 59/102/145.
  return (code >= 236 && code <= 249) || code === 8 || code === 59 || code === 102;
}

/**
 * Parses a single VT-styled line into characters tagged as dim/grey placeholder tone vs active text.
 */
function parseStyledLine(line: string): StyledChar[] {
  const result: StyledChar[] = [];
  let dim = false;
  let greyFg = false;

  let i = 0;

  while (i < line.length) {
    const code = line.charCodeAt(i);

    if (code === 0x1b && line[i + 1] === '[') {
      const end = line.indexOf('m', i + 2);
      // Scan until final CSI byte (@-~).
      let csiEnd = i + 2;

      while (csiEnd < line.length) {
        const c = line.charCodeAt(csiEnd);

        if (c >= 0x40 && c <= 0x7e) {
          break;
        }

        csiEnd += 1;
      }

      if (csiEnd < line.length && line[csiEnd] === 'm' && end === csiEnd) {
        const paramsRaw = line.slice(i + 2, csiEnd);
        const params =
          paramsRaw === '' ? [0] : paramsRaw.split(';').map((p) => (p === '' ? 0 : Number(p)));

        for (let p = 0; p < params.length; p += 1) {
          const val = params[p] ?? 0;

          if (val === 0) {
            dim = false;
            greyFg = false;
          } else if (val === 2) {
            dim = true;
          } else if (val === 22) {
            dim = false;
          } else if (val === 39) {
            greyFg = false;
          } else if (val === 90) {
            greyFg = true;
          } else if ((val >= 30 && val <= 37) || (val >= 91 && val <= 97)) {
            greyFg = false;
          } else if (val === 38) {
            const mode = params[p + 1];

            if (mode === 5 && params[p + 2] !== undefined) {
              greyFg = isPlaceholder256(params[p + 2]!);
              p += 2;
            } else if (mode === 2 && params[p + 4] !== undefined) {
              greyFg = isGreyRgb(params[p + 2]!, params[p + 3]!, params[p + 4]!);
              p += 4;
            }
          }
        }
      }

      i = csiEnd + 1;
      continue;
    }

    // Skip OSC sequences.
    if (code === 0x1b && line[i + 1] === ']') {
      let j = i + 2;

      while (j < line.length) {
        if (line.charCodeAt(j) === 0x07) {
          j += 1;
          break;
        }

        if (line.charCodeAt(j) === 0x1b && line[j + 1] === '\\') {
          j += 2;
          break;
        }

        j += 1;
      }

      i = j;
      continue;
    }

    if (code === 0x1b) {
      i += 2;
      continue;
    }

    if (code >= 0x20 || line[i] === '\t') {
      result.push({ ch: line[i]!, placeholderTone: dim || greyFg });
    }

    i += 1;
  }

  return result;
}

const SHELL_PROMPT_PREFIX_RE = /^(?:.*[ %$#❯›>])\s+/;
const AGENT_COMPOSER_RE = /^\s*(?:[>❯›])\s*(.*)$/;
const KNOWN_SHELL_PROMPT_RE =
  /^\s*(?:[^\s]+@[^\s]+\s+[^\s]+\s+[%$#]|[%$#]|.*[✗✓]\d*\s+[^\s]+@[^\s]+\s+[^\s]+\s+[%$#])\s*(.*)$/;
const HINT_STATUS_LINE_RE =
  /^(?:─+|━+|╭|╰|│|\?\s+for shortcuts|shift\+tab|ctrl\+|bypass permissions|auto-accept)/i;

export interface DraftCheckResult {
  busy: boolean;
  draftPreview: string | null;
}

/**
 * Color-aware pre-write draft check on VT screen output (Invariant #3):
 * Inspects the active composer / shell prompt line near the bottom of the screen.
 * Ignores dim (`\x1b[2m`) and grey (`90`, `38;5;236..249`, neutral grey `38;2;r;g;b`)
 * placeholder text (e.g. Claude Code's `> Ask a follow-up…`).
 * Reports `busy: true` with a redacted `draftPreview` only when non-placeholder text is present.
 */
export function inspectDraftColorAware(vtContent: string): DraftCheckResult {
  if (!vtContent) {
    return { busy: false, draftPreview: null };
  }

  const lines = vtContent.replace(/\r\n/g, '\n').split('\n');
  // Inspect up to the last 8 non-empty lines from the bottom to find the active composer/prompt.
  const candidates: string[] = [];

  for (let i = lines.length - 1; i >= 0 && candidates.length < 8; i -= 1) {
    const raw = lines[i] ?? '';
    const plain = stripAnsi(raw).trim();

    if (plain.length === 0 || HINT_STATUS_LINE_RE.test(plain)) {
      continue;
    }

    candidates.push(raw);
  }

  for (const rawLine of candidates) {
    const styled = parseStyledLine(rawLine);
    const plain = styled.map((c) => c.ch).join('');

    // Check agent composer lines starting with `>`, `❯`, or `›`.
    const agentMatch = AGENT_COMPOSER_RE.exec(plain);

    if (agentMatch) {
      const promptMarkerIdx = plain.search(/[>❯›]/);
      const afterMarker = styled.slice(promptMarkerIdx + 1);
      const activeText = afterMarker
        .filter((c) => !c.placeholderTone)
        .map((c) => c.ch)
        .join('')
        .trim();

      if (activeText.length > 0) {
        return {
          busy: true,
          draftPreview: redactSecrets(activeText.slice(0, 80)),
        };
      }

      return { busy: false, draftPreview: null };
    }

    // Check shell prompt line (`user@host dir % <typed>`).
    const shellMatch = KNOWN_SHELL_PROMPT_RE.exec(plain);

    if (shellMatch) {
      const tail = shellMatch[1] ?? '';

      if (tail.length === 0) {
        return { busy: false, draftPreview: null };
      }

      const tailStart = plain.length - tail.length;
      const tailStyled = styled.slice(tailStart);
      const activeText = tailStyled
        .filter((c) => !c.placeholderTone)
        .map((c) => c.ch)
        .join('')
        .trim();

      if (activeText.length > 0) {
        return {
          busy: true,
          draftPreview: redactSecrets(activeText.slice(0, 80)),
        };
      }

      return { busy: false, draftPreview: null };
    }

    // Only inspect the very bottom content line for generic shell prompt match.
    if (rawLine === candidates[0] && SHELL_PROMPT_PREFIX_RE.test(plain)) {
      return { busy: false, draftPreview: null };
    }
  }

  return { busy: false, draftPreview: null };
}

export function computePromptFingerprint(menuText: string): string {
  const normalized = stripAnsi(menuText)
    .replace(/\r\n/g, '\n')
    .split('\n')
    .map((line) => line.trimEnd())
    .join('\n')
    .trim();
  const digest = createHash('sha256').update(normalized).digest('hex').slice(0, 16);

  return `fp_${digest}`;
}

export interface DetectedPrompt {
  card: PromptCard;
  keyMap: Map<string, RexTerminalInputPart[]>;
  /** Keys that focus the menu's free-text row; a custom reply goes there, not to an option. */
  customTextKeys: RexTerminalInputPart[] | null;
}

const WIDENING_OPTION_RE = /\balways\b|\bsession\b|\ball\b|\bdon't ask\b|\bwidens\b|\btrust\b/i;
const DENY_OPTION_RE = /\bdeny\b|\bcancel\b|\bno\b|\breject\b|\babort\b|\bstop\b/i;
const MENU_OPTION_RE = /^([❯>›*])?\s*(\d+)\.\s+(.+)$/;
const SCREEN_RULE_RE = /^[─━═]{8,}$/;
const BOX_EDGE_RE = /^[╭╰─━═╌╍┄┅┈┉]+$/;
const PREVIEW_RULE_RE = /^[╌╍┄┅┈┉]{8,}$/;
const FREE_TEXT_OPTION_RE = /^type something\b/i;
const CHECKBOX_RE = /^\[([ xX✔✓])\]\s*(.*)$/;
const ADVANCE_ROW_RE = /^([❯>›*])?\s*(Next|Submit)$/;
const LEGACY_CONTEXT_LINES = 6;
const QUESTION_CONTEXT_LINES = 40;
const PERMISSION_CONTEXT_LINES = 40;
const PREVIEW_MAX_LINES = 4;

interface ScreenLine {
  text: string;
  /** Drawn with a leading bar: Claude Code marks a wrapped question paragraph this way. */
  barred: boolean;
}

interface MenuOption {
  num: string;
  label: string;
  /** The cursor glyph is on this row. */
  isDefault: boolean;
  description: string | null;
  /** A multi-select row's checkbox; null on a single-choice menu. */
  checked: boolean | null;
}

/** The unnumbered last row of a multi-select question: `Next`, or `Submit` on the last one. */
interface AdvanceRow {
  label: string;
  hasCursor: boolean;
}

interface Menu {
  firstIdx: number;
  options: MenuOption[];
  advance: AdvanceRow | null;
}

interface QuestionHeader {
  title: string;
  question: string;
}

function makeShortLabel(label: string): string {
  const clean = label.replace(/\s*\([^)]*\)\s*/g, '').trim();

  if (clean.length <= 14) {
    return clean;
  }

  const words = clean.split(/\s+/);
  let out = words[0] ?? clean.slice(0, 14);

  for (let i = 1; i < words.length; i += 1) {
    const next = `${out} ${words[i]}`;

    if (next.length > 14) {
      break;
    }

    out = next;
  }

  return out.length <= 14 ? out : `${out.slice(0, 13)}…`;
}

function toScreenLines(vtContent: string): ScreenLine[] {
  return stripAnsi(vtContent)
    .replace(/\r\n/g, '\n')
    .split('\n')
    .map((raw) => {
      const trimmed = raw.trim();
      const barred = /^[│┃|]/.test(trimmed);
      const text = trimmed
        .replace(/^[│┃|]\s?/, '')
        .replace(/\s?[│┃|]$/, '')
        .trim();

      return { text, barred };
    });
}

/**
 * The menu is the last numbered run that starts at 1. Numbered lists in the agent's prose
 * higher up the screen are not options, and neither are the description lines under each one.
 */
function findMenu(lines: ScreenLine[]): Menu | null {
  let firstIdx = -1;

  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const match = MENU_OPTION_RE.exec(lines[i]!.text);

    if (match && Number(match[2]) === 1) {
      firstIdx = i;

      break;
    }
  }

  if (firstIdx === -1) {
    return null;
  }

  const options: MenuOption[] = [];
  let describing: MenuOption | null = null;
  let advance: AdvanceRow | null = null;

  for (let i = firstIdx; i < lines.length; i += 1) {
    const text = lines[i]!.text;
    const match = MENU_OPTION_RE.exec(text);

    if (match && Number(match[2]) === options.length + 1) {
      const checkbox = CHECKBOX_RE.exec(match[3]!.trim());

      describing = {
        num: match[2]!,
        label: redactSecrets((checkbox ? checkbox[2]! : match[3]!).trim()),
        isDefault: Boolean(match[1]),
        description: null,
        checked: checkbox ? checkbox[1] !== ' ' : null,
      };
      options.push(describing);

      continue;
    }

    if (text.length === 0 || BOX_EDGE_RE.test(text)) {
      describing = null;

      continue;
    }

    const advanceMatch = describing?.checked != null ? ADVANCE_ROW_RE.exec(text) : null;

    if (advanceMatch) {
      advance = { label: advanceMatch[2]!, hasCursor: Boolean(advanceMatch[1]) };
      describing = null;

      continue;
    }

    if (describing) {
      const more = redactSecrets(text);

      describing.description = describing.description ? `${describing.description} ${more}` : more;
    }
  }

  return { firstIdx, options, advance };
}

function pressKey(key: string, times: number): RexTerminalInputPart[] {
  return Array.from({ length: Math.max(0, times) }, () => ({ key }));
}

interface MultiSelectKeys {
  /** Rows offered as toggles: every choice, and the free-text row once it holds a reply. */
  toggles: MenuOption[];
  toggleKeys: (opt: MenuOption) => RexTerminalInputPart[];
  advanceKeys: RexTerminalInputPart[];
  customTextKeys: RexTerminalInputPart[];
}

/**
 * Keys for a multi-select question, measured against Claude Code 2.1 on 2026-12-11. A digit
 * toggles its row without moving the cursor, but only while the cursor is on a choice. The last
 * numbered row is the free-text input: the cursor resting on it puts the picker in insert mode,
 * where a digit is typed instead. Next (or Submit) has no number and ignores digits; Down stops
 * on it and Enter confirms.
 */
function multiSelectKeys(options: MenuOption[], advance: AdvanceRow): MultiSelectKeys {
  const textRow = options.length - 1;
  const advanceRow = options.length;
  const found = options.findIndex((opt) => opt.isDefault);
  const cursor = advance.hasCursor ? advanceRow : Math.max(0, found);

  // Digits only toggle from a choice row: Next ignores them and the input types them.
  const toChoiceRow = pressKey('up', cursor - (textRow - 1));
  const toTextRow = cursor === advanceRow ? pressKey('up', 1) : pressKey('down', textRow - cursor);

  const textOption = options[textRow]!;
  const hasReply = !FREE_TEXT_OPTION_RE.test(textOption.label);

  return {
    toggles: hasReply ? options : options.slice(0, textRow),
    toggleKeys: (opt) => [...toChoiceRow, { text: opt.num }],
    advanceKeys: [...pressKey('down', advanceRow - cursor), { key: 'enter' }],
    // Ctrl+U empties the row first, so a second reply replaces the first instead of joining it.
    customTextKeys: [...toTextRow, { key: 'ctrl+u' }],
  };
}

/** How a multi-select row shows its state on a phone; empty for a single-choice row. */
function checkboxGlyph(opt: MenuOption): string {
  if (opt.checked === null) {
    return '';
  }

  return opt.checked ? '☑ ' : '☐ ';
}

/** Lines above the menu: back to the rule Claude Code draws over a question, else a few lines. */
function headerStart(lines: ScreenLine[], firstIdx: number, kind: PromptKind): number {
  if (kind === 'question') {
    const floor = Math.max(0, firstIdx - QUESTION_CONTEXT_LINES);

    for (let i = firstIdx - 1; i >= floor; i -= 1) {
      if (SCREEN_RULE_RE.test(lines[i]!.text)) {
        return i + 1;
      }
    }
  }

  return Math.max(0, firstIdx - LEGACY_CONTEXT_LINES);
}

/**
 * Claude Code question pickers open with a chrome line: `Ask · Header` for one question, or
 * `Ask  Tab ✔   Tab   Submit` for several. It is not the question; the lines under it are.
 */
function parseQuestionHeader(header: ScreenLine[], onQuestion: boolean): QuestionHeader {
  let title = 'Question';
  let body = header;
  const chrome = header[0]?.text ?? '';

  if (/^Ask(\s{2,}|\s+·\s+)\S/.test(chrome)) {
    body = header.slice(1);

    const tabs = chrome
      .replace(/^Ask\s*·?\s*/, '')
      .split(/\s{2,}/)
      .filter((tab) => tab.length > 0);
    const steps = tabs.filter((tab) => !/^Submit$/i.test(tab));
    const answered = steps.filter((tab) => tab.includes('✔')).length;

    if (steps.length > 1) {
      // A multi-select tab is ticked from its first checked box, while its question is still up.
      title =
        answered === steps.length && !onQuestion
          ? 'Review answers'
          : `Question · ${answered} of ${steps.length} answered`;
    }
  }

  const paragraphs: string[] = [];
  let wrapped = false;

  for (const line of body) {
    if (line.barred && wrapped) {
      paragraphs[paragraphs.length - 1] += ` ${line.text}`;
    } else {
      paragraphs.push(line.text);
    }

    wrapped = line.barred;
  }

  return { title, question: redactSecrets(paragraphs.join('\n')) };
}

interface PermissionHeader {
  /** Index of the first line that belongs to the prompt. */
  start: number;
  title: string;
  question: string;
  commandPreview: string | null;
}

/**
 * Claude Code draws a permission prompt as a tool title, what the call is for, the command or
 * diff between two dashed rules, then the ask:
 *
 *     Bash command
 *     Create empty probe.txt in the working directory
 *     ╌╌╌╌╌╌╌╌╌╌╌╌
 *     touch probe.txt
 *     ╌╌╌╌╌╌╌╌╌╌╌╌
 *     Do you want to proceed?
 *
 * Returns null for any other layout, which keeps the older last-lines reading.
 */
function parseRuledPermissionHeader(lines: ScreenLine[], firstIdx: number): PermissionHeader | null {
  const floor = Math.max(0, firstIdx - PERMISSION_CONTEXT_LINES);
  let close = -1;
  let open = -1;

  for (let i = firstIdx - 1; i >= floor; i -= 1) {
    if (!PREVIEW_RULE_RE.test(lines[i]!.text)) {
      continue;
    }

    if (close === -1) {
      close = i;
    } else {
      open = i;

      break;
    }
  }

  if (open === -1) {
    return null;
  }

  let start = floor;

  for (let i = open - 1; i >= floor; i -= 1) {
    if (SCREEN_RULE_RE.test(lines[i]!.text)) {
      start = i + 1;

      break;
    }
  }

  const textOf = (from: number, to: number): string[] =>
    lines
      .slice(from, to)
      .map((line) => line.text)
      .filter((text) => text.length > 0 && !BOX_EDGE_RE.test(text));

  const above = textOf(start, open);
  const preview = textOf(open + 1, close);
  const ask = textOf(close + 1, firstIdx).join(' ');
  const title = above[0] ?? 'Permission required';
  const purpose = above.slice(1).join(' ');
  const question = [purpose, ask].filter((part) => part.length > 0).join('\n');
  const shown = preview.slice(0, PREVIEW_MAX_LINES);

  if (preview.length > shown.length) {
    shown.push('…');
  }

  return {
    start,
    title,
    question: redactSecrets(question || title),
    commandPreview: shown.length > 0 ? redactSecrets(shown.join('\n')) : null,
  };
}

/**
 * Best-effort parser for live Claude / Codex / CLI permission or question prompt menus
 * when OSC 7501 reports `state === 'blocked'`. Produces opaque `optionId`s mapped to
 * server-side key actions (clients NEVER send raw menu digits).
 */
export function detectPromptFromScreen(
  blockId: string,
  vtContent: string,
  state: BlockState,
  blockedKind: PromptKind | null,
  previous?: { fingerprint: string; promptId: string; paintedAt: string } | null,
  nowIso = new Date().toISOString()
): DetectedPrompt | null {
  if (state !== 'blocked') {
    return null;
  }

  const lines = toScreenLines(vtContent);
  const menu = findMenu(lines);

  if (!menu) {
    return null;
  }

  const kind: PromptKind = blockedKind ?? 'permission';
  const ruled = kind === 'permission' ? parseRuledPermissionHeader(lines, menu.firstIdx) : null;
  const contextStart = ruled?.start ?? headerStart(lines, menu.firstIdx, kind);
  const contextLines = lines.slice(contextStart, menu.firstIdx);

  // The cursor glyph is left out: moving the selection on the Mac does not change what a
  // digit key picks, so it must not invalidate the card a phone is showing.
  const fingerprint = computePromptFingerprint(
    [
      ...contextLines.map((line) => line.text),
      ...menu.options.map((opt) => `${opt.num}. ${checkboxGlyph(opt)}${opt.label}`),
      ...(menu.advance ? [menu.advance.label] : []),
    ].join('\n')
  );
  const samePrompt = previous && previous.fingerprint === fingerprint;

  const headerLines = contextLines.filter(
    (line) => line.text.length > 0 && !BOX_EDGE_RE.test(line.text)
  );
  let title =
    kind === 'question'
      ? 'Question'
      : kind === 'auth'
        ? 'Authentication required'
        : 'Permission required';
  let question = redactSecrets(headerLines[0]?.text || `${title} — choose an option`);

  if (kind === 'question') {
    const parsed = parseQuestionHeader(headerLines, menu.advance !== null);

    title = parsed.title;
    question = parsed.question || `${title} — choose an option`;
  }

  let commandPreview =
    kind === 'permission' && headerLines.length > 1
      ? redactSecrets(headerLines[headerLines.length - 1]!.text)
      : null;

  if (ruled) {
    title = ruled.title;
    question = ruled.question;
    commandPreview = ruled.commandPreview;
  }

  // A question's free-text row is offered as the card's reply field, not as a button:
  // its digit only focuses an input on the Mac, so a bare tap would change nothing.
  const multi =
    kind === 'question' && menu.advance && menu.options.length > 1
      ? multiSelectKeys(menu.options, menu.advance)
      : null;
  const freeText =
    kind === 'question' && !multi
      ? menu.options.find((opt) => FREE_TEXT_OPTION_RE.test(opt.label))
      : undefined;
  const customTextKeys: RexTerminalInputPart[] | null = multi
    ? multi.customTextKeys
    : freeText
      ? [{ text: freeText.num }]
      : null;
  const choices = multi ? multi.toggles : menu.options.filter((opt) => opt !== freeText);

  if (choices.length === 0) {
    return null;
  }

  const keyMap = new Map<string, RexTerminalInputPart[]>();

  const optionIdFor = (idx: number, key: string): string => {
    const hash = createHash('sha256').update(`${fingerprint}:${key}`).digest('hex').slice(0, 8);

    return `opt_${idx + 1}_${hash}`;
  };

  const options: PromptOption[] = choices.map((opt, idx) => {
    const optionId = optionIdFor(idx, `${opt.num}:${opt.label}`);

    if (multi) {
      // A toggle is neither an answer nor a refusal: no default, no deny or widening colors.
      const label = `${checkboxGlyph(opt)}${opt.label}`;

      keyMap.set(optionId, multi.toggleKeys(opt));

      return {
        optionId,
        label,
        shortLabel: makeShortLabel(label),
        description: opt.description,
        isDefault: false,
        style: 'default',
        requiresConfirm: false,
        confirmLabel: null,
        inlineVisible: idx === 0,
      };
    }

    const isDeny = DENY_OPTION_RE.test(opt.label);
    // Widening is a permission concept; an answer to a question grants nothing.
    const isWidening = kind !== 'question' && !isDeny && WIDENING_OPTION_RE.test(opt.label);
    const style: PromptOption['style'] = isDeny
      ? 'danger'
      : isWidening
        ? 'warning'
        : idx === 0 || opt.isDefault
          ? 'primary'
          : 'default';

    // Claude/Codex numbered menu selection: select digit (and enter if needed for custom confirm).
    keyMap.set(optionId, [{ text: opt.num }]);

    return {
      optionId,
      label: opt.label,
      shortLabel: makeShortLabel(opt.label),
      description: opt.description,
      isDefault: opt.isDefault || idx === 0,
      style,
      requiresConfirm: isWidening,
      confirmLabel: isWidening ? 'Confirm allow' : null,
      inlineVisible: idx < 2,
    };
  });

  if (multi && menu.advance) {
    // Nathan, 2026-12-11: "it had a dismiss button where the next was and I couldn't". Without
    // this row a phone could tick boxes but never move on, and Dismiss cancelled the picker.
    const optionId = optionIdFor(options.length, `advance:${menu.advance.label}`);

    keyMap.set(optionId, multi.advanceKeys);
    options.push({
      optionId,
      label: menu.advance.label,
      shortLabel: menu.advance.label,
      description: null,
      isDefault: true,
      style: 'primary',
      requiresConfirm: false,
      confirmLabel: null,
      inlineVisible: true,
    });
  }

  const promptId = samePrompt
    ? previous.promptId
    : `prompt:${createHash('sha256').update(`${blockId}:${fingerprint}`).digest('hex').slice(0, 16)}`;

  return {
    card: {
      promptId,
      blockId,
      kind,
      title,
      question,
      commandPreview,
      fingerprint,
      paintedAt: samePrompt ? previous.paintedAt : nowIso,
      armDelayMs: DEFAULT_PROMPT_ARM_DELAY_MS,
      // A question without a free-text row (the review step) has nowhere to put a reply.
      allowCustomText: kind === 'question' ? customTextKeys !== null : true,
      options,
    },
    keyMap,
    customTextKeys,
  };
}

/**
 * The keys an answer types. A custom reply to a question goes to the menu's free-text row;
 * anywhere else it follows the chosen option, as "No, and tell Claude what to do" expects.
 */
export function promptAnswerParts(
  detected: DetectedPrompt,
  option: PromptOption,
  customText?: string
): RexTerminalInputPart[] | null {
  const reply = detected.card.allowCustomText ? (customText?.trim() ?? '') : '';
  const base = reply.length > 0 && detected.customTextKeys ? detected.customTextKeys : null;
  const parts = base ?? detected.keyMap.get(option.optionId);

  if (!parts) {
    return null;
  }

  if (reply.length === 0) {
    return [...parts];
  }

  return [...parts, { paste: reply }, { key: 'enter' }];
}

export interface VerifyPromptAnswerDeps {
  prompt: PromptCard;
  promptId: string;
  optionId: string;
  fingerprint: string;
  confirmed?: boolean;
  customText?: string;
  now?: () => number;
  sleep?: (ms: number) => Promise<void>;
  readCurrentFingerprint: () => Promise<string | null>;
  sendAnswer: (option: PromptOption, customText?: string) => Promise<void>;
  verifyTimeoutMs?: number;
  verifyPollMs?: number;
}

/**
 * Executes the 5-step server-side prompt answer verifier (Invariant #6):
 * 1. Validates promptId, optionId, and initial screen fingerprint (`409 prompt_changed`).
 * 2. Enforces `requiresConfirm` gate (`409 confirm_required`).
 * 3. Sleeps until >= `armDelayMs` (300 ms) have elapsed since `paintedAt` (Claude key-drop guard).
 * 4. Re-reads screen fingerprint post-wait (`409 prompt_unarmed` if cleared, `409 prompt_changed` if drifted).
 * 5. Writes resolved key(s) and polls up to `verifyTimeoutMs` to confirm dismissal (`504 prompt_verify_failed`).
 */
export async function verifyAndAnswerPrompt(
  deps: VerifyPromptAnswerDeps
): Promise<{ verified: boolean; waitMs: number }> {
  const now = deps.now ?? (() => Date.now());
  const sleep = deps.sleep ?? ((ms: number) => Bun.sleep(ms));

  if (deps.prompt.promptId !== deps.promptId) {
    throw new BridgeError('prompt_changed', 'Active promptId no longer matches request.');
  }

  const option = deps.prompt.options.find((opt) => opt.optionId === deps.optionId);

  if (!option) {
    throw new BridgeError('not_found', `Unknown prompt optionId: ${deps.optionId}`);
  }

  if (deps.prompt.fingerprint !== deps.fingerprint) {
    throw new BridgeError('prompt_changed', 'Prompt fingerprint does not match current screen.');
  }

  if (option.requiresConfirm && !deps.confirmed) {
    throw new BridgeError(
      'confirm_required',
      `Option "${option.label}" widens scope or is destructive and requires confirmed: true.`
    );
  }

  const currentBefore = await deps.readCurrentFingerprint();

  if (currentBefore === null) {
    throw new BridgeError('prompt_unarmed', 'Prompt is no longer displayed on screen.');
  }

  if (currentBefore !== deps.fingerprint) {
    throw new BridgeError('prompt_changed', 'Prompt changed before arming guard completed.');
  }

  const paintedAtMs = Date.parse(deps.prompt.paintedAt);
  const armDelay = Math.max(0, deps.prompt.armDelayMs ?? DEFAULT_PROMPT_ARM_DELAY_MS);
  const elapsed = Number.isNaN(paintedAtMs) ? armDelay : Math.max(0, now() - paintedAtMs);
  const waitMs = Math.max(0, armDelay - elapsed);

  if (waitMs > 0) {
    await sleep(waitMs);
    const currentAfterWait = await deps.readCurrentFingerprint();

    if (currentAfterWait === null) {
      throw new BridgeError('prompt_unarmed', 'Prompt disappeared during 300 ms arming wait.');
    }

    if (currentAfterWait !== deps.fingerprint) {
      throw new BridgeError('prompt_changed', 'Prompt changed during 300 ms arming wait.');
    }
  }

  await deps.sendAnswer(option, deps.customText);

  const verifyTimeout = deps.verifyTimeoutMs ?? DEFAULT_PROMPT_VERIFY_TIMEOUT_MS;
  const pollInterval = deps.verifyPollMs ?? DEFAULT_PROMPT_VERIFY_POLL_MS;
  const deadline = now() + verifyTimeout;

  for (;;) {
    const afterKey = await deps.readCurrentFingerprint();

    if (afterKey !== deps.fingerprint) {
      return { verified: true, waitMs };
    }

    if (now() >= deadline) {
      throw new BridgeError(
        'prompt_verify_failed',
        'Prompt key was sent after arming delay, but the prompt remained unchanged on re-read.'
      );
    }

    await sleep(pollInterval);
  }
}
