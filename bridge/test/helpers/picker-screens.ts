/**
 * Claude Code v2.1.345 AskUserQuestion screens as `hc read` returns them, captured from a
 * throwaway session on 2026-12-10. The agent's prose above the rule carries a numbered list on
 * purpose: it must never be read as the menu.
 */

const RULE = '─'.repeat(120);

const PROSE = [
  '⏺ Two things need an answer before I go on:',
  '  1. Which fruit the test should pick',
  '  2. Which color goes with it',
  '',
  '',
  RULE,
];

function screen(picker: string[]): string {
  return [...PROSE, ...picker, ''].join('\n');
}

const STEP_ONE_OPTIONS = [
  '       The classic pick; crisp and familiar.',
  '    2. Banana',
  '       Soft, yellow, and easy to peel.',
  '    3. Cherry',
  '       Small, red, and sweet with a pit.',
  '    4. Type something else',
  '',
  '  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel',
];

/** First of three questions; the question wraps, so Claude Code bars each of its lines. */
export const PICKER_STEP_ONE = screen([
  '  Ask  Fruit   Color   Size   Submit',
  '',
  '  │ Which fruit should the test pick, given that this question text is deliberately long',
  '  │ enough to wrap onto a second line of the terminal picker?',
  '  ❯ 1. Apple (Recommended)',
  ...STEP_ONE_OPTIONS,
]);

/** The same step after the selection was moved down once on the Mac. */
export const PICKER_STEP_ONE_CURSOR_MOVED = screen([
  '  Ask  Fruit   Color   Size   Submit',
  '',
  '  │ Which fruit should the test pick, given that this question text is deliberately long',
  '  │ enough to wrap onto a second line of the terminal picker?',
  '    1. Apple (Recommended)',
  '       The classic pick; crisp and familiar.',
  '  ❯ 2. Banana',
  ...STEP_ONE_OPTIONS.slice(2),
]);

/** Second question, after the first was answered. */
export const PICKER_STEP_TWO = screen([
  '  Ask  Fruit ✔   Color   Size   Submit',
  '',
  '  Which color?',
  '  ❯ 1. Red',
  '       Warm, bold, and high-contrast.',
  '    2. Green',
  '       Cool, natural, and calm.',
  '    3. Type something else',
  '',
  '  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel',
]);

/** The closing review step: no free-text row, so nowhere for a typed reply to go. */
export const PICKER_REVIEW = screen([
  '  Ask  Fruit ✔   Color ✔   Size ✔   Submit',
  '',
  '  Fruit:  Banana',
  '  Color:  hi',
  '  Size:   Small',
  '  ❯ 1. Submit answers',
  '    2. Cancel',
  '',
  '  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel',
]);

/** A picker with a single question has a header chip instead of tabs. */
export const PICKER_SINGLE = screen([
  '  Ask · Again',
  '',
  '  Run it again?',
  '  ❯ 1. Yes',
  '       Run the picker test again from Step 1.',
  '    2. No',
  '       Stop here; the test is finished.',
  '    3. Type something else',
  '',
  '  ↑/↓ to navigate · enter to select · esc to cancel',
]);

/**
 * Multi-select questions, captured from Claude Code v2.1.346 on 2026-12-11. Every row has a
 * checkbox, the last numbered row is the free-text input, and Next (Submit on a lone question)
 * is an unnumbered row under it.
 */
export const PICKER_MULTI_FIRST = screen([
  '  Ask  Fruit   Color   Submit',
  '',
  '  Which fruits do you like?',
  '  ❯ 1. [ ] Apple',
  '           Crisp and sweet, the classic pick',
  '    2. [ ] Banana',
  '           Soft, easy to grab, and high in potassium',
  '    3. [ ] Cherry',
  '           Small and sweet, with a short season',
  '    4. [ ] Type something else',
  '       Next',
  '',
  '  ↑/↓ to navigate · ←/→ to switch · space to toggle · esc to cancel',
]);

/** After 1 and 3 were toggled: digits do not move the cursor. */
export const PICKER_MULTI_TWO_TICKED = screen([
  '  Ask  Fruit ✔   Color   Submit',
  '',
  '  Which fruits do you like?',
  '  ❯ 1. [✔] Apple',
  '           Crisp and sweet, the classic pick',
  '    2. [ ] Banana',
  '           Soft, easy to grab, and high in potassium',
  '    3. [✔] Cherry',
  '           Small and sweet, with a short season',
  '    4. [ ] Type something else',
  '       Next',
  '',
  '  ↑/↓ to navigate · ←/→ to switch · space to toggle · esc to cancel',
]);

/** The cursor resting on the free-text row: the picker is in insert mode and digits are typed. */
export const PICKER_MULTI_ON_TEXT_ROW = screen([
  '  Ask · Toppings',
  '',
  '  Which toppings?',
  '    1. [ ] Cheese',
  '           Classic melted mozzarella',
  '    2. [✔] Mushroom',
  '           Sliced button or cremini mushrooms',
  '    3. [ ] Olive',
  '           Briny black or green olives',
  '  ❯ 4. [ ] Type something else',
  '       Submit',
  '',
  '  -- INSERT -- · ↑/↓ to navigate · ctrl+g to edit in Zed',
]);

/** A typed reply replaces the free-text label; Enter then parks the cursor on Submit. */
export const PICKER_MULTI_REPLIED = screen([
  '  Ask · Toppings',
  '',
  '  Which toppings?',
  '    1. [ ] Cheese',
  '           Classic melted mozzarella',
  '    2. [✔] Mushroom',
  '           Sliced button or cremini mushrooms',
  '    3. [ ] Olive',
  '           Briny black or green olives',
  '    4. [✔] pear',
  '  ❯    Submit',
  '',
  '  ↑/↓ to navigate · enter to confirm · esc to cancel',
]);
