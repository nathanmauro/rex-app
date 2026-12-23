// Narrow named verb allowlist & searchable Rex client.perform command palette (Invariant #2).
// Zero raw shell passthrough: every action must appear in ALLOWLISTED_ACTIONS.

import type { RexActionItem } from './types.ts';
import { BridgeError } from './types.ts';

export const ALLOWLISTED_ACTIONS: readonly RexActionItem[] = [
  {
    name: 'session.select',
    category: 'session',
    label: 'Show session on Mac',
    description: 'Focuses this session and pane in Rex.app on Mac.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'client.tab.new',
    category: 'client',
    label: 'New window in session',
    description: 'Creates a new terminal window in the selected session.',
    requiresBlock: false,
    destructive: false,
  },
  {
    name: 'session.rename',
    category: 'session',
    label: 'Rename session',
    description: 'Updates the session label in Rex.',
    requiresBlock: false,
    destructive: false,
  },
  {
    name: 'pane.split.right',
    category: 'pane',
    label: 'Split pane right',
    description: 'Opens a horizontal tiled split next to the current pane.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'pane.split.down',
    category: 'pane',
    label: 'Split pane down',
    description: 'Opens a vertical tiled split below the current pane.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'pane.zoom',
    category: 'pane',
    label: 'Toggle pane zoom',
    description: 'Expands or restores the pane inside its desktop window.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'pane.balance',
    category: 'pane',
    label: 'Balance split sizes',
    description: 'Resets tiled split proportions inside the active window.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'client.scroll.bottom',
    category: 'client',
    label: 'Jump Mac pane to bottom',
    description: 'Scrolls the desktop terminal viewport to the latest line.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'pane.close',
    category: 'pane',
    label: 'Close pane',
    description: 'Terminates the terminal block (requires confirmation if active).',
    requiresBlock: true,
    destructive: true,
  },
  {
    name: 'client.tab.goto',
    category: 'client',
    label: 'Jump to tab on Mac',
    description: 'Switches Rex.app active tab to this window.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'client.tab.mute',
    category: 'client',
    label: 'Toggle Mac tab mute',
    description: 'Mutes or unmutes desktop notifications for this tab.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'client.tab.unread',
    category: 'client',
    label: 'Toggle Mac unread dot',
    description: 'Marks or clears the client-local unread indicator in Rex.app.',
    requiresBlock: true,
    destructive: false,
  },
  {
    name: 'client.sidebar.activity.toggle',
    category: 'client',
    label: 'Toggle activity sidebar',
    description: 'Shows or hides the Rex.app activity sidebar on Mac.',
    requiresBlock: false,
    destructive: false,
  },
  {
    name: 'client.url.open',
    category: 'client',
    label: 'Open URL on Mac',
    description: 'Opens a listening port URL in the Mac default browser.',
    requiresBlock: false,
    destructive: false,
  },
];

const ALLOWLIST_BY_NAME = new Map<string, RexActionItem>(
  ALLOWLISTED_ACTIONS.map((item) => [item.name, item])
);

export function filterActions(
  catalog: readonly RexActionItem[],
  query: string | null | undefined
): RexActionItem[] {
  const q = query?.trim().toLowerCase() ?? '';

  if (q.length === 0) {
    return [...catalog];
  }

  return catalog.filter(
    (item) =>
      item.name.toLowerCase().includes(q) ||
      item.label.toLowerCase().includes(q) ||
      item.description.toLowerCase().includes(q) ||
      item.category.toLowerCase().includes(q)
  );
}

/**
 * Validates that an action is in the narrow allowlist and enforces `confirmed: true`
 * for destructive actions. Fails closed with `403 verb_not_allowed` or `409 confirm_required`.
 */
export function assertAllowedAction(
  actionName: string,
  opts: { blockId?: string; confirmed?: boolean; catalog?: readonly RexActionItem[] } = {}
): RexActionItem {
  const trimmed = actionName.trim();
  const item =
    (opts.catalog ? opts.catalog.find((a) => a.name === trimmed) : undefined) ??
    ALLOWLIST_BY_NAME.get(trimmed);

  // Even when a custom catalog is supplied, require membership in the strict allowlist.
  if (!item || !ALLOWLIST_BY_NAME.has(trimmed)) {
    throw new BridgeError('verb_not_allowed', `Action "${trimmed}" is not in the allowlist.`);
  }

  if (item.requiresBlock && !opts.blockId) {
    throw new BridgeError('invalid_request', `Action "${trimmed}" requires a blockId.`);
  }

  if (item.destructive && !opts.confirmed) {
    throw new BridgeError(
      'confirm_required',
      `Destructive action "${trimmed}" requires confirmed: true.`
    );
  }

  return item;
}

/** Intersects live Rex.app inspected actions with our narrow server allowlist. */
export function intersectLiveActions(declaredNames: readonly string[]): RexActionItem[] {
  if (declaredNames.length === 0) {
    return [...ALLOWLISTED_ACTIONS];
  }

  const declared = new Set(declaredNames);
  const matched = ALLOWLISTED_ACTIONS.filter((item) => declared.has(item.name));

  return matched.length > 0 ? matched : [...ALLOWLISTED_ACTIONS];
}
