#!/usr/bin/env bash
# PreToolUse/SendMessage: warn the orchestrator when it messages one of its own subagents
# whose context is already past LIMIT tokens. Each message that arrives after the prompt
# cache expires re-reads that whole context (one build agent at ~775k took 53% of a
# session's weighted input cost, den-ag-design 2026-12-17). It never blocks the send.
#
# Size = the LAST record carrying .message.usage in the agent's transcript: input +
# cache_read + cache_creation tokens. The last record, because a compacted agent drops
# back and must not warn. Any mismatch or read error: silent, exit 0.
set -uo pipefail
LIMIT=400000

. "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
gated || exit 0

to=$(hook_field .tool_input.to)
tp=$(hook_field .transcript_path)
[ -n "$to" ] && [ -n "$tp" ] || exit 0
to=$(printf '%s' "$to" | sed -E 's/ \[[^]]*\]$//') # "name [ref]" -> "name"
dir="${tp%.jsonl}/subagents"
[ -d "$dir" ] || exit 0

file=""
name="$to"
if [ -f "$dir/agent-$to.jsonl" ]; then
  file="$dir/agent-$to.jsonl"
  name=$(jq -r '.name // empty' "$dir/agent-$to.meta.json" 2>/dev/null)
  name=${name:-$to}
else
  # By name: the newest meta file whose .name matches.
  while IFS= read -r meta; do
    if [ "$(jq -r '.name // empty' "$meta" 2>/dev/null)" = "$to" ]; then
      file="${meta%.meta.json}.jsonl"
      break
    fi
  done < <(ls -t "$dir"/agent-*.meta.json 2>/dev/null)
fi
[ -n "$file" ] && [ -f "$file" ] || exit 0

size=$(tac "$file" 2>/dev/null |
  jq -R -r 'fromjson? | select(.message.usage != null) | .message.usage
    | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))' 2>/dev/null |
  head -n1)
case "$size" in '' | *[!0-9]*) exit 0 ;; esac
[ "$size" -gt "$LIMIT" ] || exit 0

msg="$name is at $((size / 1000))k tokens, past the recommended max of $((LIMIT / 1000))k. Unless it is finishing its current unit, consider giving new work to a fresh agent with a short brief."
jq -n --arg m "$msg" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $m}}'
