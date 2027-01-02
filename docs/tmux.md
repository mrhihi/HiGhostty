# 頁籤 tmux 背景執行

頁籤設定（編輯頁籤 → 背景執行 → 使用 tmux）啟用後，結束 app 時終端機仍在 tmux 背景執行，下次啟動自動恢復。

## 行為
- 每個窗格（含分割）各自一個 tmux session，名稱 `hg-<8 碼>`（`src/tmux.ts` 的 `newSessionName`）。
- 啟動命令先設定 server 的 `extended-keys always` 與 `terminal-features ... extkeys`；tmux 3.5+ 另設 `extended-keys-format csi-u`，再執行 `tmux new-session -A -s <name> -c <cwd> [命令]`。`csi-u` 格式可讓新版 Codex TUI 分辨 Shift+Enter；tmux 的 xterm 格式會在某些鍵盤回報模式中遺失這個差異。命令直接當 surface 的啟動命令（不經互動式 shell，所以不會進 shell history）；tmux 以 `tmux_path` 取得絕對路徑（GUI app 的 PATH 找不到 Homebrew tmux）。detach（⌃B d）後 surface 結束，頁籤關閉並 kill session。`-A` 讓首次啟動與恢復共用同一條命令。
- 命令／shell 結束：Ghostty embedded API 對有 `command` 的 surface 強制 `wait-after-command`，會停在 `[exited]` 等按鍵；所以前端收到 `exited` 事件時對 tmux 窗格直接 `destroy`，不等按鍵。
- 結束 app（主視窗關閉／⌘Q）：先 `save_session` 寫入 `session.json`（`data_dir`），再關閉窗格；`keepTmux` 讓 session 保留。
- 手動關閉頁籤／窗格、或 shell 結束：`forgetSurface` 呼叫 `tmux_kill_session`，避免殘留。
- 啟動時只在主視窗（label `main`）恢復「有啟用 tmux」的頁籤，非 tmux 頁籤行為不變。
- tmux 頁籤的關閉確認不看前景行程（只會是 tmux client）；結束 app（`all-info`）也略過 tmux 窗格（原生 `HGSurface.tmux`，`open` 時由 `tmux` 參數設定），不會跳強制退出。
- 「隱藏 tmux 狀態列」：啟動命令固定附 `\; set-option status on|off`；儲存設定時也會用 `tmux_set_status` 立即套用。
- 從左側 worktree 列開的頁籤，`session.json` 會多存 `worktree`，重開後才會回到主頁籤底下（見 `docs/subtabs.md`）。
- 收藏只存 `tmux` 旗標，不存 session 名稱，開啟收藏一律新建 session。
- 找不到 tmux 時恢復會提示並略過。
- 啟動命令附 `-e HIGHOSTTY_*=…`（tmux 3.2 起；`control_env` 檢查版本，過舊就不加），讓 pane 裡的程式能用 `highostty ctl`，見 `docs/agent-control.md`。`-A` 接上既有 session 時 tmux 忽略 `-e`。

## agent 狀態回報（OSC 7501）

tmux 3.9 起才支援。程式在 pane 裡問的是 tmux，不是 HiGhostty；3.8 以下（含 3.8a、3.8b）不回覆，所以那些頁籤繼續用畫面辨識（`docs/attention.md`）。

- 3.9 起 tmux 會詢問外層終端機，支援就轉送使用中 pane 的狀態。每個窗格各自一個 session，剛好一對一，不用改 `tmuxCommand`。
- tmux 只轉送根紀錄，帶 `id` 的回報（例如子 agent）會被丟掉。
- `done`／`error` 之後 pane 回到 shell 提示符號時，tmux 不會通知外層（3.9-rc 實測；`working` 則會送 `state=clear`）。所以 tmux 頁籤收到 `done`／`error` 就回到畫面辨識，「已完成／發生錯誤」仍保留到看過；`blocked`／`working`／`idle` 照常以回報為準。規則在 `liveState` 的 `tmux` 參數。
- 升級 tmux 後，要等舊的 tmux server 結束（所有 session 都關閉）才會用到新版。

## 額外環境變數

頁籤／收藏設定的環境變數（`env`，邏輯在 `src/tab-env.ts`）經 `tmuxCommand` 的 `-e` 帶入新 session；使用者指定 `PATH` 時優先於登入 shell 的 PATH，內建 `HIGHOSTTY_*` 一律勝出。tmux 3.2 以下不支援 `-e`，自訂變數不會生效。值以明文出現在行程命令列，不要放密碼。

## 驗收清單（debug 與 release 各一次）
1. 頁籤啟用 tmux 並重新開啟，執行 `sleep 9999`；結束 app，`tmux ls` 仍有 `hg-*`。
2. 重開 app：頁籤、標題、分割版面恢復，輸出仍在。
3. 分割窗格各為獨立 session，皆恢復。
4. 手動關閉 tmux 頁籤後 `tmux ls` 該 session 消失；非 tmux 頁籤行為不變。
5. 勾選「隱藏 tmux 狀態列」儲存，底部綠條立即消失；取消勾選恢復；重啟 app 後維持。
6. 只有 tmux 頁籤時 ⌘Q 不出現強制退出確認。
7. 解除安裝或改名 tmux：啟動顯示提示、不崩潰。
8. tmux 3.9 起：頁籤裡的 agent 狀態會顯示在待處理；關掉 App 再接回 session 後狀態會補上；回報 `done` 後在同一頁籤跑不回報的 agent，畫面上的詢問仍會提示。3.8 以下仍由畫面辨識提示。

## 啟動命令的路徑解析

tmux 以非互動 shell 執行啟動命令，`~/.zshrc` 加的 PATH（如 `~/.local/bin`）不生效，裸命令（`claude`）會找不到而讓 session 立刻結束。`newSurface` 開 tmux 頁籤前用 `program_path`（登入 shell 查詢）把第一個字換成絕對路徑（`withProgramPath`，`tab.command` 本身不改）；查不到就原樣執行。tmux 頁籤 5 秒內結束會顯示 `app.tmuxExitedEarly` 提示再關閉。

## 啟動命令的 AI 工具選單

頁籤／收藏編輯頁的「啟動方式」可選 Claude Code、Codex CLI、GitHub Copilot CLI、Antigravity CLI（只列出登入 shell 找得到的；已選的工具即使找不到也保留），再選模型與填額外參數。資料仍只存一條 `command` 字串；`src/launch.ts` 的 `composeLaunch`／`parseLaunch` 負責組合與讀回，不認得的命令一律當自訂命令。模型名稱只收一般識別字（`validModel`），因為會進 shell。

- Claude Code 另有「選取時自動複製」（預設沿用 Claude 設定／開／關）：以 `--settings '{"copyOnSelect":false}'` 寫進同一條 `command`（`composeLaunch` 第 4 參數，`parseLaunch` 讀回），只有 Claude 有這個選項。選取即複製是 Claude Code fullscreen 自己做的，不是 tmux 或 HiGhostty；Claude 某些版本的 fullscreen renderer 可能忽略此設定，需實測。
- tmux 頁籤不經使用者的 shell，PATH 很小：`withProgramPath` 把程式換成絕對路徑，`withProgramDir`（`src/tmux.ts`）再把該程式所在資料夾放到 `PATH` 前面，讓 `#!/usr/bin/env node` 的腳本找得到 node（`/usr/bin`、`/bin` 不加）。另外 `login_path`（Rust，登入 shell 的 `$PATH`，快取到 App 結束）會經 `new-session -e PATH=…` 帶進 session，**並**由 `withProgramDir` 直接寫進啟動命令（`PATH="…" cmd`）——實測 `-e PATH` 不會套用到第一個 pane 的啟動命令（tmux 沿用 client 的最小 PATH），只有之後新開的 window／pane 才有；讓 agent 在 pane 內再呼叫的 Homebrew 等工具也找得到；只在 tmux 支援 `-e`（3.2+）時生效，且只對新建的 session 有效，既有 session 要重開頁籤。
- 程式位置由 Rust `program_path` 用登入 shell 查，最多等 5 秒；編輯頁打開時背景偵測一次，結果快取到 App 結束。
