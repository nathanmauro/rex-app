// Lens Rack WKWebView renderer (macos/RexMac/Lens/web/lens.js) behaviour under a small
// layout-aware mock DOM: incremental transcript diffing, scroll anchoring, resize handling,
// split-diff hysteresis, and the no-HTML-sink security contract.
import { afterAll, beforeAll, beforeEach, describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const WEB_DIR = resolve(dirname(fileURLToPath(import.meta.url)), '../../macos/RexMac/Lens/web');
const LENS_JS = join(WEB_DIR, 'lens.js');

// ---------------------------------------------------------------------------
// Mock DOM with block-stacking layout
// ---------------------------------------------------------------------------

const layout = { width: 400 };
const VIEWPORT_H = 300;
const LINE_H = 20;
const CHAR_W = 8;

class TextNode {
  nodeType = 3;
  parentNode: El | null = null;
  childNodes: never[] = [];

  constructor(public textContent: string) {}
}

type Child = El | TextNode;

class El {
  nodeType = 1;
  tagName: string;
  className = '';
  parentNode: El | null = null;
  childNodes: Child[] = [];
  attributes = new Map<string, string>();
  listeners = new Map<string, Array<(ev: unknown) => void>>();
  dataset: Record<string, string> = {};
  open = false;
  checked = false;
  disabled = false;
  value = '';
  type = '';
  title = '';
  placeholder = '';
  selected = false;
  loadedHeight: number | null = null;
  private _text = '';
  private _scrollTop = 0;
  style: Record<string, unknown> & {
    setProperty(k: string, v: string): void;
    getProperty(k: string): string | undefined;
    getPropertyValue(k: string): string;
  };

  constructor(
    tag: string,
    public ownerDocument: MockDocument
  ) {
    this.tagName = tag.toUpperCase();
    const props = new Map<string, string>();

    this.style = {
      setProperty: (k: string, v: string) => props.set(k, v),
      getProperty: (k: string) => props.get(k),
      getPropertyValue: (k: string) => props.get(k) ?? '',
    };
  }

  get classList() {
    const names = () => this.className.split(/\s+/).filter(Boolean);

    return {
      add: (c: string) => {
        this.className = [...new Set([...names(), c])].join(' ');
      },
      remove: (c: string) => {
        this.className = names()
          .filter((x) => x !== c)
          .join(' ');
      },
      contains: (c: string) => names().includes(c),
    };
  }

  get textContent(): string {
    if (this.childNodes.length === 0) {
      return this._text;
    }

    return this.childNodes.map((c) => c.textContent).join('');
  }

  set textContent(v: string) {
    for (const c of this.childNodes) {
      c.parentNode = null;
    }

    this.childNodes = [];
    this._text = String(v);
  }

  get firstChild(): Child | null {
    return this.childNodes[0] ?? null;
  }

  private detach(child: Child) {
    const parent = child.parentNode;

    if (parent) {
      const idx = parent.childNodes.indexOf(child);

      if (idx >= 0) {
        parent.childNodes.splice(idx, 1);
      }
    }

    child.parentNode = null;
  }

  appendChild<T extends Child>(child: T): T {
    this.detach(child);
    this.childNodes.push(child);
    child.parentNode = this;

    return child;
  }

  insertBefore<T extends Child>(child: T, ref: Child | null): T {
    if (!ref) {
      return this.appendChild(child);
    }

    this.detach(child);
    const idx = this.childNodes.indexOf(ref);

    if (idx < 0) {
      throw new Error('insertBefore: ref is not a child');
    }

    this.childNodes.splice(idx, 0, child);
    child.parentNode = this;

    return child;
  }

  removeChild(child: Child) {
    if (child.parentNode !== this) {
      throw new Error('removeChild: not a child');
    }

    this.detach(child);

    return child;
  }

  replaceChild(next: Child, old: Child) {
    if (old.parentNode !== this) {
      throw new Error('replaceChild: not a child');
    }

    this.detach(next);
    const idx = this.childNodes.indexOf(old);

    this.childNodes[idx] = next;
    next.parentNode = this;
    old.parentNode = null;

    return old;
  }

  setAttribute(name: string, value: string) {
    this.attributes.set(name.toLowerCase(), String(value));
  }

  getAttribute(name: string) {
    return this.attributes.get(name.toLowerCase()) ?? null;
  }

  addEventListener(type: string, fn: (ev: unknown) => void) {
    const list = this.listeners.get(type) ?? [];

    list.push(fn);
    this.listeners.set(type, list);
  }

  dispatch(type: string, event: Record<string, unknown> = {}) {
    const ev = { preventDefault() {}, stopPropagation() {}, ...event };

    for (const fn of this.listeners.get(type) ?? []) {
      fn(ev);
    }
  }

  walk(visit: (el: El) => void) {
    visit(this);

    for (const c of this.childNodes) {
      if (c instanceof El) {
        c.walk(visit);
      }
    }
  }

  querySelector(selector: string): El | null {
    return this.querySelectorAll(selector)[0] ?? null;
  }

  querySelectorAll(selector: string): El[] {
    const cls = selector.startsWith('.') ? selector.slice(1) : null;
    const out: El[] = [];

    this.walk((el) => {
      if (el !== this && cls && el.classList.contains(cls)) {
        out.push(el);
      }
    });

    return out;
  }

  // --- layout -------------------------------------------------------------

  get isScroller() {
    return this.classList.contains('lens-scroll');
  }

  contentHeight(): number {
    if (this.tagName === 'IMG') {
      return this.loadedHeight ?? Number(this.getAttribute('height') ?? 0);
    }

    const explicit = typeof this.style.height === 'string' ? this.style.height : '';

    if (explicit.endsWith('px')) {
      return parseFloat(explicit);
    }

    const kids = this.childNodes.filter((c): c is El => c instanceof El);

    if (kids.length === 0) {
      const len = this.textContent.length;

      return len === 0 ? 0 : Math.ceil((len * CHAR_W) / layout.width) * LINE_H;
    }

    const visible =
      this.tagName === 'DETAILS' && !this.open ? kids.filter((k) => k.tagName === 'SUMMARY') : kids;

    return visible.reduce((sum, k) => sum + k.outerHeight(), 0);
  }

  outerHeight(): number {
    return this.isScroller ? VIEWPORT_H : this.contentHeight();
  }

  get scrollHeight() {
    return this.contentHeight();
  }

  get clientHeight() {
    return VIEWPORT_H;
  }

  get clientWidth() {
    return layout.width;
  }

  get scrollTop() {
    return this._scrollTop;
  }

  set scrollTop(v: number) {
    const max = Math.max(0, this.scrollHeight - VIEWPORT_H);
    const next = Math.max(0, Math.min(max, v));

    if (next !== this._scrollTop) {
      this._scrollTop = next;
      this.dispatch('scroll');
    }
  }

  // Re-clamp after content shrinks, like a browser does on layout.
  clampScroll() {
    this.scrollTop = this._scrollTop;
  }

  top(): number {
    const parent = this.parentNode;

    if (!parent) {
      return 0;
    }

    let offset = 0;

    for (const sib of parent.childNodes) {
      if (sib === this) {
        break;
      }

      if (sib instanceof El) {
        offset += sib.outerHeight();
      }
    }

    return parent.top() + offset - (parent.isScroller ? parent.scrollTop : 0);
  }

  getBoundingClientRect() {
    const top = this.top();
    const height = this.outerHeight();

    return { top, bottom: top + height, height, width: layout.width };
  }
}

class MockDocument {
  readyState = 'complete';
  activeElement: El | null = null;
  documentElement: El;
  root: El;

  constructor() {
    this.documentElement = new El('html', this);
    this.root = new El('main', this);
    this.documentElement.appendChild(this.root);
  }

  createElement(tag: string) {
    return new El(tag, this);
  }

  createTextNode(text: string) {
    return new TextNode(text);
  }

  getElementById(id: string) {
    return id === 'lens-root' ? this.root : null;
  }

  addEventListener() {}
}

class FakeResizeObserver {
  static instances: FakeResizeObserver[] = [];
  targets: El[] = [];
  disconnected = false;

  constructor(public callback: (entries: unknown[]) => void) {
    FakeResizeObserver.instances.push(this);
  }

  observe(target: El) {
    this.targets.push(target);
  }

  disconnect() {
    this.disconnected = true;
  }

  static fire(predicate: (target: El) => boolean) {
    for (const ro of FakeResizeObserver.instances) {
      if (ro.disconnected) {
        continue;
      }

      for (const target of ro.targets) {
        if (predicate(target)) {
          ro.callback([{ target, contentRect: { width: layout.width } }]);
        }
      }
    }
  }
}

class FakeIntersectionObserver {
  static instances: FakeIntersectionObserver[] = [];
  targets = new Set<El>();
  disconnected = false;

  constructor(public callback: (entries: unknown[]) => void) {
    FakeIntersectionObserver.instances.push(this);
  }

  observe(t: El) {
    this.targets.add(t);
  }

  unobserve(t: El) {
    this.targets.delete(t);
  }

  disconnect() {
    this.disconnected = true;
  }

  static intersect(target: El) {
    for (const io of FakeIntersectionObserver.instances) {
      if (!io.disconnected && io.targets.has(target)) {
        io.callback([{ target, isIntersecting: true }]);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

let doc: MockDocument;
let api: any;
const intents: any[] = [];
const savedGlobals: Record<string, unknown> = {};
const GLOBAL_KEYS = ['document', 'window', 'ResizeObserver', 'IntersectionObserver'];

beforeAll(async () => {
  for (const key of GLOBAL_KEYS) {
    savedGlobals[key] = (globalThis as any)[key];
  }

  doc = new MockDocument();
  (globalThis as any).document = doc;
  (globalThis as any).window = {
    webkit: { messageHandlers: { lensIntent: { postMessage: (m: unknown) => intents.push(m) } } },
  };
  (globalThis as any).ResizeObserver = FakeResizeObserver;
  (globalThis as any).IntersectionObserver = FakeIntersectionObserver;

  await import(`${LENS_JS}?lens-web-render=${Date.now()}`);
  api = (globalThis as any).__RexLensTestAPI;
});

afterAll(() => {
  for (const key of GLOBAL_KEYS) {
    if (savedGlobals[key] === undefined) {
      delete (globalThis as any)[key];
    } else {
      (globalThis as any)[key] = savedGlobals[key];
    }
  }
});

let streamSeq = 0;

beforeEach(() => {
  layout.width = 400;
  intents.length = 0;
  streamSeq += 1;
});

function send(payload: Record<string, unknown>) {
  (globalThis as any).window.__rexLensReceive(JSON.parse(JSON.stringify(payload)));
}

function turn(id: string, text: string, extra: Record<string, unknown> = {}) {
  return { turnId: id, role: 'assistant', text, timestamp: null, ...extra };
}

function transcript(pages: Array<{ pageId: string; turns: unknown[] }>, extra = {}) {
  return {
    view: 'transcript',
    blockId: `block:render-${streamSeq}`,
    encodedBlockId: `block%3Arender-${streamSeq}`,
    hasTranscript: true,
    hasMore: false,
    loading: false,
    loadingOlder: false,
    overflowText: {},
    handoffLabels: {},
    pages,
    ...extra,
  };
}

// Long enough to wrap: 6 lines at 400px, so each turn is a few viewports-worth in sum.
const PARA = 'lorem ipsum dolor sit amet '.repeat(11);

function manyTurns(prefix: string, n: number) {
  return Array.from({ length: n }, (_, i) => turn(`${prefix}${i}`, `${prefix}${i} ${PARA}`));
}

function scrollEl() {
  return doc.root.querySelector('.lens-scroll')!;
}

function turnEl(id: string) {
  return doc.root.querySelectorAll('.tx-turn').find((el) => el.getAttribute('data-turn-id') === id);
}

function viewportOffset(id: string) {
  const scroll = scrollEl();

  return turnEl(id)!.getBoundingClientRect().top - scroll.getBoundingClientRect().top;
}

function maxScroll() {
  const scroll = scrollEl();

  return scroll.scrollHeight - scroll.clientHeight;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

describe('lens.js incremental transcript diffing', () => {
  test('unchanged turns, <img> nodes and open tool cards survive a streaming update', () => {
    const t1 = turn('t1', 'First turn with a screenshot', {
      images: [{ mediaId: 'shot.1', width: 640, height: 360, label: 'shot.png' }],
      tools: [{ toolId: 'tool-1', name: 'Bash', summary: 'bun test', status: 'running' }],
    });
    const t2 = turn('t2', 'Second turn');
    const t3 = turn('t3', 'Streaming ', { streaming: true });

    send(transcript([{ pageId: 'p1', turns: [t1, t2, t3] }]));

    const article1 = turnEl('t1')!;
    const article2 = turnEl('t2')!;
    const article3 = turnEl('t3')!;
    const img = article1.querySelector('.tx-media-img')!;
    const gallery = article1.querySelector('.tx-gallery')!;
    const toolCard = article1.querySelector('.tool-card')!;

    toolCard.open = true;
    toolCard.dispatch('toggle');
    expect(article1.querySelectorAll('.tool-body')).toHaveLength(1);

    const md3 = article3.querySelector('.md-body')!;
    const head3 = article3.querySelector('.tx-turn-head')!;

    // Turn 3 streams more text and turn 4 is appended.
    const t3b = { ...t3, text: 'Streaming more words now' };
    const t4 = turn('t4', 'Fourth');

    send(transcript([{ pageId: 'p1', turns: [t1, t2, t3b, t4] }]));

    expect(turnEl('t1')).toBe(article1);
    expect(turnEl('t2')).toBe(article2);
    expect(article1.querySelector('.tx-media-img')).toBe(img);
    expect(article1.querySelector('.tx-gallery')).toBe(gallery);
    expect(article1.querySelector('.tool-card')).toBe(toolCard);
    expect(toolCard.open).toBe(true);
    expect(article1.querySelectorAll('.tool-body')).toHaveLength(1);

    // The streaming turn keeps its article and head; only its markdown part is rebuilt.
    expect(turnEl('t3')).toBe(article3);
    expect(article3.querySelector('.tx-turn-head')).toBe(head3);
    expect(article3.querySelector('.md-body')).not.toBe(md3);
    expect(article3.textContent).toContain('Streaming more words now');
    expect(turnEl('t4')).toBeDefined();

    const order = doc.root
      .querySelectorAll('.tx-turn')
      .map((el) => el.getAttribute('data-turn-id'));

    expect(order).toEqual(['t1', 't2', 't3', 't4']);
  });

  test('a changed tool card is rebuilt but stays open and hydrated (openToolIds)', () => {
    const tool = { toolId: 'tool-9', name: 'Bash', summary: 'make', status: 'running' };
    const t1 = turn('t1', 'Running a tool', { tools: [tool] });

    send(transcript([{ pageId: 'p1', turns: [t1] }]));

    const card = doc.root.querySelector('.tool-card')!;

    card.open = true;
    card.dispatch('toggle');
    expect(api.transcriptDebug().openToolIds).toContain('tool-9');

    const done = { ...tool, status: 'ok', exitCode: 0, outputPreview: 'built' };

    send(transcript([{ pageId: 'p1', turns: [{ ...t1, tools: [done] }] }]));

    const rebuilt = doc.root.querySelector('.tool-card')!;

    expect(rebuilt).not.toBe(card);
    expect(rebuilt.open).toBe(true);
    expect(rebuilt.querySelector('.tool-output')!.textContent).toBe('built');
  });

  test('Copy reads the latest streamed text and intents keep blockId/renderNonce', () => {
    const t1 = turn('t1', 'partial', { streaming: true });

    send(transcript([{ pageId: 'p1', turns: [t1] }]));
    send(transcript([{ pageId: 'p1', turns: [{ ...t1, text: 'partial and complete' }] }]));

    const copy = turnEl('t1')!
      .querySelectorAll('.lens-btn-ghost')
      .find((b) => b.textContent === 'Copy')!;

    copy.dispatch('click');
    expect(intents.at(-1)).toEqual({
      type: 'copyText',
      text: 'partial and complete',
      blockId: `block:render-${streamSeq}`,
      renderNonce: '',
    });
  });

  test('a new stream rebuilds the shell and forgets open tools', () => {
    const t1 = turn('t1', 'x', { tools: [{ toolId: 'tool-a', name: 'Bash' }] });

    send(transcript([{ pageId: 'p1', turns: [t1] }]));

    const card = doc.root.querySelector('.tool-card')!;

    card.open = true;
    card.dispatch('toggle');

    const oldScroll = scrollEl();

    streamSeq += 1;
    send(transcript([{ pageId: 'p1', turns: [t1] }]));

    expect(scrollEl()).not.toBe(oldScroll);
    expect(doc.root.querySelector('.tool-card')!.open).toBe(false);
    expect(api.transcriptDebug().openToolIds).toEqual([]);
  });
});

describe('lens.js scroll anchoring', () => {
  test('appending a turn while reading history does not move the view', () => {
    const turns = manyTurns('a', 12);

    send(transcript([{ pageId: 'p1', turns }]));

    const scroll = scrollEl();

    expect(scroll.scrollTop).toBe(maxScroll());

    scroll.scrollTop = 300;
    expect(api.transcriptDebug().pinned).toBe(false);

    const before = scroll.scrollTop;
    const anchorId = 'a2';
    const anchorOffset = viewportOffset(anchorId);

    send(transcript([{ pageId: 'p1', turns: [...turns, turn('a12', PARA)] }]));

    expect(scrollEl()).toBe(scroll);
    expect(scroll.scrollTop).toBe(before);
    expect(viewportOffset(anchorId)).toBe(anchorOffset);
  });

  test('pinned view follows the tail when a turn is appended', () => {
    const turns = manyTurns('b', 8);

    send(transcript([{ pageId: 'p1', turns }]));
    send(transcript([{ pageId: 'p1', turns: [...turns, turn('b8', PARA)] }]));

    expect(scrollEl().scrollTop).toBe(maxScroll());
  });

  test('prepending older turns keeps the first visible turn in place', () => {
    const turns = manyTurns('c', 10);

    send(transcript([{ pageId: 'p2', turns }], { hasMore: true }));

    const scroll = scrollEl();

    scroll.scrollTop = 200;

    const first = doc.root
      .querySelectorAll('.tx-turn')
      .find((el) => el.getBoundingClientRect().bottom > scroll.getBoundingClientRect().top + 1)!;
    const id = first.getAttribute('data-turn-id')!;
    const offset = viewportOffset(id);

    send(
      transcript([
        { pageId: 'p1', turns: manyTurns('older', 4) },
        { pageId: 'p2', turns },
      ])
    );

    expect(viewportOffset(id)).toBe(offset);
    expect(scroll.scrollTop).toBeGreaterThan(200);
  });
});

describe('lens.js resize handling', () => {
  test('ResizeObserver re-pins a pinned transcript after the rack narrows', () => {
    send(transcript([{ pageId: 'p1', turns: manyTurns('d', 8) }]));

    const scroll = scrollEl();

    FakeResizeObserver.fire((t) => t === scroll);
    layout.width = 250;
    expect(scroll.scrollTop).toBeLessThan(maxScroll());

    FakeResizeObserver.fire((t) => t === scroll);
    expect(scroll.scrollTop).toBe(maxScroll());
  });

  test('a width change keeps the first visible turn anchored when reading history', () => {
    send(transcript([{ pageId: 'p1', turns: manyTurns('e', 10) }]));

    const scroll = scrollEl();

    FakeResizeObserver.fire((t) => t === scroll);
    scroll.scrollTop = 500;

    const first = doc.root
      .querySelectorAll('.tx-turn')
      .find((el) => el.getBoundingClientRect().bottom > scroll.getBoundingClientRect().top + 1)!;
    const id = first.getAttribute('data-turn-id')!;
    const offsetRatioBefore = viewportOffset(id);

    layout.width = 600;
    FakeResizeObserver.fire((t) => t === scroll);

    expect(viewportOffset(id)).toBe(offsetRatioBefore);
  });

  test('a width change clears pageHeights measured at the old width', () => {
    const pages = Array.from({ length: 7 }, (_, i) => ({
      pageId: `pg${i}`,
      turns: manyTurns(`pg${i}-`, 3),
    }));

    send(transcript(pages));

    const scroll = scrollEl();

    FakeResizeObserver.fire((t) => t === scroll);
    expect(api.transcriptDebug().mountedPages).toBe(5);

    // Hydrate the first page: the window slides up and the tail pages are measured + parked.
    const slot0 = doc.root
      .querySelectorAll('.page-spacer')
      .find((el) => el.getAttribute('data-page-index') === '0')!;

    FakeIntersectionObserver.intersect(slot0);
    expect(api.transcriptDebug().pageHeights).toBeGreaterThan(0);

    // Same width: cache kept. New width: cache dropped.
    FakeResizeObserver.fire((t) => t === scroll);
    expect(api.transcriptDebug().pageHeights).toBeGreaterThan(0);

    layout.width = 320;
    FakeResizeObserver.fire((t) => t === scroll);
    expect(api.transcriptDebug().pageHeights).toBe(0);
  });

  test('hydrating any page above the viewport corrects scrollTop by its height delta', () => {
    const pages = Array.from({ length: 8 }, (_, i) => ({
      pageId: `h${i}`,
      turns: manyTurns(`h${i}-`, 3),
    }));

    send(transcript(pages));

    const scroll = scrollEl();

    // Read page 3 (mounted window is 3..7); page 2 is a spacer just above the viewport.
    const slot3 = doc.root
      .querySelectorAll('.tx-page')
      .find((el) => el.getAttribute('data-page-index') === '3')!;

    scroll.scrollTop =
      scroll.scrollTop +
      slot3.getBoundingClientRect().top -
      scroll.getBoundingClientRect().top +
      40;
    expect(api.transcriptDebug().pinned).toBe(false);

    const id = 'h3-1';
    const offset = viewportOffset(id);
    const slot2 = doc.root
      .querySelectorAll('.page-spacer')
      .find((el) => el.getAttribute('data-page-index') === '2')!;

    FakeIntersectionObserver.intersect(slot2);

    expect(slot2.classList.contains('tx-page')).toBe(true);
    expect(viewportOffset(id)).toBe(offset);
  });

  test('an image without dimensions re-pins the transcript when it loads', () => {
    const t1 = turn('img1', 'shot', { images: [{ mediaId: 'nodims.1', label: 'n.png' }] });

    send(transcript([{ pageId: 'p1', turns: [...manyTurns('f', 6), t1] }]));

    const scroll = scrollEl();
    const img = turnEl('img1')!.querySelector('.tx-media-img')!;

    img.loadedHeight = 400;
    expect(scroll.scrollTop).toBeLessThan(maxScroll());

    img.dispatch('load');
    expect(scroll.scrollTop).toBe(maxScroll());
  });
});

describe('lens.js split diff hysteresis', () => {
  test('resolveSplitMode switches to unified below 500px and back only above 540px', () => {
    const { resolveSplitMode } = api;

    expect(api.SPLIT_NARROW_ENTER_PX).toBe(500);
    expect(api.SPLIT_NARROW_EXIT_PX).toBe(540);
    expect(resolveSplitMode(true, 800, false)).toEqual({ split: true, narrow: false });
    expect(resolveSplitMode(true, 520, false)).toEqual({ split: true, narrow: false });
    expect(resolveSplitMode(true, 499, false)).toEqual({ split: false, narrow: true });
    expect(resolveSplitMode(true, 520, true)).toEqual({ split: false, narrow: true });
    expect(resolveSplitMode(true, 540, true)).toEqual({ split: false, narrow: true });
    expect(resolveSplitMode(true, 541, true)).toEqual({ split: true, narrow: false });
    expect(resolveSplitMode(false, 800, false).split).toBe(false);
    // Unknown width (hidden view) keeps the previous state.
    expect(resolveSplitMode(true, 0, true)).toEqual({ split: false, narrow: true });
  });

  test('changes view re-renders split <-> unified as the rack crosses the thresholds', () => {
    const changes = {
      view: 'changes',
      blockId: 'block:diff',
      mode: 'working',
      splitView: true,
      expandAll: true,
      filterQuery: '',
      files: [
        {
          fileId: 'f1',
          patchHash: 'h1',
          path: 'src/a.ts',
          status: 'modified',
          additions: 1,
          deletions: 1,
          patch: '@@ -1,1 +1,1 @@\n-const a = 1;\n+const a = 2;\n',
          viewed: false,
        },
      ],
    };
    const isSplit = () => doc.root.querySelectorAll('.diff-split-grid').length > 0;
    const fireRoot = () => FakeResizeObserver.fire((t) => t === doc.root);

    layout.width = 800;
    send(changes);
    expect(isSplit()).toBe(true);

    layout.width = 520;
    fireRoot();
    expect(isSplit()).toBe(true);

    layout.width = 480;
    fireRoot();
    expect(isSplit()).toBe(false);
    expect(doc.root.querySelectorAll('.diff-line').length).toBeGreaterThan(0);

    layout.width = 530;
    fireRoot();
    expect(isSplit()).toBe(false);

    layout.width = 560;
    fireRoot();
    expect(isSplit()).toBe(true);
  });
});

describe('lens.js security contract', () => {
  test('zero HTML/code sinks, inline handlers or programmatic focus', () => {
    const src = readFileSync(LENS_JS, 'utf8');
    const needles = [
      'innerHTML',
      'outerHTML',
      'insertAdjacentHTML',
      'document.write',
      'eval(',
      'new Function',
      '.focus(',
    ];

    for (const needle of needles) {
      expect(src.includes(needle)).toBe(false);
    }

    // No inline on* handlers, whether assigned as properties or attributes.
    expect(/\.on[a-z]+\s*=[^=]/.test(src)).toBe(false);
    expect(/setAttribute\(\s*['"]on/i.test(src)).toBe(false);
  });
});

describe('lens theme + responsive CSS', () => {
  test('OLED flag follows a pure-black panel and theme injection stays hex-only', () => {
    const setTheme = (globalThis as any).window.__rexLensSetTheme;
    const html = doc.documentElement;

    setTheme({ '--rex-bg-panel': '#000000', '--rex-evil': 'red; x: url(y)' }, 'dark');
    expect(html.dataset.rexOled).toBe('1');
    expect(html.dataset.rexScheme).toBe('dark');
    expect(html.style.getProperty('--rex-evil')).toBeUndefined();

    setTheme({ '--rex-bg-panel': '#FAFAF9' }, 'light');
    expect(html.dataset.rexOled).toBeUndefined();
    expect(html.dataset.rexScheme).toBe('light');
  });

  test('lens.css carries the narrow-rack, aspect and contrast fixes', () => {
    const css = readFileSync(join(WEB_DIR, 'lens.css'), 'utf8');

    const block = (selector: string) => {
      const start = css.indexOf(`\n${selector} {`);

      expect(start).toBeGreaterThanOrEqual(0);

      return css.slice(start, css.indexOf('}', start));
    };

    expect(css).toContain(":root[data-rex-scheme='dark'] {\n  color-scheme: dark;");
    expect(css).toContain(":root[data-rex-scheme='light'] {\n  color-scheme: light;");
    expect(block('.tx-gallery')).toContain('minmax(min(220px, 100%), 1fr)');
    expect(block('.tx-media-img')).toContain('object-fit: contain');
    expect(block('.tx-media-img')).toContain('max-width: 100%');
    expect(block('.diff-toolbar')).toContain('flex-wrap: nowrap');
    expect(block('.diff-filter-input')).toContain('flex: 1 1 80px');
    expect(block('.diff-filter-input')).toContain('appearance: none');
    expect(block('.diff-split-cell .diff-code')).toContain('white-space: pre-wrap');
    expect(block('.diff-split-cell .diff-code')).toContain('overflow-wrap: anywhere');
    expect(block('.tx-turn-head')).toContain('flex-wrap: wrap');
    expect(block('.tx-model-tag')).toContain('text-overflow: ellipsis');
    expect(block('.tok-com')).toContain('var(--rex-text-dim)');
    expect(css).toContain('@container lens (max-width: 440px)');
    expect(css).toContain('max-width: 1120px');
    expect(css).toMatch(/^::-webkit-scrollbar-thumb \{/m);
    // Stacked opacity on text-bearing surfaces was replaced by color-mix.
    expect(/opacity:\s*0\.(45|62|65|88)/.test(css)).toBe(false);
  });
});
