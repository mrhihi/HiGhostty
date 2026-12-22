// DOM of the sub-tab bar (#subtabs): the active group's root tab and its child tabs in a row
// above or below #terminals. It sits outside #terminals, so the native terminals never cover it
// and no overlay-cutout is needed. Rules are in subtabs.ts; main.ts fills in each tab's
// indicators and handles the actions. See docs/subtabs.md.
import { t } from "./i18n";
import { icons } from "./icons";

export type SubtabHost<T> = {
  // Fills the tab: label text and tooltip, group color, status/alert indicators (label included).
  decorate(element: HTMLElement, tab: T, label: HTMLButtonElement): void;
  activate(tab: T, event: MouseEvent): void;
  close(tab: T): void;
  rename(tab: T, label: HTMLButtonElement): void;
  menu(tab: T, event: MouseEvent, label: HTMLButtonElement): void;
  add(): void;
};

// Shown only for a group of two or more; otherwise the bar is hidden and empty.
export function renderSubtabBar<T extends { id: string }>(bar: HTMLElement, members: T[], active: T | undefined, host: SubtabHost<T>) {
  bar.hidden = members.length < 2;
  if (bar.hidden) { bar.replaceChildren(); return; }
  const items = members.map((tab) => {
    const element = document.createElement("div");
    element.className = "subtab" + (tab === active ? " active" : "");
    element.setAttribute("role", "tab");
    element.setAttribute("aria-selected", String(tab === active));
    element.dataset.tabId = tab.id;
    const label = document.createElement("button");
    label.className = "row-label subtab-label";
    label.ondblclick = () => host.rename(tab, label);
    host.decorate(element, tab, label);
    const close = document.createElement("button");
    close.className = "icon-btn subtab-close";
    close.innerHTML = icons.close;
    close.title = t("app.closeTab");
    close.setAttribute("aria-label", t("app.closeTab"));
    close.onclick = () => host.close(tab);
    element.append(close);
    element.onclick = (event) => { if (!(event.target instanceof Element && event.target.closest(".subtab-close, input"))) host.activate(tab, event); };
    // Middle click closes; pointerdown like the preview tabs (preview-tabs-view.ts).
    element.onpointerdown = (event) => { if (event.button === 1) { event.preventDefault(); host.close(tab); } };
    element.oncontextmenu = (event) => { event.preventDefault(); host.menu(tab, event, label); };
    return element;
  });
  const add = document.createElement("button");
  add.className = "icon-btn subtab-add";
  add.innerHTML = icons.plus;
  add.title = t("app.subtabAdd");
  add.setAttribute("aria-label", t("app.subtabAdd"));
  add.onclick = () => host.add();
  bar.replaceChildren(...items, add);
}
