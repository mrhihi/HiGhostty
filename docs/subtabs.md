# 子頁籤橫向列

有 `parentId` 的頁籤是「子頁籤」，一律只有一層。會產生子頁籤的操作：

- 在收藏或 worktree 頁籤按 ⌘T（純 shell）。
- ⌘⇧T（沿用來源的啟動命令與 tmux）。
- 頁籤右鍵的 shell、啟動組。
- 橫向列尾的「＋」（等同收藏頁籤的 ⌘T）。

根頁籤和它的子頁籤合稱「一組」。

## 版面

- 左側 Workspace 只畫根頁籤，一組一列，子頁籤不再出現在左側。窄欄（`renderTabStrip`）也只列根頁籤。
- 組內成員有 2 個以上時，`#workspace` 內出現橫向頁籤列 `#subtabs`，列出 `active` 所在那組的所有成員。
  - `#subtabs` 跟 `#terminals` 是兄弟元素。`#workspace` 是縱向 flex，列高固定 34px，不換行，太多時橫向捲動。
  - 原生 NSView 只蓋 `#terminals` 的矩形，所以頁籤列不會被終端機蓋住，不需要 `overlay-cutout`。
  - 頁籤列出現、消失或換位置時，`#terminals` 的大小會跟著變。這時靠 `ResizeObserver` 觸發 `updateLayout()`，重送原生矩形。
- 位置在設定的「視窗」卡片切換（`localStorage["subtab-position"]`，`top`／`bottom`，預設 `top`）。
  - 選下方時，`#workspace` 加上 `subtabs-bottom`，用 `order` 把列排到下面。
  - 只換位置時 `#terminals` 大小不變，`ResizeObserver` 不會觸發，所以切換時要明確呼叫 `scheduleLayout()`。
- `#files`、`#empty` 與各浮層都是絕對定位，不受影響。

## 左側列的一行／兩行

左側所有頁籤列（一般、收藏、worktree）共用同一條規則：名稱、各種標記與 git 徽章放得下就一行，放不下時徽章移到第二行。

- 由 CSS 的 `flex-wrap` 判斷（`style.css` 的 `.tab-line`），不要用 JS 量寬度；拖曳側欄寬度時會自己切換。
- 徽章以外的內容（狀態點、名稱、tmux、狀態文字、待處理 pill、數量）由 `main.ts` 的 `wrapRowMain` 包進 `.row-main`。不可拆掉這層，否則名稱過長時會自己掉到狀態點下面。
- `has-alert`、`busy` 等 class 留在列上，不放 `.row-main`。
- 列尾的 ⌘N／更多／編輯鈕是絕對定位，固定在第一行，不參與換行。
- 第二行仍放不下時只截分支，保留變更數；名稱比整行長時截斷名稱。

## worktree 列

收藏的主儲存庫（main work tree）底下，左側自動縮排列出同 repo 的其他 git worktree。這只是左側的顯示層級，**跟 `parentId` 無關**：每個 worktree 頁籤都是獨立的根頁籤，有自己的橫向列，關閉主目錄的頁籤不影響它。

- 列與順序只放 `src/worktrees.ts`（`arrangeRows`、`rowFor`），測試在 `tests/worktrees.test.mjs`。左側列、⌘1～9、窄欄、`tabFolder()` 都由 `main.ts` 的 `sidebarRows()` 得出，不要另外算一份。
- 已收藏的 worktree：整列移到主收藏底下（跨群組也一樣），原位置不顯示。只改顯示，收藏的 `groupId` 不變，收藏面板維持原樣。
- 同一個 repo 有多個主收藏時只掛在一個底下：優先選目錄就是 repo 根目錄的，否則選畫面順序第一個。只收藏 worktree、bare repo、非 git 目錄都不展開。
- 比對一律用 git 回傳的根目錄（`root`），不可直接比收藏路徑：收藏可能經過 symlink，或指向 repo 子目錄。
- 未收藏的 worktree 列沿用主收藏的啟動命令、載入 shell、env、tmux 設定，開單一終端機。開啟的頁籤帶 `worktree`（該 worktree 的根目錄），名稱預設用目錄名。
  - `favoriteId` 與 `worktree` 同時存在時以收藏為準。
  - 移除 worktree 的收藏時，已開啟的根頁籤補上 `worktree`（`applyFavoritesDocument`），留在主頁籤下的同一列。
  - `worktree` 只寫進 tmux 的 `session.json`，不寫進收藏（`savedTab` 只在 `sessions` 為 true 時帶出）。
  - 根頁籤關閉、子頁籤升為根時一併繼承。
  - 手動 `cd` 進 worktree 的一般頁籤不會掛過去。
- 找不到列的 `worktree` 頁籤（worktree 已移除、主收藏已刪除、還沒查到結果）退回「未分組」，不可從清單消失。
- 縮排列由 `nestRow` 收尾：整列共用一個即時提示（`data-tip`，顯示在右側），列出完整名稱、分支與路徑，名稱和徽章不再各自有提示。
- 縮排列（`.nested-row`）不設 `data-drag-kind`，不能拖曳，`move-tab` 也不處理。拖主頁籤時由 `row-drag.ts` 的 `unitOf` 帶著一起移動，同一個收藏的多個實例列也算同一個單位。
- 群組標題的數量是顯示在該群組的收藏＋未收藏的 worktree 數，同一列多開的頁籤不另外計。收藏都被掛走的群組顯示 0，但不顯示「沒有收藏」。
- 查詢見 `docs/git-strip.md` 的「worktree 清單」。

## 狀態彙總

規則只放 `src/subtabs.ts`，測試在 `tests/subtabs.test.mjs`。

- 左側根頁籤列與窄欄按鈕顯示整組的狀態（`groupState`）：
  - 待處理：取等級最高的，等級是 agent > status > prompt > signal（`attention.ts` 的 `alertRank`）。
  - busy：任一終端機在動就算。
  - 結束：全部終端機都結束才算。
- 組內有浮動頁籤時，根頁籤列也顯示浮動圖示；橫向列只標在浮動的那個頁籤上（見 `docs/float-pane.md`）。
- 根頁籤列多一個成員數 badge（2 個以上時才顯示）。組內任一成員是 `active` 時，根頁籤列就標成選取。
- 橫向列上每個頁籤只顯示自己的狀態。
- 指示器（狀態點／AI icon、待處理閃點與 pill、busy 呼吸、tmux、狀態文字、分割數）由 `main.ts` 的 `appendIndicators` 產生，左側列與橫向列共用。CSS 用 `:is(.tab-row, .subtab)` 共用同一組規則。底色（`--tab-active`）只表示選取（或編輯中），待處理不可用底色，否則兩者會看錯。

## 名稱

- 根頁籤用 `tabName`（收藏名稱或自訂標題）。
- 子頁籤會繼承收藏的 `favoriteId`，用 `tabName` 會全部顯示成收藏名稱。所以子頁籤依序用 `tab.title`、終端機標題、`basename(cwd)`（`subTabLabel`）。
  - 終端機標題變動很頻繁，`title` 事件只更新該頁籤的文字，不重畫整列。
- 改名（`renameLinked`）：子頁籤只設自己的 `tab.title`，不會改到收藏名稱；根頁籤維持原本規則（已連結收藏的改收藏名稱）。

## 操作

- 橫向列：
  - 單擊：切到該頁籤；浮動中的頁籤只聚焦浮動窗格。
  - ⌥＋單擊：浮動顯示／收回該頁籤。
  - 雙擊：就地改名。
  - 中鍵或 ×：關閉（`requestClose` → `closeTab`）。
  - 右鍵：跟左側列同一份選單（`tabMenuItems`），差別是左側列的浮動項目會列出每個成員（見 `docs/float-pane.md`）；Ctrl＋點按是 shell 選單。
  - 「＋」：在組內開純 shell 子頁籤。
- 點擊不留下 WebView 焦點，`keepTerminalFocus` 同時套在 `#tabs` 與 `#subtabs`，否則 ⌘T／⌘D 會送進 WebView。
- 按住左鍵時不可替換頁籤列的 DOM（連文字節點也不行），否則放開時不會有 `click`，頁籤看起來點不到。
  - `#tabs`、`#subtabs`、`#tab-strip`、`#favorites` 共用 `tabPress`（`src/press-gate.ts`，測試在 `tests/press-gate.test.mjs`）：按住時 `renderTabs()` 與 `title` 事件的文字更新先略過，放開並處理完 `click` 後補畫一次。不可在 `blur` 時提早解除：上一次點擊把焦點還給終端機，可能剛好落在下一次按住的途中。
  - 新增會直接改這些列的程式時，先問 `tabPress.defer()`，回傳 true 就不要改。
- 雙擊改名：第二下 `click` 由 `keepTerminalFocus` 攔下，不切換也不還焦點，否則輸入框一出現就失焦關閉。改名期間（`renaming`）`renderTabs()` 不重畫列表，結束時補畫，否則背景更新會收掉輸入框並存下打到一半的名稱。
- 拖曳排序目前不支援（`row-drag.ts` 只處理 Y 軸）。左側列的拖曳一律以根頁籤為單位。

## 快捷鍵與記住的成員

- ⌘1～⌘9 只對應左側根頁籤（`rootTabs()`）；goto-tab -3（最後一個頁籤）跳到最後一個根頁籤。切到某組時，回到該組上次看的成員。
  - 有浮動頁籤時，優先選組內未浮動的成員（`float.ts` 的 `entryMember`）；整組只有浮動頁籤時才選它，結果是聚焦浮動窗格。
- ⌘⇧[／⌘⇧]（goto-tab -1／-2）：
  - 一律略過浮動頁籤（`float.ts` 的 `cycleTab`）。
  - `active` 所在的組有 2 個以上未浮動的成員時，在組內循環（`cycleMember`）。
  - 否則在根頁籤之間循環，跳過只有浮動頁籤的組。
- 「上次看的成員」記在 `lastViewed`（根頁籤 id → 成員 id，只存在記憶體）。
  - 所有改變 `active` 的路徑最後都會呼叫 `renderTabs()`，記錄就寫在那裡。
  - 根頁籤關閉、第一個子頁籤升為根（`promoteChildren`）時，記錄搬到新的根頁籤。
  - 記住的成員已經不在時，退回根頁籤（`lastViewedMember`）。
- `orderedTabs()`（含子頁籤）仍用於「關閉其他／右側頁籤」與 session 存檔。

## 驗收清單（實機，debug 與 release 各一次；`npm test` 不涵蓋）

- [ ] 在收藏頁籤按 ⌘T 兩次：左側只有一列、badge 顯示 3；上方出現 3 個橫向頁籤，名稱可分辨。
- [ ] 子頁籤跑 `sleep 5; printf '\a'` 後切到別組：左側根頁籤列先呼吸，再出現待處理閃點與 pill。切回該組時，橫向列上那個子頁籤也有同樣指示，看過後清除。
- [ ] 同組另一個子頁籤有通知時：左側根頁籤列與窄欄按鈕同時看得出選取（亮底）與待處理（閃點），滑鼠移上去底色不變淡，底色不跟著閃。
- [ ] 子頁籤跑 agent 停在詢問：prompt 辨識的 pill 出現在左側根頁籤列與橫向列。
- [ ] 設定切到「下方」：列移到終端機下緣，終端機矩形正確、無重疊或空隙；分割窗格、git 資訊列、分隔線拖曳正常。
- [ ] 上方位置時開檔案面板（⌘O）：浮層照常落下，關閉後列恢復；⌘⇧P、⌘⇧L 等浮層的 cutout 位置正確。
- [ ] ⌘1～9 只對應左側根頁籤，並回到上次看的子頁籤；⌘⇧[／] 在橫向列內循環。
- [ ] 橫向列：× 與中鍵關閉子頁籤；關閉根頁籤時第一個子頁籤升為根（列仍正確）；雙擊改名不影響收藏名稱；右鍵選單；「＋」。點擊後 ⌘T／⌘D 仍作用在終端機。
- [ ] 子頁籤的標題不停更新（例如 agent 執行中，或迴圈送 `printf '\033]0;%s\007'`）、背景頁籤忙碌時：點橫向頁籤的文字與 icon、左側列、窄欄都一次就切換；按住拖出視窗再放開，列表仍會更新。
- [ ] 雙擊左側列與橫向頁籤的名稱：輸入框留著且可直接打字，Enter 存、Esc 取消、點別處存；改名途中背景頁籤忙碌或 `cd` 時輸入框不消失，結束後列表補上更新。
- [ ] 收起側欄時，窄欄只列根頁籤並顯示彙總狀態。
- [ ] 切換語言後，頁籤列與設定字串跟著改變。
- [ ] 收藏有多個 worktree 的主儲存庫：其他 worktree 縮排列出，徽章分支正確。收藏其中一個到別的群組：移到主頁籤下、不重複，收藏資料的群組不變。
- [ ] 一般、收藏（未開）、worktree（開／未開）列：名稱與分支都短時一行；放不下時徽章移到第二行，變更數看得到、右緣對齊。拖曳側欄寬度時即時切換，不重疊。關閉「顯示 git 狀態」時都是一行。
- [ ] 一行與兩行的列混排時：滑鼠移上去不改變列高，⌘N／更多／編輯鈕固定在第一行；拖曳排序與跨群組拖曳位置正確。
- [ ] 滑過 worktree 列立即在右側顯示完整名稱、分支與路徑。
- [ ] 主頁籤沒開時點 worktree 列（連點兩下也試）：只開一個頁籤，目錄、啟動命令、env、tmux 正確，列的位置不變。右鍵選單的項目都正常。
- [ ] 在 worktree 頁籤按 ⌘T：新頁籤在該 worktree 的橫向列。關閉根頁籤後，剩下的仍掛在原位。
- [ ] `git worktree add`／`remove`：約 15 秒內出現／消失（關閉「顯示 git 狀態」時也一樣）；移除時還開著的頁籤退到「未分組」。
- [ ] ⌘1～9、⌘⇧[／⌘⇧]、窄欄順序與畫面一致。拖主頁籤排序、拖到別的群組：縮排列跟著走。
- [ ] tmux 的 worktree 頁籤重開 App 後回到主頁籤下。
- [ ] 非 git 收藏、沒有其他 worktree 的 repo、只收藏 worktree：畫面與沒有這個功能時相同。
