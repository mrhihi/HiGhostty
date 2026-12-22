// Pure rules for the floating tab: the pane's geometry and which tab the main area, ⌥-click and
// tab switching pick while one floats. DOM-free so node tests can load it; the pane itself is in
// float-pane.ts. See docs/float-pane.md.
import { cycleMember, lastViewedMember } from "./subtabs.ts";

// Relative to #terminals, in CSS px.
export type FloatRect = { x: number; y: number; width: number; height: number };
export type Area = { width: number; height: number };
export const FLOAT_EDGES = ["n", "s", "e", "w", "ne", "nw", "se", "sw"] as const;
export type FloatEdge = (typeof FLOAT_EDGES)[number];

const MIN_WIDTH = 260;
const MIN_HEIGHT = 140;
const MARGIN = 16;
const clamp = (value: number, min: number, max: number) => Math.max(min, Math.min(max, value));

// The rect to show: at least the minimum size, never outside the area (a small area wins over the minimum).
export function clampFloat(rect: FloatRect, area: Area): FloatRect {
  const width = Math.min(Math.max(rect.width, MIN_WIDTH), area.width);
  const height = Math.min(Math.max(rect.height, MIN_HEIGHT), area.height);
  return { x: clamp(rect.x, 0, area.width - width), y: clamp(rect.y, 0, area.height - height), width, height };
}
// Bottom right, about half of the area each way.
export function defaultFloat(area: Area): FloatRect {
  const width = Math.round(area.width / 2), height = Math.round(area.height / 2);
  return clampFloat({ x: area.width - width - MARGIN, y: area.height - height - MARGIN, width, height }, area);
}
export function moveFloat(start: FloatRect, dx: number, dy: number, area: Area): FloatRect {
  return clampFloat({ ...start, x: start.x + dx, y: start.y + dy }, area);
}
// Only the dragged edges move; the opposite ones stay put even when the minimum size is reached.
export function resizeFloat(start: FloatRect, edge: FloatEdge, dx: number, dy: number, area: Area): FloatRect {
  const minWidth = Math.min(MIN_WIDTH, area.width), minHeight = Math.min(MIN_HEIGHT, area.height);
  let left = start.x, top = start.y, right = start.x + start.width, bottom = start.y + start.height;
  if (edge.includes("w")) left = clamp(left + dx, 0, right - minWidth);
  if (edge.includes("e")) right = clamp(right + dx, left + minWidth, area.width);
  if (edge.includes("n")) top = clamp(top + dy, 0, bottom - minHeight);
  if (edge.includes("s")) bottom = clamp(bottom + dy, top + minHeight, area.height);
  return { x: left, y: top, width: right - left, height: bottom - top };
}
// The remembered rect, or undefined when it is missing or unreadable.
export function parseFloatRect(text: string | null): FloatRect | undefined {
  try {
    const { x, y, width, height } = JSON.parse(text ?? "null") ?? {};
    if ([x, y, width, height].every(Number.isFinite) && width > 0 && height > 0) return { x, y, width, height };
  } catch { /* unreadable: use the default */ }
  return undefined;
}

// The tab the main area shows next: the first candidate that exists and is not floating.
export function nextMainTab<T>(candidates: (T | undefined)[], floating: T | undefined): T | undefined {
  return candidates.find((tab) => tab !== undefined && tab !== floating);
}
// The member a group opens on. The floating one only when the group has no other, otherwise the
// sidebar row could not lead back to a member shown in the main area.
export function entryMember<T extends { id: string }>(members: T[], rememberedId: string | undefined, floating: T | undefined): T {
  const others = members.filter((tab) => tab !== floating);
  return lastViewedMember(others.length ? others : members, rememberedId);
}
// ⌥-click on a sidebar row, which stands for the whole group: docks the group's floating member if it
// has one, so a second ⌥-click undoes the first; otherwise floats the member a plain click would open.
export function floatTarget<T extends { id: string }>(members: T[], rememberedId: string | undefined, floating: T | undefined): T {
  return floating && members.includes(floating) ? floating : entryMember(members, rememberedId, floating);
}
// ⌘⇧[ (-1) / ⌘⇧] (1), always skipping the floating tab: within the active tab's group while it has
// another member to show, otherwise among the groups. `entry` picks the member a group opens on.
export function cycleTab<T>(groups: T[][], active: T, floating: T | undefined, dir: 1 | -1, entry: (group: T[]) => T): T {
  const own = groups.find((group) => group.includes(active)) ?? [active];
  const members = own.filter((tab) => tab !== floating);
  if (members.length > 1) return cycleMember(members, active, dir);
  return entry(cycleMember(groups.filter((group) => group.some((tab) => tab !== floating)), own, dir));
}
