---
name: herdr-pw
description: herdr planner-worker 派工。觸發詞：派 tab2、planner-worker、tab1 只規劃、herdr 派工、執行驗收都派出去。在 herdr 裡當 planner 時用 pw.sh 把執行與驗收派給同 workspace 其他 pane，自己只規劃、監督、卡住時推進。
---

# herdr-pw（planner-worker）
## 使用者 12-20 原則（焊死）

1. tab1（planner）只規劃、監督、卡住時推進；不碰執行、不做驗收、不做其他。
2. 重點是運作狀態可見：工作預設派給可見的 worker pane 前景完成；不派背景 dispatcher／子代理。
3. 只有全部 worker 都忙時才考慮背景，且先建議詢問使用者。
4. 執行者與驗收者分開。

腳本：`scripts/pw.sh`（只用 herdr 0.9.5 原生 agent/pane 指令，無新依賴、無常駐）。
## 路由與角色

`HERDR_ENV=1` 且同 workspace 有可用 worker pane → 用本 skill；否則改用你環境中的非 herdr 派工機制。`pw roles` 不在 herdr 會印對應提示並 exit 3。

- planner 只寫工單、監督與裁決；同一個檔／目錄同一時間只交給一個 worker（以 `task/scope.txt` 判斷）。
- planner 身分可用 `pw claim` 焊死、`pw release` 解除；`planner-lock.mjs` 生效時，執行、寫檔、驗收與子代理都會被擋並帶路。
- 派前預檢：工單涉及 launchctl/ps/本機狀態時，先確認 worker 看得到同樣環境。
## 工單格式

`<工作目錄>/task/SPEC.md`＋`task/scope.txt`＋`task/verify.sh`（會失敗的驗收，最後一行印 PASS）。絕對路徑、邊做邊寫產出檔、限時 12 分鐘、一單一目標。外部模型 worker 不碰憑證與個資。主 session 寫 SPEC 被擋時，用 `pw send <pane> <dir> --inline <file|->` 請 worker 自己存；inline >8KB 改請 worker 讀檔。
## 指令

```
pw roles                            # 自己 pane＋同 workspace 其他 pane
pw send <pane> <dir> [--queue] [--queue-timeout 秒] [--inline <file|->]
pw wait <pane>... [--timeout 秒]
pw verify <dir> --by <pane>          # 只送驗收單；planner 不本機跑
pw result <dir>                      # 讀 task/verify.out 最後一行
pw read <pane>
pw nudge <pane>
pw spawn [--yes]                     # 印開 worker pane 指令；只有使用者同意才 --yes
pw claim / pw release                # planner-lock 狀態
```
## 忙碌、排隊與 scope

`pw send` 目標 working 時：同 workspace 有閒置 worker 就拒送並印「改派 <pane>」；全部都忙就拒送，請 planner 問使用者三選一：`--queue`（仍可見）、`pw spawn`（需同意）、`--background`（不建議，失去可見性）。

`--queue` 是真排隊：pw 在本機先 `herdr agent wait` 等對方 done/idle/blocked，對方停下後才送；planner 端要把這條 `pw send ... --queue` 用 run_in_background 跑。對方 blocked 不送並印畫面。送出的工單尾端固定要求在本 pane 前景完成、不得派背景 dispatcher 或子代理；並寫 `task/.executor`。

scope 最小防重：成功送出後把 `task/scope.txt` 記到 `~/.local/state/herdr-pw/active/<pane>`；送前比對其他進行中工單，重疊就拒送並說明佔用 pane。
## 監督紀律

- `pw send` 用 `--wait --timeout 60000` 確認對方開始動；timeout/stalled 不准自動重送，看 agent get＋畫面判斷。
- ack 不代表開始做；idle/done 不等於完成——完成一律以獨立驗收的 `pw result` 為準。
- 對方卡核准/提問框（agent_blocked）：pw 不自動回答對話框，印畫面，回報使用者。
- 卡住順序：`pw read` → `pw nudge` → 拆單重派；盲推上限 2 次後回報使用者。
- 長結果讀不到才請 worker 寫 md 回路徑（fallback）。
## 驗收

`pw verify <dir> --by <pane>` 必須指定非 planner、非 `task/.executor` 的 pane。它只送驗收單，請對方跑 `task/verify.sh`、把完整輸出存 `task/verify.out`，只回最後一行與 rc。planner 之後只用 `pw result <dir>` 讀最後一行；回報只寫驗收過的結果，未驗證明說。
## worker pane 的寫入 hook 隔離

herdr pane 裡的 worker 本身就是執行者。若你有其他會攔截寫檔或子代理的 hook，請在 worker pane 停用它；公開版不附任何本機 guard policy。`pw env` 只輸出一行可 eval 的提示註解，方便確認沒有隱含本機依賴。
## 禁止

- 不 close 不是自己建的 pane/tab/workspace；不 `server stop`、不 kill herdr 主程序。
- 不自動升級或重啟 herdr server；背景操作一律 `--no-focus`。
- `pw spawn` 預設只印指令；**只有使用者同意才 `--yes`**。
- 身分只用 `$HERDR_PANE_ID`/`$HERDR_WORKSPACE_ID`/`$HERDR_TAB_ID`＋agent list JSON；不靠 focused、tab 標籤或側欄順序。
