import test from "node:test";
import assert from "node:assert/strict";
import { createPressGate } from "../src/press-gate.ts";

const setup = () => { const log = []; const gate = createPressGate(() => log.push(gate.defer())); return { gate, log }; };

test("redraws go through while nothing is pressed", () => {
  const { gate, log } = setup();
  assert.equal(gate.defer(), false);
  gate.release();
  assert.deepEqual(log, []);
});

test("redraws during a press are made up for once, after the gate is open again", () => {
  const { gate, log } = setup();
  gate.press();
  assert.equal(gate.defer(), true);
  assert.equal(gate.defer(), true);
  assert.deepEqual(log, []);
  gate.release();
  // The flush itself must not be deferred.
  assert.deepEqual(log, [false]);
  gate.release();
  assert.equal(log.length, 1);
});

test("a press without redraws flushes nothing, and the next press starts clean", () => {
  const { gate, log } = setup();
  gate.press(); gate.release();
  assert.deepEqual(log, []);
  gate.press(); gate.defer(); gate.release();
  gate.press(); gate.release();
  assert.equal(log.length, 1);
});
