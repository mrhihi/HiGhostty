// OSC 7501 (Program Status Protocol 0.4): what the programs in one terminal report about themselves. Ghostty has
// already validated each report's format and length. DOM-free so it can be tested directly; rules in docs/attention.md.
const STATES = ["idle", "working", "done", "blocked", "error"] as const;
export type ProgramState = (typeof STATES)[number];
const KINDS = ["permission", "question", "auth"] as const;
export type ProgramRecord = {
  id: string; // "" is the root record
  state: ProgramState;
  kind?: (typeof KINDS)[number];
  text: string; // msg, or title when there is no msg
  handled?: boolean; // the person has seen (done, error) or dismissed (blocked) it
  ended?: boolean; // left over from a program that is gone
};
// Least recently updated first.
export type ProgramStatus = ReadonlyMap<string, ProgramRecord>;
export const emptyStatus: ProgramStatus = new Map();
export const MAX_RECORDS = 256;

const finished = (record: ProgramRecord) => record.state === "done" || record.state === "error";
const within = (id: string, parent: string) => !parent || id === parent || id.startsWith(parent + "/");
const mapRecords = (status: ProgramStatus, change: (record: ProgramRecord) => ProgramRecord): ProgramStatus =>
  new Map([...status].map(([id, record]) => [id, change(record)]));

// Untrusted text: drop bidi overrides, invisible format characters and controls.
function decodeText(value = ""): string {
  try {
    const bytes = Uint8Array.from(atob(value), (char) => char.charCodeAt(0));
    return new TextDecoder().decode(bytes).replace(/[\p{Cf}\p{Cc}\p{Zl}\p{Zp}]/gu, "").trim();
  } catch { return ""; }
}

// One report body, or the internal signal "prompt" (the shell shows a new prompt).
export function applyStatus(status: ProgramStatus, body: string): ProgramStatus {
  if (body === "prompt") return endProgram(status);
  const fields = new Map<string, string>();
  for (const pair of body.split(":")) {
    const at = pair.indexOf("=");
    const value = pair.slice(at + 1).trim();
    // Like the engine and bridge.m: a pair with an illegal value is skipped, so an earlier legal one stands. An empty value is legal.
    if (at > 0 && /^[A-Za-z0-9_.+,/=-]*$/.test(value)) fields.set(pair.slice(0, at).trim(), value);
  }
  const id = fields.get("id") ?? "";
  if (fields.get("state") === "clear") return new Map([...status].filter(([key]) => !within(key, id)));
  const state = STATES.find((value) => value === fields.get("state"));
  if (!state) return status;
  const kind = state === "blocked" ? KINDS.find((value) => value === fields.get("kind")) : undefined;
  const record: ProgramRecord = { id, state, kind, text: decodeText(fields.get("msg")) || decodeText(fields.get("title")) };
  const old = status.get(id);
  // The same question reported again is not a new one; a repeated done or error is.
  if (state === "blocked" && old?.state === state && old.kind === kind && old.text === record.text) record.handled = old.handled;
  // Working or idle again: earlier results at or below this record are no longer news.
  const next = new Map(state === "working" || state === "idle" ? mapRecords(status, (item) => (finished(item) && within(item.id, id) ? { ...item, handled: true } : item)) : status);
  next.delete(id);
  next.set(id, record);
  if (next.size > MAX_RECORDS) next.delete(next.keys().next().value!);
  return next;
}
// The program is gone (new shell prompt or process exit): only its results stay.
export function endProgram(status: ProgramStatus): ProgramStatus {
  return new Map([...status].filter(([, record]) => finished(record)).map(([id, record]) => [id, { ...record, ended: true }]));
}

// The combined state while a program is reporting; undefined means "read the screen instead".
// tmux does not pass on the shell prompt after a done or error, so in a tmux tab those never count as live.
export function liveState(status: ProgramStatus | undefined, tmux = false): ProgramState | undefined {
  const records = [...(status?.values() ?? [])].filter((record) => !record.ended && !(tmux && finished(record)));
  return (["blocked", "working", "error", "done", "idle"] as const).find((state) => records.some((record) => record.state === state));
}
// The record the person should be told about now.
export function statusNotice(status: ProgramStatus): ProgramRecord | undefined {
  const records = [...status.values()].reverse();
  const first = (state: ProgramState) => records.find((record) => record.state === state && !record.handled);
  if (records.some((record) => record.state === "blocked")) return first("blocked");
  if (records.some((record) => record.state === "working")) return undefined;
  return first("error") ?? first("done");
}
// The person looked at the terminal: results are seen, but a question still open stays open.
export const seeStatus = (status: ProgramStatus): ProgramStatus => mapRecords(status, (record) => (finished(record) ? { ...record, handled: true } : record));
// The person dismissed the notice being shown.
export function dismissStatus(status: ProgramStatus): ProgramStatus {
  const shown = statusNotice(status);
  return mapRecords(status, (record) => (record === shown ? { ...record, handled: true } : record));
}
// "Clear all": every open question and result, not only the one being shown.
export const dismissAll = (status: ProgramStatus): ProgramStatus => mapRecords(status, (record) => ({ ...record, handled: true }));
// Locale key of a notice's title.
export function noticeKey({ state, kind }: ProgramRecord): string {
  if (state === "done") return "app.statusDone";
  if (state === "error") return "app.statusError";
  return kind === "permission" ? "app.statusPermission" : kind === "question" ? "app.statusQuestion" : kind === "auth" ? "app.statusAuth" : "app.statusBlocked";
}
