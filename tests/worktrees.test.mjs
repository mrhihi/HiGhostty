import test from "node:test";
import assert from "node:assert/strict";
import { arrangeRows, rowFor } from "../src/worktrees.ts";

const fav = (id, path, groupId) => ({ id, groupId, tab: { paths: [path] } });
const items = [{ path: "/wt/a", branch: "a" }, { path: "/wt/b", branch: "" }];
const at = (root, extra = {}) => ({ root, atRoot: true, main: "/repo", items, ...extra });
const ids = (rows) => rows.map((row) => row.id);

test("a favorited main work tree lists its worktrees right after it, in its group", () => {
  const rows = arrangeRows([fav("x", "/x"), fav("m", "/repo", "g"), fav("y", "/y", "g")], new Map([["/x", null], ["/repo", at("/repo")]]));
  assert.deepEqual(rows, [
    { id: "x", favoriteId: "x", groupId: undefined },
    { id: "m", favoriteId: "m", groupId: "g" },
    { id: "worktree:/wt/a", worktree: "/wt/a", branch: "a", groupId: "g", parentFavoriteId: "m" },
    { id: "worktree:/wt/b", worktree: "/wt/b", branch: "", groupId: "g", parentFavoriteId: "m" },
    { id: "y", favoriteId: "y", groupId: "g" },
  ]);
});

test("favorited worktrees move under the main favorite from any group, matched by work tree root", () => {
  // "/link/b/src" is a subdirectory reached through a symlink; only git's answer ties it to /wt/b.
  const favorites = [fav("b", "/link/b/src", "other"), fav("m", "/repo"), fav("b2", "/wt/b")];
  const rows = arrangeRows(favorites, new Map([["/repo", at("/repo")], ["/link/b/src", at("/wt/b", { atRoot: false })], ["/wt/b", at("/wt/b")]]));
  assert.deepEqual(ids(rows), ["m", "worktree:/wt/a", "b", "b2"]);
  assert.equal(rows[2].groupId, undefined);
  assert.equal(rows[2].parentFavoriteId, "m");
  assert.equal(favorites[0].groupId, "other");
});

test("with several favorites in one repo, the one at its top level wins, else the first", () => {
  const sub = at("/repo", { atRoot: false });
  assert.deepEqual(ids(arrangeRows([fav("s", "/repo/src"), fav("m", "/repo")], new Map([["/repo/src", sub], ["/repo", at("/repo")]]))), ["s", "m", "worktree:/wt/a", "worktree:/wt/b"]);
  assert.deepEqual(ids(arrangeRows([fav("s", "/repo/src"), fav("t", "/repo/test")], new Map([["/repo/src", sub], ["/repo/test", sub]]))), ["s", "worktree:/wt/a", "worktree:/wt/b", "t"]);
});

test("nothing changes without a favorited main work tree, other worktrees or an answer", () => {
  const favorites = [fav("a", "/wt/a", "g"), fav("n", "/repo")];
  assert.deepEqual(ids(arrangeRows(favorites, new Map([["/wt/a", at("/wt/a")]]))), ["a", "n"]);
  assert.deepEqual(ids(arrangeRows(favorites, new Map())), ["a", "n"]);
  assert.deepEqual(ids(arrangeRows([fav("n", "/repo")], new Map([["/repo", at("/repo", { items: [] })]]))), ["n"]);
  // The main favorite's list is older than the worktree: it stays where it was until both agree.
  assert.deepEqual(ids(arrangeRows([fav("m", "/repo"), fav("c", "/wt/c")], new Map([["/repo", at("/repo", { items: [] })], ["/wt/c", at("/wt/c")]]))), ["m", "c"]);
});

test("a tab belongs to its favorite's row first, then its worktree's, else to none", () => {
  const rows = arrangeRows([fav("m", "/repo"), fav("b", "/wt/b"), fav("x", "/x")], new Map([["/repo", at("/repo")], ["/wt/b", at("/wt/b")]]));
  assert.equal(rowFor(rows, { worktree: "/wt/a" }).id, "worktree:/wt/a");
  assert.equal(rowFor(rows, { favoriteId: "x", worktree: "/wt/a" }).id, "x");
  assert.equal(rowFor(rows, { favoriteId: "gone", worktree: "/wt/a" }).id, "worktree:/wt/a");
  // Opened before the worktree was saved as a favorite: it joins the favorite's place.
  assert.equal(rowFor(rows, { worktree: "/wt/b" }).id, "b");
  assert.equal(rowFor(rows, { worktree: "/wt/removed" }), undefined);
  assert.equal(rowFor(rows, {}), undefined);
});
