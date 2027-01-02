# 待處理提示（響鈴／agent 等待輸入）

背景頁籤的終端機需要你時，頁籤列會標色並顯示類型（例如「等待核准」），標題列鈴鐺顯示數字，「待處理」面板可不切頁籤直接看問題、選項與當時的畫面。

支援 OSC 7501 的 agent 會自己回報狀態，HiGhostty 以回報為準；沒有回報的才讀畫面判斷。兩種都不需要在 agent 裝 hook 或外掛。

## 偵測分層（`src/attention.ts`，越上層越明確）
1. **status**：程式用 OSC 7501 回報的狀態（見下一節）。有回報時，下面兩層的畫面提示與標題 spinner 都停用，響鈴與通知照舊。
2. **prompt**：`scan` op 讀 VIEWPORT 文字並判斷子行程是否為 agent；`recognizePrompt` 依規則辨識畫面上的提示（類型、問題、選項、目前選取項）。
   - 追蹤的是「提示本身」的指紋，不是整個畫面：提示不變、畫面其他地方（spinner、時鐘）在動，不會重置計時。
   - 畫面曾變動過、提示穩定 `QUIET_MS`（1.4 秒，約連續兩次掃描）才提示。一打開就停在提示的畫面要等它變動過才算。
   - 同一個提示不會重複提示；按「忽略」後，同一個提示不再出現，提示變了才會再提示。
3. **signal**：`bridge.m` 的 `RING_BELL`、`DESKTOP_NOTIFICATION` 會 emit `bell`／`notify`；標題 spinner（點字元）消失視為 agent 停下。
   - 之後若辨識出具體提示，`prompt` 會取代 `signal`。
   - `bridge.m` 對每個終端機節流：標題與目錄每 50ms 最多送一次最新值（`emitLatest`，最後一個一定會送，其他事件送出前會先送掉暫存的），響鈴每 200ms 最多一次。不可改回逐一送：程式全速改標題時 WebView 會吃掉數 GB 記憶體並停止回應。spinner 在 50ms 內消失又出現不算停下。引擎的 `wakeup` 也要合併（`tickScheduled`），否則 main queue 會堆滿 block，主執行緒輪不到做別的事。

**畫面快照**：每次提示產生時，前端用 `scan` 擷取該終端機 VIEWPORT 末 15 行存進 alert（`screen`），「待處理」卡片顯示「問題＋選項＋當時的畫面」；之後畫面變動也不會被覆蓋。

正在看的頁籤（使用中或浮動，且本視窗是使用中的視窗）不產生提示；切到頁籤或視窗取得焦點會清除。視窗焦點看 `main.ts` 的 `windowFocused`（Tauri 視窗事件），不可改用 `document.hasFocus()`：焦點在原生終端機時它是 false。正在看的頁籤仍會掃描，離開時沒回答的詢問才會提示。

**agent 自己發的提示**：`highostty ctl alert raise`（`docs/agent-control.md`）產生來源 `agent` 的 alert，優先度最高（`signal` < `prompt` < `status` < `agent`）。畫面偵測不會覆蓋或清除它（`clearSource` 只清自己的來源）；「忽略」agent 提示不會寫入 `dismissed`（那是畫面偵測的去重記錄）。

## 程式回報的狀態（OSC 7501，`src/program-status.ts`）
依[規格 0.4](https://www.superlogical.com/rex/docs/build/program-status)。Ghostty 回覆支援查詢並驗證格式，原生送 `program-status` 事件（`bodies` 依序套用；`prompt` 是內部訊號，代表 shell 出現新提示符號）。

| 回報 | 頁籤／待處理 | `ctl agent` 狀態（畫面有高信心詢問時一律 `blocked`） |
|---|---|---|
| `working` | 背景頁籤呼吸，清掉先前的狀態提示 | `working` |
| `blocked` | 依 `kind` 顯示「等待核准／等待回答／等待登入」，沒有 `kind` 為「等待處理」 | `blocked` |
| `done`、`error` | 「已完成」、「發生錯誤」 | `idle` |
| `idle` | 清掉狀態提示，不另外提示 | `idle` |

- **live**（`liveState` 有值）：收到回報後開始；遇到 `prompt`、清除後沒有紀錄、程序結束就停止，回到畫面辨識。停止後留下的 `done`／`error` 標成 `ended`，不算 live，但提示留到使用者看過；這段期間若畫面辨識出新的詢問，先顯示詢問。tmux 頁籤的 `done`／`error` 一收到就不算 live（原因見 `docs/tmux.md`）。取值一律經 `main.ts` 的 `reportedState`。
- **多筆紀錄**：每個 `id` 一筆，整筆取代；彙總順序 blocked > working > error > done > idle。還有紀錄在執行時不提示「已完成」，等它結束才提示。某筆回報 `working`／`idle` 時，它與子層先前的結果不再提示。
- **原生端合併**（`bridge.m` 的 `queueStatus`）：每個終端機每 50ms 最多送一次，每個 `id` 只留最新一筆（`clear` 與 `prompt` 另外各留一筆，子層才清得掉），合計上限 256 筆，前端依序套用。不可改成逐筆送，洪水時 WebView 會失去回應。中間的 `working` 可能因此被合併掉，所以前端要把重複的 `done` 當成新結果。
- **看過與忽略**：看過頁籤後 `done`／`error` 不再提示；`blocked` 是持續狀態，離開時仍在就再提示。忽略後，同一筆（`id`＋`kind`＋`msg`）不再提示，中間回報過別的狀態就算新的詢問。「全部清除」會忽略有提示的終端機目前所有紀錄，單張卡片的「忽略」只忽略那一筆。
- **提示由狀態推導**：`syncStatus`（`main.ts`）讓 alert 與 `statusNotice` 一致，事件與每次掃描都呼叫；內容沒變就不動。不可改用 `raise` 合併，否則會留住舊的選項按鈕並累加次數。
- **畫面只補兩件事**：`blocked` 時補上選單選項（選單變了跟著換）；回報不是 `blocked` 但畫面有高信心詢問時，`agentState` 仍回 `blocked`，避免把字打進詢問裡（例如 tmux 丟掉子 agent 的 `blocked`）；待處理提示與呼吸仍依回報。
- 提示不看行程名，所以一般程式回報也會提示；`ctl agent list` 仍只列偵測到的 agent。
- 提示文字用 `msg`，沒有就用 `title`。它是不可信文字：已移除雙向與隱形格式字元，只能用 `textContent` 顯示。

已知限制：
- 沒有 shell integration 就收不到提示符號。agent 異常結束又沒送 `clear` 時，狀態會停在最後一次，直到下次回報或關閉。
- Claude Code 收到支援回覆後，標題不再有狀態符號，所以「停下」偵測對它無效，只能靠回報。
- tmux 頁籤要 tmux 3.9 起才有回報，見 `docs/tmux.md`。

驗收（debug 與 release 各一次，**`npm test` 不涵蓋**）：
1. 背景頁籤 `sleep 3; printf '\e]7501;state=blocked:kind=permission:msg=%s\a' "$(printf %s '要執行嗎？' | base64)"; sleep 60` → 立刻顯示「等待核准」與內文。切過去清除，再離開會再提示；忽略後不再提示。
2. 同樣方式送 `working` → 頁籤呼吸、無提示；`done`／`error` → 提示一次，看過後離開不再出現；`idle`、`clear` → 清掉提示。
3. 送 `done` 後回到 shell 提示符號 → 提示還在，看過才消失。
4. `id=a` 送 `blocked`、根紀錄送 `working` → 仍顯示等待；`state=clear:id=a` 後改為呼吸。
5. Claude Code 與 Codex：執行中呼吸、權限詢問有選項按鈕且可作答、選單換了按鈕跟著換、完成提示、中斷、離開後清掉。
6. 停在詢問時開著待處理浮層：捲動位置不跳、次數不增加。
7. 同一終端機先跑會回報的 agent，離開後跑不回報的，仍會由畫面辨識提示。
8. 焦點在終端機、正在看的頁籤收到 `blocked`、`done`、響鈴、通知或畫面詢問，等 5 秒都不提示；切走後 `blocked` 與沒回答的詢問會提示，`done` 不會。App 不在前景或別的視窗在前面時照常提示，切回來（焦點直接回到終端機）就清除。
9. 同一終端機 `id=a`、`id=b` 都 `blocked`：按「忽略」後出現另一筆；按「全部清除」後兩筆都不再出現，新的詢問照常提示。
10. `ctl agent list` 的狀態與上表一致；停在詢問時 `ctl agent prompt` 回 `agent_blocked`。

## 在卡片上直接選選項
畫面辨識出的單選選單會在卡片上列出選項按鈕（`menuAnswerable`）。條件很嚴：提示必須是 `exact`（`numberedMenu` 的 `exactBlock`）——選項是游標所在的**連續編號區塊、編號 1..n 遞增、只有一列有游標**，選項不是核取方塊（含 `1. [ ]` 這種帶編號的）、沒有「Type something／Chat about this」之類要打字的選項；另外種類須是 `menu`／`confirm`／`trust`、非低信心、2～9 個選項。畫面上別處的編號清單、回聲的 `> 1. …`、每列都有圓點的單選清單、選項間夾說明行的清單，一律不給按鈕。`confirmMenu`（「Enter to confirm」頁尾、無編號）不會是 `exact`，所以從不給按鈕。
點選＝游標移到該列再 Enter，只用既有的 `key` op（↑／↓／Enter，每鍵間隔 60ms），**沒有改 `bridge.m`／`HGSurface`**（`docs/keyboard-input.md` 的規則不受影響）。
- 送出前（`answerPrompt`）先重新 `scan`，提示的 `promptKey`（種類、問題、選項、游標列）必須與卡片上的一致（`sameMenu`），否則什麼都不按，提示使用者看新內容並重畫卡片。
- 方向鍵送完後**再掃一次**，確認還是同一個選單（`promptIdentity`）、游標確實在選定那列、仍是 `exact`，才送 Enter；不符就不送 Enter，維持上鎖並通知（方向鍵已送出，不補救、不重試）。`native` 回 `{error}` 視為失敗。
- 上鎖（`answering`）以選單身分（不含游標列）為準：自己送的方向鍵讓游標移動不會解鎖；按鈕停用，直到選單消失或內容改變，或逾時（`ANSWER_LOCK_MS`，15 秒）才解鎖；不會自動補 Enter 或重試。
- 不處理：密碼／登入／自由輸入／y-n／press-enter／低信心提示（只提供「前往」）。
- 已知限制：tmux 頁籤的窗格若在 copy-mode（捲動中），↑↓ 會變成捲動、Enter 會離開 copy-mode，而畫面仍可能辨識出舊提示；卡片目前不檢查 tmux 狀態。
- 驗收（debug 與 release 各一次，**`npm test` 不涵蓋**）：(1) 背景頁籤的 Claude Code 跳出權限選單，卡片出現選項按鈕，點第 2 項後該終端機選到第 2 項並確認，卡片消失；(2) 點之前先在該終端機用方向鍵移動游標（或讓畫面變化），點選項後不按任何鍵、出現「提示已變」通知；(3) 連點兩次只送一次；(4) 試 Codex／Antigravity 的選單與 tmux 頁籤；(5) 中文輸入法開著、焦點在別的終端機時，送出不影響輸入；(6) 密碼提示、低信心提示、核取方塊清單、畫面上方另有編號清單的選單沒有選項按鈕；(7) tmux 頁籤的 Claude Code 選單可以選，且 copy-mode 中不要試。

## 辨識規則（資料，可維護）
- 內建：`src/prompt-rules.json`（隨 App 打包）。
- 使用者覆蓋：資料目錄下的 `prompt-rules.json`（`HIGHOSTTY_DATA_DIR` 可隔離）。設定頁「提示辨識規則」可「開啟規則檔」（不存在時寫入範本）與「重新載入」。
- 合併：使用者規則排在內建前面；`id` 與內建相同即取代；`disable: ["id"]` 停用內建規則；`agents`、`footers` 追加。
- 使用者檔 JSON 壞掉、regex 編譯失敗、未知 `kind` 等：整份使用者規則忽略、退回內建，原因顯示在設定頁。

檔案欄位：
- `agents`：agent 行程名（regex 片段，比對行程名開頭）。Claude Code 原生版的行程名是版本號（如 `2.1.296`），所以內建含版本號樣式。tmux 頁籤改問 tmux 窗格的前景指令（`tmux_panes`），因為原生終端機只看得到 tmux client。
- `footers`：最後一行命中就不提示（正常執行頁尾，例如 `esc to interrupt`）。regex，不分大小寫。
- `working`：最後 12 行任一行命中，`agentState` 視為執行中（內建 `esc to interrupt`）。與 `footers` 分開，因為 `? for shortcuts` 這類頁尾 idle 時也會出現。regex，不分大小寫，使用者檔追加。
- `idle`：關閉確認時「閒置、不算仍在執行」的行程，陣列元素 `{ "name": 行程名（完全相符）, "args": [命令列必須全部包含的字串] }`，`args` 可省略。內建含 dotnet 建置伺服器（`VBCSCompiler`、MSBuild node reuse、Razor server）；使用者檔追加。載入規則後前端送 `idle-rules` op 給原生，`bridge.m` 的 `processInfo` 用它從「仍在執行」清單剔除行程；這些行程仍留在 `pids`，強制關閉時一樣會被終止。命令列用 `sysctl KERN_PROCARGS2` 讀取，只在 `name` 相符時才讀。
  - 驗收（**`npm test` 不涵蓋**）：(1) 終端機跑一次 `dotnet build`，關頁籤不跳確認，`VBCSCompiler` 與 MSBuild node 隨頁籤結束；(2) 同頁籤跑 `dotnet watch` 或 `sleep 100`，關頁籤仍跳確認；(3) 在使用者規則檔 `idle` 加 `{"name":"sleep"}` 後重新載入，`sleep 100` 不再跳確認；(4) 規則檔 `idle` 寫錯（如 `{}`）時設定頁顯示原因並退回內建。
- `rules`：依序比對，第一個命中者勝出。每條：
  - `id`（唯一）、`kind`（`menu`／`yesno`／`confirm`／`press-enter`／`password`／`login`／`trust`／`input`）、`label`（顯示文字）
  - regex 規則：`scope`、`pattern`、`flags`。`scope` 決定看畫面哪一塊：
    - `last` 最後一行（預設）、`tail` 最後 12 行
    - `after-rule` 最後一條 `─` 水平線之後；沒有水平線時為整個畫面
    - `box-body` 最後兩條水平線之間（輸入框內容）；少於兩條時為空
    - `above-box` 輸入框上方（倒數第二條水平線之前，取最後 12 行）；沒有輸入框時為整個畫面的最後 12 行
    - 水平線：`─` 開頭，且連續 3 個以上，或整行只有 `─`
  - `not`：regex 陣列（不分大小寫）。範圍內任一行命中就整條規則不成立；`scope` 為 `last` 時看最後 12 行。用來排除互斥畫面。
  - layout 規則：`layout` 為 `cursor-menu`（游標＋編號選項）或 `confirm-menu`（`confirmText` 頁尾加游標清單），解析選項與選取項的程式在 `recognizePrompt`
  - `confidence: "low"`：低信心，頁籤與卡片以「等待？」樣式顯示

任何規則命中時，若畫面上有游標＋編號選項，會一併帶出問題、選項與選取項。

## agent 狀態（`agentState`）
`agentState(text, title, rules, reported)` 回傳 `blocked`／`working`／`idle`，判定只放在 `src/attention.ts`。`reported` 是 `liveState` 的結果；有值時照上面「程式回報的狀態」的表，沒有才依下列順序看畫面：
1. `recognizePrompt` 有結果 → `blocked`（低信心也算，避免對未知提問送輸入）
2. 標題 spinner（點字元或半圓 ◐◑◒◓）或 `working` 規則命中 → `working`
3. 其餘 → `idle`

標題 spinner 除了點字元，也認 Claude Code 2.1.228 起使用的半圓字元。

新增或調整規則時：補 `tests/attention.test.mjs` 案例，並確認內建檔通過 `tests/prompt-rules.test.mjs`。

## 驗收清單
- 背景頁籤 `sleep 3; printf '\a'` → 頁籤列出現閃點與 pill（底色不變）＋鈴鐺 +1；切到該頁籤後消失。
- `printf '\e]9;hi\a'` 出現通知項目。
- 沒有回報狀態的背景頁籤 `printf '\e]0;⠋ x\a'; sleep 1; printf '\e]0;x\a'` → 出現「停下」提示。
- 全速送標題與響鈴（設時間上限）時其他頁籤與 `ctl ping` 仍有回應，停止後標題是最後一個。
- 背景頁籤的 agent（Claude Code／Codex／Antigravity）跳出權限、計畫核准、工作區信任詢問，數秒後卡片顯示類型、問題、選項與選取項；回答後清除。
- 背景頁籤 `printf 'Continue? [y/N] '; sleep 60`、`read -p "Password: "` 分類正確。
- 卡片顯示當時畫面；agent 繼續執行、畫面改變後該卡片內容不變。
- 「忽略」後同一個提示不再跳出。
- agent 執行中（頁尾 `esc to interrupt`）不誤報；20+ 頁籤不卡；標題列拖曳正常（`docs/window-drag.md`）。
- 在使用者規則檔新增一條規則並「重新載入」立即生效；寫壞規則檔時設定頁顯示原因、偵測仍用內建規則。
- debug 與 release 都要試。

## 畫面變動（忙碌）指示
背景頁籤的終端機畫面文字在 `BUSY_MS`（3 秒，約兩次掃描）內變動過，該列頁籤（含分割窗格任一格）加 `.busy`，小點與 AI 圖示呼吸（`busy-breathe`）；工作區收合時的窄欄（`renderTabStrip`，`.strip-btn.busy`）整顆按鈕同樣呼吸。
- 程式有回報狀態時（live）只看 `working`，不看畫面變動。
- 判定只放 `src/attention.ts` 的 `busyStep`（首次掃描只記錄，不算忙）；`scanAttention` 對所有被掃描的 surface 都做，與是否偵測到 agent 無關。
- 正在看的頁籤不顯示；有待處理（`.has-alert`）時改由琥珀 `alert-pulse` 優先。忙碌集合有變才 `renderTabs()`。
- 沒有回報狀態、畫面有時鐘的頁籤（如 tmux status）會每分鐘忙一下，屬已知限制。
- 驗收：背景頁籤跑 `while true; do date; sleep 0.5; done` 呼吸、Ctrl-C 後約 3 秒停止；`sleep 100` 不動；切到該頁籤後消失；減少動態效果時不動。

## 待處理浮層（`src/attention-drop.ts`）

「待處理」不在側欄 drawer，而是仿 ⌘⇧P 的頂部浮層（`#attention-drop`，鈴鐺與 rail 鈴鐺都是 toggle）。
- 終端機 NSView 在 WebView 之上，靠 `overlay-cutout` 顯示；關閉時一定要送全零取消遮罩。
- 與片段面板、用量浮層共用 `default` slot（`cutoutRequests[label]["default"]`），不可同時開；檔案浮層用獨立的 `files` slot，可與它們同時存在：開一個前先 `close(false)` 另一個（見 `toggleAttention`、`toggle-palette`）。
- 鍵盤：↑↓ 選卡片、Enter 前往、⌫ 忽略、Esc 關閉；輸入法組字中不處理。字體刻意放大（標題 16px／內文 14px），改 CSS 時別縮回去。
- 驗收：兩個鈴鐺皆可開關、浮層不被終端機蓋住且可點、關閉後終端機整面可點並取回焦點、與 ⌘⇧P 互斥。
- 重繪（`renderAttention`）會每 1.5 秒被掃描觸發：內容沒變就不重建（簽章比對，含問題與選項），重建時要保留清單與各卡片 `.alert-body` 的捲動位置與「畫面內容」`<details>` 的展開狀態（預設收合，記在 `expandedBodies`）；重建後把焦點拉回浮層（被按的按鈕已消失），最後一張被忽略時自動關閉浮層。⌘⇧P 在浮層開著時只關浮層。
