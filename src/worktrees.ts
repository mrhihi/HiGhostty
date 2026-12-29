// Sidebar rows: every favorite, plus the git worktrees of a favorited main work tree listed under it.
// Pure rules only; the query is `git_worktrees` (src-tauri/src/git.rs), the DOM is in main.ts. See docs/subtabs.md.

export type WorktreeList = { root: string; atRoot: boolean; main: string; items: { path: string; branch: string }[] };
// `worktree` is the worktree's root. Rows with `parentFavoriteId` sit indented under that favorite, in its group.
export type SidebarRow = { id: string; groupId?: string; favoriteId?: string; worktree?: string; branch?: string; parentFavoriteId?: string };
type Favorite = { id: string; groupId?: string; tab: { paths: string[] } };

// `favorites` in screen order; `infos` maps a favorite's directory to its repo (missing: not known yet).
// Every favorite gets exactly one row.
export function arrangeRows(favorites: Favorite[], infos: ReadonlyMap<string, WorktreeList | null>): SidebarRow[] {
  const infoOf = (item: Favorite) => infos.get(item.tab.paths[0]) ?? undefined;
  // One favorite per repo carries the worktrees: the one at the repo's top level, else the first on screen.
  const owners = new Map<string, Favorite>();
  for (const item of favorites) {
    const info = infoOf(item);
    if (!info || info.root !== info.main) continue;
    const owner = owners.get(info.main);
    if (!owner || (info.atRoot && !infoOf(owner)!.atRoot)) owners.set(info.main, item);
  }
  const nested = new Map<string, SidebarRow[]>();
  const attached = new Set<string>();
  for (const owner of owners.values()) {
    const placed = { groupId: owner.groupId, parentFavoriteId: owner.id };
    nested.set(owner.id, infoOf(owner)!.items.flatMap(({ path, branch }): SidebarRow[] => {
      const saved = favorites.filter((item) => infoOf(item)?.root === path);
      if (!saved.length) return [{ id: `worktree:${path}`, worktree: path, branch, ...placed }];
      return saved.map((item) => { attached.add(item.id); return { id: item.id, favoriteId: item.id, worktree: path, ...placed }; });
    }));
  }
  return favorites.filter((item) => !attached.has(item.id))
    .flatMap((item) => [{ id: item.id, favoriteId: item.id, groupId: item.groupId }, ...(nested.get(item.id) ?? [])]);
}

// The row a root tab belongs to: its favorite's, else its worktree's. None: a plain tab, or a worktree
// that is no longer listed; both show as ungrouped tabs.
export function rowFor(rows: SidebarRow[], tab: { favoriteId?: string; worktree?: string }): SidebarRow | undefined {
  return (tab.favoriteId ? rows.find((row) => row.favoriteId === tab.favoriteId) : undefined)
    ?? (tab.worktree ? rows.find((row) => row.worktree === tab.worktree) : undefined);
}
