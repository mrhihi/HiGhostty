// Instant tooltip for elements carrying `data-tip`. The native `title` tooltip waits about a second
// and cannot be tuned, so badges that are hovered often use this instead.
// `data-tip-side="right"` puts it beside the element instead of below it.
// Native terminals cover HTML, so the host gets the box (undefined when hidden) to cut them out.
type OnChange = (box: DOMRect | undefined) => void;
let onChange: OnChange = () => {};
let watch: ReturnType<typeof setInterval> | undefined;
let tip: HTMLElement | null = null;
let current: HTMLElement | null = null;
let pointerLeft = false;

function hide() {
  current = null;
  clearInterval(watch);
  if (!tip || tip.hidden) return;
  tip.hidden = true;
  onChange(undefined);
}

function show(target: HTMLElement) {
  const text = target.dataset.tip;
  if (!text) return hide();
  current = target;
  if (!tip) {
    tip = document.createElement("div");
    tip.id = "tooltip";
    tip.setAttribute("role", "tooltip");
    document.body.append(tip);
  }
  tip.textContent = text;
  tip.hidden = false;
  const r = target.getBoundingClientRect();
  const w = tip.offsetWidth;
  const h = tip.offsetHeight;
  const below = r.bottom + 6 + h <= window.innerHeight;
  const beside = target.dataset.tipSide === "right";
  const left = beside ? r.right + 6 : r.left;
  const top = beside ? Math.min(r.top + (r.height - h) / 2, window.innerHeight - h - 4) : below ? r.bottom + 6 : r.top - 6 - h;
  tip.style.left = `${Math.max(4, Math.min(left, window.innerWidth - w - 4))}px`;
  tip.style.top = `${Math.max(4, top)}px`;
  onChange(tip.getBoundingClientRect());
  // The element can be rebuilt or hidden without any mouse event; never leave the tooltip (and its hole) behind.
  clearInterval(watch);
  watch = setInterval(() => { if (!target.isConnected || !target.getClientRects().length) hide(); }, 200);
}

// The page gets no mouse events over a native terminal, so the host reports the pointer going there. The page
// then still thinks it is on the old element: coming back to it fires mousemove but no mouseover.
export function tooltipPointerLeft() {
  hide();
  pointerLeft = true;
}

function update(e: MouseEvent) {
  pointerLeft = false;
  const target = (e.target as Element | null)?.closest<HTMLElement>("[data-tip]") ?? null;
  if (target === current) return;
  if (target) show(target);
  else hide();
}

export function initTooltips(changed: OnChange = () => {}) {
  onChange = changed;
  document.addEventListener("mouseover", update);
  document.addEventListener("mousemove", (e) => { if (pointerLeft) update(e); });
  document.addEventListener("mousedown", hide, true);
  document.documentElement.addEventListener("mouseleave", hide);
  window.addEventListener("blur", hide);
  window.addEventListener("resize", hide);
}
