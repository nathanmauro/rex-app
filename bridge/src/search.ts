// Fast fuzzy roster search across block titles, sessions, repos, branches, ports, and lastWords.

import type { BlockSummary, RosterSearchHit } from './types.ts';

function scoreMatch(haystack: string, needle: string, baseWeight: number): number {
  const lower = haystack.toLowerCase();

  if (lower === needle) {
    return baseWeight + 50;
  }

  if (lower.startsWith(needle)) {
    return baseWeight + 30;
  }

  const idx = lower.indexOf(needle);

  if (idx !== -1) {
    return baseWeight + Math.max(5, 20 - Math.min(15, idx));
  }

  // Ordered subsequence fuzzy match (only for short non-space queries).
  if (needle.length >= 2 && !needle.includes(' ')) {
    let hi = 0;
    let gaps = 0;

    for (let ni = 0; ni < needle.length; ni += 1) {
      const ch = needle[ni]!;
      const found = lower.indexOf(ch, hi);

      if (found === -1) {
        return 0;
      }

      if (found > hi) {
        gaps += found - hi;
      }

      hi = found + 1;
    }

    if (gaps <= haystack.length * 0.6) {
      return Math.max(1, Math.round(baseWeight * 0.4 - Math.min(10, gaps)));
    }
  }

  return 0;
}

export function searchRoster(
  blocks: readonly BlockSummary[],
  query: string,
  limit = 50
): RosterSearchHit[] {
  const needle = query.trim().toLowerCase();

  if (needle.length === 0) {
    return [];
  }

  const hits: RosterSearchHit[] = [];

  for (const block of blocks) {
    const candidates: Array<{
      field: RosterSearchHit['matchField'];
      text: string;
      weight: number;
    }> = [
      { field: 'title', text: block.title, weight: 100 },
      { field: 'session', text: `${block.sessionLabel} / ${block.windowLabel}`, weight: 80 },
      ...(block.repo ? [{ field: 'repo' as const, text: block.repo, weight: 75 }] : []),
      ...(block.branch ? [{ field: 'branch' as const, text: block.branch, weight: 70 }] : []),
      ...(block.ports.length > 0
        ? [{ field: 'port' as const, text: block.ports.map(String).join(', '), weight: 85 }]
        : []),
      ...(block.lastWords
        ? [{ field: 'lastWords' as const, text: block.lastWords, weight: 45 }]
        : []),
    ];

    let bestField: RosterSearchHit['matchField'] | null = null;
    let bestSnippet = '';
    let bestScore = 0;

    for (const candidate of candidates) {
      const score = scoreMatch(candidate.text, needle, candidate.weight);

      if (score > bestScore) {
        bestScore = score;
        bestField = candidate.field;
        bestSnippet = candidate.text;
      }
    }

    if (bestField && bestScore > 0) {
      hits.push({
        blockId: block.blockId,
        sessionId: block.sessionId,
        title: block.title,
        sessionLabel: block.sessionLabel,
        windowLabel: block.windowLabel,
        agent: block.agent,
        state: block.state,
        branch: block.branch,
        ports: [...block.ports],
        matchField: bestField,
        snippet: bestSnippet.slice(0, 160),
        score: bestScore,
      });
    }
  }

  hits.sort((a, b) => {
    if (b.score !== a.score) {
      return b.score - a.score;
    }

    return a.blockId.localeCompare(b.blockId);
  });

  return hits.slice(0, Math.max(1, limit));
}
