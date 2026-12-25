---
name: verify
description: 在不影響使用者正在用的 HiGhostty 的情況下，啟動隔離的 App 並實機驗證改動。
---

# 隔離啟動

使用者通常正開著 HiGhostty，agent 的 shell 也可能就在裡面，不可直接對它操作。

1. 用 release 的 `HiGhostty.app`（`$CARGO_TARGET_DIR/release/bundle/macos`），先確認是要驗的版本；沒有才照 `README.md` 建置。
2. 複製到暫存目錄，用 `plutil` 改 `CFBundleIdentifier`（localStorage 跟著 bundle id，不改會共用使用者的設定），移除 `CFBundleDocumentTypes`，再 `codesign -f -s - --entitlements <含 com.apple.security.get-task-allow>`（否則 `leaks` 附加不上）。
3. 直接執行 `Contents/MacOS/highostty`：先 `env -u` 清掉所有 `HIGHOSTTY_*` 與 `TMUX`，再設 `HIGHOSTTY_DATA_DIR`、`ZDOTDIR`、`XDG_CONFIG_HOME`、`TMUX_TMPDIR` 到暫存目錄。資料目錄先放 `control.json`：`{"mode":"full"}`。

# 操作

- 第一個頁籤：`HIGHOSTTY_DATA_DIR=<測試目錄> <測試 binary> --dir <目錄>`。之後 `ctl` 要設 `HIGHOSTTY_SOCKET=<測試目錄>/ctl.sock` 與 `HIGHOSTTY_SURFACE_ID=<tab list 取得的 id>`；沒有有效 surface 時 `tab new`、`favorite add` 會回 `not_found`。
- `--timeout` 要放在 `--` 前面，否則會變成命令的一部分。
- 按鈕用 Accessibility 的 `AXPress`，快捷鍵用 `CGEvent.postToPid`，不會誤送到其他 App。畫面用 ScreenCaptureKit 只錄測試視窗（60fps），比對逐格差異找閃爍。
- 剪貼簿對話框：在 `cat` 裡貼多行文字（zsh 有 bracketed paste，不會跳）；OSC 52 寫入要在測試設定加 `clipboard-write = ask`。
- 每次量測前先確認指令真的執行到（讀回畫面內容），再採信數字。

# 注意

- 不可無上限地送標題／響鈴：事件沒有節流，WebView 會吃掉數 GB 記憶體並停止回應。設次數或時間上限並監看 RSS。
- 測關閉時的死結：洪水程式忽略 SIGHUP 並分批送，再按 ⌘W →「終止並關閉」。
- 結束後清掉測試行程、剪貼簿與 `~/Library/{WebKit,Caches}/<測試 bundle id>`。
