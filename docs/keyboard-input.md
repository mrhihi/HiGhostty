# 鍵盤輸入交接（修改前必讀）

鍵盤輸入全部在 `src-tauri/native/bridge.m` 的 `HGSurface`（`NSView <NSTextInputClient>`）。這段程式已經壞過兩次：一次是字元打不出來，一次是按修飾鍵讓整個 App abort。修改 `HGSurface` 的任何輸入方法、`inputTrace`、`keyEvent()`、`sendKey`，或調整 `build.rs` 的編譯旗標前，請先讀完本文件。

## 輸入流程

```
NSApp sendEvent → tao TaoWindow sendEvent:（Rust extern "C"）→ NSWindow
  ├─ performKeyEquivalent: → handleKeyEquivalent:   ⌘／⌃ 組合、Ghostty binding
  ├─ keyDown: → handleKeyDown:
  │     activeKeyTexts = []                         開始累積本次按鍵的文字
  │     inputContext handleEvent:                    交給輸入法（同 interpretKeyEvents:，另取得是否處理）
  │        ├─ insertText:  → handleInsertText:      確定的文字 → 加入 activeKeyTexts
  │        ├─ setMarkedText: → handleMarkedText:    組字中（preedit）
  │        └─ doCommandBySelector: → handleCommand: 方向鍵、Enter 等
  │     texts 有內容 → 每段文字各呼叫一次 sendKey(text)
  │                    （Tab／Backspace 例外：改用 ghostty_surface_text 只送文字）
  │     texts 為空   → sendKey(ghosttyCharacters(event))
  │                    （輸入法吃掉、沒文字、沒組字、沒交回指令時不送，見規則 6）
  ├─ keyUp:        → sendKey(RELEASE)
  └─ flagsChanged: → handleFlagsChanged:            修飾鍵按下／放開
```

另有兩個路徑會先看到按鍵：`initialize()` 裡的 `NSEvent` local monitor（app 層快捷鍵、⌘O、⌘0）與 `globalKey` event tap（全域快捷鍵）。

## 不可違反的規則

1. **輸入法給的字串一定要 `copy`。**
   - `insertText:` 收到的可能是 `NSMutableAttributedString`；`-[NSAttributedString string]` 回傳的是即時 backing store，不是副本。
   - 輸入法會在 `insertText:` 回傳後清空並重用同一個物件。只存參照的話，`handleKeyDown` 讀到時已變成 `""`。
   - 症狀：只有方向鍵、Enter、Backspace 有效，一般字元時好時壞或完全打不出來。
   - 存到 `activeKeyTexts`、property 或之後才使用的任何輸入法字串，都要先 `copy`。`setMarkedText` 用 `initWithAttributedString:` 建新物件，已是副本。

2. **不可讓 Objective-C exception 離開任何 AppKit 回呼。**
   - 事件經過 tao 以 Rust `extern "C"` 實作的 `sendEvent:`。exception 穿過這個 frame 會觸發 `panic_cannot_unwind`，App 直接 abort，沒有任何錯誤畫面。
   - 每個 responder／`NSTextInputClient` 進入點都是「外層 `@try/@catch` 呼叫 `reportInputException:`，實作放在 `handle…` 方法」。新增進入點（例如 `mouseDown:`、`scrollWheel:` 若加入會丟例外的呼叫，或新的 `NSTextInputClient` 方法）也要沿用。
   - `performKeyEquivalent:` 在 catch 時回傳 `NO`。

3. **只有 `NSEventTypeKeyDown`／`KeyUp` 可以讀 `characters`、`charactersIgnoringModifiers`、`charactersByApplyingModifiers:`。**
   - 對 `flagsChanged` 等事件讀取會丟 `NSInternalInconsistencyException`。
   - `keyEvent()` 與 `inputTrace()` 都已依事件類型判斷；新增的記錄或轉換程式碼也要先檢查 `event.type`。

4. **debug 與 release 是不同程式碼。**
   - `build.rs` 在 debug profile 定義 `HG_DEBUG_INPUT`，開啟 `inputTrace`。上次 abort 只發生在 debug（`npm run tauri -- dev`），因為只有 trace 會對修飾鍵讀 `characters`。
   - 修改 trace 程式碼時要用 debug build 實測修飾鍵。

5. **`activeKeyTexts` 累積流程不要拆掉。**
   - 一次 `interpretKeyEvents:` 可能產生多段 `insertText:`（例如中文輸入法送出整句），每段都要作為該按鍵的 text 交給 `ghostty_surface_key`，Ghostty 才能正確處理 key encoding。
   - `activeKeyTexts` 為 `nil` 時（非按鍵觸發，例如輸入法選字視窗點選），才直接呼叫 `ghostty_surface_text`。
   - 例外：Tab 與 Backspace。Ghostty 的 key encoder 對 Tab 只送 `\t`、對 Backspace 不送任何東西，附帶的文字會被丟掉（Enter、Esc 則會送出文字）。所以這兩個鍵期間輸入法有送出文字時（例如 HiIme 按 Tab 帶入 AI 建議），改用 `ghostty_surface_text` 直接送文字，不送這個鍵。

6. **輸入法吃掉的按鍵不送給終端機。**
   - 輸入法可以吃掉按鍵只改自己的狀態，例如 HiIme 用 ⌥數字選建議、Esc 取消建議浮窗。這時沒有文字、沒有組字，也不會呼叫 `doCommandBySelector:`。
   - 以前這類按鍵仍會照 `ghosttyCharacters` 送出，shell 會收到 Esc＋數字（⌥ 被當 Alt）或 Esc。
   - 判斷條件：`handleEvent:` 回傳 YES、沒有文字、沒有 `doCommandBySelector:`（`sawCommand`）、按鍵前後都沒組字、沒有 ⌘／⌃，且目前輸入來源是輸入法（不是 ABC 等鍵盤配置）。單純鍵盤配置與 ⌘／⌃ 組合維持原本流程。
   - 用輸入法時，交給 `handleEvent:` 的是原始事件（含 ⌥），不是拿掉 ⌥ 重建的 translationEvent：重建的事件不會被送進輸入法，輸入法也看不到 ⌥。
     - 輸入法沒吃、系統照預設插入 ⌥ 字元（例如 ⌥1 的「¡」，等於 `event.characters`）時，當作沒有文字，照原本送 Alt＋鍵。
     - 輸入法在 ⌥ 當 Alt 的按鍵上送出文字時，用 `ghostty_surface_text` 原樣送出，避免 Ghostty 加上 Esc 前綴。
     - 代價：用輸入法時，⌥e 這類死鍵會先變成組字，不再是 Alt＋e。單純鍵盤配置（ABC 等）不受影響。

## 選取與複製時機

- 選取（拖曳、雙擊、三擊）本身不複製。Ghostty 1.4.0 的 `copy-on-select` 在 macOS 預設是 `none`。
  - 設為 `true`／`clipboard`／`both` 時，選取後引擎會直接寫進系統剪貼簿（STANDARD），這是使用者自己選的，不攔截。
  - `primary` 與 `both` 會另外寫 SELECTION，`writeClipboard` 一律忽略。
  - `runtime.supports_selection_clipboard=true` 要保留：中鍵貼上（`middle-click-action = primary-paste`）靠它讀 SELECTION，`readClipboard` 給的是系統剪貼簿內容。
- 選取被取消時才複製：`copySelectionBeforeClear` 在左鍵按下（`handleMouseButton:`）與非 Esc、非 ⌘ 的 `handleKeyDown:` 開頭呼叫。
  - 例外：焦點換到另一個終端機（分割窗格、浮動頁籤、其他頁籤）時，若它留有舊選取，點擊或打字取消這段舊選取時不複製，之後恢復。否則在 a 按 ⌘C 後點進 b，或在 b 先打 `sudo ` 再按 ⌘V，剪貼簿會被 b 的舊選取蓋掉。不論是直接點進 b、點 b 的頁籤、⌘數字或拖浮動標題列取得焦點都一樣。
  - 拖曳選取本身就是第一次左鍵按下，所以新選取取消時照常複製。取得焦點時沒有舊選取，也不跳過（例如之後按 ⌘A 再點擊，仍會複製）。
  - 左鍵點擊一次就恢復；按鍵則要等處理完、舊選取真的不在了才恢復。⌘ 組合鍵、單獨的修飾鍵，以及沒有清除選取的按鍵（例如設定了 `selection-clear-on-typing = false`）都不會提早恢復，下一個按鍵才不會又複製同一段舊選取。
  - 焦點從 a 到 WebView（浮層、檔案面板、標題列）再回到 a，不算換終端機，照原本的習慣複製；從 a 經 WebView 到 b 才算。
  - 狀態是 `copyOnClear`（弱參照、所有視窗共用一個），點擊與打字共用，由 `copySelectionBeforeClear` 檢查，在 `becomeFirstResponder`、`handleMouseButton:` 與 `keyDown:` 更新。`layout` 的 `keepFocus` 會隱藏再還原焦點，還原後要把它設回原值。
- Esc 取消選取不複製，也不送給程式（否則 shell／TUI 會收到 Esc 進入奇怪狀態）：`handleKeyDown:` 在有選取且無修飾鍵、無組字時吃掉 Esc，用不移動的左鍵點擊清除選取（Ghostty 沒有 clear_selection action）；⌘C／⌘V 不經過上述預先複製，避免用選取蓋掉要貼上的剪貼簿。

## 事故紀錄：2026-10-13

- 症狀：`tauri dev` 下只能輸入方向鍵／Enter／Backspace；打一陣子 App 消失。
- 證據：
  - `/private/tmp/highostty-keyboard.log` 中字母出現 `insert-text-accumulated sentChars=1`，接著卻是 `interpret sentChars=0`。
  - 整份 log 沒有任何修飾鍵（keyCode 54–63）紀錄，因為 trace 在寫入前就丟出 exception。
  - `~/Library/Logs/DiagnosticReports/highostty-*.ips` 主執行緒為 `tao::…::window::send_event` → `panic_cannot_unwind` → `abort`。
- 修正：規則 1、2、3。
- 注意：`docs/verification.md` 先前已記錄「不再因 modifier event 中止」，之後仍再次發生。輸入相關修改不能只靠程式碼審閱，必須照下方清單實測。

## 除錯方法

- **按鍵 trace**：debug build 會寫入 `/private/tmp/highostty-keyboard.log`（也會出現在 Console 的 `[HiGhostty keyboard]`）。測試前先清空檔案。
  - `key-down` → `insert-text-accumulated` → `interpret` → `surface-key` 為一次正常按鍵。
  - 字母的 `interpret` 與第一個 `surface-key` 應為 `sentChars=1`；若變成 0，代表文字在累積後遺失。
  - 第二個 `surface-key`（`result=0`）通常是 keyUp。
- **閃退**：查 `~/Library/Logs/DiagnosticReports/highostty-*.ips`。頂端若有 `panic_cannot_unwind` 與 tao `send_event`，幾乎都是 Objective-C exception 漏出 AppKit 回呼（規則 2）。
- 被 `@catch` 攔下的 exception 會以 warning 事件顯示「鍵盤輸入失敗：<name> <reason>」，看到時應找出來源，不要只靠 catch 吞掉。

## 修改輸入程式碼後的驗收清單

在 debug build（`CARGO_TARGET_DIR=/private/tmp/highostty-target npm run tauri -- dev`）逐項確認：

- [ ] 英文（ABC）輸入 `echo hello`，Enter 執行正常。
- [ ] Shift 打大寫、符號；單獨按放 Shift／Ctrl／Option／Cmd 不會閃退。
- [ ] 中文輸入法（注音、拼音等）組字時顯示 preedit，選字送出後正確。
- [ ] 切換輸入法（⌃Space 或 Caps Lock）後繼續輸入正常。
- [ ] ⌃C、⌃D、⌘C／⌘V、⌘T、⌘⇧T、⌘D 正常（含焦點在分割／分組收藏終端機時 ⌘T）。
- [ ] 方向鍵、Backspace、Tab、Esc 正常。
- [ ] 用會在 Tab 送出文字的輸入法（例如 HiIme 帶入 AI 建議）：按 Tab 帶入的文字出現在 shell，且沒有觸發補全；沒有建議時 Tab 仍是補全。
- [ ] HiIme 有建議時按 ⌥2：浮窗的選取移到第 2 個建議，shell 沒有收到 Esc＋2；按 Esc 取消建議，shell 沒有收到 Esc。沒有建議時 ⌥數字、Esc 照常送給 shell。
- [ ] 用輸入法（注音、HiIme）時，F 鍵、方向鍵、Enter、⌃C、⌃D 仍正常送給 shell。
- [ ] 剪貼簿先放 AAA：選取 BBB 後剪貼簿仍是 AAA；按 Esc 清除選取後仍是 AAA；點空白處或直接打字取消選取後變 BBB。
- [ ] 兩個分割窗格 a、b：b 先選取 BBB 留著反白，在 a 選取 AAA 按 ⌘C，點進 b 按 ⌘V，貼上的是 AAA。b 是浮動頁籤時也一樣。
- [ ] 同上，但在 a 按 ⌘C 後先用別的方式讓 b 取得焦點（拖浮動標題列、點 b 的頁籤、⌘數字、⌥ 點擊浮出），再點 b 的內容按 ⌘V，貼上的仍是 AAA。拖曳或縮放浮動窗格後也一樣。
- [ ] 同上，但 b 取得焦點後不點內容，直接打 `sudo ` 再按 ⌘V：貼上的是 AAA。用注音組字、選字送出後再按 ⌘V 也一樣；先單獨按放 Shift／⌘ 再打字也一樣。
- [ ] 點進 b（或在 b 打字）之後，在 b 新選取 CCC，再點空白處或打字，剪貼簿變成 CCC。
- [ ] 同一窗格內選取後再點空白處，仍會複製選取內容；焦點從該終端機移到檔案面板、再點回來，也仍會複製。
- [ ] log 中字母 `interpret` 為 `sentChars=1`，且有修飾鍵紀錄。
- [ ] `~/Library/Logs/DiagnosticReports` 沒有新增 `highostty-*.ips`。

再用 release build（`CARGO_TARGET_DIR=/private/tmp/highostty-target npm run tauri -- build`）抽測英文、中文輸入與修飾鍵，確認行為一致。
