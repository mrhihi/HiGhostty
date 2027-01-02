// A click only fires when the element under the press is still there at the release, so the tab lists
// must not be redrawn in between. While the button is down, redraws are put off and made up for once
// on release. DOM-free; main.ts wires the events. See docs/subtabs.md.
export function createPressGate(flush: () => void) {
  let held = false, pending = false;
  return {
    press() { held = true; },
    release() {
      if (!held) return;
      held = false;
      if (!pending) return;
      pending = false;
      flush();
    },
    // True while pressed: the caller skips its redraw, and flush runs on release.
    defer(): boolean {
      if (held) pending = true;
      return held;
    },
  };
}
