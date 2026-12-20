#!/usr/bin/env bash
# planner-lock-test.sh：暫存狀態檔（PLANNER_LOCK_STATE 覆寫），不碰真實狀態檔。
set -u
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
HOOK="$SCRIPT_DIR/planner-lock.mjs"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export PLANNER_LOCK_STATE="$T/planner"
fails=0

run() { # run <pane> <tool> <command或空>
  local pane="$1" tool="$2" cmd="${3:-}"
  local payload
  if [ -n "$cmd" ]; then
    payload=$(python3 -c "import json,sys;print(json.dumps({'tool_name':sys.argv[1],'tool_input':{'command':sys.argv[2]},'cwd':'/tmp'}))" "$tool" "$cmd")
  else
    payload=$(python3 -c "import json,sys;print(json.dumps({'tool_name':sys.argv[1],'tool_input':{'file_path':'/tmp/x.txt'},'cwd':'/tmp'}))" "$tool")
  fi
  HERDR_ENV=1 HERDR_PANE_ID="$pane" HERDR_WORKSPACE_ID=w9 node "$HOOK" <<<"$payload" 2>/dev/null
}

chk() { # chk <描述> <want: deny|allow> <實際輸出>
  local desc="$1" want="$2" out="$3"
  local got=allow
  printf '%s' "$out" | grep -q '"permissionDecision":"deny"' && got=deny
  if [ "$got" = "$want" ]; then echo "ok: ${desc}"
  else echo "FAIL: ${desc}（要 ${want} 實得 ${got}）"; fails=$((fails+1)); fi
}

# 1. 未 claim（無狀態檔）：全放行
chk "未 claim Write 放行" allow "$(run w9:p1 Write)"
chk "未 claim bash verify 放行" allow "$(run w9:p1 Bash 'bash task/verify.sh')"

# 2. claim 後（狀態檔內容＝w9:p1）
printf 'w9:p1' > "$PLANNER_LOCK_STATE"
chk "claim 後 Write 擋" deny "$(run w9:p1 Write)"
chk "claim 後 Edit 擋" deny "$(run w9:p1 Edit)"
chk "claim 後 Agent 擋" deny "$(run w9:p1 Agent)"
chk "claim 後 bash verify.sh 擋" deny "$(run w9:p1 Bash 'bash task/verify.sh')"
chk "claim 後 echo 重導向擋" deny "$(run w9:p1 Bash 'echo x > f')"
chk "claim 後 tee 擋" deny "$(run w9:p1 Bash 'echo x | tee f')"
chk "claim 後 rm 擋" deny "$(run w9:p1 Bash 'rm -f x')"
chk "claim 後 mkdir 擋" deny "$(run w9:p1 Bash 'mkdir -p x')"
chk "claim 後 git commit 擋" deny "$(run w9:p1 Bash 'git commit -m x')"
chk "claim 後 python 腳本擋" deny "$(run w9:p1 Bash 'python3 task/verify.py')"
chk "claim 後 pw verify 無 --by 擋" deny "$(run w9:p1 Bash 'bash scripts/pw.sh verify /tmp/x')"
chk "herdr agent list 放行" allow "$(run w9:p1 Bash 'herdr agent list')"
chk "pw.sh send 放行" allow "$(run w9:p1 Bash 'bash scripts/pw.sh send w9:p2 /tmp/x --inline -')"
chk "pw verify --by 放行" allow "$(run w9:p1 Bash 'bash scripts/pw.sh verify /tmp/x --by w9:p3')"
chk "pw claim 放行" allow "$(run w9:p1 Bash 'bash scripts/pw.sh claim')"
chk "pw release 放行" allow "$(run w9:p1 Bash 'bash scripts/pw.sh release')"
chk "cat 放行" allow "$(run w9:p1 Bash 'cat /tmp/x.txt')"
chk "管線唯讀放行" allow "$(run w9:p1 Bash 'cat /tmp/x.txt | grep foo | wc -l')"
chk "sed -n 放行" allow "$(run w9:p1 Bash 'sed -n 1,5p /tmp/x.txt')"
chk "sed 無 -n 擋" deny "$(run w9:p1 Bash 'sed s/a/b/ /tmp/x.txt')"
chk "git log 放行" allow "$(run w9:p1 Bash 'git log --oneline -3')"
chk "launchctl print 放行" allow "$(run w9:p1 Bash 'launchctl print gui/501/x')"
chk "awk 無重導向放行" allow "$(run w9:p1 Bash 'awk 1 /tmp/x.txt')"
chk "jq 放行" allow "$(run w9:p1 Bash 'jq . /tmp/x.json')"
chk "for+背景 herdr+wait 放行" allow "$(run w9:p1 Bash 'for p in a b; do herdr agent wait $p & done; wait')"
chk "while true 監督迴圈放行" allow "$(run w9:p1 Bash 'while true; do herdr agent list; sleep 5; done')"
chk "if/then/fi 放行" allow "$(run w9:p1 Bash 'if true; then herdr agent list; fi')"
chk "echo date substitution 放行" allow "$(run w9:p1 Bash 'echo $(date +%T)')"
chk "echo 其他 substitution 擋" deny "$(run w9:p1 Bash 'echo $(rm x)')"
chk "tail claude task output 放行" allow "$(run w9:p1 Bash 'tail -20 /private/tmp/claude-test/abc/tasks/x.output')"
chk "grep claude task output 放行" allow "$(run w9:p1 Bash 'grep PASS /private/tmp/claude-test/*/tasks/x.output')"
chk "背景藏 rm 仍擋" deny "$(run w9:p1 Bash 'herdr agent list & rm -f x')"
chk "herdr 背景放行" allow "$(run w9:p1 Bash 'herdr agent list &')"
chk "stderr 複製不誤判" allow "$(run w9:p1 Bash 'grep x /tmp/f 2>&1')"

multi_prompt="herdr agent prompt w9:p2 '第一行
做到 <工作目錄> 100% 完成
第二行 50% <閒置pane>'"
chk "多行單引號工單含角括號百分號放行" allow "$(run w9:p1 Bash "$multi_prompt")"

heredoc_send="bash scripts/pw.sh send w9:p2 /tmp/x --inline - <<'EOF'
（工單全文：目錄、scope、每步寫產出檔、限時、最後跑 task/verify.sh 貼原文）
EOF"
chk "pw.sh send 加 heredoc 放行" allow "$(run w9:p1 Bash "$heredoc_send")"
chk "heredoc 內文藏 rm 不視為本機指令" allow "$(run w9:p1 Bash "bash scripts/pw.sh send w9:p2 /tmp/x --inline - <<'EOF'
rm -rf x
EOF")"
chk "單引號內重導向符號不視為重導向" allow "$(run w9:p1 Bash "herdr agent prompt w9:p2 'echo x > f 只是文字'")"
chk "單引號內 substitution 不視為本機執行" allow "$(run w9:p1 Bash "herdr agent prompt w9:p2 '請注意 \$(rm x) 只是文字'")"
chk "雙引號內 substitution 仍擋" deny "$(run w9:p1 Bash 'echo "$(rm x)"')"
chk "寫檔 fd 重導向仍擋" deny "$(run w9:p1 Bash 'echo x 2>f')"
chk "fd 複製到 stderr 放行" allow "$(run w9:p1 Bash 'echo x 1>&2')"
chk "無空白寫檔重導向仍擋" deny "$(run w9:p1 Bash 'echo x>f')"
quoted_fake_heredoc="herdr agent prompt w9:p2 'multi
<<EOF
'; rm -f x"
chk "引號內假 heredoc 不遮蔽後面真指令" deny "$(run w9:p1 Bash "$quoted_fake_heredoc")"

mkdir -p "$T/bin"
cat > "$T/bin/herdr" <<'SH'
#!/bin/bash
cat <<'JSON'
{"id":"cli:agent:list","result":{"agents":[{"pane_id":"w9:p1","workspace_id":"w9","agent":"claude","agent_status":"idle"},{"pane_id":"w9:p2","workspace_id":"w9","agent":"workerbot","agent_status":"done"},{"pane_id":"w9:p3","workspace_id":"w9","agent":"workerbot","agent_status":"working"},{"pane_id":"w1:p1","workspace_id":"w1","agent":"claude","agent_status":"idle"},{"pane_id":"w1:p7","workspace_id":"w1","agent":"workerbot","agent_status":"done"}]}}
JSON
SH
chmod +x "$T/bin/herdr"
oldpath=$PATH
PATH="$T/bin:$PATH"
out=$(run w9:p1 Write)
PATH=$oldpath
if printf '%s' "$out" | grep -q 'w9:p2' && ! printf '%s' "$out" | grep -q 'w1:p1' && ! printf '%s' "$out" | grep -q 'w1:p7'; then echo "ok: 閒置清單只含同 workspace 非 planner"; else echo "FAIL: 閒置清單跨 workspace 或含 planner"; fails=$((fails+1)); fi

# 3. 擋下訊息含 pw.sh send
out=$(run w9:p1 Write)
if printf '%s' "$out" | grep -q 'pw.sh send'; then echo "ok: 擋下訊息含 pw.sh send"; else echo "FAIL: 擋下訊息缺 pw.sh send"; fails=$((fails+1)); fi
printf '%s' "$out" | grep -q 'planner' && echo "ok: 訊息說明 planner 職責" || { echo "FAIL: 訊息缺 planner 說明"; fails=$((fails+1)); }

# 4. HERDR_PANE_ID 不同的 pane 不受影響
chk "其他 pane Write 放行" allow "$(run w9:p2 Write)"
chk "其他 pane rm 放行" allow "$(run w9:p2 Bash 'rm -f x')"

# 5. HERDR_ENV 不是 1 全放行
out=$(PLANNER_LOCK_STATE="$PLANNER_LOCK_STATE" HERDR_ENV= HERDR_PANE_ID=w9:p1 node "$HOOK" <<<'{"tool_name":"Write","tool_input":{"file_path":"/tmp/x"},"cwd":"/tmp"}' 2>/dev/null)
chk "非 herdr Write 放行" allow "$out"

echo
if [ "$fails" -gt 0 ]; then echo "PLANNER-LOCK-TEST-FAIL（${fails} 項）"; exit 1; fi
echo "PLANNER-LOCK-TEST-PASS"
