import test from "node:test";
import assert from "node:assert/strict";
import { cycleMember, groupState, lastViewedMember, subTabLabel } from "../src/subtabs.ts";

const alert = (surfaceId, source, extra = {}) => ({ surfaceId, source, title: source, body: "", since: 0, count: 1, ...extra });

test("groupState takes the strongest alert of the group", () => {
  const attention = new Map([["a", alert("a", "signal")], ["b", alert("b", "agent")], ["c", alert("c", "prompt")]]);
  assert.equal(groupState(["a", "b", "c"], attention, new Set(), () => false).alert?.surfaceId, "b");
  assert.equal(groupState(["a", "c"], attention, new Set(), () => false).alert?.surfaceId, "c");
  // Same rank: the first member wins.
  const same = new Map([["a", alert("a", "signal")], ["b", alert("b", "signal")]]);
  assert.equal(groupState(["a", "b"], same, new Set(), () => false).alert?.surfaceId, "a");
  assert.equal(groupState(["x"], attention, new Set(), () => false).alert, undefined);
});

test("groupState is busy when any terminal is, exited only when all are", () => {
  const exited = new Set(["a"]);
  const state = groupState(["a", "b"], new Map(), new Set(["b"]), (id) => exited.has(id));
  assert.equal(state.busy, true);
  assert.equal(state.exited, false);
  exited.add("b");
  assert.equal(groupState(["a", "b"], new Map(), new Set(), (id) => exited.has(id)).exited, true);
  assert.equal(groupState(["a", "b"], new Map(), new Set(), (id) => exited.has(id)).busy, false);
  assert.equal(groupState([], new Map(), new Set(), () => true).exited, false);
});

test("cycleMember wraps around both ways", () => {
  const members = ["r", "c1", "c2"];
  assert.equal(cycleMember(members, "r", 1), "c1");
  assert.equal(cycleMember(members, "c2", 1), "r");
  assert.equal(cycleMember(members, "r", -1), "c2");
  assert.equal(cycleMember(members, "c1", -1), "r");
});

test("subTabLabel: root uses its tab name, a child its own title, terminal title, then folder", () => {
  assert.equal(subTabLabel({ isRoot: true, rootName: "API", title: "x", surfaceTitle: "zsh", cwd: "/code/api" }), "API");
  assert.equal(subTabLabel({ isRoot: false, rootName: "API", title: "logs", surfaceTitle: "zsh", cwd: "/code/api" }), "logs");
  assert.equal(subTabLabel({ isRoot: false, rootName: "API", surfaceTitle: "vim", cwd: "/code/api" }), "vim");
  assert.equal(subTabLabel({ isRoot: false, rootName: "API", surfaceTitle: "", cwd: "/code/api/" }), "api");
  assert.equal(subTabLabel({ isRoot: false, rootName: "API" }), "/");
});

test("lastViewedMember falls back to the root when the remembered member is gone", () => {
  const members = [{ id: "r" }, { id: "c1" }];
  assert.equal(lastViewedMember(members, "c1").id, "c1");
  assert.equal(lastViewedMember(members, "gone").id, "r");
  assert.equal(lastViewedMember(members, undefined).id, "r");
});
