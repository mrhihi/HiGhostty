// Pure rules for the sub-tab bar (a root tab and its child tabs shown above or below the
// terminals) and the root row that stands for the whole group in the sidebar. DOM-free so
// node tests can load it; the bar itself is in subtab-bar.ts. See docs/subtabs.md.
import { alertRank, type Alert, type AttentionState } from "./attention.ts";

export type GroupState = { alert?: Alert; busy: boolean; exited: boolean };

// Combined state of every terminal in a group: the strongest alert, busy if any terminal is,
// exited only when all of them are.
export function groupState(ids: string[], attention: AttentionState, busy: ReadonlySet<string>, exited: (id: string) => boolean): GroupState {
  let alert: Alert | undefined;
  for (const id of ids) {
    const next = attention.get(id);
    if (next && (!alert || alertRank(next) > alertRank(alert))) alert = next;
  }
  return { alert, busy: ids.some((id) => busy.has(id)), exited: ids.length > 0 && ids.every(exited) };
}

// Previous (-1) / next (1) member, wrapping around.
export function cycleMember<T>(members: T[], current: T, dir: 1 | -1): T {
  const index = members.indexOf(current);
  return members[(Math.max(0, index) + dir + members.length) % members.length];
}

// Child tabs inherit the favorite, so the favorite's name would label all of them alike;
// a child uses its own title, then the terminal title, then its folder.
export function subTabLabel(tab: { isRoot: boolean; rootName: string; title?: string; surfaceTitle?: string; cwd?: string }): string {
  if (tab.isRoot) return tab.rootName;
  return tab.title || tab.surfaceTitle || (tab.cwd || "/").split("/").filter(Boolean).at(-1) || "/";
}

// The member a group opens on: the one viewed last, or the root when that one is gone.
export function lastViewedMember<T extends { id: string }>(members: T[], rememberedId: string | undefined): T {
  return members.find((member) => member.id === rememberedId) ?? members[0];
}
