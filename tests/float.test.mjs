import test from "node:test";
import assert from "node:assert/strict";
import { clampFloat, cycleTab, defaultFloat, entryMember, floatTarget, moveFloat, nextMainTab, parseFloatRect, resizeFloat } from "../src/float.ts";

const area = { width: 1000, height: 800 };
const start = { x: 200, y: 200, width: 400, height: 300 };

test("the default rect is the bottom-right half and stays inside small areas", () => {
  assert.deepEqual(defaultFloat(area), { x: 484, y: 384, width: 500, height: 400 });
  assert.deepEqual(defaultFloat({ width: 200, height: 100 }), { x: 0, y: 0, width: 200, height: 100 });
});

test("clamping keeps the rect inside the area without touching the remembered one", () => {
  const remembered = { x: 700, y: 600, width: 500, height: 400 };
  assert.deepEqual(clampFloat(remembered, area), { x: 500, y: 400, width: 500, height: 400 });
  assert.deepEqual(clampFloat(remembered, { width: 300, height: 200 }), { x: 0, y: 0, width: 300, height: 200 });
  assert.deepEqual(clampFloat(remembered, { width: 100, height: 50 }), { x: 0, y: 0, width: 100, height: 50 });
  assert.deepEqual(clampFloat({ x: 0, y: 0, width: 10, height: 10 }, area), { x: 0, y: 0, width: 260, height: 140 });
  assert.deepEqual(remembered, { x: 700, y: 600, width: 500, height: 400 });
  // The area grows back: the remembered place shows again.
  assert.deepEqual(clampFloat(remembered, { width: 1400, height: 1200 }), remembered);
});

test("moving keeps the size and stops at the area's edges", () => {
  assert.deepEqual(moveFloat(start, 50, -30, area), { x: 250, y: 170, width: 400, height: 300 });
  assert.deepEqual(moveFloat(start, -999, 999, area), { x: 0, y: 500, width: 400, height: 300 });
});

test("resizing moves only the dragged edges", () => {
  assert.deepEqual(resizeFloat(start, "e", 100, 50, area), { x: 200, y: 200, width: 500, height: 300 });
  assert.deepEqual(resizeFloat(start, "s", 100, 50, area), { x: 200, y: 200, width: 400, height: 350 });
  assert.deepEqual(resizeFloat(start, "w", -50, 50, area), { x: 150, y: 200, width: 450, height: 300 });
  assert.deepEqual(resizeFloat(start, "n", 50, -50, area), { x: 200, y: 150, width: 400, height: 350 });
  assert.deepEqual(resizeFloat(start, "nw", 10, 20, area), { x: 210, y: 220, width: 390, height: 280 });
  assert.deepEqual(resizeFloat(start, "ne", 10, 20, area), { x: 200, y: 220, width: 410, height: 280 });
  assert.deepEqual(resizeFloat(start, "sw", 10, 20, area), { x: 210, y: 200, width: 390, height: 320 });
  assert.deepEqual(resizeFloat(start, "se", 10, 20, area), { x: 200, y: 200, width: 410, height: 320 });
});

test("resizing stops at the minimum size and the area, leaving the opposite edge in place", () => {
  assert.deepEqual(resizeFloat(start, "nw", 999, 999, area), { x: 340, y: 360, width: 260, height: 140 });
  assert.deepEqual(resizeFloat(start, "se", -999, -999, area), { x: 200, y: 200, width: 260, height: 140 });
  assert.deepEqual(resizeFloat(start, "nw", -999, -999, area), { x: 0, y: 0, width: 600, height: 500 });
  assert.deepEqual(resizeFloat(start, "se", 999, 999, area), { x: 200, y: 200, width: 800, height: 600 });
});

test("unreadable remembered rects are ignored", () => {
  assert.deepEqual(parseFloatRect(JSON.stringify(start)), start);
  for (const text of [null, "", "null", "{", "[]", '{"x":1}', '{"x":0,"y":0,"width":0,"height":5}', '{"x":"1","y":0,"width":9,"height":5}'])
    assert.equal(parseFloatRect(text), undefined, String(text));
});

const [a, b, c, d] = ["a", "b", "c", "d"].map((id) => ({ id }));

test("the next main tab skips the floating one", () => {
  assert.equal(nextMainTab([undefined, b, c], b), c);
  assert.equal(nextMainTab([a, b], undefined), a);
  assert.equal(nextMainTab([undefined, b, b], b), undefined);
});

test("a group opens on a member that is not floating", () => {
  assert.equal(entryMember([a, b, c], "b", b), a);
  assert.equal(entryMember([a, b, c], "c", b), c);
  assert.equal(entryMember([b, c], "b", b), c);
  assert.equal(entryMember([b], undefined, b), b);
  assert.equal(entryMember([a, b], "b", undefined), b);
});

test("⌥-click docks the group's floating member, else targets the entry member", () => {
  assert.equal(floatTarget([b, c], "c", b), b);
  assert.equal(floatTarget([a, b], "b", b), b);
  assert.equal(floatTarget([a, b], "b", undefined), b);
  assert.equal(floatTarget([a, c], "c", b), c);
});

test("previous/next skip the floating tab", () => {
  const entry = (floating) => (group) => entryMember(group, undefined, floating);
  // Within the group.
  assert.equal(cycleTab([[a, b, c], [d]], a, b, 1, entry(b)), c);
  assert.equal(cycleTab([[a, b, c], [d]], a, b, -1, entry(b)), c);
  // Only the floating member is left in the group: go on to the other groups.
  assert.equal(cycleTab([[a, b], [d]], a, b, 1, entry(b)), d);
  // Among groups: a floating lone root is skipped, a floating root with children opens a child.
  assert.equal(cycleTab([[a], [b], [c]], a, b, 1, entry(b)), c);
  assert.equal(cycleTab([[a], [b, d], [c]], a, b, 1, entry(b)), d);
  // Nothing else to switch to: stay.
  assert.equal(cycleTab([[a], [b]], a, b, 1, entry(b)), a);
  // Nothing floating: unchanged behavior.
  assert.equal(cycleTab([[a], [b], [c]], a, undefined, -1, entry()), c);
});
