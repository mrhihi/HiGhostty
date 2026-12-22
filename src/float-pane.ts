// DOM of the floating tab's frame (#float-pane): title bar, dock button and resize edges around
// .float-body, where the native terminals go. It sits in #workspace, over #terminals. The rules are
// in float.ts; main.ts lays out the terminals and sends the frame to the native side. See docs/float-pane.md.
import { clampFloat, defaultFloat, FLOAT_EDGES, moveFloat, parseFloatRect, resizeFloat, type FloatEdge, type FloatRect } from "./float";
import { icons } from "./icons";

const STORAGE_KEY = "float-rect";

export type FloatPaneHost = {
  // The area the pane has to stay in.
  terminals: HTMLElement;
  dock(): void;
  // The title bar or an edge was released: the keyboard goes back to the floating tab.
  focus(): void;
  layoutChanged(): void;
};

export function initFloatPane(host: FloatPaneHost) {
  const element = document.createElement("section");
  element.id = "float-pane";
  element.hidden = true;
  element.setAttribute("data-i18n-aria-label", "app.floatPane");
  element.innerHTML = `<div class="float-title"><span class="float-name"></span><button class="icon-btn float-dock" data-i18n-title="app.floatDock" data-i18n-aria-label="app.floatDock">${icons.dock}</button></div><div class="float-body"></div>${FLOAT_EDGES.map((edge) => `<div class="float-edge" data-edge="${edge}"></div>`).join("")}`;
  const title = element.querySelector<HTMLElement>(".float-title")!;
  const name = element.querySelector<HTMLElement>(".float-name")!;
  const body = element.querySelector<HTMLElement>(".float-body")!;

  // Where the user left the pane. A smaller workspace only clamps what is shown, never this.
  let remembered: FloatRect | undefined;
  try { remembered = parseFloatRect(localStorage.getItem(STORAGE_KEY)); } catch {}
  const area = () => host.terminals.getBoundingClientRect();
  const shownRect = () => (remembered ? clampFloat(remembered, area()) : defaultFloat(area()));

  // Dragging only changes `remembered`; the element moves in place(), in the same frame as the native layout.
  function wireDrag(handle: HTMLElement, next: (start: FloatRect, dx: number, dy: number) => FloatRect) {
    handle.addEventListener("pointerdown", (down) => {
      if (down.button !== 0 || (down.target instanceof Element && down.target.closest("button"))) return;
      const start = shownRect();
      let moved = false;
      handle.setPointerCapture(down.pointerId);
      const move = (event: PointerEvent) => {
        const dx = event.clientX - down.clientX, dy = event.clientY - down.clientY;
        if (!moved && !dx && !dy) return;
        moved = true;
        remembered = next(start, dx, dy);
        host.layoutChanged();
      };
      const end = () => {
        handle.removeEventListener("pointermove", move);
        handle.removeEventListener("pointerup", end);
        handle.removeEventListener("pointercancel", end);
        if (moved) try { localStorage.setItem(STORAGE_KEY, JSON.stringify(remembered)); } catch {}
        host.focus();
      };
      handle.addEventListener("pointermove", move);
      handle.addEventListener("pointerup", end);
      handle.addEventListener("pointercancel", end);
    });
  }
  wireDrag(title, (start, dx, dy) => moveFloat(start, dx, dy, area()));
  for (const handle of element.querySelectorAll<HTMLElement>(".float-edge"))
    wireDrag(handle, (start, dx, dy) => resizeFloat(start, handle.dataset.edge as FloatEdge, dx, dy, area()));
  element.querySelector<HTMLElement>(".float-dock")!.onclick = () => host.dock();

  return {
    element,
    body,
    setTitle(text: string) { name.textContent = name.title = text; },
    setFocused(focused: boolean) { element.classList.toggle("focused", focused); },
    // Shows, hides and positions the pane; returns its outer frame in viewport coordinates while shown.
    place(shown: boolean): FloatRect | undefined {
      element.hidden = !shown;
      if (!shown) return undefined;
      const rect = shownRect(), terminals = area(), parent = element.parentElement!.getBoundingClientRect();
      element.style.cssText = `left:${terminals.x - parent.x + rect.x}px;top:${terminals.y - parent.y + rect.y}px;width:${rect.width}px;height:${rect.height}px`;
      return { ...rect, x: terminals.x + rect.x, y: terminals.y + rect.y };
    },
  };
}
