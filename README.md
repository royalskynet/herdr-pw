# herdr-pw

`herdr-pw` is a small planner-worker toolkit for herdr. It helps a planner pane delegate implementation and verification to visible worker panes instead of doing the work itself.

## Planner-worker principles

1. The planner only plans, supervises, and unblocks. It does not implement or verify the work itself.
2. Work goes to a visible worker pane and runs in that pane in the foreground.
3. Background delegation is considered only when every worker is busy, and the planner asks the user first.
4. The executor is never the verifier.
5. One file or directory is assigned to at most one active worker at a time, using `task/scope.txt` as the boundary.

## Install as a Claude Code skill

Copy this repository into your Claude Code skills directory, for example:

```bash
mkdir -p "$HOME/.claude/skills/herdr-pw"
cp -R SKILL.md scripts "$HOME/.claude/skills/herdr-pw/"
chmod +x "$HOME/.claude/skills/herdr-pw/scripts/"*.sh
```

To enforce the planner role, merge the following `PreToolUse` entry into your existing `settings.json` (do not replace unrelated hooks):

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Write|Edit|MultiEdit|NotebookEdit|Agent|Task|Bash",
        "hooks": [
          {
            "type": "command",
            "command": "node $HOME/.claude/skills/herdr-pw/scripts/planner-lock.mjs",
            "timeout": 10
          }
        ]
      }
    ]
  }
}
```

If you have another hook that blocks file writes or subagents, disable it in the planner pane. Worker panes are the executors; they must still be able to write inside their assigned scope.

## Commands

| Command | Purpose |
|---|---|
| `pw roles` | Show your pane and other panes in the same herdr workspace. |
| `pw send <pane> <dir>` | Send the work order in `<dir>/task/SPEC.md` to a worker. |
| `pw send ... --queue` | Wait for a busy worker to become done, idle, or blocked before sending. |
| `pw send ... --inline <file\|->` | Send an inline work order instead of asking the worker to read `SPEC.md`. |
| `pw wait <pane>...` | Wait for one or more workers. |
| `pw verify <dir> --by <pane>` | Ask an independent worker to run `<dir>/task/verify.sh`. |
| `pw result <dir>` | Print the last line of `<dir>/task/verify.out`. |
| `pw read <pane>` | Read the recent visible output of a worker pane. |
| `pw nudge <pane>` | Ask a stuck worker to write partial results and report the blocker. |
| `pw spawn [--yes]` | Print the command for a new worker pane; execute it only with `--yes` after user approval. |
| `pw claim` / `pw release` | Mark or clear the current pane as the planner. |
| `pw env` | Print an eval-safe note confirming that no machine-local guard policy is bundled. |

## Known limitations

- Requires herdr 0.9.5-compatible agent and pane commands.
- The shell lexer in `planner-lock.mjs` is intentionally small. It covers common planner commands, quotes, heredocs, redirection, and fd duplication, but it is not a complete POSIX shell parser.
- Scope overlap detection is path-prefix based. It is a guardrail, not a distributed lock.
- `pw send --queue` waits in the planner-side shell process. Run it in the planner's background mechanism if you do not want to block the interactive prompt.
- Acknowledgement from a worker is not completion. Completion is only the independent verifier's final result.

## 繁體中文摘要

這個工具把 planner 與 worker 分開：planner 只規劃、監督、解卡；實作派給看得見的 worker pane 前景執行；所有 worker 都忙時才考慮背景，而且先問使用者；執行者不能兼任驗收者；同一個檔案或目錄同一時間只交給一個 worker。

安裝時把本 repo 放進 Claude Code 的 skill 目錄，並在 `settings.json` 註冊 `PreToolUse` hook。若你另有會攔截寫檔或子代理的 hook，請在 planner pane 停用它。完成與否一律看獨立驗收者跑出的 `verify.out` 最後一行，不看 worker 的口頭回報。
