// Pure state for "this terminal wants attention": bell, desktop notification,
// title spinner stop, an agent TUI sitting at a recognised prompt, or a program's own status report. DOM-free
// so it can be tested directly; main.ts renders the result.
import type { ProgramState } from "./program-status";
import type { CompiledRules, Prompt, Scope } from "./prompt-rules";
// "status": reported by the program through OSC 7501 (program-status.ts).
// "agent": the program itself asked for attention through `highostty ctl alert raise`.
export type AlertSource = "signal" | "prompt" | "status" | "agent";
export type Alert = {
  surfaceId: string;
  source: AlertSource;
  title: string;
  body: string;
  since: number;
  count: number;
  // Visible screen text captured when the alert was raised (frozen, so it
  // still shows what the agent asked after the screen moves on).
  screen?: string;
  // What the agent is asking, when a prompt was recognised on screen.
  prompt?: Prompt;
};
export type AttentionState = ReadonlyMap<string, Alert>;

const RANK: Record<AlertSource, number> = { signal: 1, prompt: 2, status: 3, agent: 4 };
// Higher is more reliable (agent > status > prompt > signal).
export const alertRank = (alert: Alert) => RANK[alert.source];

export const emptyAttention: AttentionState = new Map();

// One alert per surface; a more reliable source replaces a weaker one, and
// repeated alerts of the same source are merged into a count.
export function raise(state: AttentionState, next: Omit<Alert, "count">): AttentionState {
  const current = state.get(next.surfaceId);
  if (current && RANK[current.source] > RANK[next.source]) return state;
  const merged = current && current.source === next.source && current.title === next.title && current.body === next.body
    ? { ...current, count: current.count + 1, screen: next.screen ?? current.screen, prompt: next.prompt ?? current.prompt }
    : { ...next, count: 1 };
  return new Map(state).set(next.surfaceId, merged);
}
// Attach the captured screen to an existing alert; no-op if it was cleared meanwhile.
export function attachScreen(state: AttentionState, surfaceId: string, screen: string): AttentionState {
  const current = state.get(surfaceId);
  if (!current || !screen || current.screen === screen) return state;
  return new Map(state).set(surfaceId, { ...current, screen });
}
export function clear(state: AttentionState, surfaceId: string): AttentionState {
  if (!state.has(surfaceId)) return state;
  const map = new Map(state);
  map.delete(surfaceId);
  return map;
}
// Drop an alert only if it came from `source` (e.g. prompt detection must not
// erase a bell alert when the screen changes).
export function clearSource(state: AttentionState, surfaceId: string, source: AlertSource): AttentionState {
  return state.get(surfaceId)?.source === source ? clear(state, surfaceId) : state;
}
export function prune(state: AttentionState, alive: (surfaceId: string) => boolean): AttentionState {
  let next = state;
  for (const id of state.keys()) if (!alive(id)) next = clear(next, id);
  return next;
}
export function unreadCount(state: AttentionState): number {
  return state.size;
}
export function sorted(state: AttentionState): Alert[] {
  return [...state.values()].sort((a, b) => RANK[b.source] - RANK[a.source] || a.since - b.since);
}
export function tabsWithAlerts(state: AttentionState, tabOf: (surfaceId: string) => string | undefined): Map<string, Alert> {
  const out = new Map<string, Alert>();
  for (const alert of sorted(state)) {
    const tab = tabOf(alert.surfaceId);
    if (tab && !out.has(tab)) out.set(tab, alert);
  }
  return out;
}
export function badgeText(count: number): string {
  return count > 99 ? "99+" : String(count);
}

// Agents (Claude Code, Codex, Antigravity, Copilot …) put a spinner glyph in the
// terminal title while working and drop it when they stop to ask something.
// Braille dots, plus the half circles Claude Code 2.1.228+ uses as its busy spinner.
const BRAILLE = /^[⠀-⣿◐-◓]/;
export function titleWorking(title: string): boolean {
  return BRAILLE.test(title.trimStart());
}
export function titleSpinnerStopped(previous: string, next: string): boolean {
  return titleWorking(previous) && !titleWorking(next);
}

// Prompt recognition. Wording lives in the rules (prompt-rules.json); the two
// layout parsers below read option lists that regexes cannot.
const MENU_CURSOR = /^\s*[❯›>▶●○◉]\s*\d+[.)]\s+\S/;
const MENU_OPTION = /^\s*(?:[❯›>▶●○◉]\s*)?\d+[.)]\s+\S/;
const CURSOR = /^[❯›>▶]/;
const LAYOUT_LINES = 25;
const TAIL_LINES = 12;
const QUESTION_END = /[?:？：]$/;
const clean = (line: string) => line.replace(/^[❯›>▶●○◉]\s*/, "").trim();

type Menu = { question: string; options: string[]; selected?: number; exact?: boolean };
// Numbered options with a cursor on one of them (Claude, Codex, Antigravity menus).
function numberedMenu(lines: string[]): Menu | undefined {
  const tail = lines.slice(-LAYOUT_LINES);
  const cursor = tail.findLastIndex((line) => MENU_CURSOR.test(line));
  if (cursor < 0) return undefined;
  const found = tail.map((line, index) => (MENU_OPTION.test(line) ? index : -1)).filter((index) => index >= 0);
  if (found.length < 2) return undefined;
  const first = found[0];
  const question = tail.slice(Math.max(0, first - 6), first).reverse().find((line) => QUESTION_END.test(line)) ?? tail[first - 1] ?? "";
  const options = found.map((index) => clean(tail[index]));
  return { question: clean(question), options, selected: found.indexOf(cursor), exact: exactBlock(tail, found, cursor, options) };
}
// Is `found` one unbroken block of rows numbered 1, 2, 3… with the cursor on exactly one of them? Anything else (an
// earlier numbered list in the output, an echoed "> 1. …" line, radio dots on every row, description lines between
// options) means row N on screen is not options[N], so no key may be pressed on that reading.
const FIRST_NUMBER = /^\s*(?:[❯›>▶●○◉]\s*)?(\d+)[.)]/;
const NEEDS_TYPING = /type something|chat about this|something else/i;
const CHECKBOX_AFTER_NUMBER = /^\d+[.)]\s*(?:\[[ x✔✓*]\]|\([ x*]\)|[☐☑☒])/i;
function exactBlock(tail: string[], found: number[], cursor: number, options: string[]): boolean {
  if (!found.includes(cursor)) return false;
  if (found.some((index, i) => i > 0 && index !== found[i - 1] + 1)) return false;
  if (found.some((index, i) => Number(FIRST_NUMBER.exec(tail[index])?.[1]) !== i + 1)) return false;
  if (found.filter((index) => /^\s*[❯›>▶●○◉]/.test(tail[index])).length !== 1) return false;
  return !options.some((option) => CHECKBOX_AFTER_NUMBER.test(option) || NEEDS_TYPING.test(option));
}
// "Enter to confirm" footer with an unnumbered list above it.
function confirmMenu(lines: string[], confirmText: string): Menu | undefined {
  if (!lines.at(-1)?.toLowerCase().includes(confirmText)) return undefined;
  const selected = lines.findLastIndex((line) => CURSOR.test(line));
  if (selected < 0) return undefined;
  const above = lines.slice(0, selected).findLastIndex((line) => QUESTION_END.test(line));
  const start = above >= 0 ? above + 1 : Math.max(0, selected - 1);
  const end = lines.length - 1;
  if (end - start < 2 || end - start > 6) return undefined;
  return { question: clean(lines[start - 1] ?? ""), options: lines.slice(start, end).map(clean), selected: selected - start };
}
const nonEmpty = (lines: string[]) => lines.map((line) => line.trim()).filter(Boolean);

// Horizontal rule an agent TUI draws around its prompt box: three or more ─, or
// a line that is only ─.
function isRule(line: string): boolean {
  const trimmed = line.trim();
  const run = trimmed.match(/^─+/)?.[0].length ?? 0;
  return run > 0 && (run >= 3 || trimmed.slice(run).trim() === "");
}
// The lines a rule looks at. The rule-relative scopes follow the prompt box:
// after-rule is below the last rule, box-body is between the last two rules,
// above-box is what was printed above the box (capped to the tail).
function scopeLines(all: string[], scope: Scope): string[] {
  const rules = all.flatMap((line, index) => (isRule(line) ? [index] : []));
  switch (scope) {
    case "last": return all.slice(-1);
    case "tail": return all.slice(-TAIL_LINES);
    case "after-rule": return all.slice((rules.at(-1) ?? -1) + 1);
    case "box-body": return rules.length < 2 ? [] : all.slice(rules.at(-2)! + 1, rules.at(-1));
    case "above-box": return (rules.length < 2 ? all : all.slice(0, rules.at(-2))).slice(-TAIL_LINES);
  }
}

// The first matching rule wins; null when the screen shows a normal running
// footer or nothing recognisable.
export function recognizePrompt(lines: string[], rules: CompiledRules): Prompt | null {
  const all = nonEmpty(lines);
  const last = all.at(-1) ?? "";
  if (!last || rules.footers.some((footer) => footer.test(last))) return null;
  const tail = all.slice(-TAIL_LINES);
  for (const rule of rules.rules) {
    const region = scopeLines(all, rule.scope);
    // `not` looks at the same lines; for the one-line "last" scope it looks at the tail.
    const notLines = rule.scope === "last" ? tail : region;
    if (rule.not?.some((re) => notLines.some((line) => re.test(line)))) continue;
    let prompt: Prompt | undefined;
    if (rule.layout === "cursor-menu") {
      const menu = numberedMenu(all);
      if (menu) prompt = { kind: rule.kind, label: rule.label, ...menu };
    } else if (rule.layout === "confirm-menu") {
      const menu = confirmMenu(all, rule.confirmText ?? "enter to confirm");
      if (menu) prompt = { kind: rule.kind, label: rule.label, ...menu };
    } else if (rule.re) {
      const hit = region.findLast((line) => rule.re!.test(line));
      if (hit !== undefined) {
        const menu = numberedMenu(all);
        prompt = { kind: rule.kind, label: rule.label, question: menu?.question || hit, options: menu?.options ?? [], selected: menu?.selected, ...(menu?.exact ? { exact: true } : {}) };
      }
    }
    if (prompt) return rule.low ? { ...prompt, low: true } : prompt;
  }
  return null;
}
// Coarse state of an agent screen: blocked on a prompt (a low-confidence guess
// counts, so nothing is typed into an unknown question), working (spinner in the
// title or a `working` footer such as "esc to interrupt"), otherwise idle.
// `reported` (OSC 7501, while live) replaces the guess; the screen can then only add a confident prompt, so
// nothing is typed into a question the program did not report.
export type AgentState = "blocked" | "working" | "idle";
export function agentState(text: string, title: string, rules: CompiledRules, reported?: ProgramState): AgentState {
  if (reported === "blocked") return reported;
  const lines = text.split("\n");
  const prompt = recognizePrompt(lines, rules);
  if (reported) return prompt && !prompt.low ? "blocked" : reported === "working" ? "working" : "idle";
  if (prompt) return "blocked";
  if (titleWorking(title)) return "working";
  return nonEmpty(lines).slice(-TAIL_LINES).some((line) => rules.working.some((re) => re.test(line))) ? "working" : "idle";
}
// Identity of a prompt, so a repeat scan of the same question is not a new alert.
export function promptKey(prompt: Prompt | undefined): string {
  return prompt ? JSON.stringify([prompt.kind, prompt.question, prompt.options, prompt.selected]) : "";
}
// The visible question: last non-empty lines of the screen, for display.
export function snapshot(text: string, max = 15): string {
  const lines = text.split("\n").map((line) => line.replace(/\s+$/, ""));
  while (lines.length && !lines[lines.length - 1]) lines.pop();
  return lines.slice(-max).join("\n");
}

export type IdleTrack = { hash: string; since: number; changed: boolean };
export const QUIET_MS = 1400;
export function hashText(text: string): string {
  let h = 5381;
  for (let i = 0; i < text.length; i++) h = ((h << 5) + h + text.charCodeAt(i)) | 0;
  return String(h) + ":" + text.length;
}
// A surface whose screen text changed within BUSY_MS is "busy" (tab dot breathes). The first sighting only records
// the hash, so a screen that merely exists is not busy.
export type BusyTrack = { hash: string; changedAt?: number };
export const BUSY_MS = 3000;
export function busyStep(previous: BusyTrack | undefined, text: string, now: number): { track: BusyTrack; busy: boolean } {
  const hash = hashText(text);
  const track: BusyTrack = !previous ? { hash } : previous.hash !== hash ? { hash, changedAt: now } : previous;
  return { track, busy: track.changedAt !== undefined && now - track.changedAt < BUSY_MS };
}
// One poll of a surface running an agent. The track follows the recognised
// prompt (not the whole screen), so a spinner or clock elsewhere does not
// restart the timer. `waiting` becomes true once the screen was alive, then the
// same prompt stayed for QUIET_MS.
export function idleStep(previous: IdleTrack | undefined, text: string, now: number, rules: CompiledRules): { track: IdleTrack; waiting: boolean; prompt: Prompt | null } {
  const prompt = recognizePrompt(text.split("\n"), rules);
  const hash = prompt ? "p:" + promptKey(prompt) : hashText(text);
  const track: IdleTrack = !previous
    ? { hash, since: now, changed: false }
    : previous.hash !== hash
      ? { hash, since: now, changed: true }
      : previous;
  const waiting = !!prompt && track.changed && now - track.since >= QUIET_MS;
  return { track, waiting, prompt };
}

// ---- answering a menu from the attention card ----
// Only a plain single-choice menu whose cursor row was read off the screen qualifies: the answer is "move the cursor
// to row N, press Enter", using the ordinary arrow and Enter keys. Anything else (a low-confidence guess, a password or
// login, free text, a checkbox list where Enter would submit a selection nobody looked at) is left to the person.
export const MAX_MENU_OPTIONS = 9;
const CHECKBOX_ROW = /^\s*(?:\[[ x✔✓*]\]|\([ x*]\)|[☐☑☒✓])/i;
export function menuAnswerable(prompt: Prompt | undefined): prompt is Prompt & { selected: number } {
  if (!prompt || prompt.low || prompt.exact !== true || !["menu", "confirm", "trust"].includes(prompt.kind)) return false;
  const n = prompt.options.length;
  if (n < 2 || n > MAX_MENU_OPTIONS || !Number.isInteger(prompt.selected) || prompt.selected! < 0 || prompt.selected! >= n) return false;
  return !prompt.options.some((option) => CHECKBOX_ROW.test(option));
}
// The keys that choose option `index`, or undefined when that is not something we will send.
export function menuKeys(prompt: Prompt | undefined, index: number): string[] | undefined {
  if (!menuAnswerable(prompt) || !Number.isInteger(index) || index < 0 || index >= prompt.options.length) return undefined;
  const steps = index - prompt.selected;
  return [...Array<string>(Math.abs(steps)).fill(steps > 0 ? "down" : "up"), "enter"];
}
// Before anything is sent the screen is read again: the same question, the same options and the cursor where we
// thought it was. Anything else means the person or the agent moved on, and the card must be redrawn instead.
// The menu without its cursor row: still the same menu after our arrow keys moved the cursor.
export const promptIdentity = (prompt: Prompt | undefined): string => (prompt ? JSON.stringify([prompt.kind, prompt.question, prompt.options]) : "");
export const sameMenu = (shown: Prompt, now: Prompt | null | undefined): boolean => !!now && promptKey(now) === promptKey(shown);
// After sending we wait for the screen to change; if it never does, let the person try again or go there themselves.
export const ANSWER_LOCK_MS = 15_000;
