#!/bin/bash
# pw.sh — herdr planner-worker 派工工具（planner 用，只用 herdr 0.9.5 原生 agent 子指令）
# 身分一律用 $HERDR_PANE_ID / $HERDR_WORKSPACE_ID，pane ID 從 agent list JSON 解析；
# 不靠 focused、不靠 tab 標籤、不從側欄順序推 ID。
set -u

die() { echo "pw: $*" >&2; exit 1; }

need_herdr() {
  [ "${HERDR_ENV:-}" = "1" ] && return 0
  echo "不在 herdr：請改用你環境中的非 herdr 派工機制" >&2
  exit 3
}

check_protocol() {
  local st
  st="$(herdr status 2>/dev/null)" || { echo "pw: 警告：herdr status 失敗，server 可能沒跑（不自動重啟）" >&2; return 0; }
  printf '%s\n' "$st" | grep -q 'endpoint_compatible: *yes' || \
    echo "pw: 警告：client/server protocol 可能不一致（不自動升級或重啟 server）：" >&2
  printf '%s\n' "$st" | grep -q 'endpoint_compatible: *yes' || printf '%s\n' "$st" >&2
}

# herdr agent list 的 JSON 取同 workspace 其他 pane：pane_id<TAB>agent<TAB>status
list_others() {
  herdr agent list 2>/dev/null | python3 -c '
import json, sys, os
me = os.environ.get("HERDR_PANE_ID", "")
ws = os.environ.get("HERDR_WORKSPACE_ID", "")
try:
    data = json.load(sys.stdin)
    agents = data.get("result", {}).get("agents", [])
except Exception:
    sys.exit(0)
for a in agents:
    if a.get("workspace_id") == ws and a.get("pane_id") != me:
        print("%s\t%s\t%s" % (a.get("pane_id", "?"), a.get("agent", "?"), a.get("agent_status", "?")))
'
}

pane_status() {
  herdr agent list 2>/dev/null | python3 -c '
import json, sys
target = sys.argv[1]
try:
    data = json.load(sys.stdin)
    agents = data.get("result", {}).get("agents", [])
except Exception:
    sys.exit(0)
for a in agents:
    if a.get("pane_id") == target:
        print(a.get("agent_status", "unknown"))
        break
' "$1"
}

idle_workers_except() {
  list_others | awk -F '\t' -v target="$1" '$1 != target && ($3 == "idle" || $3 == "done") { print $1 }'
}

read_pane() {
  herdr agent read "$1" --source recent-unwrapped --lines 80 2>/dev/null
}

cmd_roles() {
  need_herdr
  check_protocol
  echo "herdr 注入的環境變數（只印名稱）：HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID"
  echo "自己 pane：${HERDR_PANE_ID:-unknown}（workspace ${HERDR_WORKSPACE_ID:-unknown}）"
  echo "同 workspace 其他 agent pane（id	agent	status）："
  list_others
}

foreground_tail() {
  printf '\n\n在本 pane 前景完成，不得派背景 dispatcher 或子代理；做不完就寫出已完成部分並回報'
}

build_msg() {
  local workdir="$1" inline_text="$2"
  if [ -n "$inline_text" ]; then
    cat <<EOF
你是唯一執行者。工單全文在本則訊息末尾，第一步先 mkdir -p "$workdir/task" 並把工單全文存成 "$workdir/task/SPEC.md"，然後照做：
1. 讀 SPEC 照做；只能改 "$workdir/task/scope.txt" 列的路徑，其餘一律不准動。
2. 每一步把指令與輸出邊做邊寫進產出檔。
3. 限時 12 分鐘；來不及做完就把已完成部分寫出、未完成標「未查」。
4. 最後跑 bash "$workdir/task/verify.sh"，把輸出原文貼在回覆；沒過就照實說，不要假裝完成。

──── 工單全文 ────
$inline_text
EOF
    foreground_tail
  else
    cat <<EOF
你是唯一執行者。工單在 "$workdir/task/SPEC.md"：
1. 讀 SPEC 照做；只能改 "$workdir/task/scope.txt" 列的路徑，其餘一律不准動。
2. 每一步把指令與輸出邊做邊寫進產出檔。
3. 限時 12 分鐘；來不及做完就把已完成部分寫出、未完成標「未查」。
4. 最後跑 bash "$workdir/task/verify.sh"，把輸出原文貼在回覆；沒過就照實說，不要假裝完成。
EOF
    foreground_tail
  fi
}

# prompt 失敗時的診斷輸出（不自動重送：timeout 不證明沒送達）
diag_pane() {
  echo "── herdr agent get $1：" >&2
  herdr agent get "$1" 2>&1 >&2
  echo "── $1 最近畫面：" >&2
  read_pane "$1" | grep . | tail -15 >&2
}

busy_guidance() {
  local pane="$1" idle="$2"
  if [ -n "$idle" ]; then
    echo "pw: 拒送：$pane 正在 working；改派 $idle" >&2
    return 1
  fi
  cat >&2 <<EOF
pw: 拒送：$pane 正在 working，且同 workspace 全部 worker 都在忙。
請 planner 先問使用者三選一：
(1) --queue 排在某 worker 後面（仍可見）
(2) 開新 worker pane：pw spawn（需使用者同意才 --yes）
(3) --background 背景派工（不建議，失去可見性；pw 不代執行背景 dispatcher）
EOF
  return 1
}

active_dir() {
  printf '%s' "${HERDR_PW_ACTIVE_DIR:-$HOME/.local/state/herdr-pw/active}"
}

paths_overlap() {
  local a="${1%/}" b="${2%/}"
  [ -n "$a" ] && [ -n "$b" ] || return 1
  [ "$a" = "$b" ] && return 0
  case "$b" in "$a"/*) return 0 ;; esac
  case "$a" in "$b"/*) return 0 ;; esac
  return 1
}

prune_active() {
  local dir f owner st
  dir="$(active_dir)"
  [ -d "$dir" ] || return 0
  for f in "$dir"/*; do
    [ -f "$f" ] || continue
    owner="${f##*/}"
    st="$(pane_status "$owner")"
    case "$st" in
      ""|idle|done) rm -f "$f" ;;
    esac
  done
}

check_scope_overlap() {
  local pane="$1" workdir="$2" queue="$3"
  local scope="$workdir/task/scope.txt" dir f owner new old
  [ -f "$scope" ] || return 0
  prune_active
  dir="$(active_dir)"
  [ -d "$dir" ] || return 0
  while IFS= read -r new || [ -n "$new" ]; do
    case "$new" in ''|\#*) continue ;; esac
    for f in "$dir"/*; do
      [ -f "$f" ] || continue
      owner="${f##*/}"
      [ "$owner" = "$pane" ] && [ "$queue" = "1" ] && continue
      while IFS= read -r old || [ -n "$old" ]; do
        case "$old" in ''|\#*) continue ;; esac
        if paths_overlap "$new" "$old"; then
          die "scope 與進行中工單重疊：$new ↔ ${old}（佔用 pane ${owner}）；同一檔/目錄同一時間只交給一個 worker"
        fi
      done < "$f"
    done
  done < "$scope"
}

record_scope() {
  local pane="$1" workdir="$2"
  local scope="$workdir/task/scope.txt" dir
  [ -f "$scope" ] || return 0
  dir="$(active_dir)"
  mkdir -p "$dir" 2>/dev/null || return 0
  {
    echo "# workdir=$workdir"
    grep -v '^[[:space:]]*#' "$scope" 2>/dev/null | sed '/^[[:space:]]*$/d'
  } > "$dir/$pane"
}

cmd_send() {
  need_herdr
  local pane="${1:-}" workdir="${2:-}"
  shift 2 2>/dev/null || die "用法：pw send <pane> <工作目錄> [--queue] [--inline <file|->]"
  [ -n "$pane" ] && [ -n "$workdir" ] || die "用法：pw send <pane> <工作目錄> [--queue] [--inline <file|->]"
  local queue=0 queue_timeout=900 inline_src=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --queue) queue=1 ;;
      --queue-timeout) queue_timeout="${2:-}"; shift ;;
      --inline) inline_src="${2:-}"; shift ;;
      --background) die "--background 不是可見 worker 派工；請先問使用者，並由 planner 另走背景派工機制" ;;
      *) die "未知參數：$1" ;;
    esac
    shift
  done
  [ "$pane" != "${HERDR_PANE_ID:-}" ] || die "拒送：目標 $pane 是自己"
  case "$queue_timeout" in ''|*[!0-9]*) die "--queue-timeout 要是秒數" ;; esac
  local inline_text=""
  if [ -n "$inline_src" ]; then
    if [ "$inline_src" = "-" ]; then
      inline_text="$(cat)"
    else
      [ -f "$inline_src" ] || die "--inline 檔案不存在：$inline_src"
      inline_text="$(cat "$inline_src")"
    fi
    printf '%s' "$inline_text" | grep -q '## 驗收\|verify' || die "--inline 內文缺「## 驗收」或 verify 指令"
    local bytes
    bytes=$(printf '%s' "$inline_text" | wc -c | tr -d ' ')
    [ "$bytes" -gt 8192 ] && echo "pw: 警告：inline 工單 ${bytes}B > 8KB，建議改成請 worker 讀檔（agent prompt 雖用 bracketed paste 不受 canonical line 限制，但長文還是走檔案穩）" >&2
  else
    [ -f "$workdir/task/SPEC.md" ] || die "缺 $workdir/task/SPEC.md（或用 --inline）"
    [ -f "$workdir/task/verify.sh" ] || die "缺 $workdir/task/verify.sh（或用 --inline）"
  fi
  local st idle
  st="$(pane_status "$pane")"
  case "$st" in
    idle|done) ;;
    working)
      if [ "$queue" != "1" ]; then
        idle="$(idle_workers_except "$pane" | head -1)"
        busy_guidance "$pane" "$idle" || exit 1
      fi
      ;;
    "") die "查不到 pane：$pane" ;;
    *) die "拒送：$pane 狀態是 ${st}（只收 idle/done；working 需依忙碌規則）" ;;
  esac
  local queued=0 waitout waitrc waitms
  if [ "$st" = "working" ] && [ "$queue" = "1" ]; then
    echo "已排隊，對方目前在忙；本機等待對方停下後才送（planner 端請用 run_in_background）"
    waitms=$((queue_timeout * 1000))
    waitout="$(herdr agent wait "$pane" --until done --until idle --until blocked --timeout "$waitms" 2>&1)" && waitrc=0 || waitrc=$?
    if [ "$waitrc" -ne 0 ]; then
      echo "pw: 排隊等待逾時或失敗（rc=${waitrc}），未送出：$waitout" >&2
      return 2
    fi
    st="$(pane_status "$pane")"
    case "$st" in
      idle|done) ;;
      blocked)
        echo "pw: $pane 停在 blocked，未送出。最近畫面：" >&2
        read_pane "$pane" | grep . | tail -15 >&2
        return 2
        ;;
      *) die "排隊等待結束但 $pane 狀態是 ${st:-unknown}，未送出" ;;
    esac
    queued=1
  fi
  check_scope_overlap "$pane" "$workdir" "$queue"
  local out rc
  out="$(herdr agent prompt "$pane" "$(build_msg "$workdir" "$inline_text")" --wait --until working --until blocked --timeout 60000 2>&1)" && rc=0 || rc=$?
  printf '%s\n' "$out"
  if [ $rc -ne 0 ]; then
    if printf '%s' "$out" | grep -q 'agent_blocked'; then
      echo "pw: $pane 卡在核准/提問對話框（agent_blocked），pw 不自動回答對話框。畫面如上；請回報使用者。" >&2
      diag_pane "$pane"
      return 2
    fi
    if printf '%s' "$out" | grep -q 'agent_prompt_stalled\|timeout'; then
      echo "pw: $out" >&2
      echo "pw: 未確認對方開始動；timeout/ stalled 不證明沒送達，不准自動重送。診斷如下，請 planner 判斷：" >&2
      diag_pane "$pane"
      return 2
    fi
    die "herdr agent prompt 失敗（rc=${rc}）"
  fi
  mkdir -p "$workdir/task" 2>/dev/null || true
  printf '%s\n' "$pane" > "$workdir/task/.executor" || die "送出了但無法寫 $workdir/task/.executor"
  record_scope "$pane" "$workdir"
  if [ "$queued" = "1" ]; then
    echo "排隊等待結束，工單已送出且對方開始處理"
  else
    echo "已送 $pane 且確認開始動（working/blocked）"
  fi
}

cmd_wait() {
  need_herdr
  local timeout=""
  local panes=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --timeout) timeout="${2:-}"; shift 2 ;;
      *) panes="$panes $1"; shift ;;
    esac
  done
  [ -n "${panes# }" ] || die "用法：pw wait <pane>... [--timeout 秒]"
  local ms=""
  [ -n "$timeout" ] && ms=$((timeout * 1000))
  local p rc_all=0
  for p in $panes; do
    if [ -n "$ms" ]; then
      herdr agent wait "$p" --until done --until idle --until blocked --timeout "$ms" >/dev/null 2>&1
    else
      herdr agent wait "$p" --until done --until idle --until blocked >/dev/null 2>&1
    fi
    local rc=$?
    echo "== ${p}（wait rc=${rc}）最後 12 行非空輸出："
    read_pane "$p" | grep . | tail -12
    [ $rc -eq 0 ] || rc_all=1
  done
  echo "提示：idle/done 不等於完成（herdr issue #5024 #4511 #2354；可能有未辨識核准框或背景子代理仍在跑）；以獨立驗收為準。"
  return $rc_all
}

cmd_verify() {
  need_herdr
  local workdir="${1:-}"
  shift 2>/dev/null || true
  [ -n "$workdir" ] || die "用法：pw verify <工作目錄> --by <pane>"
  local by=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --by) by="${2:-}"; shift ;;
      *) die "未知參數：$1" ;;
    esac
    shift
  done
  [ -n "$by" ] || die "pw verify 必須 --by <pane>；planner 不本機執行驗收"
  [ -f "$workdir/task/verify.sh" ] || die "缺 $workdir/task/verify.sh"
  [ "$by" != "${HERDR_PANE_ID:-}" ] || die "--by 不能是 planner 自己"
  local executor=""
  [ -f "$workdir/task/.executor" ] && executor="$(cat "$workdir/task/.executor" 2>/dev/null)"
  [ -z "$executor" ] || [ "$by" != "$executor" ] || die "--by 不能是執行者 ${executor}（執行者與驗收者分開）"
  local prompt
  prompt=$(cat <<EOF
請獨立驗收，不要改任何檔。在前景執行：
verify_script="$workdir/task/verify.sh"
bash "\$verify_script" > "$workdir/task/verify.out" 2>&1
rc=\$?
last=\$(tail -1 "$workdir/task/verify.out" 2>/dev/null)
只回兩行：
last: \$last
rc: \$rc
EOF
)
  herdr agent prompt "$by" "$prompt" >/dev/null 2>&1 || die "herdr agent prompt 失敗"
  echo "已送驗收單給 ${by}；之後用 pw result $workdir 讀 verify.out 最後一行（ack 不代表完成）"
}

cmd_result() {
  local workdir="${1:-}"
  [ -n "$workdir" ] || die "用法：pw result <工作目錄>"
  [ -f "$workdir/task/verify.out" ] || die "缺 $workdir/task/verify.out"
  tail -1 "$workdir/task/verify.out"
}

cmd_read() {
  need_herdr
  [ -n "${1:-}" ] || die "用法：pw read <pane>"
  read_pane "$1" | grep . | tail -15
}

cmd_nudge() {
  need_herdr
  [ -n "${1:-}" ] || die "用法：pw nudge <pane>"
  herdr agent prompt "$1" "先停手：把目前成果寫進產出檔，未完成標未查，回報卡在哪" >/dev/null 2>&1 || die "herdr agent prompt 失敗"
  echo "已 nudge $1"
}

cmd_env() {
  echo "# herdr-pw: no local guard policy is bundled; disable conflicting write-blocking hooks in worker panes."
}

planner_state_file() {
  printf '%s' "${PLANNER_LOCK_STATE:-$HOME/.local/state/herdr-pw/planner}"
}

cmd_claim() {
  need_herdr
  local f dir
  f="$(planner_state_file)"
  dir="$(dirname "$f")"
  mkdir -p "$dir" || die "無法建立 $dir"
  printf '%s\n' "${HERDR_PANE_ID:-}" > "$f" || die "無法寫 $f"
  echo "已 claim planner：${HERDR_PANE_ID:-unknown}（planner-lock 生效條件齊時只規劃監督）"
}

cmd_release() {
  need_herdr
  local f cur
  f="$(planner_state_file)"
  if [ -f "$f" ]; then
    cur="$(cat "$f" 2>/dev/null)"
    if [ "$cur" = "${HERDR_PANE_ID:-}" ]; then
      rm -f "$f" || die "無法移除 $f"
      echo "已 release planner：$cur"
    else
      die "planner lock 屬於 ${cur:-unknown}，不是本 pane，拒絕 release"
    fi
  else
    echo "本來就沒有 planner lock"
  fi
}

pane_ids() {
  herdr pane list 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
def walk(x):
    if isinstance(x, dict):
        v = x.get("pane_id") or x.get("id")
        if isinstance(v, str) and ":" in v:
            print(v)
        for y in x.values(): walk(y)
    elif isinstance(x, list):
        for y in x: walk(y)
walk(data)
' | sort -u
}

extract_pane_id() {
  printf '%s\n' "$1" | grep -oE '[A-Za-z0-9_-]+:p[0-9]+' | head -1
}

cmd_spawn() {
  need_herdr
  local yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes) yes=1 ;;
      *) die "未知參數：$1" ;;
    esac
    shift
  done
  echo "開新 worker pane 指令："
  echo "  herdr pane split --current --direction right --cwd \"$PWD\" --no-focus"
  echo "  herdr agent start <name> --kind claude --pane <new-pane>"
  if [ "$yes" != "1" ]; then
    echo "預設不執行；只有使用者同意才加 --yes。"
    return 0
  fi
  local before after out newpane startout
  before="$(pane_ids)"
  out="$(herdr pane split --current --direction right --cwd "$PWD" --no-focus 2>&1)" || die "herdr pane split 失敗：$out"
  printf '%s\n' "$out"
  newpane="$(extract_pane_id "$out")"
  if [ -z "$newpane" ]; then
    after="$(pane_ids)"
    newpane="$(comm -13 <(printf '%s\n' "$before" | sort -u) <(printf '%s\n' "$after" | sort -u) | head -1)"
  fi
  [ -n "$newpane" ] || die "pane 已開但找不到 new pane id；請用 herdr pane list 確認後手動 agent start"
  startout="$(herdr agent start "pw-worker-$newpane" --kind claude --pane "$newpane" 2>&1)" || die "herdr agent start 失敗：$startout"
  printf '%s\n' "$startout"
  echo "已開 worker pane：$newpane"
}

case "${1:-}" in
  env) shift; cmd_env "$@" ;;
  roles) shift; cmd_roles "$@" ;;
  send) shift; cmd_send "$@" ;;
  wait) shift; cmd_wait "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  result) shift; cmd_result "$@" ;;
  read) shift; cmd_read "$@" ;;
  nudge) shift; cmd_nudge "$@" ;;
  spawn) shift; cmd_spawn "$@" ;;
  claim) shift; cmd_claim "$@" ;;
  release) shift; cmd_release "$@" ;;
  *) echo "用法：pw <env|roles|send|wait|verify|result|read|nudge|spawn|claim|release> ..." >&2; exit 64 ;;
esac
