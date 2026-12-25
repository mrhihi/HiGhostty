---
name: verify
description: 在不影響使用者正在用的 HiGhostty 的情況下，啟動隔離的 App 並實機驗證改動。
---

使用者通常正開著 HiGhostty，agent 的 shell 也可能就在裡面，不可直接對它操作。一律用 `tools/hgv.sh` 開一份隔離的 App：bundle id、資料目錄、socket、tmux server、Ghostty 與 zsh 設定都是獨立的。

# 啟動

先建置要驗的版本（見 `README.md`；debug 與 release 共用 `dist`，不能同時建），再：

```sh
export HGV_DIR=<暫存目錄的絕對路徑>
H="$PWD/.claude/skills/verify/tools/hgv.sh"
"$H" start /private/tmp/highostty-target/release/bundle/macos/HiGhostty.app
S=$("$H" open <目錄>)                      # 開頁籤，取得 surface id
"$H" ctl surface run $S -- 'echo hi'
"$H" stop                                  # 結束並清理
```

換一個 build 要換新的 `HGV_DIR`。不帶參數執行 `hgv.sh` 會列出所有指令。第一次需要「螢幕錄製」與「輔助使用」權限。

# 操作

- 介面：`ui dump` 看有哪些元件，`ui press AXButton 取消` 按按鈕，`ui key v c` 送 ⌘V（只送到測試 App）。
- 畫面：`shot 檔案.png`；確認對話框用 `shot 檔案.png dialog`。
- 找閃爍或跳動：`rec 2 <目錄> "$H" ui key 1 c` 錄下切換過程，再用 `frames <目錄> 寬:高:x:y` 列出畫面改變的時間點，多出來的狀態就是閃爍。只比對指定的範圍。
- 洩漏：`leaks $("$H" pid)`，操作前後各量一次。
- 改設定後重開：`quit`，改 `$HGV_DIR/data` 或 `$HGV_DIR/xdg/ghostty/config`，再 `start`。

# 注意

- 採信數字前，先讀回畫面確認指令真的執行到。
- `ctl` 的 `--timeout` 要放在 `--` 前面，否則會變成命令的一部分。
- 多行貼上的確認框要在 `cat` 裡測；zsh 有 bracketed paste，不會跳。測試設定已加 `clipboard-write = ask`，所以 OSC 52 寫入一定會詢問。
- 會動到系統剪貼簿：測試前先看內容，測完還原。
- 不可無上限地送標題／響鈴：0.18.2 以前沒有節流，會吃掉數 GB 記憶體並停止回應；節流若改壞也會如此。設時間上限，並監看 App 與 WebView 的 RSS。
- 測關閉時的死結：洪水程式忽略 SIGHUP 並分批送，再按 ⌘W →「終止並關閉」。
