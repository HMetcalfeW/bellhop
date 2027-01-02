#!/usr/bin/env bash
# Fake four agent sessions so you can see every state without running agents.
#   scripts/demo.sh         start the demo
#   scripts/demo.sh clear   end it
set -euo pipefail
export BELLHOP_DEMO=1
HOOK="${BELLHOP_HOOK:-$HOME/Applications/Bellhop.app/Contents/MacOS/bellhop-hook}"
PIDS="${TMPDIR:-/tmp}/bellhop-demo.pids"
P="$HOME/Projects"

if [ "${1:-}" = "clear" ]; then
  if [ -f "$PIDS" ]; then
    # Only a demo sleeper is stopped: the file may be old, and its pids someone else's by now.
    while read -r pid; do
      case "$pid" in ''|*[!0-9]*|0*|1) continue ;; esac
      name="$(ps -o ucomm= -p "$pid" 2>/dev/null || true)"
      [ "${name%% *}" != sleep ] || kill "$pid" 2>/dev/null || true
    done < "$PIDS"
  fi
  rm -f "$PIDS"
  for i in 1 2 3 4; do
    echo "{\"session_id\":\"demo-$i\",\"hook_event_name\":\"SessionEnd\"}" | "$HOOK"
  done
  echo "Demo cleared."
  exit 0
fi

# Each fake session gets its own long-lived process so Bellhop's liveness check keeps it.
: > "$PIDS"
fake() { nohup sleep 86400 >/dev/null 2>&1 & echo $! >> "$PIDS"; echo $!; }
send() { BELLHOP_PID="$1" "$HOOK" <<<"$2"; }

a=$(fake); b=$(fake); c=$(fake); d=$(fake)

send $a "{\"session_id\":\"demo-1\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$P/atlas\"}"
send $a "{\"session_id\":\"demo-1\",\"hook_event_name\":\"UserPromptSubmit\",\"cwd\":\"$P/atlas\",\"prompt\":\"move the tile cache to LRU eviction\"}"
send $a "{\"session_id\":\"demo-1\",\"hook_event_name\":\"PreToolUse\",\"cwd\":\"$P/atlas\",\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"$P/atlas/src/cache/tiles.rs\"}}"

send $b "{\"session_id\":\"demo-2\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$P/velox\"}"
send $b "{\"session_id\":\"demo-2\",\"hook_event_name\":\"UserPromptSubmit\",\"cwd\":\"$P/velox\",\"prompt\":\"why is the p99 so spiky\"}"
send $b "{\"session_id\":\"demo-2\",\"hook_event_name\":\"Stop\",\"cwd\":\"$P/velox\",\"last_assistant_message\":\"The spikes line up with GC pauses in the batch writer. I capped the buffer at 4 MB and p99 dropped from 180 ms to 41 ms.\"}"

send $c "{\"session_id\":\"demo-3\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$P/cartographer\"}"
send $c "{\"session_id\":\"demo-3\",\"hook_event_name\":\"UserPromptSubmit\",\"cwd\":\"$P/cartographer\",\"prompt\":\"add auth to the export endpoint\"}"
send $c "{\"session_id\":\"demo-3\",\"hook_event_name\":\"PreToolUse\",\"cwd\":\"$P/cartographer\",\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"question\":\"Should exports require an API key or reuse the session cookie?\",\"header\":\"Auth\",\"options\":[{\"label\":\"API key\"},{\"label\":\"Session cookie\"},{\"label\":\"Both\"}]}]}}"

send $d "{\"session_id\":\"demo-4\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$P/scout-ai\"}"
sleep 1
send $d "{\"session_id\":\"demo-4\",\"hook_event_name\":\"UserPromptSubmit\",\"cwd\":\"$P/scout-ai\",\"prompt\":\"run the migrations against staging\"}"
send $d "{\"session_id\":\"demo-4\",\"hook_event_name\":\"PermissionRequest\",\"cwd\":\"$P/scout-ai\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"npm run migrate -- --env staging\"}}"

echo "Demo running. Click the notch. 'scripts/demo.sh clear' to end it."
