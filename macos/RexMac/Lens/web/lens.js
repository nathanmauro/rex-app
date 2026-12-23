/* Sandboxed stateless renderer for Rex macOS Lens Rack (Transcript, Stage Transcript, Changes).
 * Security contract (§3.4):
 * - DOM-by-construction ONLY (`createElement` + `textContent`).
 * - Zero dynamic HTML/code sinks, zero network calls, zero programmatic focus calls (§3.3).
 */
(function () {
  'use strict';

  var MAX_MOUNTED_PAGES = 5;
  var MAX_TURNS_WINDOW = 300;
  var MAX_DOM_NODES = 25000;
  var ESTIMATED_DEFAULT_PAGE_HEIGHT = 480;

  var currentPayload = null;
  var pageHeights = new Map();
  var mountedPages = new Set();
  var activeStreamSignature = '';
  var lastRenderedView = '';
  var pendingFilterTimer = null;
  var collapsedDiffFiles = new Map();
  var openToolIds = new Set();

  // Split diff falls back to unified when narrow; the gap between the two thresholds keeps
  // it from flapping while the rack divider is dragged across one width.
  var SPLIT_NARROW_ENTER_PX = 500;
  var SPLIT_NARROW_EXIT_PX = 540;
  var splitNarrow = false;
  var renderedSplitView = false;
  var rootResizeObserver = null;

  // =========================================================================
  // Outbound typed intents
  // =========================================================================

  function postIntent(intent) {
    if (
      typeof window !== 'undefined' &&
      window.webkit &&
      window.webkit.messageHandlers &&
      window.webkit.messageHandlers.lensIntent
    ) {
      var outbound = intent;

      if (
        intent &&
        typeof intent === 'object' &&
        intent.type !== 'ready' &&
        currentPayload &&
        typeof currentPayload.blockId === 'string'
      ) {
        outbound = Object.assign({}, intent, {
          blockId: currentPayload.blockId,
          renderNonce:
            typeof window.__rexLensRenderNonce === 'string' ? window.__rexLensRenderNonce : '',
        });
      }

      window.webkit.messageHandlers.lensIntent.postMessage(outbound);
    }
  }

  // =========================================================================
  // URL & ID sanitization
  // =========================================================================

  function sanitizeHref(raw) {
    if (typeof raw !== 'string') {
      return null;
    }

    var trimmed = raw.trim();

    if (!trimmed || trimmed.length > 4096) {
      return null;
    }

    // Reject control chars or whitespace inside scheme
    for (var i = 0; i < trimmed.length; i++) {
      if (trimmed.charCodeAt(i) < 0x20) {
        return null;
      }
    }

    try {
      var parsed = new URL(trimmed);

      if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
        if (parsed.hostname && parsed.hostname.length > 0) {
          return parsed.href;
        }
      }

      return null;
    } catch (_err) {
      return null;
    }
  }

  function isSafeOpaqueId(value) {
    if (typeof value !== 'string' || value.length === 0 || value.length > 256) {
      return false;
    }

    return (
      value.indexOf('/') === -1 &&
      value.indexOf('\\') === -1 &&
      value.indexOf('..') === -1 &&
      value.indexOf('\0') === -1
    );
  }

  function buildMediaURL(encodedBlockId, mediaId) {
    if (typeof encodedBlockId !== 'string' || !encodedBlockId) {
      return null;
    }

    if (!isSafeOpaqueId(mediaId)) {
      return null;
    }

    return 'rexlens://media/' + encodedBlockId + '/' + encodeURIComponent(mediaId);
  }

  // =========================================================================
  // Zero-CDN Syntax Tokenizer (maps strictly to --rex-ansi-* classes)
  // =========================================================================

  var KEYWORD_SETS = {
    swift: new Set([
      'import',
      'struct',
      'class',
      'actor',
      'enum',
      'protocol',
      'extension',
      'func',
      'init',
      'deinit',
      'let',
      'var',
      'public',
      'private',
      'internal',
      'fileprivate',
      'open',
      'static',
      'final',
      'override',
      'mutating',
      'nonisolated',
      'async',
      'await',
      'throws',
      'rethrows',
      'try',
      'catch',
      'throw',
      'guard',
      'if',
      'else',
      'switch',
      'case',
      'default',
      'for',
      'in',
      'while',
      'repeat',
      'return',
      'break',
      'continue',
      'defer',
      'where',
      'some',
      'any',
      'as',
      'is',
      'nil',
      'true',
      'false',
      'self',
      'Self',
      'super',
      'typealias',
      'weak',
      'unowned',
    ]),
    py: new Set([
      'import',
      'from',
      'as',
      'def',
      'class',
      'return',
      'if',
      'elif',
      'else',
      'for',
      'in',
      'while',
      'try',
      'except',
      'finally',
      'raise',
      'with',
      'yield',
      'lambda',
      'pass',
      'break',
      'continue',
      'and',
      'or',
      'not',
      'is',
      'None',
      'True',
      'False',
      'async',
      'await',
      'global',
      'nonlocal',
      'assert',
      'del',
    ]),
    ts: new Set([
      'import',
      'export',
      'from',
      'default',
      'function',
      'const',
      'let',
      'var',
      'class',
      'extends',
      'implements',
      'interface',
      'type',
      'enum',
      'namespace',
      'async',
      'await',
      'return',
      'if',
      'else',
      'switch',
      'case',
      'for',
      'of',
      'in',
      'while',
      'do',
      'try',
      'catch',
      'finally',
      'throw',
      'new',
      'typeof',
      'instanceof',
      'keyof',
      'readonly',
      'private',
      'public',
      'protected',
      'static',
      'as',
      'satisfies',
      'null',
      'undefined',
      'true',
      'false',
      'this',
      'super',
      'void',
      'break',
      'continue',
      'declare',
    ]),
    go: new Set([
      'package',
      'import',
      'func',
      'type',
      'struct',
      'interface',
      'map',
      'chan',
      'var',
      'const',
      'if',
      'else',
      'switch',
      'case',
      'default',
      'for',
      'range',
      'return',
      'go',
      'defer',
      'select',
      'break',
      'continue',
      'nil',
      'true',
      'false',
      'fallthrough',
    ]),
    rs: new Set([
      'use',
      'mod',
      'pub',
      'fn',
      'struct',
      'enum',
      'trait',
      'impl',
      'for',
      'in',
      'let',
      'mut',
      'const',
      'static',
      'if',
      'else',
      'match',
      'loop',
      'while',
      'return',
      'break',
      'continue',
      'async',
      'await',
      'move',
      'ref',
      'where',
      'type',
      'crate',
      'self',
      'Self',
      'super',
      'as',
      'true',
      'false',
      'unsafe',
      'dyn',
    ]),
    kt: new Set([
      'package',
      'import',
      'class',
      'data',
      'sealed',
      'object',
      'interface',
      'fun',
      'val',
      'var',
      'private',
      'public',
      'internal',
      'protected',
      'override',
      'suspend',
      'if',
      'else',
      'when',
      'for',
      'in',
      'while',
      'return',
      'try',
      'catch',
      'finally',
      'throw',
      'null',
      'true',
      'false',
      'this',
      'super',
      'is',
      'as',
      'companion',
      'lateinit',
      'by',
    ]),
    sh: new Set([
      'if',
      'then',
      'else',
      'elif',
      'fi',
      'for',
      'in',
      'do',
      'done',
      'while',
      'case',
      'esac',
      'function',
      'local',
      'export',
      'readonly',
      'return',
      'exit',
      'set',
      'unset',
      'shift',
      'true',
      'false',
    ]),
    sql: new Set([
      'SELECT',
      'FROM',
      'WHERE',
      'JOIN',
      'LEFT',
      'RIGHT',
      'INNER',
      'ON',
      'AS',
      'INSERT',
      'INTO',
      'VALUES',
      'UPDATE',
      'SET',
      'DELETE',
      'CREATE',
      'TABLE',
      'INDEX',
      'DROP',
      'ALTER',
      'ORDER',
      'BY',
      'GROUP',
      'HAVING',
      'LIMIT',
      'AND',
      'OR',
      'NOT',
      'NULL',
      'PRIMARY',
      'KEY',
      'DISTINCT',
      'select',
      'from',
      'where',
      'join',
      'on',
      'as',
      'insert',
      'into',
      'values',
      'update',
      'set',
      'delete',
      'create',
      'table',
      'order',
      'by',
      'group',
      'limit',
      'and',
      'or',
      'not',
      'null',
    ]),
    json: new Set(['true', 'false', 'null']),
  };

  function normalizeLang(raw) {
    if (!raw || typeof raw !== 'string') {
      return 'txt';
    }

    var l = raw.toLowerCase().trim();

    if (l === 'python' || l === 'py') {
      return 'py';
    }

    if (l === 'typescript' || l === 'ts' || l === 'tsx') {
      return 'ts';
    }

    if (l === 'javascript' || l === 'js' || l === 'jsx' || l === 'mjs' || l === 'cjs') {
      return 'js';
    }

    if (l === 'swift') {
      return 'swift';
    }

    if (l === 'rust' || l === 'rs') {
      return 'rs';
    }

    if (l === 'golang' || l === 'go') {
      return 'go';
    }

    if (l === 'kotlin' || l === 'kt' || l === 'kts') {
      return 'kt';
    }

    if (l === 'bash' || l === 'zsh' || l === 'shell' || l === 'sh') {
      return 'sh';
    }

    if (l === 'json' || l === 'jsonc') {
      return 'json';
    }

    if (l === 'markdown' || l === 'md') {
      return 'md';
    }

    if (l === 'sql') {
      return 'sql';
    }

    if (l === 'yaml' || l === 'yml') {
      return 'yml';
    }

    if (l === 'css') {
      return 'css';
    }

    return l.slice(0, 8) || 'txt';
  }

  function langFromPath(filePath) {
    if (!filePath || typeof filePath !== 'string') {
      return 'txt';
    }

    var slash = filePath.lastIndexOf('/');
    var base = slash >= 0 ? filePath.slice(slash + 1) : filePath;
    var dot = base.lastIndexOf('.');

    if (dot <= 0 || dot === base.length - 1) {
      return 'txt';
    }

    return normalizeLang(base.slice(dot + 1));
  }

  function tokenizeCode(line, rawLang) {
    var text = typeof line === 'string' ? line : '';

    if (text.length === 0) {
      return [];
    }

    // Guard against huge minified single lines stalling the renderer
    if (text.length > 2048) {
      return [{ type: null, text: text }];
    }

    var lang = normalizeLang(rawLang);
    var keywords = KEYWORD_SETS[lang] || (lang === 'js' ? KEYWORD_SETS.ts : null);
    var hashComments = lang === 'py' || lang === 'sh' || lang === 'yml';
    var slashComments =
      lang === 'swift' ||
      lang === 'ts' ||
      lang === 'js' ||
      lang === 'go' ||
      lang === 'rs' ||
      lang === 'kt' ||
      lang === 'css';
    var dashComments = lang === 'sql';

    var tokens = [];
    var i = 0;
    var n = text.length;

    function push(type, value) {
      if (!value) {
        return;
      }

      if (tokens.length > 0 && tokens[tokens.length - 1].type === type) {
        tokens[tokens.length - 1].text += value;
      } else {
        tokens.push({ type: type, text: value });
      }
    }

    while (i < n) {
      var ch = text[i];

      // Line comments
      if (hashComments && ch === '#') {
        push('com', text.slice(i));
        break;
      }

      if (slashComments && ch === '/' && text[i + 1] === '/') {
        push('com', text.slice(i));
        break;
      }

      if (slashComments && ch === '/' && text[i + 1] === '*') {
        var closeBlock = text.indexOf('*/', i + 2);

        if (closeBlock >= 0) {
          push('com', text.slice(i, closeBlock + 2));
          i = closeBlock + 2;
        } else {
          push('com', text.slice(i));
          break;
        }

        continue;
      }

      if (dashComments && ch === '-' && text[i + 1] === '-') {
        push('com', text.slice(i));
        break;
      }

      // Attributes / decorators (@MainActor, @dataclass)
      if (ch === '@' && i + 1 < n && /[A-Za-z_]/.test(text[i + 1])) {
        var aEnd = i + 2;

        while (aEnd < n && /[A-Za-z0-9_]/.test(text[aEnd])) {
          aEnd++;
        }

        push('attr', text.slice(i, aEnd));
        i = aEnd;
        continue;
      }

      // Quoted strings
      if (
        ch === '"' ||
        ch === "'" ||
        (ch === '`' && (lang === 'ts' || lang === 'js' || lang === 'go'))
      ) {
        var quote = ch;
        var j = i + 1;

        while (j < n) {
          if (text[j] === '\\' && j + 1 < n) {
            j += 2;
            continue;
          }

          if (text[j] === quote) {
            j++;
            break;
          }

          j++;
        }

        var literal = text.slice(i, j);

        // JSON object keys vs string values
        if (lang === 'json' && quote === '"') {
          var k = j;

          while (k < n && (text[k] === ' ' || text[k] === '\t')) {
            k++;
          }

          push(text[k] === ':' ? 'prop' : 'str', literal);
        } else {
          push('str', literal);
        }

        i = j;
        continue;
      }

      // Numbers
      if (/[0-9]/.test(ch) && (i === 0 || !/[A-Za-z0-9_]/.test(text[i - 1]))) {
        var numEnd = i + 1;

        if (ch === '0' && (text[numEnd] === 'x' || text[numEnd] === 'X')) {
          numEnd++;

          while (numEnd < n && /[0-9A-Fa-f_]/.test(text[numEnd])) {
            numEnd++;
          }
        } else {
          while (numEnd < n && /[0-9._]/.test(text[numEnd])) {
            numEnd++;
          }
        }

        push('num', text.slice(i, numEnd));
        i = numEnd;
        continue;
      }

      // Identifiers / keywords / types / function calls
      if (/[A-Za-z_]/.test(ch)) {
        var idEnd = i + 1;

        while (idEnd < n && /[A-Za-z0-9_]/.test(text[idEnd])) {
          idEnd++;
        }

        var word = text.slice(i, idEnd);

        if (keywords && keywords.has(word)) {
          push('kw', word);
        } else if (/^[A-Z][A-Za-z0-9_]*$/.test(word) && word.length > 1) {
          push('type', word);
        } else if (text[idEnd] === '(') {
          push('fn', word);
        } else if (i > 0 && text[i - 1] === '.') {
          push('prop', word);
        } else {
          push(null, word);
        }

        i = idEnd;
        continue;
      }

      // Operators
      if ('=+-*/%<>!&|?:~^'.indexOf(ch) >= 0) {
        push('op', ch);
        i++;
        continue;
      }

      push(null, ch);
      i++;
    }

    return tokens;
  }

  function appendHighlightedLine(parent, doc, line, lang) {
    var tokens = tokenizeCode(line, lang);

    if (tokens.length === 0) {
      parent.appendChild(doc.createTextNode(' '));

      return;
    }

    for (var i = 0; i < tokens.length; i++) {
      var tok = tokens[i];

      if (!tok.type) {
        parent.appendChild(doc.createTextNode(tok.text));
      } else {
        var span = doc.createElement('span');

        span.className = 'tok-' + tok.type;
        span.textContent = tok.text;
        parent.appendChild(span);
      }
    }
  }

  // =========================================================================
  // Safe Zero-CDN Markdown AST Parser (`html: false` by construction)
  // =========================================================================

  function parseInlineTokens(text) {
    var input = typeof text === 'string' ? text : '';
    var tokens = [];
    var i = 0;
    var n = input.length;

    function pushText(s) {
      if (!s) {
        return;
      }

      if (tokens.length > 0 && tokens[tokens.length - 1].kind === 'text') {
        tokens[tokens.length - 1].value += s;
      } else {
        tokens.push({ kind: 'text', value: s });
      }
    }

    while (i < n) {
      var ch = input[i];

      // Backslash escape
      if (ch === '\\' && i + 1 < n && '\\`*_{}[]()#+-.!~'.indexOf(input[i + 1]) >= 0) {
        pushText(input[i + 1]);
        i += 2;
        continue;
      }

      // Inline code span
      if (ch === '`') {
        var closeTick = input.indexOf('`', i + 1);

        if (closeTick > i + 1) {
          tokens.push({ kind: 'code', value: input.slice(i + 1, closeTick) });
          i = closeTick + 1;
          continue;
        }
      }

      // Safe Markdown link: [label](url)
      if (ch === '[') {
        var closeBracket = input.indexOf(']', i + 1);

        if (closeBracket > i + 1 && input[closeBracket + 1] === '(') {
          var closeParen = input.indexOf(')', closeBracket + 2);

          if (closeParen > closeBracket + 2) {
            var label = input.slice(i + 1, closeBracket);
            var rawHref = input.slice(closeBracket + 2, closeParen);
            var safeHref = sanitizeHref(rawHref);

            if (safeHref) {
              tokens.push({ kind: 'link', label: label, href: safeHref });
            } else {
              // Unsafe schemes (javascript:, data:, vbscript:, file:, etc.) degrade to plain text
              pushText(label);
            }

            i = closeParen + 1;
            continue;
          }
        }
      }

      // Bold (**text** or __text__)
      if ((ch === '*' && input[i + 1] === '*') || (ch === '_' && input[i + 1] === '_')) {
        var marker = ch + ch;
        var closeBold = input.indexOf(marker, i + 2);

        if (closeBold > i + 2) {
          tokens.push({
            kind: 'strong',
            children: parseInlineTokens(input.slice(i + 2, closeBold)),
          });
          i = closeBold + 2;
          continue;
        }
      }

      // Strikethrough (~~text~~)
      if (ch === '~' && input[i + 1] === '~') {
        var closeStrike = input.indexOf('~~', i + 2);

        if (closeStrike > i + 2) {
          tokens.push({
            kind: 'del',
            children: parseInlineTokens(input.slice(i + 2, closeStrike)),
          });
          i = closeStrike + 2;
          continue;
        }
      }

      // Italic (*text* or _text_)
      if (ch === '*' || (ch === '_' && (i === 0 || /\s/.test(input[i - 1])))) {
        var closeEm = input.indexOf(ch, i + 1);

        if (closeEm > i + 1 && input[i + 1] !== ' ' && input[closeEm - 1] !== ' ') {
          tokens.push({
            kind: 'em',
            children: parseInlineTokens(input.slice(i + 1, closeEm)),
          });
          i = closeEm + 1;
          continue;
        }
      }

      pushText(ch);
      i++;
    }

    return tokens;
  }

  function parseMarkdownBlocks(rawText) {
    var text = typeof rawText === 'string' ? rawText.replace(/\r\n?/g, '\n') : '';
    var lines = text.split('\n');
    var blocks = [];
    var i = 0;

    while (i < lines.length) {
      var line = lines[i];

      if (/^\s*$/.test(line)) {
        i++;
        continue;
      }

      // Fenced code block ```lang
      var fenceMatch = /^\s*```([A-Za-z0-9_+-]*)\s*$/.exec(line);

      if (fenceMatch) {
        var lang = fenceMatch[1] || '';
        var codeLines = [];

        i++;

        while (i < lines.length && !/^\s*```\s*$/.test(lines[i])) {
          codeLines.push(lines[i]);
          i++;
        }

        if (i < lines.length) {
          i++;
        }

        blocks.push({ kind: 'code', lang: lang, text: codeLines.join('\n') });
        continue;
      }

      // Horizontal rule
      if (/^\s*(?:---+|___+|\*\*\*+)\s*$/.test(line)) {
        blocks.push({ kind: 'hr' });
        i++;
        continue;
      }

      // Heading (#..####)
      var headMatch = /^(#{1,4})\s+(.+)$/.exec(line);

      if (headMatch) {
        blocks.push({ kind: 'heading', level: headMatch[1].length, text: headMatch[2].trim() });
        i++;
        continue;
      }

      // Blockquote
      if (/^\s*>\s?/.test(line)) {
        var quoteLines = [];

        while (i < lines.length && /^\s*>\s?/.test(lines[i])) {
          quoteLines.push(lines[i].replace(/^\s*>\s?/, ''));
          i++;
        }

        blocks.push({ kind: 'blockquote', text: quoteLines.join('\n') });
        continue;
      }

      // Unordered list
      if (/^\s*[-*+]\s+/.test(line)) {
        var ulItems = [];

        while (i < lines.length && /^\s*[-*+]\s+/.test(lines[i])) {
          ulItems.push(lines[i].replace(/^\s*[-*+]\s+/, ''));
          i++;
        }

        blocks.push({ kind: 'ul', items: ulItems });
        continue;
      }

      // Ordered list
      if (/^\s*\d+\.\s+/.test(line)) {
        var olItems = [];

        while (i < lines.length && /^\s*\d+\.\s+/.test(lines[i])) {
          olItems.push(lines[i].replace(/^\s*\d+\.\s+/, ''));
          i++;
        }

        blocks.push({ kind: 'ol', items: olItems });
        continue;
      }

      // Paragraph
      var paraLines = [];

      while (
        i < lines.length &&
        !/^\s*$/.test(lines[i]) &&
        !/^\s*```/.test(lines[i]) &&
        !/^(#{1,4})\s+/.test(lines[i]) &&
        !/^\s*>\s?/.test(lines[i]) &&
        !/^\s*[-*+]\s+/.test(lines[i]) &&
        !/^\s*\d+\.\s+/.test(lines[i]) &&
        !/^\s*(?:---+|___+|\*\*\*+)\s*$/.test(lines[i])
      ) {
        paraLines.push(lines[i]);
        i++;
      }

      if (paraLines.length > 0) {
        blocks.push({ kind: 'paragraph', text: paraLines.join('\n') });
      }
    }

    return blocks;
  }

  function appendInlineNodes(parent, doc, tokens, onOpenLink) {
    for (var i = 0; i < tokens.length; i++) {
      var tok = tokens[i];

      if (tok.kind === 'text') {
        parent.appendChild(doc.createTextNode(tok.value));
      } else if (tok.kind === 'code') {
        var codeEl = doc.createElement('code');

        codeEl.className = 'md-inline-code';
        codeEl.textContent = tok.value;
        parent.appendChild(codeEl);
      } else if (tok.kind === 'strong') {
        var strong = doc.createElement('strong');

        appendInlineNodes(strong, doc, tok.children, onOpenLink);
        parent.appendChild(strong);
      } else if (tok.kind === 'em') {
        var em = doc.createElement('em');

        appendInlineNodes(em, doc, tok.children, onOpenLink);
        parent.appendChild(em);
      } else if (tok.kind === 'del') {
        var del = doc.createElement('del');

        appendInlineNodes(del, doc, tok.children, onOpenLink);
        parent.appendChild(del);
      } else if (tok.kind === 'link') {
        var safeUrl = sanitizeHref(tok.href);

        if (!safeUrl) {
          parent.appendChild(doc.createTextNode(tok.label));
        } else {
          var anchor = doc.createElement('a');

          anchor.className = 'md-link';
          anchor.setAttribute('href', safeUrl);
          anchor.setAttribute('rel', 'noreferrer noopener');
          anchor.textContent = tok.label;

          (function (href) {
            anchor.addEventListener('click', function (ev) {
              ev.preventDefault();

              if (onOpenLink) {
                onOpenLink(href);
              }
            });
          })(safeUrl);

          parent.appendChild(anchor);
        }
      }
    }
  }

  function buildMarkdownDOM(doc, rawText, hooks) {
    var container = doc.createElement('div');

    container.className = 'md-body';
    var blocks = parseMarkdownBlocks(rawText);

    var onCopy =
      hooks && hooks.onCopy
        ? hooks.onCopy
        : function (t) {
            postIntent({ type: 'copyText', text: t });
          };

    var onLink =
      hooks && hooks.onOpenLink
        ? hooks.onOpenLink
        : function (u) {
            postIntent({ type: 'openLink', url: u });
          };

    for (var i = 0; i < blocks.length; i++) {
      var b = blocks[i];

      if (b.kind === 'paragraph') {
        var p = doc.createElement('p');
        var pLines = b.text.split('\n');

        for (var pl = 0; pl < pLines.length; pl++) {
          if (pl > 0) {
            p.appendChild(doc.createElement('br'));
          }

          appendInlineNodes(p, doc, parseInlineTokens(pLines[pl]), onLink);
        }

        container.appendChild(p);
      } else if (b.kind === 'heading') {
        var tag = 'h' + Math.max(1, Math.min(4, b.level));
        var h = doc.createElement(tag);

        appendInlineNodes(h, doc, parseInlineTokens(b.text), onLink);
        container.appendChild(h);
      } else if (b.kind === 'hr') {
        container.appendChild(doc.createElement('hr'));
      } else if (b.kind === 'blockquote') {
        var bq = doc.createElement('blockquote');

        appendInlineNodes(bq, doc, parseInlineTokens(b.text), onLink);
        container.appendChild(bq);
      } else if (b.kind === 'ul' || b.kind === 'ol') {
        var list = doc.createElement(b.kind);

        for (var li = 0; li < b.items.length; li++) {
          var item = doc.createElement('li');

          appendInlineNodes(item, doc, parseInlineTokens(b.items[li]), onLink);
          list.appendChild(item);
        }

        container.appendChild(list);
      } else if (b.kind === 'code') {
        var wrap = doc.createElement('div');

        wrap.className = 'md-code-wrap';

        var head = doc.createElement('div');

        head.className = 'md-code-head';
        var langSpan = doc.createElement('span');

        langSpan.textContent = b.lang ? b.lang : 'text';
        head.appendChild(langSpan);

        var copyBtn = doc.createElement('button');

        copyBtn.type = 'button';
        copyBtn.className = 'lens-btn-ghost';
        copyBtn.textContent = 'Copy';

        (function (codeText) {
          copyBtn.addEventListener('click', function () {
            onCopy(codeText);
          });
        })(b.text);

        head.appendChild(copyBtn);
        wrap.appendChild(head);

        var pre = doc.createElement('pre');

        pre.className = 'md-code-pre';
        var code = doc.createElement('code');
        var cLines = b.text.split('\n');

        for (var cl = 0; cl < cLines.length; cl++) {
          if (cl > 0) {
            code.appendChild(doc.createTextNode('\n'));
          }

          appendHighlightedLine(code, doc, cLines[cl], b.lang);
        }

        pre.appendChild(code);
        wrap.appendChild(pre);
        container.appendChild(wrap);
      }
    }

    return container;
  }

  // =========================================================================
  // Windowed Virtualization Budget Calculator (§3.2)
  // =========================================================================

  function estimatePageNodes(page) {
    if (!page || !Array.isArray(page.turns)) {
      return 1;
    }

    var nodes = 4;

    for (var i = 0; i < page.turns.length; i++) {
      var t = page.turns[i];
      // Base turn chrome + inline markdown estimate + collapsed tool headers (lazy bodies!)
      var textLen = typeof t.text === 'string' ? t.text.length : 0;

      nodes += 16 + Math.min(400, Math.ceil(textLen / 40));

      if (Array.isArray(t.tools)) {
        nodes += t.tools.length * 8;
      }

      if (Array.isArray(t.images)) {
        nodes += t.images.length * 6;
      }

      if (Array.isArray(t.handoffs)) {
        nodes += t.handoffs.length * 2;
      }
    }

    return nodes;
  }

  /**
   * Selects a contiguous window of page indices centered around `anchorIndex` honoring:
   * - max `maxPages` (default 5)
   * - max `maxTurns` (default 300)
   * - max `maxNodes` (default 25,000)
   * Always includes `anchorIndex` when `pages.length > 0`.
   */
  function computeVirtualWindow(pages, anchorIndex, opts) {
    if (!Array.isArray(pages) || pages.length === 0) {
      return { indices: [], totalNodes: 0, totalTurns: 0 };
    }

    var maxPages = opts && opts.maxPages ? opts.maxPages : MAX_MOUNTED_PAGES;
    var maxTurns = opts && opts.maxTurns ? opts.maxTurns : MAX_TURNS_WINDOW;
    var maxNodes = opts && opts.maxNodes ? opts.maxNodes : MAX_DOM_NODES;
    var estimator = opts && opts.estimateNodes ? opts.estimateNodes : estimatePageNodes;

    var clampedAnchor = Math.max(0, Math.min(pages.length - 1, anchorIndex));
    var left = clampedAnchor;
    var right = clampedAnchor;
    var totalNodes = estimator(pages[clampedAnchor]);
    var totalTurns = Array.isArray(pages[clampedAnchor].turns)
      ? pages[clampedAnchor].turns.length
      : 0;

    var expandRightNext = false;

    while (right - left + 1 < maxPages) {
      var canLeft = left > 0;
      var canRight = right < pages.length - 1;

      if (!canLeft && !canRight) {
        break;
      }

      var candidate = -1;

      if (expandRightNext && canRight) {
        candidate = right + 1;
      } else if (!expandRightNext && canLeft) {
        candidate = left - 1;
      } else if (canLeft) {
        candidate = left - 1;
      } else {
        candidate = right + 1;
      }

      var candNodes = estimator(pages[candidate]);
      var candTurns = Array.isArray(pages[candidate].turns) ? pages[candidate].turns.length : 0;

      if (totalNodes + candNodes <= maxNodes && totalTurns + candTurns <= maxTurns) {
        if (candidate < left) {
          left = candidate;
        } else {
          right = candidate;
        }

        totalNodes += candNodes;
        totalTurns += candTurns;
        expandRightNext = !expandRightNext;
      } else {
        // Try the opposite side once before stopping
        var alt = candidate < left ? (canRight ? right + 1 : -1) : canLeft ? left - 1 : -1;

        if (alt >= 0) {
          var altNodes = estimator(pages[alt]);
          var altTurns = Array.isArray(pages[alt].turns) ? pages[alt].turns.length : 0;

          if (totalNodes + altNodes <= maxNodes && totalTurns + altTurns <= maxTurns) {
            if (alt < left) {
              left = alt;
            } else {
              right = alt;
            }

            totalNodes += altNodes;
            totalTurns += altTurns;
            expandRightNext = !expandRightNext;
            continue;
          }
        }

        break;
      }
    }

    var indices = [];

    for (var idx = left; idx <= right; idx++) {
      indices.push(idx);
    }

    return { indices: indices, totalNodes: totalNodes, totalTurns: totalTurns };
  }

  // =========================================================================
  // Unified Patch Parser & Side-by-Side Split Pairing
  // =========================================================================

  function parseUnifiedPatch(patchText) {
    if (typeof patchText !== 'string' || !patchText.trim()) {
      return [];
    }

    var lines = patchText.replace(/\r\n?/g, '\n').split('\n');
    var hunks = [];
    var current = null;
    var oldLn = 0;
    var newLn = 0;

    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];

      // Skip git file headers
      if (
        line.indexOf('diff --git ') === 0 ||
        line.indexOf('index ') === 0 ||
        line.indexOf('--- ') === 0 ||
        line.indexOf('+++ ') === 0 ||
        line.indexOf('new file mode') === 0 ||
        line.indexOf('deleted file mode') === 0 ||
        line.indexOf('rename from ') === 0 ||
        line.indexOf('rename to ') === 0
      ) {
        continue;
      }

      var hunkMatch = /^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@(.*)$/.exec(line);

      if (hunkMatch) {
        oldLn = parseInt(hunkMatch[1], 10);
        newLn = parseInt(hunkMatch[2], 10);
        current = { header: line, lines: [] };
        hunks.push(current);
        continue;
      }

      if (!current) {
        if (line === '') {
          continue;
        }

        oldLn = 1;
        newLn = 1;
        current = { header: '@@ -1 +1 @@', lines: [] };
        hunks.push(current);
      }

      if (line.indexOf('\\ No newline at end of file') === 0) {
        continue;
      }

      // Skip trailing blank line from multiline patch string termination
      if (i === lines.length - 1 && line === '') {
        continue;
      }

      var prefix = line.charAt(0);

      if (prefix === '+') {
        current.lines.push({ kind: 'add', oldLn: null, newLn: newLn++, text: line.slice(1) });
      } else if (prefix === '-') {
        current.lines.push({ kind: 'del', oldLn: oldLn++, newLn: null, text: line.slice(1) });
      } else if (prefix === ' ') {
        current.lines.push({ kind: 'ctx', oldLn: oldLn++, newLn: newLn++, text: line.slice(1) });
      } else {
        current.lines.push({ kind: 'ctx', oldLn: oldLn++, newLn: newLn++, text: line });
      }
    }

    return hunks;
  }

  function buildSplitRows(hunkLines) {
    var rows = [];
    var i = 0;

    while (i < hunkLines.length) {
      var item = hunkLines[i];

      if (item.kind === 'ctx') {
        rows.push({ left: item, right: item });
        i++;
        continue;
      }

      var dels = [];
      var adds = [];

      while (i < hunkLines.length && hunkLines[i].kind === 'del') {
        dels.push(hunkLines[i++]);
      }

      while (i < hunkLines.length && hunkLines[i].kind === 'add') {
        adds.push(hunkLines[i++]);
      }

      var maxLen = Math.max(dels.length, adds.length);

      for (var k = 0; k < maxLen; k++) {
        rows.push({
          left: k < dels.length ? dels[k] : null,
          right: k < adds.length ? adds[k] : null,
        });
      }
    }

    return rows;
  }

  // =========================================================================
  // Formatting helpers
  // =========================================================================

  function formatDuration(ms) {
    if (typeof ms !== 'number' || !isFinite(ms) || ms < 0) {
      return '';
    }

    if (ms < 1000) {
      return Math.round(ms) + 'ms';
    }

    var sec = Math.floor(ms / 1000);

    if (sec < 60) {
      return sec + 's';
    }

    var min = Math.floor(sec / 60);
    var rem = sec % 60;

    return rem === 0 ? min + 'm' : min + 'm ' + rem + 's';
  }

  function formatTimestamp(iso) {
    if (typeof iso !== 'string' || !iso) {
      return '';
    }

    var d = new Date(iso);

    if (isNaN(d.getTime())) {
      return '';
    }

    var hh = String(d.getHours()).padStart(2, '0');
    var mm = String(d.getMinutes()).padStart(2, '0');
    var ss = String(d.getSeconds()).padStart(2, '0');

    return hh + ':' + mm + ':' + ss;
  }

  function verdictToneClass(status, verdict) {
    var v = (verdict || '').toLowerCase();
    var s = (status || '').toLowerCase();

    if (v.indexOf('fail') >= 0 || v.indexOf('error') >= 0 || s === 'failed' || s === 'killed') {
      return 'tone-fail';
    }

    if (v.indexOf('defect') >= 0 || v.indexOf('warn') >= 0 || s === 'running' || s === 'stale') {
      return 'tone-warn';
    }

    if (v === 'pass' || v === 'done' || v === 'ok' || s === 'done' || s === 'completed') {
      return 'tone-pass';
    }

    return 'tone-neutral';
  }

  function clearNode(node) {
    while (node.firstChild) {
      node.removeChild(node.firstChild);
    }
  }

  // =========================================================================
  // Keyed DOM reconciliation (mock-tolerant: childNodes, appendChild, insertBefore,
  // replaceChild, removeChild only)
  // =========================================================================

  function childAt(parent, index) {
    var kids = parent.childNodes;

    return kids && index < kids.length ? kids[index] : null;
  }

  function isChildOf(parent, node) {
    if (!node) {
      return false;
    }

    if (node.parentNode !== undefined) {
      return node.parentNode === parent;
    }

    return Array.prototype.indexOf.call(parent.childNodes, node) >= 0;
  }

  function removeIfChild(parent, node) {
    if (isChildOf(parent, node)) {
      parent.removeChild(node);
    }
  }

  function placeChildAt(parent, node, index) {
    var ref = childAt(parent, index);

    if (ref === node) {
      return;
    }

    if (ref) {
      parent.insertBefore(node, ref);
    } else {
      parent.appendChild(node);
    }
  }

  /**
   * Makes `parent`'s children exactly `entries`, in order, reusing cached nodes whose `sig`
   * is unchanged. `build(rec)` returns the node for a new or changed entry; it may patch and
   * return `rec.node` in place. `rec.extra` persists per key across reconciles.
   */
  function reconcileKeyed(parent, entries, cache) {
    var live = new Set();
    var desired = [];

    for (var i = 0; i < entries.length; i++) {
      var entry = entries[i];
      var rec = cache.get(entry.key);

      if (!rec) {
        rec = { node: null, sig: null, extra: {} };
        cache.set(entry.key, rec);
      }

      if (rec.node === null || rec.sig !== entry.sig) {
        var next = entry.build(rec);

        if (rec.node && rec.node !== next && isChildOf(parent, rec.node)) {
          parent.replaceChild(next, rec.node);
        }

        rec.node = next;
        rec.sig = entry.sig;
      }

      live.add(entry.key);
      desired.push(rec.node);
    }

    cache.forEach(function (staleRec, key) {
      if (!live.has(key)) {
        removeIfChild(parent, staleRec.node);
        cache.delete(key);
      }
    });

    for (var di = 0; di < desired.length; di++) {
      placeChildAt(parent, desired[di], di);
    }

    while (parent.childNodes.length > desired.length) {
      parent.removeChild(parent.childNodes[desired.length]);
    }
  }

  // Keys must be unique within one parent; repeated or missing ids get a stable suffix.
  function uniqueKeys(items, keyOf, fallbackPrefix) {
    var seen = new Map();
    var keys = [];

    for (var i = 0; i < items.length; i++) {
      var base = keyOf(items[i]) || fallbackPrefix + i;
      var count = seen.get(base) || 0;

      seen.set(base, count + 1);
      keys.push(count === 0 ? base : base + '#' + count);
    }

    return keys;
  }

  // =========================================================================
  // Scroll geometry: pinning and first-visible-turn anchoring
  // =========================================================================

  var PINNED_SLOP_PX = 48;

  function isPinnedToBottom(scroll) {
    return scroll.scrollHeight - (scroll.scrollTop + scroll.clientHeight) < PINNED_SLOP_PX;
  }

  function pinToBottom(scroll) {
    scroll.scrollTop = scroll.scrollHeight;
  }

  function canMeasure(node) {
    return !!node && typeof node.getBoundingClientRect === 'function';
  }

  function nodeHeight(node) {
    return canMeasure(node) ? node.getBoundingClientRect().height : 0;
  }

  function captureAnchor(scroll) {
    if (!canMeasure(scroll) || typeof scroll.querySelectorAll !== 'function') {
      return null;
    }

    var viewTop = scroll.getBoundingClientRect().top;
    var turns = scroll.querySelectorAll('.tx-turn');

    for (var i = 0; i < turns.length; i++) {
      var turnId = turns[i].getAttribute('data-turn-id');

      if (!turnId) {
        continue;
      }

      var rect = turns[i].getBoundingClientRect();

      if (rect.bottom > viewTop + 1) {
        return { turnId: turnId, offset: rect.top - viewTop };
      }
    }

    return null;
  }

  function restoreAnchor(scroll, anchor) {
    if (!anchor || !canMeasure(scroll)) {
      return false;
    }

    var turns = scroll.querySelectorAll('.tx-turn');

    for (var i = 0; i < turns.length; i++) {
      if (turns[i].getAttribute('data-turn-id') !== anchor.turnId) {
        continue;
      }

      var viewTop = scroll.getBoundingClientRect().top;
      var drift = turns[i].getBoundingClientRect().top - viewTop - anchor.offset;

      if (drift !== 0) {
        scroll.scrollTop = scroll.scrollTop + drift;
      }

      return true;
    }

    return false;
  }

  // =========================================================================
  // Transcript & Stage Transcript Renderer
  // =========================================================================

  // Persistent transcript shell for the active stream; null when another view is shown.
  var txState = null;

  function teardownTranscript() {
    if (!txState) {
      return;
    }

    if (txState.pageObserver) {
      txState.pageObserver.disconnect();
    }

    if (txState.resizeObserver) {
      txState.resizeObserver.disconnect();
    }

    txState = null;
    mountedPages.clear();
  }

  // Re-pin (or re-anchor) after content changes height without a scroll event.
  function onTranscriptContentResized() {
    var st = txState;

    if (!st) {
      return;
    }

    if (st.pinned) {
      pinToBottom(st.scroll);
    } else if (st.anchor) {
      restoreAnchor(st.scroll, st.anchor);
    }
  }

  function buildImageGallery(doc, encodedBlockId, images) {
    var gallery = doc.createElement('div');

    gallery.className = 'tx-gallery';

    for (var i = 0; i < images.length; i++) {
      var att = images[i];

      if (!att || !att.mediaId) {
        continue;
      }

      var src = buildMediaURL(encodedBlockId, att.mediaId);

      if (!src) {
        continue;
      }

      var card = doc.createElement('button');

      card.type = 'button';
      card.className = 'tx-media-card';
      card.title = 'Open full resolution in Quick Look';

      var img = doc.createElement('img');

      img.className = 'tx-media-img';
      img.setAttribute('src', src);
      img.setAttribute('loading', 'lazy');
      img.setAttribute('decoding', 'async');
      img.setAttribute('alt', att.label || 'Captured image');

      if (typeof att.width === 'number' && att.width > 0) {
        img.setAttribute('width', String(att.width));
      }

      if (typeof att.height === 'number' && att.height > 0) {
        img.setAttribute('height', String(att.height));
      }

      // Images without dimensions change height when decoded; keep the pin / anchor.
      img.addEventListener('load', onTranscriptContentResized);
      card.appendChild(img);

      var caption = doc.createElement('div');

      caption.className = 'tx-media-caption';
      var lbl = doc.createElement('span');

      lbl.className = 'tx-media-label';
      lbl.textContent = att.label || att.mediaId;
      caption.appendChild(lbl);

      if (att.width && att.height) {
        var dims = doc.createElement('span');

        dims.textContent = att.width + '×' + att.height;
        caption.appendChild(dims);
      }

      card.appendChild(caption);

      (function (mediaId, label) {
        card.addEventListener('click', function () {
          postIntent({ type: 'openMedia', mediaId: mediaId, label: label || null });
        });
      })(att.mediaId, att.label);

      gallery.appendChild(card);
    }

    return gallery;
  }

  function buildToolCard(doc, tool, payload, toolKey) {
    var details = doc.createElement('details');

    details.className = 'tool-card';

    var summary = doc.createElement('summary');

    summary.className = 'tool-summary';

    var chev = doc.createElement('span');

    chev.className = 'diff-chevron';
    chev.textContent = '▸';
    summary.appendChild(chev);

    var nameEl = doc.createElement('span');

    nameEl.className = 'tool-name';
    nameEl.textContent = tool.name || 'Tool';
    summary.appendChild(nameEl);

    var cmdEl = doc.createElement('span');

    cmdEl.className = 'tool-cmd';
    cmdEl.textContent = tool.summary || '';
    summary.appendChild(cmdEl);

    if (tool.status === 'running') {
      var runPill = doc.createElement('span');

      runPill.className = 'tool-exit run';
      runPill.textContent = '…';
      summary.appendChild(runPill);
    } else if (typeof tool.exitCode === 'number') {
      var exitPill = doc.createElement('span');

      exitPill.className = 'tool-exit ' + (tool.exitCode === 0 ? 'ok' : 'err');
      exitPill.textContent = String(tool.exitCode);
      summary.appendChild(exitPill);
    }

    var dur = formatDuration(tool.durationMs);

    if (dur) {
      var durEl = doc.createElement('span');

      durEl.className = 'tool-dur';
      durEl.textContent = dur;
      summary.appendChild(durEl);
    }

    details.appendChild(summary);

    // Tool output DOM is lazily constructed ONLY when toggled open (§3.2).
    var built = false;

    function populateToolBody() {
      if (built) {
        return;
      }

      built = true;

      var body = doc.createElement('div');

      body.className = 'tool-body';

      var overflowMap = payload.overflowText || {};
      var fullText = tool.outputMediaId ? overflowMap[tool.outputMediaId] : null;
      var outText = typeof fullText === 'string' ? fullText : tool.outputPreview;

      if (outText) {
        var pre = doc.createElement('pre');

        pre.className = 'tool-output';
        pre.textContent = outText;
        body.appendChild(pre);
      }

      if (Array.isArray(tool.images) && tool.images.length > 0) {
        body.appendChild(buildImageGallery(doc, payload.encodedBlockId, tool.images));
      }

      var actionRow = doc.createElement('div');

      actionRow.style.display = 'flex';
      actionRow.style.gap = '6px';

      if (outText) {
        var copyOut = doc.createElement('button');

        copyOut.type = 'button';
        copyOut.className = 'lens-btn';
        copyOut.textContent = 'Copy output';
        copyOut.addEventListener('click', function () {
          postIntent({ type: 'copyText', text: outText });
        });
        actionRow.appendChild(copyOut);
      }

      if (tool.outputMediaId && typeof fullText !== 'string') {
        var loadBtn = doc.createElement('button');

        loadBtn.type = 'button';
        loadBtn.className = 'lens-btn';
        loadBtn.textContent = 'Load full output';

        (function (mediaId, toolId) {
          loadBtn.addEventListener('click', function () {
            loadBtn.textContent = 'Loading…';
            loadBtn.disabled = true;
            postIntent({ type: 'loadOverflowText', mediaId: mediaId, targetId: toolId });
          });
        })(tool.outputMediaId, tool.toolId);

        actionRow.appendChild(loadBtn);
      }

      if (tool.agentId) {
        var openBtn = doc.createElement('button');

        openBtn.type = 'button';
        openBtn.className = 'lens-btn';
        var label = (payload.handoffLabels && payload.handoffLabels[tool.agentId]) || tool.agentId;

        openBtn.textContent = label + ' →';

        (function (aid, lbl) {
          openBtn.addEventListener('click', function () {
            postIntent({ type: 'openStage', agentId: aid, label: lbl });
          });
        })(tool.agentId, label);

        actionRow.appendChild(openBtn);
      }

      if (actionRow.childNodes.length > 0) {
        body.appendChild(actionRow);
      }

      details.appendChild(body);
    }

    details.addEventListener('toggle', function () {
      chev.textContent = details.open ? '▾' : '▸';

      if (details.open) {
        openToolIds.add(toolKey);
        populateToolBody();
      } else {
        openToolIds.delete(toolKey);
      }
    });

    // Keep cards the user opened (or whose overflow they loaded) open across rebuilds.
    var overflowLoaded =
      tool.outputMediaId && payload.overflowText && payload.overflowText[tool.outputMediaId];

    if (openToolIds.has(toolKey) || overflowLoaded) {
      details.open = true;
      chev.textContent = '▾';
      populateToolBody();
    }

    return details;
  }

  function handoffLabel(payload, id) {
    return (payload.handoffLabels && payload.handoffLabels[id]) || id;
  }

  function toolSignature(tool, payload) {
    var overflow =
      tool.outputMediaId && payload.overflowText ? payload.overflowText[tool.outputMediaId] : null;

    return [
      JSON.stringify(tool),
      payload.encodedBlockId || '',
      typeof overflow === 'string' ? overflow.length : -1,
      tool.agentId ? handoffLabel(payload, tool.agentId) : '',
    ].join('|');
  }

  function handoffsSignature(turn, payload) {
    var handoffs = Array.isArray(turn.handoffs) ? turn.handoffs : [];

    return handoffs
      .map(function (id) {
        return id + '=' + handoffLabel(payload, id);
      })
      .join('\n');
  }

  // Everything a turn card renders: the turn itself plus the payload maps it reads.
  function turnSignature(turn, payload) {
    var tools = Array.isArray(turn.tools) ? turn.tools : [];
    var toolDeps = tools
      .map(function (tool) {
        return toolSignature(tool, payload);
      })
      .join('\n');

    return [
      JSON.stringify(turn),
      payload.encodedBlockId || '',
      handoffsSignature(turn, payload),
      toolDeps,
    ].join('\u0000');
  }

  function turnHeadSignature(turn) {
    return [
      turn.role || '',
      turn.model || '',
      turn.timestamp || '',
      turn.durationMs || '',
      turn.streaming ? 1 : 0,
      turn.turnId || '',
    ].join('|');
  }

  function buildTurnHead(doc, turn, turnRec) {
    var role = (turn.role || 'assistant').toLowerCase();
    var head = doc.createElement('div');

    head.className = 'tx-turn-head';

    var roleTag = doc.createElement('span');

    roleTag.className = 'tx-role-tag';
    roleTag.textContent = role;
    head.appendChild(roleTag);

    if (turn.model) {
      var modelEl = doc.createElement('span');

      modelEl.className = 'tx-model-tag';
      modelEl.textContent = turn.model;
      modelEl.title = turn.model;
      head.appendChild(modelEl);
    }

    var ts = formatTimestamp(turn.timestamp);

    if (ts) {
      var timeEl = doc.createElement('span');

      timeEl.className = 'tx-time';
      timeEl.textContent = ts;
      head.appendChild(timeEl);
    }

    var dur = formatDuration(turn.durationMs);

    if (dur) {
      var durEl = doc.createElement('span');

      durEl.className = 'tx-time';
      durEl.textContent = '· ' + dur;
      head.appendChild(durEl);
    }

    if (turn.streaming) {
      var live = doc.createElement('span');

      live.className = 'tx-streaming-pill';
      live.textContent = 'streaming';
      head.appendChild(live);
    }

    var spacer = doc.createElement('span');

    spacer.className = 'tx-head-spacer';
    head.appendChild(spacer);

    var copyBtn = doc.createElement('button');

    copyBtn.type = 'button';
    copyBtn.className = 'lens-btn-ghost';
    copyBtn.textContent = 'Copy';
    // Reads the latest turn so a streamed text update never copies a stale prefix.
    copyBtn.addEventListener('click', function () {
      postIntent({ type: 'copyText', text: turnRec.turn.text || '' });
    });
    head.appendChild(copyBtn);

    if (turn.turnId) {
      var jumpBtn = doc.createElement('button');
      var turnId = turn.turnId;

      jumpBtn.type = 'button';
      jumpBtn.className = 'lens-btn-ghost';
      jumpBtn.textContent = 'Jump PTY ↗';
      jumpBtn.addEventListener('click', function () {
        postIntent({ type: 'jumpPty', turnId: turnId });
      });
      head.appendChild(jumpBtn);
    }

    return head;
  }

  function buildHandoffs(doc, turn, payload) {
    var handoffsWrap = doc.createElement('div');

    handoffsWrap.className = 'tx-handoffs';

    for (var hi = 0; hi < turn.handoffs.length; hi++) {
      var targetId = turn.handoffs[hi];
      var label = handoffLabel(payload, targetId);
      var pill = doc.createElement('button');

      pill.type = 'button';
      pill.className = 'handoff-pill';
      pill.textContent = label + ' →';

      (function (aid, lbl) {
        pill.addEventListener('click', function () {
          postIntent({ type: 'openStage', agentId: aid, label: lbl });
        });
      })(targetId, label);

      handoffsWrap.appendChild(pill);
    }

    return handoffsWrap;
  }

  function patchToolCards(doc, turnRec, turn, payload) {
    if (!turnRec.toolsWrap) {
      turnRec.toolsWrap = doc.createElement('div');
      turnRec.toolsWrap.className = 'tx-tools';
      turnRec.toolsGen = (turnRec.toolsGen || 0) + 1;
      turnRec.toolCache = new Map();
    }

    var tools = turn.tools;
    var turnKey = turn.turnId || '';
    var keys = uniqueKeys(
      tools,
      function (tool) {
        return tool && tool.toolId;
      },
      turnKey + ':tool:'
    );
    var entries = [];

    for (var ti = 0; ti < tools.length; ti++) {
      (function (tool, key) {
        entries.push({
          key: key,
          sig: toolSignature(tool, payload),
          build: function () {
            return buildToolCard(doc, tool, payload, key);
          },
        });
      })(tools[ti], keys[ti]);
    }

    reconcileKeyed(turnRec.toolsWrap, entries, turnRec.toolCache);
  }

  /**
   * Builds or patches one turn card in place. Unchanged parts (head, markdown, gallery,
   * individual tool cards, handoffs) keep their DOM nodes, so selection, open tool cards
   * and decoded <img> elements survive streaming updates.
   */
  function patchTurnCard(doc, rec, turn, payload) {
    var turnRec = rec.extra;
    var article = rec.node;

    if (!article) {
      article = doc.createElement('article');
      turnRec.parts = new Map();
    }

    turnRec.turn = turn;

    var role = (turn.role || 'assistant').toLowerCase();

    article.className =
      'tx-turn role-' + (role === 'user' || role === 'system' ? role : 'assistant');
    article.setAttribute('data-turn-id', turn.turnId || '');

    var entries = [
      {
        key: 'head',
        sig: turnHeadSignature(turn),
        build: function () {
          return buildTurnHead(doc, turn, turnRec);
        },
      },
    ];

    if (turn.text && turn.text.length > 0) {
      entries.push({
        key: 'md',
        sig: turn.text,
        build: function () {
          return buildMarkdownDOM(doc, turn.text);
        },
      });
    }

    if (Array.isArray(turn.images) && turn.images.length > 0) {
      entries.push({
        key: 'gallery',
        sig: (payload.encodedBlockId || '') + '|' + JSON.stringify(turn.images),
        build: function () {
          return buildImageGallery(doc, payload.encodedBlockId, turn.images);
        },
      });
    }

    if (Array.isArray(turn.tools) && turn.tools.length > 0) {
      patchToolCards(doc, turnRec, turn, payload);
      entries.push({
        key: 'tools',
        sig: 'tools#' + turnRec.toolsGen,
        build: function () {
          return turnRec.toolsWrap;
        },
      });
    } else {
      turnRec.toolsWrap = null;
      turnRec.toolCache = null;
    }

    if (Array.isArray(turn.handoffs) && turn.handoffs.length > 0) {
      entries.push({
        key: 'handoffs',
        sig: handoffsSignature(turn, payload),
        build: function () {
          return buildHandoffs(doc, turn, payload);
        },
      });
    }

    if (turn.truncated) {
      entries.push({
        key: 'note',
        sig: 'truncated',
        build: function () {
          var note = doc.createElement('div');

          note.className = 'tx-truncated-note';
          note.textContent = 'Turn text capped at bridge 64 KiB limit.';

          return note;
        },
      });
    }

    reconcileKeyed(article, entries, turnRec.parts);

    return article;
  }

  function patchSlotTurns(doc, slotRec, page, payload) {
    var turns = Array.isArray(page.turns) ? page.turns : [];
    var keys = uniqueKeys(
      turns,
      function (turn) {
        return turn && turn.turnId;
      },
      'turn:'
    );
    var entries = [];

    for (var ti = 0; ti < turns.length; ti++) {
      (function (turn, key) {
        entries.push({
          key: key,
          sig: turnSignature(turn, payload),
          build: function (rec) {
            return patchTurnCard(doc, rec, turn, payload);
          },
        });
      })(turns[ti], keys[ti]);
    }

    reconcileKeyed(slotRec.el, entries, slotRec.turnCache);
  }

  function buildTranscriptErrorBar(doc, message) {
    var errBar = doc.createElement('div');

    errBar.className = 'lens-error-bar';
    var errSpan = doc.createElement('span');

    errSpan.textContent = message;
    errBar.appendChild(errSpan);
    var retryBtn = doc.createElement('button');

    retryBtn.type = 'button';
    retryBtn.className = 'lens-btn';
    retryBtn.textContent = 'Retry';
    retryBtn.addEventListener('click', function () {
      postIntent({ type: 'loadNewer' });
    });
    errBar.appendChild(retryBtn);

    return errBar;
  }

  function buildStageHeader(doc, st) {
    var header = doc.createElement('section');

    header.className = 'stage-header';

    var topRow = doc.createElement('div');

    topRow.className = 'stage-header-top';

    var stTitle = doc.createElement('span');

    stTitle.className = 'stage-title';
    stTitle.textContent = st.label || st.agentId;
    topRow.appendChild(stTitle);

    if (st.phaseTitle) {
      var ph = doc.createElement('span');

      ph.className = 'stage-phase-chip';
      ph.textContent = st.phaseTitle;
      topRow.appendChild(ph);
    }

    var vLabel = st.verdict || st.status || 'done';
    var vPill = doc.createElement('span');

    vPill.className = 'verdict-pill ' + verdictToneClass(st.status, st.verdict);
    vPill.textContent = vLabel;
    topRow.appendChild(vPill);

    var hSpacer = doc.createElement('span');

    hSpacer.className = 'tx-head-spacer';
    topRow.appendChild(hSpacer);

    if (st.summary) {
      var copyVerdict = doc.createElement('button');

      copyVerdict.type = 'button';
      copyVerdict.className = 'lens-btn';
      copyVerdict.textContent = 'Copy verdict';
      copyVerdict.addEventListener('click', function () {
        postIntent({ type: 'copyText', text: st.summary });
      });
      topRow.appendChild(copyVerdict);
    }

    header.appendChild(topRow);

    var metaRow = doc.createElement('div');

    metaRow.className = 'stage-meta-row';

    if (st.model) {
      var m = doc.createElement('span');

      m.textContent = st.model;
      metaRow.appendChild(m);
    }

    if (st.durationText) {
      var d = doc.createElement('span');

      d.textContent = st.durationText;
      metaRow.appendChild(d);
    }

    if (typeof st.toolCalls === 'number') {
      var tc = doc.createElement('span');

      tc.textContent = st.toolCalls + ' tools';
      metaRow.appendChild(tc);
    }

    if (st.tokensText) {
      var tk = doc.createElement('span');

      tk.textContent = st.tokensText;
      metaRow.appendChild(tk);
    }

    if (metaRow.childNodes.length > 0) {
      header.appendChild(metaRow);
    }

    if (st.summary) {
      var sumBox = doc.createElement('pre');

      sumBox.className = 'stage-summary-box';
      sumBox.textContent = st.summary;
      header.appendChild(sumBox);
    }

    return header;
  }

  function buildLoadOlder(doc, payload) {
    var olderWrap = doc.createElement('div');

    olderWrap.className = 'tx-load-older-wrap';
    var olderBtn = doc.createElement('button');
    var cursor = payload.nextCursor || null;

    olderBtn.type = 'button';
    olderBtn.className = 'lens-btn';
    olderBtn.disabled = !!payload.loadingOlder;
    olderBtn.textContent = payload.loadingOlder ? 'Loading older turns…' : 'Load older turns';
    olderBtn.addEventListener('click', function () {
      postIntent({ type: 'loadOlder', before: cursor });
    });
    olderWrap.appendChild(olderBtn);

    return olderWrap;
  }

  function createTranscriptShell(doc, signature) {
    var scroll = doc.createElement('div');

    scroll.className = 'lens-scroll';

    var pagesContainer = doc.createElement('div');

    pagesContainer.className = 'tx-pages';

    var st = {
      doc: doc,
      signature: signature,
      scroll: scroll,
      pagesContainer: pagesContainer,
      payload: null,
      pages: [],
      rootCache: new Map(),
      scrollCache: new Map(),
      slotCache: new Map(),
      slotRecs: new Map(),
      windowAnchorPageId: null,
      pinned: true,
      anchor: null,
      anchorScheduled: false,
      lastWidth: 0,
      pageObserver: null,
      resizeObserver: null,
    };

    scroll.addEventListener(
      'scroll',
      function () {
        if (txState !== st) {
          return;
        }

        st.pinned = isPinnedToBottom(scroll);
        scheduleAnchorCapture(st);
      },
      { passive: true }
    );

    if (typeof ResizeObserver !== 'undefined') {
      st.resizeObserver = new ResizeObserver(function (entries) {
        var rect = entries && entries[0] && entries[0].contentRect;
        var width = rect ? rect.width : scroll.clientWidth || 0;

        handleTranscriptResize(st, width);
      });
      st.resizeObserver.observe(scroll);
    }

    return st;
  }

  function scheduleAnchorCapture(st) {
    if (st.anchorScheduled) {
      return;
    }

    function capture() {
      st.anchorScheduled = false;

      if (txState === st) {
        st.anchor = st.pinned ? null : captureAnchor(st.scroll);
      }
    }

    if (typeof requestAnimationFrame === 'function') {
      st.anchorScheduled = true;
      requestAnimationFrame(capture);
    } else {
      capture();
    }
  }

  // Text reflows when the rack width changes: drop heights measured at the old width,
  // then keep the reader where they were (bottom, or the first visible turn).
  function handleTranscriptResize(st, width) {
    if (txState !== st) {
      return;
    }

    var widthChanged = width > 0 && Math.abs(width - st.lastWidth) >= 1;

    if (widthChanged) {
      if (st.lastWidth > 0) {
        pageHeights.clear();
      }

      st.lastWidth = width;
    }

    if (st.pinned) {
      pinToBottom(st.scroll);
    } else if (widthChanged && st.anchor) {
      restoreAnchor(st.scroll, st.anchor);
    }
  }

  function syncPageSlots(doc, st, pages) {
    var keys = uniqueKeys(
      pages,
      function (page) {
        return page && page.pageId;
      },
      'page:'
    );
    var entries = [];
    var liveKeys = new Set(keys);

    for (var i = 0; i < pages.length; i++) {
      (function (key, index) {
        entries.push({
          key: key,
          sig: 'slot',
          build: function () {
            var slotEl = doc.createElement('div');

            slotEl.setAttribute('data-page-id', key);
            st.slotRecs.set(key, { el: slotEl, turnCache: new Map(), key: key });

            if (st.pageObserver) {
              st.pageObserver.observe(slotEl);
            }

            return slotEl;
          },
        });
      })(keys[i], i);
    }

    st.slotRecs.forEach(function (slotRec, key) {
      if (!liveKeys.has(key)) {
        if (st.pageObserver) {
          st.pageObserver.unobserve(slotRec.el);
        }

        st.slotRecs.delete(key);
        mountedPages.delete(key);
      }
    });

    reconcileKeyed(st.pagesContainer, entries, st.slotCache);

    st.pageKeys = keys;

    for (var si = 0; si < keys.length; si++) {
      st.slotRecs.get(keys[si]).el.setAttribute('data-page-index', String(si));
    }
  }

  /**
   * Mounts the virtual window around `anchorIndex` and swaps everything else for spacers.
   * `adjustScroll` corrects scrollTop by the height change of every slot that starts above
   * the viewport (WebKit has no overflow-anchor), not only the first page.
   */
  function applyTranscriptWindow(st, anchorIndex, opts) {
    var doc = st.doc;
    var pages = st.pages;
    var keys = st.pageKeys || [];

    if (pages.length === 0) {
      return;
    }

    var adjustScroll = !!(opts && opts.adjustScroll);
    var patchMounted = !!(opts && opts.patchMounted);
    var win = computeVirtualWindow(pages, anchorIndex);
    var keep = new Set(win.indices);
    var viewTop = adjustScroll && canMeasure(st.scroll) ? st.scroll.getBoundingClientRect().top : 0;

    st.windowAnchorPageId = keys[Math.max(0, Math.min(keys.length - 1, anchorIndex))];

    // Read every geometry value before the first write: mounting one slot shifts the ones
    // below it, which would misclassify them as inside the viewport.
    var plans = [];

    for (var idx = 0; idx < pages.length; idx++) {
      var slotRec = st.slotRecs.get(keys[idx]);
      var slot = slotRec.el;
      var shouldMount = keep.has(idx);
      var isMounted = mountedPages.has(keys[idx]);
      var plan = {
        slotRec: slotRec,
        shouldMount: shouldMount,
        isMounted: isMounted,
        needsSpacer: !shouldMount && !isMounted && slot.className !== 'page-spacer',
        above: false,
        beforeH: 0,
        measuredH: 0,
      };
      var changes = shouldMount !== isMounted || plan.needsSpacer;

      if (adjustScroll && changes && canMeasure(slot)) {
        var rect = slot.getBoundingClientRect();

        plan.above = rect.top < viewTop;
        plan.beforeH = rect.height;
      }

      if (!shouldMount && isMounted) {
        plan.measuredH = nodeHeight(slot);
      }

      plans.push(plan);
    }

    for (var pi = 0; pi < plans.length; pi++) {
      var p = plans[pi];
      var key = keys[pi];
      var page = pages[pi];
      var el = p.slotRec.el;

      if (p.shouldMount && !p.isMounted) {
        clearNode(el);
        el.className = 'tx-page';
        el.style.height = '';
        p.slotRec.turnCache = new Map();
        patchSlotTurns(doc, p.slotRec, page, st.payload);
        mountedPages.add(key);
      } else if (p.shouldMount && patchMounted) {
        patchSlotTurns(doc, p.slotRec, page, st.payload);
      } else if (!p.shouldMount && p.isMounted) {
        var h =
          p.measuredH > 20
            ? Math.round(p.measuredH)
            : pageHeights.get(key) || ESTIMATED_DEFAULT_PAGE_HEIGHT;

        pageHeights.set(key, h);
        clearNode(el);
        p.slotRec.turnCache = new Map();
        el.className = 'page-spacer';
        el.style.height = h + 'px';
        mountedPages.delete(key);
      } else if (p.needsSpacer) {
        var fallbackH =
          pageHeights.get(key) || Math.max(120, (page.turns ? page.turns.length : 1) * 90);

        el.className = 'page-spacer';
        el.style.height = fallbackH + 'px';
      }
    }

    var delta = 0;

    for (var ai = 0; ai < plans.length; ai++) {
      if (plans[ai].above) {
        delta += nodeHeight(plans[ai].slotRec.el) - plans[ai].beforeH;
      }
    }

    if (delta !== 0) {
      st.scroll.scrollTop = st.scroll.scrollTop + delta;
    }
  }

  function ensurePageObserver(st) {
    if (st.pageObserver || typeof IntersectionObserver === 'undefined') {
      return;
    }

    if (st.pages.length <= MAX_MOUNTED_PAGES) {
      return;
    }

    // Hydrate / collapse off-window pages smoothly as they near the viewport.
    st.pageObserver = new IntersectionObserver(
      function (entries) {
        if (txState !== st) {
          return;
        }

        for (var ei = 0; ei < entries.length; ei++) {
          if (!entries[ei].isIntersecting) {
            continue;
          }

          var targetIdx = parseInt(entries[ei].target.getAttribute('data-page-index') || '', 10);
          var key = st.pageKeys ? st.pageKeys[targetIdx] : null;

          if (!isNaN(targetIdx) && key && !mountedPages.has(key)) {
            applyTranscriptWindow(st, targetIdx, { adjustScroll: true });
          }

          break;
        }
      },
      { root: st.scroll, rootMargin: '600px 0px' }
    );

    st.slotRecs.forEach(function (slotRec) {
      st.pageObserver.observe(slotRec.el);
    });
  }

  function renderTranscriptView(root, payload) {
    var doc = root.ownerDocument;
    var pages = Array.isArray(payload.pages) ? payload.pages : [];
    var sig = payload.blockId + '|' + (payload.stage ? payload.stage.agentId : 'root');
    var streamChanged = sig !== activeStreamSignature || lastRenderedView !== payload.view;

    if (streamChanged) {
      pageHeights.clear();
      openToolIds.clear();
      activeStreamSignature = sig;
    }

    var totalLoadedTurns = 0;

    for (var pi = 0; pi < pages.length; pi++) {
      totalLoadedTurns += Array.isArray(pages[pi].turns) ? pages[pi].turns.length : 0;
    }

    var showLoading = payload.loading && totalLoadedTurns === 0;
    var showEmpty = totalLoadedTurns === 0 && !payload.stage;

    if (showLoading || showEmpty) {
      teardownTranscript();
      clearNode(root);

      if (payload.error) {
        root.appendChild(buildTranscriptErrorBar(doc, payload.error));
      }

      if (showLoading) {
        renderEmpty(root, 'Loading transcript…', 'Reading indexed turns from bridge.');
      } else {
        renderEmpty(
          root,
          payload.hasTranscript ? 'No turns recorded yet' : 'Shell pane — no transcript',
          payload.hasTranscript
            ? 'Conversation turns, tool outputs, and inline screenshots will stream here.'
            : 'This pane does not have an active agent transcript attached.'
        );
      }

      return;
    }

    var st = txState;
    var reuse =
      !streamChanged &&
      st !== null &&
      st.signature === sig &&
      root.querySelector('.lens-scroll') === st.scroll;
    var pinned = true;
    var anchor = null;
    var prevTop = 0;

    if (reuse) {
      pinned = isPinnedToBottom(st.scroll);
      anchor = pinned ? null : captureAnchor(st.scroll);
      prevTop = st.scroll.scrollTop;
    } else {
      teardownTranscript();
      clearNode(root);
      st = createTranscriptShell(doc, sig);
      txState = st;
    }

    st.payload = payload;
    st.pages = pages;

    var rootEntries = [];

    if (payload.error) {
      rootEntries.push({
        key: 'error',
        sig: payload.error,
        build: function () {
          return buildTranscriptErrorBar(doc, payload.error);
        },
      });
    }

    rootEntries.push({
      key: 'scroll',
      sig: 'shell',
      build: function () {
        return st.scroll;
      },
    });

    var scrollEntries = [];

    if (payload.stage) {
      scrollEntries.push({
        key: 'stage',
        sig: JSON.stringify(payload.stage),
        build: function () {
          return buildStageHeader(doc, payload.stage);
        },
      });
    }

    if (payload.hasMore) {
      scrollEntries.push({
        key: 'older',
        sig: (payload.loadingOlder ? 1 : 0) + '|' + (payload.nextCursor || ''),
        build: function () {
          return buildLoadOlder(doc, payload);
        },
      });
    }

    scrollEntries.push({
      key: 'pages',
      sig: 'pages',
      build: function () {
        return st.pagesContainer;
      },
    });

    reconcileKeyed(st.scroll, scrollEntries, st.scrollCache);
    syncPageSlots(doc, st, pages);

    // Keep the reader's page window; only follow the tail while pinned to the bottom.
    var anchorIndex = Math.max(0, pages.length - 1);

    if (!pinned && st.windowAnchorPageId) {
      var keptIndex = st.pageKeys.indexOf(st.windowAnchorPageId);

      if (keptIndex >= 0) {
        anchorIndex = keptIndex;
      }
    }

    applyTranscriptWindow(st, anchorIndex, { patchMounted: true });
    reconcileKeyed(root, rootEntries, st.rootCache);
    ensurePageObserver(st);

    if (pinned) {
      pinToBottom(st.scroll);
    } else if (!restoreAnchor(st.scroll, anchor)) {
      st.scroll.scrollTop = prevTop;
    }

    st.pinned = pinned;
    st.anchor = pinned ? null : anchor || captureAnchor(st.scroll);
  }

  // =========================================================================
  // Changes (Accordion Diff) Renderer — Reference Screenshot 2
  // =========================================================================

  function splitPathParts(filePath) {
    var slash = filePath.lastIndexOf('/');

    if (slash < 0) {
      return { dir: '', base: filePath };
    }

    return { dir: filePath.slice(0, slash + 1), base: filePath.slice(slash + 1) };
  }

  function statusBadgeInfo(rawStatus) {
    var s = (rawStatus || 'modified').toLowerCase();

    if (s === 'added' || s === 'a' || s === 'untracked' || s === '??') {
      return { letter: 'A', cls: 'st-added' };
    }

    if (s === 'deleted' || s === 'd' || s === 'removed') {
      return { letter: 'D', cls: 'st-deleted' };
    }

    if (s === 'renamed' || s === 'r') {
      return { letter: 'R', cls: 'st-renamed' };
    }

    return { letter: 'M', cls: 'st-modified' };
  }

  function renderDiffBody(doc, file, splitView) {
    var body = doc.createElement('div');

    body.className = 'diff-body';

    if (file.binary) {
      var binNote = doc.createElement('div');

      binNote.className = 'diff-notice';
      binNote.textContent = 'Binary file — patch preview omitted.';
      body.appendChild(binNote);

      return body;
    }

    var hunks = parseUnifiedPatch(file.patch || '');

    if (hunks.length === 0) {
      var emptyNote = doc.createElement('div');

      emptyNote.className = 'diff-notice';
      emptyNote.textContent = 'No textual diff lines.';
      body.appendChild(emptyNote);

      return body;
    }

    var lang = langFromPath(file.path);

    for (var hi = 0; hi < hunks.length; hi++) {
      var hunk = hunks[hi];

      if (hunks.length > 1 || (hunk.header && hunk.header.indexOf('@@ -0,0') !== 0)) {
        var bar = doc.createElement('div');

        bar.className = 'diff-hunk-bar';
        bar.textContent = hunk.header;
        body.appendChild(bar);
      }

      if (splitView) {
        var grid = doc.createElement('div');

        grid.className = 'diff-split-grid';
        var pairs = buildSplitRows(hunk.lines);

        for (var ri = 0; ri < pairs.length; ri++) {
          var pair = pairs[ri];

          grid.appendChild(buildSplitCell(doc, pair.left, false, lang));
          grid.appendChild(buildSplitCell(doc, pair.right, true, lang));
        }

        body.appendChild(grid);
      } else {
        for (var li = 0; li < hunk.lines.length; li++) {
          var dl = hunk.lines[li];
          var row = doc.createElement('div');

          row.className =
            'diff-line' + (dl.kind === 'add' ? ' line-add' : dl.kind === 'del' ? ' line-del' : '');

          var lnOld = doc.createElement('span');

          lnOld.className = 'diff-ln';
          lnOld.textContent = dl.oldLn !== null ? String(dl.oldLn) : '';
          row.appendChild(lnOld);

          var lnNew = doc.createElement('span');

          lnNew.className = 'diff-ln ln-secondary';
          lnNew.textContent = dl.newLn !== null ? String(dl.newLn) : '';
          row.appendChild(lnNew);

          var sigil = doc.createElement('span');

          sigil.className = 'diff-sigil';
          sigil.textContent = dl.kind === 'add' ? '+' : dl.kind === 'del' ? '-' : ' ';
          row.appendChild(sigil);

          var code = doc.createElement('span');

          code.className = 'diff-code';
          appendHighlightedLine(code, doc, dl.text, lang);
          row.appendChild(code);

          body.appendChild(row);
        }
      }
    }

    return body;
  }

  function buildSplitCell(doc, lineObj, isRight, lang) {
    var cell = doc.createElement('div');

    if (!lineObj) {
      cell.className = 'diff-split-cell line-empty' + (isRight ? ' is-right' : '');
      var blankLn = doc.createElement('span');

      blankLn.className = 'diff-ln ln-secondary';
      blankLn.textContent = '';
      cell.appendChild(blankLn);

      return cell;
    }

    var lineCls = lineObj.kind === 'add' ? ' line-add' : lineObj.kind === 'del' ? ' line-del' : '';

    cell.className = 'diff-split-cell' + lineCls + (isRight ? ' is-right' : '');

    var ln = doc.createElement('span');

    ln.className = 'diff-ln ln-secondary';
    var num = isRight ? lineObj.newLn : lineObj.oldLn;

    ln.textContent = num !== null ? String(num) : '';
    cell.appendChild(ln);

    var code = doc.createElement('span');

    code.className = 'diff-code';
    appendHighlightedLine(code, doc, lineObj.text, lang);
    cell.appendChild(code);

    return cell;
  }

  function resolveSplitMode(wantSplit, width, wasNarrow) {
    var narrow = !!wasNarrow;

    if (typeof width === 'number' && width > 0) {
      if (width < SPLIT_NARROW_ENTER_PX) {
        narrow = true;
      } else if (width > SPLIT_NARROW_EXIT_PX) {
        narrow = false;
      }
    }

    return { split: !!wantSplit && !narrow, narrow: narrow };
  }

  function measureWidth(node) {
    return node && typeof node.clientWidth === 'number' ? node.clientWidth : 0;
  }

  // Re-render the changes view only when the effective split mode flips.
  function handleRootResize(root) {
    if (lastRenderedView !== 'changes' || !currentPayload || currentPayload.view !== 'changes') {
      return;
    }

    var mode = resolveSplitMode(currentPayload.splitView, measureWidth(root), splitNarrow);

    if (mode.split !== renderedSplitView) {
      renderChangesView(root, currentPayload);
    } else {
      splitNarrow = mode.narrow;
    }
  }

  function ensureRootResizeObserver(root) {
    if (rootResizeObserver || typeof ResizeObserver === 'undefined') {
      return;
    }

    rootResizeObserver = new ResizeObserver(function () {
      handleRootResize(root);
    });
    rootResizeObserver.observe(root);
  }

  function renderChangesView(root, payload) {
    teardownTranscript();
    var doc = root.ownerDocument;
    var splitMode = resolveSplitMode(payload.splitView, measureWidth(root), splitNarrow);

    splitNarrow = splitMode.narrow;

    var splitFlipped = splitMode.split !== renderedSplitView;

    renderedSplitView = splitMode.split;
    var prevScroll = root.querySelector('.lens-scroll');
    var prevScrollTop = lastRenderedView === 'changes' && prevScroll ? prevScroll.scrollTop : 0;

    // Keep active filter input alive across incremental filter updates so typing is never
    // interrupted, without ever issuing programmatic focus calls.
    var existingFilter = root.querySelector('.diff-filter-input');
    var filterIsFocused =
      existingFilter && doc.activeElement && doc.activeElement === existingFilter;

    if (lastRenderedView === 'changes' && filterIsFocused && !splitFlipped) {
      var existingCounter = root.querySelector('.diff-viewed-counter');
      var existingListWrap = root.querySelector('.diff-content-region');

      if (existingListWrap) {
        var curFiles = Array.isArray(payload.files) ? payload.files : [];
        var curViewed = 0;

        for (var cvi = 0; cvi < curFiles.length; cvi++) {
          if (curFiles[cvi].viewed) {
            curViewed++;
          }
        }

        if (existingCounter) {
          existingCounter.className =
            'diff-viewed-counter' +
            (curFiles.length > 0 && curViewed === curFiles.length ? ' all-done' : '');
          existingCounter.textContent = 'viewed ' + curViewed + '/' + curFiles.length;
        }

        clearNode(existingListWrap);
        populateDiffContent(doc, existingListWrap, payload, prevScrollTop);

        return;
      }
    }

    clearNode(root);

    // Rounded pill toolbar matching Reference Screenshot 2
    var toolbar = doc.createElement('header');

    toolbar.className = 'diff-toolbar';

    // Pill 1: [Branch ▾  +add -del]
    var modePill = doc.createElement('div');

    modePill.className = 'diff-pill diff-pill-mode';

    var modeSelect = doc.createElement('select');

    modeSelect.className = 'diff-select';
    modeSelect.setAttribute('aria-label', 'Diff mode');
    var optBranch = doc.createElement('option');

    optBranch.value = 'branch';
    optBranch.textContent = 'Branch';
    optBranch.selected = payload.mode === 'branch';
    var optWorking = doc.createElement('option');

    optWorking.value = 'working';
    optWorking.textContent = 'Working';
    optWorking.selected = payload.mode !== 'branch';
    modeSelect.appendChild(optBranch);
    modeSelect.appendChild(optWorking);
    modeSelect.addEventListener('change', function () {
      postIntent({ type: 'setDiffMode', mode: modeSelect.value });
    });
    modePill.appendChild(modeSelect);

    var modeCaret = doc.createElement('span');

    modeCaret.className = 'diff-caret';
    modeCaret.textContent = '▾';
    modePill.appendChild(modeCaret);

    var addSpan = doc.createElement('span');

    addSpan.className = 'diff-stat-add';
    addSpan.textContent = '+' + (payload.additions || 0);
    modePill.appendChild(addSpan);

    var delSpan = doc.createElement('span');

    delSpan.className = 'diff-stat-del';
    delSpan.textContent = '-' + (payload.deletions || 0);
    modePill.appendChild(delSpan);

    toolbar.appendChild(modePill);

    // Pill 2: [head  ⊶  origin/main ▾]
    if (payload.mode === 'branch') {
      var refPill = doc.createElement('div');

      refPill.className = 'diff-pill diff-pill-ref';

      var headEl = doc.createElement('span');

      headEl.className = 'diff-head-branch';
      headEl.textContent = payload.headBranch || 'HEAD';
      headEl.title = payload.headSha
        ? (payload.headBranch || 'HEAD') + ' (' + payload.headSha + ')'
        : payload.headBranch || 'HEAD';
      refPill.appendChild(headEl);

      var fork = doc.createElement('span');

      fork.className = 'diff-branch-arrow';
      fork.textContent = '⊶';
      refPill.appendChild(fork);

      var baseSelect = doc.createElement('select');

      baseSelect.className = 'diff-select diff-select-mono';
      baseSelect.setAttribute('aria-label', 'Base branch');
      var bases =
        Array.isArray(payload.bases) && payload.bases.length > 0
          ? payload.bases
          : ['origin/main', 'main'];

      for (var bi = 0; bi < bases.length; bi++) {
        var bOpt = doc.createElement('option');

        bOpt.value = bases[bi];
        bOpt.textContent = bases[bi];
        bOpt.selected = bases[bi] === payload.selectedBase;
        baseSelect.appendChild(bOpt);
      }

      baseSelect.addEventListener('change', function () {
        postIntent({ type: 'setDiffBase', base: baseSelect.value });
      });
      refPill.appendChild(baseSelect);

      var baseCaret = doc.createElement('span');

      baseCaret.className = 'diff-caret';
      baseCaret.textContent = '▾';
      refPill.appendChild(baseCaret);

      toolbar.appendChild(refPill);
    }

    var spacer = doc.createElement('span');

    spacer.className = 'diff-toolbar-spacer';
    toolbar.appendChild(spacer);

    // Compact filter input (never auto-focused!)
    var filterInput = doc.createElement('input');

    filterInput.type = 'search';
    filterInput.className = 'diff-filter-input';
    filterInput.placeholder = 'Filter files…';
    filterInput.value = payload.filterQuery || '';
    filterInput.setAttribute('aria-label', 'Filter changed files');
    filterInput.addEventListener('input', function () {
      var val = filterInput.value;

      if (pendingFilterTimer) {
        clearTimeout(pendingFilterTimer);
      }

      pendingFilterTimer = setTimeout(function () {
        postIntent({ type: 'setDiffFilter', query: val });
      }, 140);
    });
    toolbar.appendChild(filterInput);

    // Action pill group: Refresh, Split toggle, Expand/Collapse All, Viewed N/M
    var group = doc.createElement('div');

    group.className = 'diff-actions-group';

    var refreshBtn = doc.createElement('button');

    refreshBtn.type = 'button';
    refreshBtn.className = 'diff-icon-btn';
    refreshBtn.title = 'Refresh diff';
    refreshBtn.textContent = payload.loading ? '…' : '↻';
    refreshBtn.addEventListener('click', function () {
      postIntent({ type: 'refreshDiff' });
    });
    group.appendChild(refreshBtn);

    var splitBtn = doc.createElement('button');

    splitBtn.type = 'button';
    var autoUnified = Boolean(payload.splitView && !splitMode.split);

    splitBtn.className = 'diff-icon-btn' + (splitMode.split ? ' is-active' : '');
    splitBtn.title = payload.splitView
      ? splitMode.split
        ? 'Switch to unified diff'
        : 'Split diff (auto-unified below 500px — widen panel for Split)'
      : 'Switch to side-by-side split diff';
    splitBtn.textContent = splitMode.split ? 'Split' : 'Unified';

    if (autoUnified) {
      splitBtn.dataset.autoUnified = '1';
    }

    splitBtn.addEventListener('click', function () {
      postIntent({ type: 'setDiffSplit', split: !payload.splitView });
    });
    group.appendChild(splitBtn);

    var expandBtn = doc.createElement('button');

    expandBtn.type = 'button';
    expandBtn.className = 'diff-icon-btn';
    expandBtn.title = payload.expandAll ? 'Collapse all files' : 'Expand all files';
    expandBtn.textContent = payload.expandAll ? '⊟' : '⊞';
    expandBtn.addEventListener('click', function () {
      collapsedDiffFiles.clear();
      postIntent({ type: 'setExpandAll', expand: !payload.expandAll });
    });
    group.appendChild(expandBtn);

    var allFiles = Array.isArray(payload.files) ? payload.files : [];
    var viewedCount = 0;

    for (var vi = 0; vi < allFiles.length; vi++) {
      if (allFiles[vi].viewed) {
        viewedCount++;
      }
    }

    var counter = doc.createElement('span');

    counter.className =
      'diff-viewed-counter' +
      (allFiles.length > 0 && viewedCount === allFiles.length ? ' all-done' : '');
    counter.textContent = 'viewed ' + viewedCount + '/' + allFiles.length;
    group.appendChild(counter);

    toolbar.appendChild(group);
    root.appendChild(toolbar);

    var contentRegion = doc.createElement('div');

    contentRegion.className = 'diff-content-region';
    populateDiffContent(doc, contentRegion, payload, prevScrollTop);
    root.appendChild(contentRegion);
  }

  function populateDiffContent(doc, container, payload, prevScrollTop) {
    if (payload.error) {
      var errBar = doc.createElement('div');

      errBar.className = 'lens-error-bar';
      var errMsg = doc.createElement('span');

      errMsg.textContent = payload.error;
      errBar.appendChild(errMsg);
      container.appendChild(errBar);
    }

    var allFiles = Array.isArray(payload.files) ? payload.files : [];
    var needle = (payload.filterQuery || '').trim().toLowerCase();
    var files = needle
      ? allFiles.filter(function (f) {
          return (
            (f.path || '').toLowerCase().indexOf(needle) >= 0 ||
            (f.oldPath || '').toLowerCase().indexOf(needle) >= 0
          );
        })
      : allFiles;

    if (payload.loading && allFiles.length === 0) {
      renderEmpty(container, 'Loading diff…', 'Computing git changes.');

      return;
    }

    if (allFiles.length === 0) {
      renderEmpty(
        container,
        'Working tree clean',
        payload.mode === 'branch'
          ? 'No differences against ' + (payload.selectedBase || 'origin/main') + '.'
          : 'No staged or unstaged changes in this pane repository.'
      );

      return;
    }

    if (files.length === 0) {
      renderEmpty(
        container,
        'No files match filter',
        'Clear the filter input to see all ' + allFiles.length + ' changed files.'
      );

      return;
    }

    var scroll = doc.createElement('div');

    scroll.className = 'lens-scroll';
    var list = doc.createElement('div');

    list.className = 'diff-list';

    for (var fi = 0; fi < files.length; fi++) {
      list.appendChild(buildDiffCard(doc, files[fi], payload));
    }

    if (payload.truncated) {
      var trunc = doc.createElement('div');

      trunc.className = 'diff-notice';
      trunc.textContent = 'Diff output truncated by bridge size guard.';
      list.appendChild(trunc);
    }

    scroll.appendChild(list);
    container.appendChild(scroll);
    scroll.scrollTop = prevScrollTop;
  }

  function buildDiffCard(doc, file, payload) {
    var key = file.fileId + ':' + file.patchHash;
    var details = doc.createElement('details');

    details.className = 'diff-card' + (file.viewed ? ' is-viewed' : '');

    var explicitOpen = collapsedDiffFiles.get(key);
    var shouldOpen =
      typeof explicitOpen === 'boolean' ? explicitOpen : payload.expandAll && !file.viewed;

    details.open = shouldOpen;

    var summary = doc.createElement('summary');

    summary.className = 'diff-card-summary';

    var chev = doc.createElement('span');

    chev.className = 'diff-chevron';
    chev.textContent = '▸';
    summary.appendChild(chev);

    var lang = langFromPath(file.path);
    var chip = doc.createElement('span');

    chip.className = 'diff-lang-chip lang-' + lang;
    chip.textContent = lang;
    summary.appendChild(chip);

    var parts = splitPathParts(file.path || '');
    var pathEl = doc.createElement('span');

    pathEl.className = 'diff-file-path';

    if (parts.dir) {
      var dirSpan = doc.createElement('span');

      dirSpan.className = 'diff-path-dir';
      dirSpan.textContent = parts.dir;
      pathEl.appendChild(dirSpan);
    }

    var baseSpan = doc.createElement('span');

    baseSpan.className = 'diff-path-base';
    baseSpan.textContent = parts.base;
    pathEl.appendChild(baseSpan);

    if (file.oldPath && file.oldPath !== file.path) {
      var oldSpan = doc.createElement('span');

      oldSpan.className = 'diff-path-old';
      oldSpan.textContent = '← ' + file.oldPath;
      pathEl.appendChild(oldSpan);
    }

    summary.appendChild(pathEl);

    var badge = statusBadgeInfo(file.status);
    var stBadge = doc.createElement('span');

    stBadge.className = 'diff-status-badge ' + badge.cls;
    stBadge.textContent = badge.letter;
    summary.appendChild(stBadge);

    var stats = doc.createElement('span');

    stats.className = 'diff-file-stats';
    var addEl = doc.createElement('span');

    addEl.className = 'diff-stat-add';
    addEl.textContent = '+' + (file.additions || 0);
    var delEl = doc.createElement('span');

    delEl.className = 'diff-stat-del';
    delEl.textContent = '-' + (file.deletions || 0);
    stats.appendChild(addEl);
    stats.appendChild(delEl);
    summary.appendChild(stats);

    // Viewed checkbox keyed by fileId:patchHash
    var chkLabel = doc.createElement('label');

    chkLabel.className = 'diff-viewed-label';
    chkLabel.title = file.viewed ? 'Marked viewed (uncheck to reopen)' : 'Mark file viewed';
    chkLabel.addEventListener('click', function (ev) {
      ev.stopPropagation();
    });

    var checkbox = doc.createElement('input');

    checkbox.type = 'checkbox';
    checkbox.className = 'diff-viewed-checkbox';
    checkbox.checked = !!file.viewed;
    checkbox.setAttribute('aria-label', 'Mark ' + file.path + ' viewed');
    checkbox.addEventListener('change', function (ev) {
      ev.stopPropagation();
      var nextViewed = !!checkbox.checked;

      collapsedDiffFiles.set(key, !nextViewed);
      details.open = !nextViewed;

      if (nextViewed) {
        details.classList.add('is-viewed');
      } else {
        details.classList.remove('is-viewed');
      }

      postIntent({
        type: 'toggleViewed',
        fileId: file.fileId,
        patchHash: file.patchHash,
        viewed: nextViewed,
      });
    });
    chkLabel.appendChild(checkbox);
    summary.appendChild(chkLabel);

    var copyBtn = doc.createElement('button');

    copyBtn.type = 'button';
    copyBtn.className = 'lens-btn-ghost';
    copyBtn.title = 'Copy file path';
    copyBtn.textContent = '⧉';
    copyBtn.addEventListener('click', function (ev) {
      ev.preventDefault();
      ev.stopPropagation();
      postIntent({ type: 'copyText', text: file.path || '' });
    });
    summary.appendChild(copyBtn);

    details.appendChild(summary);

    // Lazy diff body mount so collapsed/viewed files stay cheap in DOM nodes
    var bodyMounted = false;

    function mountBodyIfNeeded() {
      if (bodyMounted) {
        return;
      }

      bodyMounted = true;
      details.appendChild(renderDiffBody(doc, file, renderedSplitView));
    }

    if (shouldOpen) {
      mountBodyIfNeeded();
    }

    details.addEventListener('toggle', function () {
      collapsedDiffFiles.set(key, details.open);

      if (details.open) {
        mountBodyIfNeeded();
      }
    });

    return details;
  }

  function renderEmpty(root, title, message) {
    var doc = root.ownerDocument;
    var wrap = doc.createElement('div');

    wrap.className = 'lens-empty';
    var h = doc.createElement('h3');

    h.className = 'lens-empty-title';
    h.textContent = title || '';
    var p = doc.createElement('p');

    p.className = 'lens-empty-msg';
    p.textContent = message || '';
    wrap.appendChild(h);
    wrap.appendChild(p);
    root.appendChild(wrap);
  }

  // =========================================================================
  // Native Entry Points (`callAsyncJavaScript` — arguments dictionary only)
  // =========================================================================

  var CSS_KEY_RE = /^--rex-[a-z0-9-]+$/;
  var CSS_HEX_RE = /^#[0-9A-Fa-f]{6}(?:[0-9A-Fa-f]{2})?$/;

  function applyTheme(vars, scheme) {
    if (typeof document === 'undefined' || !document.documentElement) {
      return;
    }

    if (!vars || typeof vars !== 'object') {
      return;
    }

    var root = document.documentElement;
    var keys = Object.keys(vars);

    for (var i = 0; i < keys.length; i++) {
      var k = keys[i];
      var v = vars[k];

      if (CSS_KEY_RE.test(k) && typeof v === 'string' && CSS_HEX_RE.test(v)) {
        root.style.setProperty(k, v);
      }
    }

    if (scheme === 'light' || scheme === 'dark') {
      root.dataset.rexScheme = scheme;
    }

    syncOledFlag();
  }

  var PURE_BLACK_RE = /^#000000(?:ff)?$/i;

  // OLED themes paint the panel pure #000; CSS lifts card surfaces under this flag.
  function syncOledFlag() {
    if (typeof document === 'undefined' || !document.documentElement) {
      return;
    }

    var root = document.documentElement;
    var style = root.style;

    if (!style || typeof style.getPropertyValue !== 'function' || !root.dataset) {
      return;
    }

    var panel = String(style.getPropertyValue('--rex-bg-panel') || '').trim();

    if (PURE_BLACK_RE.test(panel)) {
      root.dataset.rexOled = '1';
    } else {
      delete root.dataset.rexOled;
    }
  }

  function receivePayload(payload) {
    if (!payload || typeof payload !== 'object') {
      return;
    }

    if (typeof document === 'undefined') {
      return;
    }

    var root = document.getElementById('lens-root');

    if (!root) {
      return;
    }

    currentPayload = payload;
    ensureRootResizeObserver(root);

    if (payload.view === 'changes') {
      renderChangesView(root, payload);
    } else if (payload.view === 'transcript' || payload.view === 'stage') {
      renderTranscriptView(root, payload);
    } else {
      teardownTranscript();
      clearNode(root);
      renderEmpty(root, payload.title || 'No pane selected', payload.message || '');
    }

    lastRenderedView = payload.view || '';
  }

  function receiveJSON(jsonString) {
    if (typeof jsonString !== 'string' || !jsonString) {
      return;
    }

    try {
      var parsed = JSON.parse(jsonString);

      receivePayload(parsed);
    } catch (_err) {
      // Drop malformed payloads silently.
    }
  }

  if (typeof window !== 'undefined') {
    window.__rexLensSetTheme = applyTheme;
    window.__rexLensReceiveJSON = receiveJSON;
    window.__rexLensReceive = receivePayload;

    if (typeof document !== 'undefined') {
      // The document-start theme script sets variables without calling applyTheme.
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function () {
          syncOledFlag();
          postIntent({ type: 'ready' });
        });
      } else {
        syncOledFlag();
        postIntent({ type: 'ready' });
      }
    }
  }

  // Expose pure functions for offline Bun unit verification.
  if (typeof globalThis !== 'undefined') {
    globalThis.__RexLensTestAPI = {
      MAX_MOUNTED_PAGES: MAX_MOUNTED_PAGES,
      MAX_TURNS_WINDOW: MAX_TURNS_WINDOW,
      MAX_DOM_NODES: MAX_DOM_NODES,
      sanitizeHref: sanitizeHref,
      buildMediaURL: buildMediaURL,
      normalizeLang: normalizeLang,
      langFromPath: langFromPath,
      tokenizeCode: tokenizeCode,
      parseInlineTokens: parseInlineTokens,
      parseMarkdownBlocks: parseMarkdownBlocks,
      buildMarkdownDOM: buildMarkdownDOM,
      estimatePageNodes: estimatePageNodes,
      computeVirtualWindow: computeVirtualWindow,
      parseUnifiedPatch: parseUnifiedPatch,
      buildSplitRows: buildSplitRows,
      resolveSplitMode: resolveSplitMode,
      reconcileKeyed: reconcileKeyed,
      SPLIT_NARROW_ENTER_PX: SPLIT_NARROW_ENTER_PX,
      SPLIT_NARROW_EXIT_PX: SPLIT_NARROW_EXIT_PX,
      transcriptDebug: function () {
        return {
          pageHeights: pageHeights.size,
          mountedPages: mountedPages.size,
          openToolIds: Array.from(openToolIds),
          pinned: txState ? txState.pinned : null,
          splitNarrow: splitNarrow,
          renderedSplitView: renderedSplitView,
        };
      },
    };
  }
})();
