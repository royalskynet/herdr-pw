#!/usr/bin/env node
// planner-lock（W2b，使用者 12-20 要求焊死）：herdr planner pane 只規劃、監督、解卡。
// 生效條件（全部成立才管，否則一律放行）：HERDR_ENV=1、狀態檔存在且內容等於 $HERDR_PANE_ID。
// 狀態檔：$PLANNER_LOCK_STATE 覆寫（測試用），預設 ~/.local/state/herdr-pw/planner。
// 擋下訊息帶路：列閒置 worker＋可照抄的 pw.sh send --inline 範例；驗收用 pw verify --by。
// fail-open：髒 payload、例外 → exit 0。
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const HOME = os.homedir();
const PW = path.join(HOME, '.claude/skills/herdr-pw/scripts/pw.sh');
const stateFile = () => process.env.PLANNER_LOCK_STATE || path.join(HOME, '.local/state/herdr-pw/planner');

function lockActive() {
  if (process.env.HERDR_ENV !== '1') return false;
  const me = process.env.HERDR_PANE_ID;
  if (!me) return false;
  try { return fs.readFileSync(stateFile(), 'utf8').trim() === me.trim(); } catch { return false; }
}

function idleWorkers() {
  try {
    const out = execFileSync('herdr', ['agent', 'list'], { timeout: 5000, encoding: 'utf8' });
    const agents = JSON.parse(out)?.result?.agents ?? [];
    const me = process.env.HERDR_PANE_ID;
    const ws = process.env.HERDR_WORKSPACE_ID;
    if (!ws) return '（HERDR_WORKSPACE_ID 不明，無法安全列同 workspace worker）';
    const idle = agents.filter((a) => a.workspace_id === ws && a.pane_id !== me && /idle|done/.test(String(a.agent_status ?? '')))
      .map((a) => `${a.pane_id}（${a.agent ?? '?'}，${a.agent_status}）`);
    return idle.length ? idle.join('、') : '（目前同 workspace 沒有閒置 worker；用 herdr agent list 確認或請使用者加開）';
  } catch {
    return '（herdr agent list 查不到，請自行確認同 workspace 閒置 pane）';
  }
}

function blockMessage(what) {
  const list = idleWorkers();
  const firstIdle = list.startsWith('（') ? '<閒置pane>' : list.split('、')[0].split('（')[0];
  return [
    `planner-lock：這個 pane 是 planner，只規劃、監督、解卡——${what}屬於執行，不在你的職責內，被焊死擋下。`,
    `目前閒置的 worker：${list}`,
    '正確走法（可直接照抄，把工單全文放進 heredoc）：',
    `bash ${PW} send ${firstIdle} <工作目錄> --inline - <<'EOF'`,
    '（工單全文：目錄、scope、每步寫產出檔、限時、最後跑 task/verify.sh 貼原文）',
    'EOF',
    `驗收不要自己跑：bash ${PW} verify <工作目錄> --by <另一個worker>`,
    `監督用：bash ${PW} wait <pane> ／ bash ${PW} read <pane> ／卡住用 bash ${PW} nudge <pane>`,
    '解除鎖定（確定不再當 planner 時）：pw release',
  ].join('\n');
}

// ── Bash 指令分析 ─────────────────────────────────────────────
const READONLY = new Set(['cat', 'head', 'tail', 'grep', 'egrep', 'fgrep', 'rg', 'ls', 'wc', 'awk', 'ps', 'pgrep', 'date', 'jq', 'sed']);
const GIT_OK = new Set(['log', 'status', 'diff', 'show']);
const LAUNCHCTL_OK = new Set(['list', 'print']);
const PW_OK = new Set(['roles', 'send', 'wait', 'read', 'nudge', 'result', 'env', 'spawn', 'claim', 'release']);

function heredocDelims(line, initialQuote = null) {
  const found = [];
  let quote = initialQuote;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (quote) {
      if (ch === "\\" && quote !== "'") i++;
      else if (ch === quote) quote = null;
      continue;
    }
    if (ch === "'" || ch === '"') { quote = ch; continue; }
    if (ch === "\\") { i++; continue; }
    if (ch !== "<" || line[i + 1] !== "<" || line[i + 2] === "<") continue;
    let j = i + 2;
    let allowTabs = false;
    if (line[j] === "-") { allowTabs = true; j++; }
    while (/[ \t]/.test(line[j] ?? "")) j++;
    let delim = "", q = null;
    if (line[j] === "'" || line[j] === '"') q = line[j++];
    while (j < line.length && !/[\s|&;()<>`]/.test(line[j]) && line[j] !== q) delim += line[j++];
    if (delim) found.push({ delim, allowTabs });
    i = j;
  }
  return { found, quote };
}

function stripHeredocBodies(command) {
  const out = [];
  const pending = [];
  let quote = null;
  for (const line of String(command).split("\n")) {
    if (pending.length > 0) {
      const first = pending[0];
      const closing = first.allowTabs ? line.replace(/^\t+/, "") : line;
      if (closing === first.delim) pending.shift();
      continue;
    }
    out.push(line);
    const scan = heredocDelims(line, quote);
    quote = scan.quote;
    pending.push(...scan.found);
  }
  return out.join("\n");
}

function lexShell(command) {
  const segments = [];
  let tokens = [], current = "", quote = null, has = false;
  const endToken = () => {
    if (has) tokens.push({ value: current, redirect: false });
    current = ""; has = false;
  };
  const endSegment = () => {
    endToken();
    if (tokens.length > 0) segments.push(tokens);
    tokens = [];
  };
  const pushRedirect = (op) => {
    if (has && /^\d+$/.test(current)) { current = ""; has = false; }
    endToken();
    tokens.push({ value: op, redirect: true });
  };
  const text = stripHeredocBodies(command);
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (quote) {
      if (ch === "\\" && quote !== "'" && text[i + 1] !== undefined) {
        if (text[i + 1] !== "\n") { current += text[i]; current += text[i + 1]; }
        i++; has = true; continue;
      }
      if (ch === quote) quote = null;
      else { current += ch; has = true; }
      continue;
    }
    if (ch === "'" || ch === '"') { quote = ch; has = true; continue; }
    if (ch === "\\" && text[i + 1] !== undefined) {
      if (text[i + 1] !== "\n") current += text[++i];
      else i++;
      has = true; continue;
    }
    if (/[ \t\r]/.test(ch)) { endToken(); continue; }
    if (ch === "&" && text[i + 1] === ">") {
      let op = "&>"; i++;
      if (text[i + 1] === ">") op += text[++i];
      pushRedirect(op);
      continue;
    }
    if (/[|;&\n]/.test(ch)) { endSegment(); while (/[|;&\n\s]/.test(text[i + 1] ?? "")) i++; continue; }
    if (ch === "<" || ch === ">") {
      let op = ch;
      if (text[i + 1] === ch) op += text[++i];
      if (text[i + 1] === "&") {
        op += text[++i];
        let attached = "";
        while (/[0-9-]/.test(text[i + 1] ?? "")) attached += text[++i];
        if (attached) op += attached;
      } else if (ch === ">" && text[i + 1] === "|") {
        op += text[++i];
      } else if (ch === "<" && text[i + 1] === ">") {
        op += text[++i];
      } else if (ch === "<" && text[i + 1] === "<") {
        op += text[++i];
      }
      pushRedirect(op);
      continue;
    }
    current += ch; has = true;
  }
  endSegment();
  return segments;
}

function stripLeadingEnv(w) {
  let i = 0;
  while (i < w.length && /^\w+=\S*$/.test(w[i])) i++;
  return w.slice(i);
}

function redirectWrites(tok, next) {
  const op = tok.value;
  if (!op.includes(">")) return false;
  if (op.startsWith("<") && op !== "<>") return false;
  if (/^>&[0-9-]+$/.test(op)) return false;
  const target = next && !next.redirect ? next.value : null;
  if (op === ">&" && /^(\d+|-)$/.test(target ?? "")) return false;
  if (target === "/dev/null") return false;
  return true;
}

function hasWriteRedirect(segments) {
  for (const seg of segments) {
    for (let i = 0; i < seg.length; i++) {
      if (seg[i]?.redirect && redirectWrites(seg[i], seg[i + 1])) return true;
    }
  }
  return false;
}

function pwSubVerdict(sub, w) {
  if (PW_OK.has(sub)) return null;
  if (sub === 'verify') return w.includes('--by') ? null : 'planner 不得自己跑驗收：pw verify 必須加 --by <另一個worker>';
  return 'pw.sh 這個子指令不在 planner 白名單';
}

function segmentVerdict(seg, depth = 0) {
  if (depth > 8) return '殼層結構巢狀太深，planner 請拆成簡單監督指令';
  const words = seg.filter((t) => t && !t.redirect).map((t) => t.value);
  const w = stripLeadingEnv(words.filter(Boolean));
  if (!w.length) return null;
  const first = w[0];
  if (first === 'for') return null;   // for header 本身不執行指令；command substitution 另擋
  if (first === 'do' || first === 'then' || first === 'while' || first === 'if') {
    if (w.length === 1) return null;
    return segmentVerdict(w.slice(1).map((value) => ({ value, redirect: false })), depth + 1);
  }
  if (first === 'done' || first === 'fi') {
    return w.length === 1 ? null : `殼層結構 ${first} 後面還有內容，請拆行`;
  }
  const base = path.basename(first);
  if (['wait', 'sleep', 'true', 'echo'].includes(base)) return null;
  if (base === 'bash' && w[1] && /pw\.sh$/.test(w[1])) return pwSubVerdict(w[2], w);
  if (/pw\.sh$/.test(base)) return pwSubVerdict(w[1], w);
  if (base === 'herdr') return null;
  if (base === 'git') return GIT_OK.has(w[1]) ? null : `git ${w[1] ?? ''} 不是唯讀子指令`;
  if (base === 'launchctl') return LAUNCHCTL_OK.has(w[1]) ? null : `launchctl ${w[1] ?? ''} 不是唯讀子指令`;
  if (base === 'sed') return w.slice(1).some((x) => /^-[^-]*n/.test(x)) ? null : 'sed 沒帶 -n（唯讀列印）';
  if (READONLY.has(base)) return null;
  return `指令 ${base} 不在 planner 白名單（執行與驗收請派 worker）`;
}

function shellSubstitutionVerdict(cmd) {
  const text = stripHeredocBodies(cmd);
  let quote = null;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (ch === "\\" && quote !== "'") { i++; continue; }
    if (quote) {
      if (ch === quote) { quote = null; continue; }
    } else if (ch === "'" || ch === '"') {
      quote = ch; continue;
    }
    if (quote === "'") continue;
    if (ch !== '$' || text[i + 1] !== '(') continue;
    let depth = 1, body = "", j = i + 2;
    for (; j < text.length; j++) {
      const c = text[j];
      if (c === "\\") { body += c + (text[++j] ?? ""); continue; }
      if (c === "(") depth++;
      if (c === ")") {
        depth--;
        if (depth === 0) break;
      }
      body += c;
    }
    if (depth !== 0 || body.trim() !== 'date +%T') {
      return 'command substitution 只放行 $(date +%T)；其他請派 worker';
    }
    i = j;
  }
  return null;
}

function bashVerdict(cmd) {
  const segments = lexShell(cmd);
  if (hasWriteRedirect(segments)) return '含輸出重導向或 tee（寫檔是執行，派 worker 做）';
  const sub = shellSubstitutionVerdict(cmd);
  if (sub) return sub;
  for (const seg of segments) {
    const v = segmentVerdict(seg);
    if (v) return v;
  }
  return null;
}

function deny(reason) {
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: reason },
  }));
}

try {
  const raw = fs.readFileSync(0, 'utf8');
  const payload = JSON.parse(raw || '{}');
  if (!payload.tool_name || !lockActive()) process.exit(0);
  const tool = payload.tool_name;
  if (['Write', 'Edit', 'MultiEdit', 'NotebookEdit'].includes(tool)) {
    deny(blockMessage(`直接寫檔（${tool}）`));
    process.exit(0);
  }
  if (['Agent', 'Task'].includes(tool)) {
    deny(blockMessage(`開子代理（${tool}＝背景執行）`));
    process.exit(0);
  }
  if (tool === 'Bash') {
    const cmd = String(payload.tool_input?.command ?? '');
    const v = bashVerdict(cmd);
    if (v) deny(blockMessage(v));
  }
} catch {
  // fail-open
}
process.exit(0);
