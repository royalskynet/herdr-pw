#!/bin/bash
# pw-test.sh — pw.sh 單元測試：PATH 前置假 herdr stub，不碰真 herdr。
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PW="$SCRIPT_DIR/pw.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
export STUB_DIR="$T"
export STUB_MODE="ok"
export STUB_ALL_BUSY=0

cat > "$T/bin/herdr" <<'STUB'
#!/bin/bash
# 假 herdr stub：行為由 STUB_MODE / STUB_ALL_BUSY 控制，呼叫記到 $STUB_DIR/*-log
case "$1 $2" in
  "status ")
    printf 'client:\n  protocol: 22\nserver:\n  status: running\n  endpoint_compatible: yes\n'
    ;;
  "agent list")
    if [ "${STUB_ALL_BUSY:-0}" = "1" ]; then
      cat <<'JSON'
{"id":"x","result":{"agents":[
{"pane_id":"w9:p1","agent":"claude","agent_status":"idle","workspace_id":"w9","tab_id":"w9:t1"},
{"pane_id":"w9:p2","agent":"claude","agent_status":"working","workspace_id":"w9","tab_id":"w9:t2"},
{"pane_id":"w9:p3","agent":"claude","agent_status":"working","workspace_id":"w9","tab_id":"w9:t3"}
],"type":"agent_list"}}
JSON
    else
      p3=working
      [ -f "$STUB_DIR/p3-done" ] && p3=done
      [ -f "$STUB_DIR/p3-blocked" ] && p3=blocked
      printf '{"id":"x","result":{"agents":[\n'
      printf '{"pane_id":"w9:p1","agent":"claude","agent_status":"idle","workspace_id":"w9","tab_id":"w9:t1"},\n'
      printf '{"pane_id":"w9:p2","agent":"claude","agent_status":"idle","workspace_id":"w9","tab_id":"w9:t2"},\n'
      printf '{"pane_id":"w9:p3","agent":"claude","agent_status":"%s","workspace_id":"w9","tab_id":"w9:t3"},\n' "$p3"
      printf '{"pane_id":"w8:p1","agent":"claude","agent_status":"idle","workspace_id":"w8","tab_id":"w8:t1"}\n'
      printf '],"type":"agent_list"}}\n'
    fi
    ;;
  "agent prompt")
    echo "PWCALL $*" >> "$STUB_DIR/prompt-log"
    case "$STUB_MODE" in
      stalled) echo "agent_prompt_stalled" >&2; exit 1 ;;
      blocked) echo "agent_blocked" >&2; exit 1 ;;
      timeout) echo "timeout" >&2; exit 1 ;;
    esac
    echo '{"type":"agent_prompt","ok":true}'
    ;;
  "agent get") echo '{"pane_id":"'$3'","agent_status":"unknown"}' ;;
  "agent read") printf 'line1\n\nline2 測試輸出\nline3\n' ;;
  "agent wait")
    echo "PWWAIT $*" >> "$STUB_DIR/wait-log"
    if [ "${STUB_WAIT_GATE:-0}" = "1" ]; then
      n=0
      while [ ! -f "$STUB_DIR/wait-release" ]; do
        sleep 0.05
        n=$((n+1))
        [ "$n" -gt 200 ] && exit 1
      done
    fi
    exit 0
    ;;
  "pane split")
    echo "PWSPLIT $*" >> "$STUB_DIR/split-log"
    echo '{"pane_id":"w9:p4"}'
    ;;
  "pane list")
    printf '{"result":{"panes":[{"pane_id":"w9:p1"},{"pane_id":"w9:p2"},{"pane_id":"w9:p3"}]}}'
    ;;
  "agent start")
    echo "PWSTART $*" >> "$STUB_DIR/start-log"
    echo '{"type":"agent_start","ok":true}'
    ;;
  *) echo "stub: unknown $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/bin/herdr"
export PATH="$T/bin:$PATH"

export HERDR_ENV=1 HERDR_PANE_ID=w9:p1 HERDR_WORKSPACE_ID=w9 HERDR_TAB_ID=w9:t1
export HERDR_PW_ACTIVE_DIR="$T/active"
export PLANNER_LOCK_STATE="$T/planner-state"

fails=0
chk() { # chk <描述> <預期rc> <實際rc> <必要的輸出關鍵字或空> <實際輸出>
  local desc="$1" wantrc="$2" gotrc="$3" needle="$4" out="$5"
  if [ "$wantrc" != "$gotrc" ]; then
    echo "FAIL: ${desc}（rc 預期 ${wantrc} 實得 ${gotrc}；實際：${out}）"; fails=$((fails+1)); return
  fi
  if [ -n "$needle" ] && ! printf '%s' "$out" | grep -q -- "$needle"; then
    echo "FAIL: ${desc}（輸出缺「${needle}」；實際：${out}）"; fails=$((fails+1)); return
  fi
  echo "ok: ${desc}"
}

# 準備測試用工單目錄
WD="$T/work"
mkdir -p "$WD/task"
echo "spec" > "$WD/task/SPEC.md"
printf '#!/bin/bash\necho hi\necho PASS\n' > "$WD/task/verify.sh"
printf '/tmp/w2c-scope-a\n' > "$WD/task/scope.txt"
WDBAD="$T/workbad"
mkdir -p "$WDBAD/task"
echo "spec" > "$WDBAD/task/SPEC.md"   # 故意不放 verify.sh

# 1. 缺 verify.sh 被拒
out=$(bash "$PW" send w9:p2 "$WDBAD" 2>&1); rc=$?
chk "缺 verify.sh 被拒" 1 "$rc" "缺 $WDBAD/task/verify.sh" "$out"

# 2. 送給自己被拒
out=$(bash "$PW" send w9:p1 "$WD" 2>&1); rc=$?
chk "送給自己被拒" 1 "$rc" "目標 w9:p1 是自己" "$out"

# 3. a：working 目標且同 workspace 有閒置 worker → 拒送並改派
out=$(bash "$PW" send w9:p3 "$WD" 2>&1); rc=$?
chk "working 有閒置者改派" 1 "$rc" "改派 w9:p2" "$out"

# 4. a：全部都忙 → 拒送並印三個選項
out=$(STUB_ALL_BUSY=1 bash "$PW" send w9:p3 "$WD" 2>&1); rc=$?
chk "全忙拒送" 1 "$rc" "先問使用者三選一" "$out"
chk "全忙選項 queue" 0 0 "--queue" "$out"
chk "全忙選項 spawn" 0 0 "pw spawn" "$out"
chk "全忙選項 background" 0 0 "--background" "$out"

# 5. d：verify 缺 --by 被拒，且 planner 不本機執行（不該出現 verify.sh 的 hi）
out=$(bash "$PW" verify "$WD" 2>&1); rc=$?
chk "verify 缺 --by 被拒" 1 "$rc" "必須 --by" "$out"
if printf '%s' "$out" | grep -q '^hi$'; then
  echo "FAIL: verify 缺 --by 不該本機執行"; fails=$((fails+1))
else
  echo "ok: verify 缺 --by 未本機執行"
fi

# 6. 不在 herdr 時 roles exit 3
out=$(env -u HERDR_ENV bash "$PW" roles 2>&1); rc=$?
chk "不在 herdr roles exit 3" 3 "$rc" "不在 herdr：請改用你環境中的非 herdr 派工機制" "$out"

# 7. b/c：正常 send 帶 wait/timeout、固定前景 tail，並記 .executor
rm -f "$T/prompt-log" "$WD/task/.executor"
out=$(bash "$PW" send w9:p2 "$WD" 2>&1); rc=$?
chk "正常 send rc=0" 0 "$rc" "確認開始動" "$out"
chk "send 帶 --wait" 0 0 "--wait" "$(cat "$T/prompt-log" 2>/dev/null)"
chk "send 帶 --timeout 60000" 0 0 "--timeout 60000" "$(cat "$T/prompt-log" 2>/dev/null)"
chk "send 訊息含前景完成 tail" 0 0 "在本 pane 前景完成，不得派背景 dispatcher 或子代理；做不完就寫出已完成部分並回報" "$(cat "$T/prompt-log" 2>/dev/null)"
if [ "$(cat "$WD/task/.executor" 2>/dev/null)" = "w9:p2" ]; then
  echo "ok: .executor 記錄執行者"
else
  echo "FAIL: .executor 內容不是 w9:p2"; fails=$((fails+1))
fi

# 8. stalled 不自動重送（prompt 只叫一次）且印診斷
rm -f "$T/prompt-log"
export STUB_MODE=stalled; out=$(bash "$PW" send w9:p2 "$WD" 2>&1); rc=$?; export STUB_MODE=ok
chk "stalled rc=2" 2 "$rc" "不准自動重送" "$out"
n=$(grep -c "^PWCALL " "$T/prompt-log" 2>/dev/null)
if [ "${n:-0}" = "1" ]; then echo "ok: stalled prompt 只送一次"; else echo "FAIL: stalled prompt 只送一次（次數 ${n:-0}）"; fails=$((fails+1)); fi

# 9. blocked 拒送並提示回報使用者，不自動答框
export STUB_MODE=blocked; out=$(bash "$PW" send w9:p2 "$WD" 2>&1); rc=$?; export STUB_MODE=ok
chk "blocked rc=2" 2 "$rc" "不自動回答對話框" "$out"
chk "blocked 提示回報使用者" 0 0 "回報使用者" "$out"

# 10. roles 正常輸出同 workspace 不含其他 workspace
out=$(bash "$PW" roles 2>&1); rc=$?
chk "roles rc=0" 0 "$rc" "w9:p2" "$out"
if printf '%s' "$out" | grep -q 'w8:p1'; then
  echo "FAIL: roles 列出不屬同 workspace 的 w8:p1"; fails=$((fails+1))
else
  echo "ok: roles 不含其他 workspace"
fi

# 11. --inline 內文缺驗收被拒
echo "沒有驗收二字的工單" > "$T/badinline.md"
out=$(bash "$PW" send w9:p2 "$WD" --inline "$T/badinline.md" 2>&1); rc=$?
chk "--inline 缺驗收被拒" 1 "$rc" "缺「## 驗收」或 verify" "$out"

# 12. --inline 正常可送（含 verify 字樣）且 tail 一樣存在
printf '工單\n## 驗收\nbash task/verify.sh\n' > "$T/okinline.md"
rm -f "$T/prompt-log"
out=$(bash "$PW" send w9:p2 "$WD" --inline "$T/okinline.md" 2>&1); rc=$?
chk "--inline 正常送出" 0 "$rc" "確認開始動" "$out"
chk "--inline 訊息含先存 SPEC" 0 0 "存成" "$(cat "$T/prompt-log" 2>/dev/null)"
chk "--inline 訊息含前景 tail" 0 0 "在本 pane 前景完成" "$(cat "$T/prompt-log" 2>/dev/null)"

# 13. --queue 是真排隊：working 時先 agent wait，未停下前不呼叫 agent prompt
rm -f "$T/prompt-log" "$T/wait-log" "$T/wait-release" "$T/p3-done" "$T/p3-blocked" "$T/q.out"
STUB_WAIT_GATE=1 bash "$PW" send w9:p3 "$WD" --queue --queue-timeout 5 >"$T/q.out" 2>&1 &
qpid=$!
for i in $(seq 1 20); do [ -s "$T/wait-log" ] && break; sleep 0.05; done
if [ -e "$T/prompt-log" ]; then
  echo "FAIL: --queue 在 working 時立刻呼叫 agent prompt"; fails=$((fails+1))
else
  echo "ok: --queue working 時未立刻呼叫 agent prompt"
fi
if [ -s "$T/wait-log" ]; then echo "ok: --queue 先呼叫 agent wait"; else echo "FAIL: --queue 未呼叫 agent wait"; fails=$((fails+1)); fi
touch "$T/wait-release" "$T/p3-done"
wait "$qpid"; rc=$?
out=$(cat "$T/q.out" 2>/dev/null)
chk "--queue 對方停下後送出" 0 "$rc" "排隊等待結束，工單已送出" "$out"
chk "--queue 保留忙碌提示" 0 0 "已排隊，對方目前在忙" "$out"
if printf '%s' "$out" | grep -q '確認開始動'; then
  echo "FAIL: --queue 不該印確認開始動"; fails=$((fails+1))
else
  echo "ok: --queue 不印確認開始動"
fi
if [ "$(cat "$WD/task/.executor" 2>/dev/null)" = "w9:p3" ]; then
  echo "ok: queue 也更新 .executor"
else
  echo "FAIL: queue 未更新 .executor"; fails=$((fails+1))
fi

# 13b. --queue 等到 blocked：不送，印畫面
rm -f "$T/prompt-log" "$T/wait-log" "$T/wait-release" "$T/p3-done" "$T/p3-blocked" "$T/q.out"
STUB_WAIT_GATE=1 bash "$PW" send w9:p3 "$WD" --queue --queue-timeout 5 >"$T/q.out" 2>&1 &
qpid=$!
for i in $(seq 1 20); do [ -s "$T/wait-log" ] && break; sleep 0.05; done
touch "$T/wait-release" "$T/p3-blocked"
wait "$qpid"; rc=$?
out=$(cat "$T/q.out" 2>/dev/null)
chk "--queue 等到 blocked rc=2" 2 "$rc" "停在 blocked，未送出" "$out"
chk "--queue blocked 印畫面" 0 0 "line2 測試輸出" "$out"
if [ -e "$T/prompt-log" ]; then
  echo "FAIL: blocked 時不該呼叫 agent prompt"; fails=$((fails+1))
else
  echo "ok: blocked 時未送出"
fi
rm -f "$T/p3-blocked"

# 14. d：驗收者不得是 executor
out=$(bash "$PW" verify "$WD" --by w9:p3 2>&1); rc=$?
chk "verify by  executor 被拒" 1 "$rc" "執行者與驗收者分開" "$out"

# 15. d：驗收者不得是 planner 自己
printf 'w9:p3\n' > "$WD/task/.executor"
out=$(bash "$PW" verify "$WD" --by w9:p1 2>&1); rc=$?
chk "verify by planner 被拒" 1 "$rc" "不能是 planner 自己" "$out"

# 16. d：合法驗收者收到驗收單，內容要求 verify.out、最後一行與 rc
rm -f "$T/prompt-log"
out=$(bash "$PW" verify "$WD" --by w9:p2 2>&1); rc=$?
chk "verify 送驗收單 rc=0" 0 "$rc" "pw result" "$out"
chk "驗收單含 verify.out" 0 0 "verify.out" "$(cat "$T/prompt-log" 2>/dev/null)"
chk "驗收單含 tail -1" 0 0 "tail -1" "$(cat "$T/prompt-log" 2>/dev/null)"
chk "驗收單含 rc" 0 0 "rc:" "$(cat "$T/prompt-log" 2>/dev/null)"

# 17. d：pw result 只讀 verify.out 最後一行
printf '第一行\nW2A-PASS\n' > "$WD/task/verify.out"
out=$(bash "$PW" result "$WD" 2>&1); rc=$?
chk "pw result 讀最後一行" 0 "$rc" "W2A-PASS" "$out"
if [ "$out" = "W2A-PASS" ]; then echo "ok: result 不多印"; else echo "FAIL: result 應只印最後一行"; fails=$((fails+1)); fi

# 18. e：spawn 預設只印指令不執行
rm -f "$T/split-log" "$T/start-log"
out=$(bash "$PW" spawn 2>&1); rc=$?
chk "spawn 預設 rc=0" 0 "$rc" "herdr pane split --current --direction right" "$out"
chk "spawn 提醒同意才 yes" 0 0 "只有使用者同意" "$out"
if [ -e "$T/split-log" ] || [ -e "$T/start-log" ]; then
  echo "FAIL: spawn 預設不該執行 split/start"; fails=$((fails+1))
else
  echo "ok: spawn 預設未執行"
fi

# 19. e：spawn --yes 才執行 split + agent start
out=$(bash "$PW" spawn --yes 2>&1); rc=$?
chk "spawn --yes rc=0" 0 "$rc" "已開 worker pane：w9:p4" "$out"
chk "spawn --yes 有 split" 0 0 "PWSPLIT" "$(cat "$T/split-log" 2>/dev/null)"
chk "spawn --yes 有 agent start" 0 0 "--pane w9:p4" "$(cat "$T/start-log" 2>/dev/null)"

# 20. pw env 印出可 eval 的中性提示（公開版不綁本機 guard）
out=$(bash "$PW" env 2>&1); rc=$?
chk "pw env rc=0" 0 "$rc" "no local guard policy is bundled" "$out"
printf %s "$out" | grep -q "^#" && echo "ok: env 輸出可 eval 的註解" || { echo "FAIL: env 輸出不是可 eval 註解"; fails=$((fails+1)); }

# 21. scope 送出後記到 active/<pane>
rm -rf "$HERDR_PW_ACTIVE_DIR"
out=$(bash "$PW" send w9:p2 "$WD" 2>&1); rc=$?
chk "scope 無重疊可送" 0 "$rc" "確認開始動" "$out"
if grep -q '^/tmp/w2c-scope-a$' "$HERDR_PW_ACTIVE_DIR/w9:p2" 2>/dev/null; then
  echo "ok: scope 記到 active/pane"
else
  echo "FAIL: scope 未記到 active/pane"; fails=$((fails+1))
fi

# 22. scope 與其他 working worker 重疊：拒送
mkdir -p "$HERDR_PW_ACTIVE_DIR"
printf '/tmp/w2c-scope-a\n' > "$HERDR_PW_ACTIVE_DIR/w9:p3"
out=$(bash "$PW" send w9:p2 "$WD" 2>&1); rc=$?
chk "scope 重疊拒送" 1 "$rc" "scope 與進行中工單重疊" "$out"
chk "scope 拒送說明單一 worker" 0 0 "同一檔/目錄同一時間只交給一個 worker" "$out"
rm -rf "$HERDR_PW_ACTIVE_DIR"

# 23. claim/release 寫與清 planner 狀態
rm -f "$PLANNER_LOCK_STATE"
out=$(bash "$PW" claim 2>&1); rc=$?
chk "pw claim rc=0" 0 "$rc" "已 claim planner：w9:p1" "$out"
if [ "$(cat "$PLANNER_LOCK_STATE" 2>/dev/null)" = "w9:p1" ]; then echo "ok: claim 寫狀態"; else echo "FAIL: claim 未寫狀態"; fails=$((fails+1)); fi
out=$(bash "$PW" release 2>&1); rc=$?
chk "pw release rc=0" 0 "$rc" "已 release planner：w9:p1" "$out"
if [ ! -e "$PLANNER_LOCK_STATE" ]; then echo "ok: release 清狀態"; else echo "FAIL: release 未清狀態"; fails=$((fails+1)); fi

echo
if [ "$fails" -gt 0 ]; then
  echo "PW-TEST-FAIL（$fails 項）"
  exit 1
fi
echo "PW-TEST-PASS"
