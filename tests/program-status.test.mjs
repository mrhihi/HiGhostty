import test from "node:test";
import assert from "node:assert/strict";
import { applyStatus, dismissAll, dismissStatus, emptyStatus, endProgram, liveState, MAX_RECORDS, noticeKey, seeStatus, statusNotice } from "../src/program-status.ts";

const b64 = (text) => Buffer.from(text, "utf8").toString("base64");
const from = (status, ...bodies) => bodies.reduce((all, body) => applyStatus(all, body), status);
const run = (...bodies) => from(emptyStatus, ...bodies);

test("parses a report: trimming, repeated and unknown keys, base64 without padding", () => {
  const record = run(` state = working : state=blocked:nope=1:junk: kind =permission:app=claude-code:msg=${b64("要執行 npm test 嗎？").replace(/=+$/, "")}`).get("");
  assert.deepEqual(record, { id: "", state: "blocked", kind: "permission", text: "要執行 npm test 嗎？" });
});

test("unknown state is ignored whole; unknown kind and kind outside blocked are dropped", () => {
  const before = run("state=working");
  assert.equal(applyStatus(before, "state=paused"), before);
  assert.equal(applyStatus(before, "kind=permission"), before);
  assert.equal(run("state=blocked:kind=other").get("").kind, undefined);
  assert.equal(run("state=done:kind=auth").get("").kind, undefined);
});

test("text: bidi, invisible and control characters go, title stands in for msg, bad base64 is empty", () => {
  assert.equal(run(`state=done:msg=${b64("a\u202Eb\u200Bc\u2066d\uFEFF\u001b")}`).get("").text, "abcd");
  assert.equal(run(`state=done:title=${b64("build")}`).get("").text, "build");
  assert.equal(run(`state=done:title=${b64("build")}:msg=${b64("ok")}`).get("").text, "ok");
  assert.equal(run("state=done:msg=%%%").get("").text, "");
});

test("a pair with an illegal value is skipped, keeping the earlier legal one", () => {
  assert.equal(run("state=working:state=w%x").get("").state, "working");
  assert.equal(run("state=working", "state=done:id=a", "state=clear:state=w%x").size, 0);
  assert.equal(run("state=blocked:kind=permission:kind=a%b").get("").kind, "permission");
  // An empty value is legal and replaces the earlier one.
  assert.equal(run(`state=done:msg=${b64("A")}:msg=`).get("").text, "");
  assert.equal(run("state=blocked:kind=auth:kind=").get("").kind, undefined);
});

test("a report replaces the whole record with the same id", () => {
  const status = run(`state=blocked:kind=auth:msg=${b64("login")}`, "state=blocked");
  assert.deepEqual([status.size, status.get("").kind, status.get("").text], [1, undefined, ""]);
});

test("clear removes a record and its children, or everything without an id", () => {
  const all = ["state=idle", "state=working:id=a", "state=working:id=a/b", "state=working:id=ab"];
  assert.deepEqual([...run(...all, "state=clear:id=a").keys()], ["", "ab"]);
  const none = run(...all, "state=clear");
  assert.equal(none.size, 0);
  assert.equal(liveState(none), undefined);
});

test("combined state: blocked > working > error > done > idle", () => {
  const order = ["idle", "done", "error", "working", "blocked"];
  let status = emptyStatus;
  for (const state of order) {
    status = applyStatus(status, `state=${state}:id=${state}`);
    assert.equal(liveState(status), state);
  }
});

test("prompt or exit keeps only results, and those do not keep the terminal live", () => {
  const status = run("state=working", "state=blocked:id=a", "state=idle:id=b", "state=done:id=c", "state=error:id=d", "prompt");
  assert.deepEqual([...status.keys()], ["c", "d"]);
  assert.equal(liveState(status), undefined);
  assert.equal(statusNotice(status).id, "d");
  assert.deepEqual(endProgram(status), status);
  // The next program reports under its own id and clears it: the leftovers still do not count.
  const next = from(status, "state=working:id=x");
  assert.equal(liveState(next), "working");
  assert.equal(liveState(from(next, "state=clear:id=x")), undefined);
});

test("in a tmux tab results are shown but not live", () => {
  for (const state of ["done", "error"]) {
    const status = run("state=working", `state=${state}`);
    assert.equal(liveState(status, true), undefined);
    assert.equal(liveState(status), state);
    assert.equal(statusNotice(status).state, state);
  }
  for (const state of ["blocked", "working", "idle"]) assert.equal(liveState(run(`state=${state}`), true), state);
});

test("the least recently updated record is evicted", () => {
  let status = emptyStatus;
  for (let i = 0; i < MAX_RECORDS; i++) status = applyStatus(status, `state=working:id=${i}`);
  status = from(status, "state=idle:id=0", "state=working:id=new");
  assert.equal(status.size, MAX_RECORDS);
  assert.ok(status.has("0") && status.has("new") && !status.has("1"));
});

test("a result is shown until seen, and again when reported again", () => {
  const done = run("state=working", "state=done");
  assert.equal(statusNotice(done).state, "done");
  const seen = seeStatus(done);
  assert.equal(statusNotice(seen), undefined);
  assert.equal(liveState(seen), "done");
  assert.equal(statusNotice(applyStatus(seen, "prompt")), undefined);
  assert.equal(statusNotice(applyStatus(seen, "state=done")).state, "done");
  assert.equal(statusNotice(applyStatus(done, "state=working")), undefined);
  assert.equal(statusNotice(applyStatus(done, "state=idle")), undefined);
});

test("blocked survives being seen; once dismissed only a different question returns", () => {
  const ask = `state=blocked:kind=permission:msg=${b64("rm?")}`;
  const blocked = seeStatus(run(ask));
  assert.equal(statusNotice(blocked).text, "rm?");
  const dismissed = dismissStatus(blocked);
  assert.equal(statusNotice(dismissed), undefined);
  assert.equal(liveState(dismissed), "blocked");
  assert.equal(statusNotice(applyStatus(dismissed, ask)), undefined);
  assert.ok(statusNotice(applyStatus(dismissed, "state=blocked:kind=permission")));
  assert.ok(statusNotice(from(dismissed, "state=working", ask)));
});

test("several records: dismissing one question leaves the other, children do not hide results", () => {
  const two = dismissStatus(run("state=blocked:id=a", "state=blocked:id=b"));
  assert.equal(statusNotice(two).id, "a");
  // Finished while a child still works: told once the child is gone.
  const waiting = run("state=working:id=a", "state=done");
  assert.equal(statusNotice(waiting), undefined);
  assert.equal(statusNotice(applyStatus(waiting, "state=clear:id=a")).state, "done");
  // An error already seen does not hide a new result.
  assert.equal(statusNotice(applyStatus(seeStatus(run("state=error:id=a")), "state=done")).state, "done");
  // The main program going idle is not news about its finished children.
  assert.equal(statusNotice(run("state=working", "state=done:id=a", "state=idle")), undefined);
});

test("clear all dismisses every open question and result, not later ones", () => {
  const cleared = dismissAll(run("state=done:id=c", "state=blocked:id=a", "state=blocked:id=b"));
  assert.equal(statusNotice(cleared), undefined);
  assert.equal(liveState(cleared), "blocked");
  assert.equal(statusNotice(from(cleared, "state=blocked:id=a", "state=clear:id=b")), undefined);
  assert.equal(statusNotice(from(cleared, "state=clear:id=a", "state=clear:id=b")), undefined);
  assert.equal(statusNotice(applyStatus(cleared, "state=blocked:id=b:kind=auth")).id, "b");
  assert.equal(statusNotice(applyStatus(cleared, "state=blocked:id=new")).id, "new");
});

test("notice titles", () => {
  const key = (body) => noticeKey(run(body).get(""));
  assert.deepEqual(["permission", "question", "auth", "other"].map((kind) => key(`state=blocked:kind=${kind}`)), ["app.statusPermission", "app.statusQuestion", "app.statusAuth", "app.statusBlocked"]);
  assert.deepEqual([key("state=done"), key("state=error")], ["app.statusDone", "app.statusError"]);
});
