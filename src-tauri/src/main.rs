#![cfg(target_os = "macos")]
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    ffi::{CStr, CString},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering}, Mutex,
        mpsc, OnceLock,
    },
};
use tauri::{Emitter, Manager};
mod control;
mod files;
mod git;
mod locales;
mod preview;
mod snippets;
mod todos;
mod tools;
mod usage;
mod window_layout;
static EXIT_APPROVED: AtomicBool = AtomicBool::new(false);
static FAVORITES_LOCK: Mutex<()> = Mutex::new(());
static PENDING_OPEN: Mutex<Vec<String>> = Mutex::new(Vec::new());
static RESOURCES: OnceLock<PathBuf> = OnceLock::new();
static APP: OnceLock<tauri::AppHandle> = OnceLock::new();
/// Launch arguments with `--add-favorite` paths made absolute (see `absolute_favorite_args`).
static STARTUP_ARGS: OnceLock<Vec<String>> = OnceLock::new();
extern "C" {
    fn hg_command(
        window: *mut std::ffi::c_void,
        label: *const libc::c_char,
        resources: *const libc::c_char,
        request: *const libc::c_char,
        emit: extern "C" fn(*const libc::c_char, *const libc::c_char),
    ) -> *mut libc::c_char;
    fn hg_shutdown();
    fn hg_window(window: *mut std::ffi::c_void, request: *const libc::c_char) -> *mut libc::c_char;
}
extern "C" fn native_event(label: *const libc::c_char, event: *const libc::c_char) {
    // Never unwind through the C ABI.
    let _ = std::panic::catch_unwind(|| unsafe {
        if label.is_null() || event.is_null() {
            return;
        }
        if let Some(app) = APP.get() {
            let label = CStr::from_ptr(label).to_string_lossy();
            if let (Some(window), Ok(value)) = (
                app.get_webview_window(&label),
                serde_json::from_slice::<Value>(CStr::from_ptr(event).to_bytes()),
            ) {
                let _ = window.emit("native-event", value);
            }
        }
    });
}
const PROMPT_RULES_TEMPLATE: &str = r#"{
  "_readme": "提示辨識規則（使用者覆蓋檔）。規則排在內建規則前面；id 與內建相同即取代；disable 可停用內建規則；idle 追加「閒置不算仍在執行」的行程（{\"name\": 行程名, \"args\": [命令列須包含的字串]}）。內建規則見專案 src/prompt-rules.json 與 docs/attention.md。",
  "version": 1,
  "agents": [],
  "footers": [],
  "idle": [],
  "disable": [],
  "rules": []
}
"#;
fn prompt_rules_file(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    Ok(data_dir(app)?.join("prompt-rules.json"))
}
/// 使用者的提示辨識規則原文；檔案不存在回傳空字串。
#[tauri::command]
fn prompt_rules_read(app: tauri::AppHandle) -> Result<String, String> {
    match std::fs::read_to_string(prompt_rules_file(&app)?) {
        Ok(text) => Ok(text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(err(e)),
    }
}
/// 以預設文字編輯器開啟規則檔；不存在時先寫入範本。
#[tauri::command]
fn prompt_rules_open(app: tauri::AppHandle) -> Result<(), String> {
    let path = prompt_rules_file(&app)?;
    if !path.exists() {
        std::fs::write(&path, PROMPT_RULES_TEMPLATE).map_err(err)?;
    }
    std::process::Command::new("open")
        .arg("-t")
        .arg(&path)
        .spawn()
        .map_err(err)?;
    Ok(())
}
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}
fn data_dir(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    let dir = std::env::var_os("HIGHOSTTY_DATA_DIR")
        .map(PathBuf::from)
        .unwrap_or(app.path().app_config_dir().map_err(err)?);
    std::fs::create_dir_all(&dir).map_err(err)?;
    Ok(dir)
}
/// 主視窗大小與位置；結束 app 時記住，下次啟動沿用。`placement` 為 "center"（預設，螢幕置中）或 "remember"（沿用上次位置）。
fn window_size_file(app: &tauri::AppHandle) -> Option<PathBuf> {
    data_dir(app).ok().map(|dir| dir.join("window-state.json"))
}
fn read_window_state(app: &tauri::AppHandle) -> Value {
    window_size_file(app)
        .and_then(|path| std::fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_else(|| json!({}))
}
fn update_window_state(app: &tauri::AppHandle, patch: Value) {
    let mut state = read_window_state(app);
    if let (Some(map), Some(patch)) = (state.as_object_mut(), patch.as_object()) {
        map.extend(patch.clone());
    }
    if let Some(path) = window_size_file(app) {
        let _ = std::fs::write(path, state.to_string());
    }
}
fn remembers_position(app: &tauri::AppHandle) -> bool {
    read_window_state(app).get("placement").and_then(Value::as_str) == Some("remember")
}
/// 主視窗的位置與大小一律用 AppKit points、整個視窗一次 setFrame，細節見 docs/window-placement.md。
fn window_native(window: &tauri::Window, request: Value) -> Option<Value> {
    let ptr = window.ns_window().ok()?;
    let request = CString::new(request.to_string()).ok()?;
    unsafe {
        let raw = hg_window(ptr, request.as_ptr());
        if raw.is_null() {
            return None;
        }
        let value = serde_json::from_slice::<Value>(CStr::from_ptr(raw).to_bytes()).ok();
        libc::free(raw.cast());
        value.filter(|v| v.get("error").is_none())
    }
}
/// 記下視窗目前所在螢幕與外框（必須在主執行緒）；全螢幕／最小化不存；縮放（雙擊標題列、拉滿螢幕）算使用者要的大小。
fn save_window_frame(window: &tauri::Window) {
    let Some(info) = window_native(window, json!({"op": "frame"})) else { return };
    if info.get("normal").and_then(Value::as_bool) != Some(true) {
        return;
    }
    let (Some(frame), Some(visible), Some(key)) = (
        info.get("frame").and_then(window_layout::Rect::from_json),
        info.get("visible").and_then(window_layout::Rect::from_json),
        info.get("screen").and_then(Value::as_str),
    ) else {
        return;
    };
    let mut state = read_window_state(window.app_handle());
    window_layout::record(&mut state, frame, key, visible);
    if let Some(path) = window_size_file(window.app_handle()) {
        let _ = std::fs::write(path, state.to_string());
    }
}
/// 啟動排版完成前的 Moved／Resized 都是中間狀態，不可存。
static LAYOUT_READY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// 縮放／移動事件連續觸發，且最大化、全螢幕的過渡中旗標尚未翻轉；等穩定後才判斷並寫入。
fn schedule_window_save(window: &tauri::Window) {
    static GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    use std::sync::atomic::Ordering;
    if !LAYOUT_READY.load(Ordering::SeqCst) {
        return;
    }
    let generation = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let window = window.clone();
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(500));
        if GENERATION.load(Ordering::SeqCst) == generation {
            let target = window.clone();
            let _ = window.run_on_main_thread(move || save_window_frame(&target));
        }
    });
}
/// 啟動時只套用一次：視窗以隱藏狀態建立，算好目標螢幕上的外框後一次設定再顯示，之後視窗大小完全由使用者決定。
fn apply_startup_layout(window: &tauri::WebviewWindow) {
    let app = window.app_handle();
    let inner = window.as_ref().window();
    let screens = window_native(&inner, json!({"op": "screens"})).map(|v| window_layout::parse_screens(&v)).unwrap_or_default();
    let state = read_window_state(app);
    if let Some(frame) = window_layout::startup_frame(&state, &screens, remembers_position(app)) {
        window_native(&inner, json!({"op": "set-frame", "x": frame.x, "y": frame.y, "w": frame.w, "h": frame.h}));
    }
    let _ = window.show();
    LAYOUT_READY.store(true, std::sync::atomic::Ordering::SeqCst);
}
#[tauri::command]
fn window_placement(app: tauri::AppHandle) -> String {
    if remembers_position(&app) { "remember" } else { "center" }.into()
}
#[tauri::command]
fn set_window_placement(app: tauri::AppHandle, mode: String) -> Result<(), String> {
    if mode != "center" && mode != "remember" {
        return Err("未知的視窗位置模式".into());
    }
    update_window_state(&app, json!({"placement": mode}));
    if let Some(window) = app.get_webview_window("main") {
        save_window_frame(&window.as_ref().window());
    }
    Ok(())
}
fn user_home() -> Result<PathBuf, String> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or("找不到家目錄".into())
}
fn expand_path(path: &str, base: Option<&str>) -> Result<PathBuf, String> {
    let p = if path == "~" {
        user_home()?
    } else if let Some(rest) = path.strip_prefix("~/") {
        user_home()?.join(rest)
    } else if path.starts_with('~') {
        return Err("請使用 ~ 或 ~/子目錄；不支援 ~其他使用者".into());
    } else {
        PathBuf::from(path)
    };
    if p.is_absolute() {
        Ok(p)
    } else {
        let base = base.map(PathBuf::from).unwrap_or(user_home()?);
        Ok(base.join(p))
    }
}
#[tauri::command]
fn home() -> Result<String, String> {
    Ok(user_home()?.to_string_lossy().into_owned())
}
#[tauri::command]
fn resolve_path(path: String, base: Option<String>) -> Result<String, String> {
    let p = std::fs::canonicalize(expand_path(&path, base.as_deref())?).map_err(err)?;
    if !p.is_dir() {
        return Err("請選擇目錄".into());
    }
    Ok(p.to_string_lossy().into_owned())
}
fn resources(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    if let Some(path) = RESOURCES.get() {
        return Ok(path.clone());
    }
    let bundle = app
        .path()
        .resource_dir()
        .unwrap_or_default()
        .join("ghostty");
    if bundle.is_dir() {
        let _ = RESOURCES.set(bundle.clone());
        return Ok(bundle);
    }
    let dev = Path::new(env!("CARGO_MANIFEST_DIR")).join("vendor/share/ghostty");
    if dev.is_dir() {
        let _ = RESOURCES.set(dev.clone());
        return Ok(dev);
    }
    Err("缺少 Ghostty resources，請先執行 npm run native:bootstrap".into())
}
async fn call_native(window: tauri::WebviewWindow, request: Value) -> Result<Value, String> {
    let resource = resources(window.app_handle())?;
    let (tx, rx) = mpsc::channel();
    let dispatch = window.clone();
    window
        .run_on_main_thread(move || {
            let result = (|| {
                let label = CString::new(dispatch.label()).map_err(err)?;
                let resource = CString::new(resource.to_string_lossy().as_bytes()).map_err(err)?;
                let req = CString::new(request.to_string()).map_err(err)?;
                let raw = unsafe {
                    hg_command(
                        dispatch.ns_window().map_err(err)?,
                        label.as_ptr(),
                        resource.as_ptr(),
                        req.as_ptr(),
                        native_event,
                    )
                };
                if raw.is_null() {
                    return Err("原生橋接未傳回結果".into());
                }
                let result = unsafe {
                    serde_json::from_slice::<Value>(CStr::from_ptr(raw).to_bytes()).map_err(err)
                };
                unsafe {
                    libc::free(raw.cast());
                }
                let value = result?;
                if let Some(error) = value.get("error").and_then(Value::as_str) {
                    return Err(error.to_owned());
                }
                Ok(value)
            })();
            let _ = tx.send(result);
        })
        .map_err(err)?;
    tauri::async_runtime::spawn_blocking(move || rx.recv().map_err(err)?)
        .await
        .map_err(err)?
}
#[tauri::command]
async fn native(window: tauri::WebviewWindow, mut request: Value) -> Result<Value, String> {
    if request.get("op").and_then(Value::as_str) == Some("open") {
        let path = request
            .get("path")
            .and_then(Value::as_str)
            .ok_or("缺少目錄")?;
        request["path"] = Value::String(resolve_path(path.into(), None)?);
        let id = uuid::Uuid::new_v4().to_string();
        request["env"] = control::surface_env(window.app_handle(), &id, request.get("env"))?;
        request["id"] = Value::String(id);
    }
    call_native(window, request).await
}
#[tauri::command]
async fn pick_directory(
    window: tauri::WebviewWindow,
    path: String,
) -> Result<Option<String>, String> {
    let resolved = expand_path(&path, None)?;
    let (tx, rx) = mpsc::channel();
    let dispatch = window.clone();
    // NSOpenPanel stays on the AppKit thread, and is a sheet attached to this window.
    window
        .run_on_main_thread(move || unsafe {
            let req = json!({"op":"pick-directory","path":resolved});
            let result = (|| {
                let label = CString::new(dispatch.label()).map_err(err)?;
                let res = CString::new(
                    resources(dispatch.app_handle())?
                        .to_string_lossy()
                        .as_bytes(),
                )
                .map_err(err)?;
                let request = CString::new(req.to_string()).map_err(err)?;
                let raw = hg_command(
                    dispatch.ns_window().map_err(err)?,
                    label.as_ptr(),
                    res.as_ptr(),
                    request.as_ptr(),
                    native_event,
                );
                if raw.is_null() {
                    return Err("資料夾挑選器未傳回結果".into());
                }
                let value =
                    serde_json::from_slice::<Value>(CStr::from_ptr(raw).to_bytes()).map_err(err);
                libc::free(raw.cast());
                let value = value?;
                Ok(value.get("path").and_then(Value::as_str).map(str::to_owned))
            })();
            let _ = tx.send(result);
        })
        .map_err(err)?;
    tauri::async_runtime::spawn_blocking(move || rx.recv().map_err(err)?)
        .await
        .map_err(err)?
}
#[derive(Serialize, Deserialize, Clone)]
struct Favorite {
    id: String,
    alias: String,
    path: String,
}
fn favorites_file(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    let dir = std::env::var_os("HIGHOSTTY_DATA_DIR")
        .map(PathBuf::from)
        .unwrap_or(app.path().app_config_dir().map_err(err)?);
    std::fs::create_dir_all(&dir).map_err(err)?;
    Ok(dir.join("favorites.json"))
}
#[tauri::command]
fn favorites(app: tauri::AppHandle) -> Result<Vec<Favorite>, String> {
    let path = favorites_file(&app)?;
    if !path.exists() {
        return Ok(Vec::new());
    }
    serde_json::from_slice(&std::fs::read(path).map_err(err)?).map_err(err)
}
#[tauri::command]
fn save_favorites(items: Vec<Favorite>, app: tauri::AppHandle) -> Result<(), String> {
    for item in &items {
        if item.alias.trim().is_empty() {
            return Err("收藏別名不可空白".into());
        }
    }
    let path = favorites_file(&app)?;
    let temp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    let content = serde_json::to_vec_pretty(&items).map_err(err)?;
    use std::io::Write;
    let mut file = std::fs::File::create(&temp).map_err(err)?;
    file.write_all(&content).map_err(err)?;
    file.sync_all().map_err(err)?;
    std::fs::rename(temp, path).map_err(err)?;
    app.emit("favorites-changed", &items).map_err(err)
}
#[tauri::command]
fn load_workspace_favorites(app: &tauri::AppHandle) -> Result<WorkspaceFavorites, String> {
    let dir = data_dir(&app)?;
    let path = dir.join("workspace-favorites-v2.json");
    if path.exists() {
        let value: Value = serde_json::from_slice(&std::fs::read(&path).map_err(err)?).map_err(err)?;
        if value.is_array() {
            let items: Vec<Value> = serde_json::from_value(value).map_err(err)?;
            return Ok(WorkspaceFavorites { revision: 0, items });
        }
        return serde_json::from_value(value).map_err(err);
    }
    let old_groups_path = dir.with_file_name("group-favorites.json");
    let items: Vec<Value> = if old_groups_path.exists() {
        serde_json::from_slice(&std::fs::read(&old_groups_path).map_err(err)?).map_err(err)?
    } else { Vec::new() };
    let legacy_path = favorites_file(&app)?;
    let legacy: Vec<Favorite> = if legacy_path.exists() {
        serde_json::from_slice(&std::fs::read(legacy_path).map_err(err)?).map_err(err)?
    } else { Vec::new() };
    let items = migrate_workspace_favorites(items, legacy);
    let document = WorkspaceFavorites { revision: 0, items };
    write_workspace_favorites(&path, &document)?;
    Ok(document)
}
fn migrate_workspace_favorites(mut groups: Vec<Value>, directories: Vec<Favorite>) -> Vec<Value> {
    for item in &mut groups {
        if item.get("kind").is_none() {
            let name = item.pointer("/group/name").cloned().unwrap_or(Value::String("群組".into()));
            item["kind"] = Value::String("group".into());
            item["name"] = name;
        }
    }
    for item in directories {
        if !groups.iter().any(|existing| existing.get("id").and_then(Value::as_str) == Some(item.id.as_str())) {
            groups.push(serde_json::json!({
                "id": item.id, "kind": "tab", "name": item.alias,
                "tab": { "paths": [item.path], "tree": { "kind": "leaf", "id": "0" }, "focused": 0 }
            }));
        }
    }
    groups
}
#[tauri::command]
fn group_favorites(app: tauri::AppHandle) -> Result<WorkspaceFavorites, String> {
    let _guard = FAVORITES_LOCK.lock().map_err(err)?;
    load_workspace_favorites(&app)
}
#[derive(Serialize, Deserialize, Clone)]
struct WorkspaceFavorites { revision: u64, items: Vec<Value> }
fn write_workspace_favorites(path: &Path, document: &WorkspaceFavorites) -> Result<(), String> {
    let temp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temp, serde_json::to_vec_pretty(document).map_err(err)?).map_err(err)?;
    std::fs::rename(temp, path).map_err(err)
}
fn next_favorites_revision(current: u64, expected: u64) -> Result<u64, String> {
    if current != expected {
        return Err("收藏已在其他視窗更新。列表已重新載入，請再套用你的修改。".into());
    }
    current.checked_add(1).ok_or_else(|| "收藏修訂號已達上限".into())
}
#[tauri::command]
fn save_group_favorites(items: Vec<Value>, expected_revision: u64, app: tauri::AppHandle) -> Result<WorkspaceFavorites, String> {
    let _guard = FAVORITES_LOCK.lock().map_err(err)?;
    let current = load_workspace_favorites(&app)?;
    let revision = next_favorites_revision(current.revision, expected_revision)?;
    let document = WorkspaceFavorites { revision, items };
    let path = data_dir(&app)?.join("workspace-favorites-v2.json");
    write_workspace_favorites(&path, &document)?;
    app.emit("group-favorites-changed", &document).map_err(err)?;
    Ok(document)
}
/// 工作階段（tmux 頁籤）快照；內容由前端決定，這裡只負責原子寫入。
#[tauri::command]
fn load_session(app: tauri::AppHandle) -> Result<Value, String> {
    let path = data_dir(&app)?.join("session.json");
    Ok(read_session(&path))
}
fn read_session(path: &Path) -> Value {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({ "tabs": [] }))
}
#[tauri::command]
fn save_session(session: Value, app: tauri::AppHandle) -> Result<(), String> {
    let path = data_dir(&app)?.join("session.json");
    let temp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    std::fs::write(&temp, serde_json::to_vec_pretty(&session).map_err(err)?).map_err(err)?;
    std::fs::rename(temp, path).map_err(err)
}
fn valid_tmux_session(name: &str) -> bool {
    name.len() == 11 && name.starts_with("hg-") && name[3..].bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
}
fn find_tmux() -> Option<PathBuf> {
    ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        .iter()
        .map(PathBuf::from)
        .find(|p| p.is_file())
}
/// 手動關閉頁籤時結束對應 session；找不到 tmux 或 session 時靜默略過。
#[tauri::command]
fn tmux_kill_session(name: String) -> Result<(), String> {
    if !valid_tmux_session(&name) {
        return Err("無效的 tmux session 名稱".into());
    }
    if let Some(tmux) = find_tmux() {
        let _ = std::process::Command::new(tmux)
            .args(["kill-session", "-t", &format!("={name}")])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
    Ok(())
}
/// 即時切換 session 的狀態列，不必重開頁籤。
#[tauri::command]
fn tmux_set_status(name: String, visible: bool) -> Result<(), String> {
    if !valid_tmux_session(&name) {
        return Err("無效的 tmux session 名稱".into());
    }
    if let Some(tmux) = find_tmux() {
        let _ = std::process::Command::new(tmux)
            .args(["set-option", "-t", &format!("={name}"), "status", if visible { "on" } else { "off" }])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
    Ok(())
}
/// 每個 tmux session 目前前景的指令名稱（pane_current_command），供待處理偵測判斷 agent；
/// tmux 頁籤裡原生終端機看到的前景行程只是 tmux client。
#[tauri::command]
fn tmux_panes() -> Result<std::collections::HashMap<String, String>, String> {
    let Some(tmux) = find_tmux() else { return Ok(Default::default()) };
    let out = std::process::Command::new(tmux)
        .args(["list-panes", "-a", "-F", "#{session_name}\t#{pane_current_command}"])
        .output()
        .map_err(err)?;
    let mut map = std::collections::HashMap::new();
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        if let Some((session, command)) = line.split_once('\t') {
            map.entry(session.to_string()).or_insert_with(|| command.to_string());
        }
    }
    Ok(map)
}
/// 每個 tmux session 目前窗格的 shell pid，供原生查前景程式（頁籤圖示）。
#[tauri::command]
async fn tmux_pane_pids() -> Result<std::collections::HashMap<String, i32>, String> {
    tauri::async_runtime::spawn_blocking(|| {
        let Some(tmux) = find_tmux() else { return Ok(Default::default()) };
        let out = std::process::Command::new(tmux)
            .args(["list-panes", "-a", "-F", "#{window_active}#{pane_active}\t#{pane_pid}\t#{session_name}"])
            .output()
            .map_err(err)?;
        Ok(active_pane_pids(&String::from_utf8_lossy(&out.stdout)))
    })
    .await
    .map_err(err)?
}
fn active_pane_pids(text: &str) -> std::collections::HashMap<String, i32> {
    text.lines()
        .filter_map(|line| {
            let (pid, session) = line.strip_prefix("11\t")?.split_once('\t')?;
            Some((session.to_string(), pid.parse().ok()?))
        })
        .collect()
}
/// tmux 的絕對路徑，供前端組成不經互動式 shell 的啟動命令。
#[tauri::command]
fn tmux_path() -> Option<String> {
    if let Some(p) = find_tmux() {
        return Some(p.to_string_lossy().into_owned());
    }
    let out = std::process::Command::new("sh").args(["-lc", "command -v tmux"]).output().ok()?;
    let path = String::from_utf8(out.stdout).ok()?.trim().to_string();
    (out.status.success() && path.starts_with('/')).then_some(path)
}
/// tmux 3.5 added the CSI-u extended key format needed by Codex TUI.
#[tauri::command]
fn tmux_supports_csi_u() -> bool {
    let Some(tmux) = tmux_path() else { return false };
    let Ok(version) = std::process::Command::new(tmux).arg("-V").output() else { return false };
    control::tmux_supports_csi_u(&String::from_utf8_lossy(&version.stdout))
}
/// 給 tmux session 的 HIGHOSTTY_* 環境變數（new-session -e）；tmux 低於 3.2 不支援 -e，回傳空表。
#[tauri::command]
fn control_env(app: tauri::AppHandle, session: String) -> Result<std::collections::HashMap<String, String>, String> {
    if !valid_tmux_session(&session) {
        return Err("無效的 tmux session 名稱".into());
    }
    let Some(tmux) = tmux_path() else { return Ok(Default::default()) };
    let version = std::process::Command::new(tmux).arg("-V").output().map_err(err)?;
    if !control::tmux_supports_env(&String::from_utf8_lossy(&version.stdout)) {
        return Ok(Default::default());
    }
    control::tmux_env(&app, &session)
}
/// 用登入 shell 查程式的絕對路徑（tmux 內不經互動式 shell，PATH 可能找不到）；查不到回 None。
#[tauri::command]
async fn program_path(name: String) -> Option<String> {
    lookup_program(&name)
}
/// 同 program_path，給 Rust 端共用（從 Finder 開 App 時 PATH 沒有 ~/.local/bin 之類的路徑）；會阻塞最多 5 秒。
fn lookup_program(name: &str) -> Option<String> {
    let valid = !name.is_empty() && !name.starts_with('-') && !name.contains('/') && name.chars().all(|c| c.is_ascii_alphanumeric() || "._+-".contains(c));
    if !valid {
        return None;
    }
    let shell = std::env::var("SHELL").ok().filter(|s| s.starts_with('/')).unwrap_or_else(|| "/bin/zsh".into());
    let lookup = if shell.ends_with("/zsh") { format!("whence -p {name}") } else { format!("command -v {name}") };
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let out = std::process::Command::new(&shell).args(["-lic", &lookup]).stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null()).output();
        let _ = tx.send(out);
    });
    let Ok(Ok(out)) = rx.recv_timeout(std::time::Duration::from_secs(5)) else { return None };
    String::from_utf8_lossy(&out.stdout).lines().map(str::trim).find(|l| l.starts_with('/') && !l.contains(char::is_whitespace)).map(String::from)
}
/// 登入 shell 的 PATH（tmux 頁籤不經使用者的 shell，要靠 new-session -e 帶進去）；查不到回 None，成功的結果快取到 App 結束。
#[tauri::command]
async fn login_path() -> Option<String> {
    static CACHE: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    if let Some(path) = CACHE.get() {
        return Some(path.clone());
    }
    let shell = std::env::var("SHELL").ok().filter(|s| s.starts_with('/')).unwrap_or_else(|| "/bin/zsh".into());
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let out = std::process::Command::new(&shell).args(["-lic", "printf '\\n__HG_PATH__%s\\n' \"$PATH\""]).stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null()).output();
        let _ = tx.send(out);
    });
    let Ok(Ok(out)) = rx.recv_timeout(std::time::Duration::from_secs(5)) else { return None };
    // rc 檔可能印出其他文字，PATH 也可能含空白（如 "Local Workspace"）：靠標記前綴取最後一行。
    let path = String::from_utf8_lossy(&out.stdout).lines().rev().find_map(|l| l.trim().strip_prefix("__HG_PATH__")).filter(|p| p.starts_with('/')).map(String::from)?;
    Some(CACHE.get_or_init(|| path).clone())
}
#[tauri::command]
fn tmux_available() -> bool {
    find_tmux().is_some() || std::process::Command::new("sh").args(["-lc", "command -v tmux"]).output().map(|o| o.status.success()).unwrap_or(false)
}
#[tauri::command]
fn new_window(app: tauri::AppHandle, path: String, quick: bool) -> Result<String, String> {
    if quick {
        if let Some(window) = app
            .webview_windows()
            .values()
            .find(|w| w.label().starts_with("quick-"))
        {
            let label = window.label().to_string();
            let win = window.clone();
            tauri::async_runtime::spawn(async move {
                let _ = call_native(win, json!({"op":"quick"})).await;
            });
            return Ok(label);
        }
    }
    let path = resolve_path(path, None)?;
    let label = format!(
        "{}-{}",
        if quick { "quick" } else { "window" },
        uuid::Uuid::new_v4()
    );
    tauri::WebviewWindowBuilder::new(&app, &label, tauri::WebviewUrl::App("index.html".into()))
        .title("HiGhostty")
        .inner_size(1280.0, 820.0)
        .min_inner_size(720.0, 480.0)
        .initialization_script(format!(
            "window.__HIGHOSTTY_INITIAL_PATH__={};",
            serde_json::to_string(&path).map_err(err)?,
        ))
        .transparent(true)
        .build()
        .map_err(err)?;
    Ok(label)
}
/// Windows that host terminals; the standalone preview windows are not among them.
fn terminal_windows(app: &tauri::AppHandle) -> std::collections::HashMap<String, tauri::WebviewWindow> {
    app.webview_windows()
        .into_iter()
        .filter(|(label, _)| !preview::is_preview_window(label))
        .collect()
}
#[tauri::command]
fn list_windows(app: tauri::AppHandle) -> Vec<String> {
    let mut labels: Vec<_> = app
        .webview_windows()
        .keys()
        .filter(|label| !preview::is_preview_window(label))
        .cloned()
        .collect();
    labels.sort();
    labels
}
#[tauri::command]
fn focus_window(app: tauri::AppHandle, label: String) -> Result<(), String> {
    let window = app.get_webview_window(&label).ok_or("找不到視窗")?;
    window.show().map_err(err)?;
    window.set_focus().map_err(err)
}
#[tauri::command]
fn quit_app(app: tauri::AppHandle) {
    EXIT_APPROVED.store(true, Ordering::SeqCst);
    app.exit(0);
}
/// Directories to open for URLs delivered by Finder/Dock; files map to their parent.
fn open_directories(urls: &[tauri::Url]) -> Vec<String> {
    urls.iter()
        .filter_map(|url| url.to_file_path().ok())
        .filter_map(|path| if path.is_dir() { Some(path) } else { path.parent().map(Path::to_path_buf) })
        .map(|path| path.to_string_lossy().into_owned())
        .collect()
}
#[tauri::command]
fn take_pending_open_paths() -> Vec<String> {
    std::mem::take(&mut *PENDING_OPEN.lock().unwrap_or_else(|e| e.into_inner()))
}
/// `--tab`/`--dir`/`--add-favorite` launch arguments, handed to the first terminal window that asks (once).
#[tauri::command]
fn take_startup_args() -> Vec<String> {
    static TAKEN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if TAKEN.swap(true, Ordering::SeqCst) {
        return Vec::new();
    }
    STARTUP_ARGS.get().cloned().unwrap_or_default()
}
/// `--add-favorite <dir>` is relative to where the command was typed, but a running
/// instance resolves it elsewhere: make it absolute here. `~` is left to `expand_path`.
fn absolute_favorite_args(args: &[String], cwd: &Path) -> Vec<String> {
    let absolute = |value: &str| {
        if value.is_empty() || value.starts_with('/') || value.starts_with('~') { value.to_string() } else { cwd.join(value).to_string_lossy().into_owned() }
    };
    let mut out = Vec::with_capacity(args.len());
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if let Some(value) = arg.strip_prefix("--add-favorite=") {
            out.push(format!("--add-favorite={}", absolute(value)));
        } else if arg == "--add-favorite" {
            out.push(arg.clone());
            if let Some(value) = iter.next() { out.push(absolute(value)); }
        } else {
            out.push(arg.clone());
        }
    }
    out
}
/// Data directory before the app (and its AppHandle) exists: what `data_dir` resolves to.
fn plain_data_dir() -> Option<PathBuf> {
    std::env::var_os("HIGHOSTTY_DATA_DIR").map(PathBuf::from).or_else(|| {
        std::env::var_os("HOME").map(|home| PathBuf::from(home).join("Library/Application Support/net.mrhihi.highostty"))
    })
}
/// `highostty --help`.
const HELP: &str = "\
用法：highostty [選項]
  --tab <收藏名稱或ID>  開啟指定收藏頁籤（可重複，也可寫成 --tab=名稱）
  --dir <目錄>          開啟指定目錄的新頁籤（可重複）
  --new                 強制開新實例（預設把 --tab/--dir/--add-favorite 轉交給執行中的 HiGhostty）
  --add-favorite <目錄> 把目錄加入收藏並開啟（可重複；相對路徑以目前目錄為準）
    --favorite-name <名稱>   套用到前一個 --add-favorite 的收藏名稱（預設為目錄名）
    --favorite-group <群組>  套用到前一個 --add-favorite 的群組（名稱或 ID，須已存在）
  --list-tabs           列出所有收藏（名稱與 ID，以 Tab 分隔）
  -h, --help            顯示這份說明

  highostty ctl <指令>  控制執行中的 HiGhostty（需在 HiGhostty 的終端機內執行）
  highostty ctl help    列出所有 ctl 指令
  highostty ctl favorite add <目錄> [--name 名稱] [--group 群組]
                        在 HiGhostty 終端機內把目錄加入收藏（需要「完整」模式，回 JSON）
";
/// `highostty --list-tabs`: one favorite per line, `name<TAB>id`, for use with `--tab`.
fn list_tabs() -> i32 {
    let Some(path) = plain_data_dir().map(|dir| dir.join("workspace-favorites-v2.json")) else { return 1 };
    let Ok(bytes) = std::fs::read(&path) else { return 0 };
    let Ok(value) = serde_json::from_slice::<Value>(&bytes) else {
        eprintln!("無法讀取 {}", path.display());
        return 1;
    };
    let items = value.get("items").unwrap_or(&value).as_array().cloned().unwrap_or_default();
    for item in items.iter().filter(|i| i.get("kind").and_then(Value::as_str) == Some("tab")) {
        let text = |key: &str| item.get(key).and_then(Value::as_str).unwrap_or("");
        println!("{}\t{}", text("name"), text("id"));
    }
    0
}
/// A launch request forwarded by a second `highostty --tab/--dir`: the focused window opens them.
fn open_in_running(app: &tauri::AppHandle, args: Vec<Value>) -> Value {
    let windows = terminal_windows(app);
    let window = windows
        .values()
        .find(|w| w.is_focused().unwrap_or(false))
        .or_else(|| windows.get("main"))
        .or_else(|| windows.values().next());
    let Some(window) = window else {
        return json!({ "ok": false, "error": { "code": "no_window", "message": "沒有終端機視窗" } });
    };
    let _ = window.show();
    let _ = window.set_focus();
    let _ = window.emit("startup-args", args);
    json!({ "ok": true })
}
fn main() {
    // `highostty ctl …` is the agent-facing CLI: talk to the running app and exit, no GUI.
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("ctl") {
        std::process::exit(control::cli(args[1..].to_vec()));
    }
    if args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return;
    }
    // `--tab`/`--dir`/`--add-favorite` go to an already running instance unless `--new` asks for a fresh one.
    let args = match std::env::current_dir() { Ok(cwd) => absolute_favorite_args(&args, &cwd), Err(_) => args };
    let _ = STARTUP_ARGS.set(args.clone());
    let wants_tabs = args.iter().any(|a| ["--tab", "--dir", "--add-favorite"].contains(&a.split('=').next().unwrap_or("")));
    if wants_tabs && !args.iter().any(|a| a == "--new") && control::forward_launch(&args) {
        return;
    }
    if args.iter().any(|a| a == "--list-tabs") {
        std::process::exit(list_tabs());
    }
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let dir = std::env::temp_dir().join("highostty-diagnostics");
        if std::fs::create_dir_all(&dir).is_ok() {
            use std::io::Write;
            if let Ok(mut file) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(dir.join("last-crash.txt"))
            {
                let _ = writeln!(file, "{info}");
            }
        }
        previous(info);
    }));
    tauri::Builder::default()
        .register_uri_scheme_protocol("hgpage", |_ctx, request| preview::serve_page(request))
        .on_window_event(|window, event| {
            if window.label() == "main" {
                if matches!(event, tauri::WindowEvent::Resized(_) | tauri::WindowEvent::Moved(_)) {
                    schedule_window_save(window);
                }
            }
        })
        .setup(|app| {
            let _ = APP.set(app.handle().clone());
            control::init(app.handle());
            if let Some(window) = app.get_webview_window("main") {
                apply_startup_layout(&window);
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            home,
            window_placement,
            set_window_placement,
            tmux_panes,
            tmux_pane_pids,
            prompt_rules_read,
            prompt_rules_open,
            resolve_path,
            files::list_files,
            files::dir_stamp,
            files::file_op,
            preview::preview_stat,
            preview::preview_read,
            preview::preview_bytes,
            preview::preview_print,
            preview::preview_open_url,
            preview::open_preview_window,
            preview::preview_window_open,
            preview::preview_dock,
            preview::preview_take_pending,
            preview::open_files_window,
            preview::close_files_window,
            preview::preview_reveal,
            locales::ui_language,
            locales::set_ui_language,
            locales::locales_list,
            locales::locale_save,
            locales::locale_delete,
            locales::locale_read_file,
            locales::locale_write_file,
            snippets::snippets,
            tools::load_launch_tools,
            tools::save_launch_tools,
            tools::open_with_app,
            git::git_status,
            git::git_worktree,
            git::git_worktrees,
            usage::usage_codex,
            usage::usage_claude,
            usage::usage_grok,
            usage::usage_agy,
            snippets::save_snippets,
            todos::todos,
            todos::save_todos,
            native,
            take_pending_open_paths,
            take_startup_args,
            pick_directory,
            favorites,
            save_favorites,
            group_favorites,
            save_group_favorites,
            load_session,
            save_session,
            tmux_kill_session,
            tmux_set_status,
            tmux_available,
            tmux_path,
            tmux_supports_csi_u,
            program_path,
            login_path,
            control_env,
            control::control_reply,
            control::control_mode,
            control::control_resolve_files,
            control::skill_status,
            control::skill_install,
            control::skill_uninstall,
            control::skill_text,
            control::set_control_mode,
            new_window,
            list_windows,
            focus_window,
            quit_app
        ])
        .build(tauri::generate_context!())
        .expect("啟動失敗")
        .run(|app, event| {
            if let tauri::RunEvent::ExitRequested { api, .. } = &event {
                if !EXIT_APPROVED.load(Ordering::SeqCst) {
                    let windows = terminal_windows(app);
                    if !windows.is_empty() {
                        api.prevent_exit();
                        let window = windows
                            .values()
                            .find(|w| w.is_focused().unwrap_or(false))
                            .or_else(|| windows.get("main"))
                            .or_else(|| windows.values().next());
                        if let Some(window) = window {
                            let _ = window.emit("native-event", json!({"type":"quit"}));
                        }
                    }
                }
            }
            if let tauri::RunEvent::Opened { urls } = &event {
                let paths = open_directories(urls);
                if !paths.is_empty() {
                    PENDING_OPEN.lock().unwrap_or_else(|e| e.into_inner()).extend(paths);
                    let windows = terminal_windows(app);
                    let window = windows
                        .values()
                        .find(|w| w.is_focused().unwrap_or(false))
                        .or_else(|| windows.get("main"))
                        .or_else(|| windows.values().next());
                    if let Some(window) = window {
                        let _ = window.show();
                        let _ = window.set_focus();
                        let _ = window.emit("open-paths", ());
                    }
                }
            }
            // Preview windows are only satellites of the terminal windows: when the
            // last terminal window is gone they go too, instead of keeping the app alive.
            if let tauri::RunEvent::WindowEvent { event: tauri::WindowEvent::Destroyed, label, .. } = &event {
                if !preview::is_preview_window(label) && terminal_windows(app).is_empty() {
                    for window in app.webview_windows().into_values() {
                        let _ = window.destroy();
                    }
                }
            }
            if let tauri::RunEvent::Exit = event {
                control::shutdown();
                unsafe {
                    hg_shutdown();
                }
            }
        });
}

#[cfg(test)]
mod tests {
    #[test]
    fn add_favorite_paths_become_absolute() {
        let args: Vec<String> = ["--add-favorite", "a", "--add-favorite=/b", "--add-favorite", "~/c", "--dir", "d", "--add-favorite=e"].map(String::from).to_vec();
        let out = super::absolute_favorite_args(&args, std::path::Path::new("/cwd"));
        assert_eq!(out, ["--add-favorite", "/cwd/a", "--add-favorite=/b", "--add-favorite", "~/c", "--dir", "d", "--add-favorite=/cwd/e"]);
    }
    use super::*;
    #[test]
    fn favorite_writes_reject_stale_revisions() {
        assert_eq!(next_favorites_revision(4, 4).unwrap(), 5);
        assert!(next_favorites_revision(5, 4).unwrap_err().contains("其他視窗更新"));
    }
    #[test]
    fn pane_pids_take_the_active_pane_of_the_active_window() {
        let pids = super::active_pane_pids("01\t10\ta\n10\t11\ta\n11\t12\ta\n11\t20\tb\nbad\n");
        assert_eq!(pids, [("a".to_string(), 12), ("b".to_string(), 20)].into());
    }
    #[test]
    fn old_favorites_migrate_once_into_tab_and_group_variants() {
        let old_group = serde_json::json!({ "id": "group-id", "group": { "id": "g", "name": "開發" }, "tabs": [], "activeIndex": 0 });
        let old_directory = Favorite { id: "directory-id".into(), alias: "專案".into(), path: "/tmp/project".into() };
        let migrated = migrate_workspace_favorites(vec![old_group], vec![old_directory.clone(), old_directory]);
        assert_eq!(migrated.len(), 2);
        assert_eq!(migrated[0]["kind"], "group");
        assert_eq!(migrated[0]["name"], "開發");
        assert_eq!(migrated[1]["kind"], "tab");
        assert_eq!(migrated[1]["tab"]["paths"][0], "/tmp/project");
    }
    #[test]
    fn session_reads_fall_back_on_missing_or_corrupt_files() {
        let dir = std::env::temp_dir().join(format!("hg-session-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.json");
        assert_eq!(read_session(&path), json!({ "tabs": [] }));
        std::fs::write(&path, "{broken").unwrap();
        assert_eq!(read_session(&path), json!({ "tabs": [] }));
        std::fs::write(&path, r#"{"tabs":[{"tmux":true}]}"#).unwrap();
        assert_eq!(read_session(&path)["tabs"][0]["tmux"], true);
        std::fs::remove_dir_all(dir).ok();
    }
    #[test]
    fn tmux_session_names_are_validated() {
        assert!(valid_tmux_session("hg-abcd1234"));
        assert!(!valid_tmux_session("hg-abcd123;"));
        assert!(!valid_tmux_session("other"));
    }
    #[test]
    fn opened_urls_map_to_directories() {
        let dir = std::env::temp_dir();
        let urls = [
            tauri::Url::from_directory_path(&dir).unwrap(),
            tauri::Url::parse("https://example.com/x").unwrap(),
        ];
        assert_eq!(open_directories(&urls), vec![dir.to_string_lossy().into_owned()]);
        let file = tauri::Url::from_file_path("/etc/hosts").unwrap();
        assert_eq!(open_directories(&[file]), vec!["/etc".to_string()]);
    }
    #[test]
    fn paths_expand_only_the_home_prefix() {
        assert_eq!(expand_path("~", None).unwrap(), user_home().unwrap());
        assert_eq!(
            expand_path("~/中文 目錄", None).unwrap(),
            user_home().unwrap().join("中文 目錄")
        );
        assert_eq!(
            expand_path("child", Some("/private/tmp")).unwrap(),
            PathBuf::from("/private/tmp/child")
        );
        assert!(expand_path("~another", None).is_err());
        assert_eq!(
            expand_path("/tmp/a~b", None).unwrap(),
            PathBuf::from("/tmp/a~b")
        );
    }
}
