// Entry of the popped-out files panel (files.html): the same panel as beside a terminal,
// in its own window. Anything that needs a terminal is sent to the window it came from;
// the panel state is sent back so the tab keeps (and saves) it.
import "./style.css";
import { invoke } from "@tauri-apps/api/core";
import { emitTo, listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { initFilesPanel } from "./files-panel";
import { loadLaunchTools } from "./launch-settings";
import type { FilesState } from "./files";
import { icons } from "./icons";
import { applyI18n, initI18n } from "./i18n-runtime";
import { initPreviewPanel } from "./preview-panel";
import { addPreviewFile, previewFromGroups, previewGroups, type PreviewGroups, type PreviewState } from "./preview";

type Init = { tab: string; origin: string; cwd?: string; home: string; files: FilesState; preview?: PreviewGroups | null };
declare global { interface Window { __HIGHOSTTY_FILES__?: Init } }
export const FILES_WINDOW_SIZE_KEY = "files-window-size";

async function main() {
  const init = window.__HIGHOSTTY_FILES__;
  if (!init) return;
  const notice = document.getElementById("notice")!;
  const notify = (error: unknown) => {
    notice.textContent = String(error);
    notice.classList.add("show");
    setTimeout(() => notice.classList.remove("show"), 7000);
  };
  let cwd = init.cwd;
  // Menus read the launch presets synchronously; reload on focus in case settings changed them.
  await loadLaunchTools();
  window.addEventListener("focus", () => { loadLaunchTools().catch(() => {}); });
  const tab: { files: FilesState; preview?: PreviewState } = {
    files: { ...init.files, open: true, detached: undefined },
    preview: previewFromGroups(init.preview),
  };
  const send = (event: string, payload: Record<string, unknown> = {}) => emitTo(init.origin, event, { tab: init.tab, ...payload }).catch(notify);
  // Coalesce the stream of tab edits (dragging a split fires on every move) into one snapshot.
  let gen = 0;
  let reportTimer: ReturnType<typeof setTimeout> | undefined;
  const reportPreview = () => {
    clearTimeout(reportTimer);
    reportTimer = setTimeout(() => { send("files-preview", { gen: ++gen, preview: previewGroups(tab.preview) ?? { items: [], active: 0 } }); }, 40);
  };
  const dock = async (close: boolean) => {
    clearTimeout(reportTimer);
    await send("files-dock", { files: tab.files, close, preview: previewGroups(tab.preview) ?? { items: [], active: 0 } });
    await invoke("close_files_window", { tab: init.tab }).catch(notify);
  };
  let syncPreview = () => {};
  const showPreviewLocal = (path: string) => {
    tab.preview = addPreviewFile(tab.preview, path);
    syncPreview();
    reportPreview();
  };
  const panel = initFilesPanel({
    native: (request) => invoke("native", { request }),
    activeTab: () => tab,
    cwd: () => cwd,
    home: () => init.home,
    displayPath: (path) => init.home && (path === init.home || path.startsWith(init.home + "/")) ? "~" + path.slice(init.home.length) : path,
    openTerminal: async (path) => { await send("files-request", { op: "open-terminal", path }); },
    launch: async (path, command) => { await send("files-request", { op: "launch", path, command }); },
    editInTerminal: async (directory, command) => { await send("files-request", { op: "edit", directory, command }); },
    // Explicit open goes back to the terminal window, which sends it here or to the preview window.
    previewFile: (path) => { send("files-request", { op: "preview", path }); },
    followPreview: showPreviewLocal,
    hasPreview: () => !!tab.preview,
    insertIntoTerminal: async (text) => { await send("files-request", { op: "insert", text }); },
    focusTerminal: () => {},
    layoutChanged: () => syncPreview(),
    visibilityChanged: (changed) => { send("files-state", { files: changed.files }); },
    notify,
    standalone: true,
    popOut: () => { dock(false); },
    closeWindow: () => { dock(true); },
    icons,
  });
  const previewPanel = initPreviewPanel({
    activeTab: () => tab,
    close: () => { tab.preview = undefined; syncPreview(); reportPreview(); },
    reveal: (path) => { invoke("native", { request: { op: "files-reveal", paths: [path] } }).catch(notify); },
    changed: () => reportPreview(),
    notify,
  });
  syncPreview = () => previewPanel.sync(panel.refreshPreview());
  await listen<{ path?: string }>("files-preview-open", ({ payload }) => { if (payload.path) showPreviewLocal(payload.path); });
  await listen("files-preview-close", () => { tab.preview = undefined; syncPreview(); reportPreview(); });
  await listen<{ cwd: string }>("files-cwd", ({ payload }) => { cwd = payload.cwd; panel.cwdChanged(payload.cwd).catch(notify); });
  await listen<{ type: string; key?: string; shift?: boolean }>("native-event", ({ payload }) => panel.handleEvent(payload));
  // Drops from Finder etc.: move or copy into the folder under the pointer, like in the tab panel.
  await getCurrentWindow().onDragDropEvent(async ({ payload }) => {
    const dpr = window.devicePixelRatio || 1;
    const destination = "position" in payload ? panel.dropTarget(document.elementFromPoint(payload.position.x / dpr, payload.position.y / dpr)) : undefined;
    panel.highlightDrop(payload.type === "drop" || payload.type === "leave" ? undefined : destination);
    if (payload.type === "drop" && destination) await panel.drop(payload.paths, destination).catch(notify);
  });
  // The close button returns the panel to a closed tab panel rather than leaving it popped out.
  await getCurrentWindow().onCloseRequested((event) => { event.preventDefault(); dock(true); });
  // Remember the window size for the next pop-out.
  let timer: ReturnType<typeof setTimeout> | undefined;
  window.addEventListener("resize", () => {
    clearTimeout(timer);
    timer = setTimeout(() => { try { localStorage.setItem(FILES_WINDOW_SIZE_KEY, JSON.stringify({ width: window.innerWidth, height: window.innerHeight })); } catch {} }, 300);
  });
  panel.sync();
  syncPreview();
  applyI18n(document.body);
}
initI18n({ native: false }).catch(() => {}).then(() => main().catch((error) => document.body.append(String(error))));
