#!/usr/bin/env bash
# Tests relevo.sh against stub engines: model table, quota relay, detached runs.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../bin/relevo.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export RELEVO_RUNS="$TMP/runs" RELEVO_MODELS="$HERE/../bin/models.conf" HOME="$TMP/home"
mkdir -p "$TMP/bin" "$TMP/work" "$HOME"
fails=0

check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$3], got [$2]"; fails=$((fails + 1)); fi
}

# Stub engines: each records its args; codex fails on quota when STUB_CODEX_QUOTA=1.
cat > "$TMP/bin/codex" <<'EOF'
#!/usr/bin/env bash
echo "$*" > "$RELEVO_RUNS/.codex-args"
if [ "${STUB_CODEX_APPROVAL:-0}" = 1 ]; then echo "ERROR: command requires approval; approval rejected, unauthorized in exec mode" >&2; exit 1; fi
if [ "${STUB_CODEX_QUOTA:-0}" = 1 ]; then echo "ERROR: You have hit your usage limit." >&2; exit 1; fi
out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
cat > /dev/null
echo '{"type":"thread.started","thread_id":"t-1"}'
echo '{"type":"turn.completed","usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":10,"reasoning_output_tokens":0}}'
if [ "${STUB_CODEX_BIG:-0}" = 1 ]; then
  python3 -c 'import json; print(json.dumps({"type":"item.completed","item":{"type":"agent_message","text":"Status: OK\n"+"hallazgo largo\n"*400}}))'
  echo '{"type":"item.completed","item":{"type":"agent_message","text":"Informe arriba."}}'
  printf 'Informe arriba.\n' > "$out"
else
  printf 'Status: OK\nFiles: a.txt\n' > "$out"
fi
EOF
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "$*" > "$RELEVO_RUNS/.claude-args"
echo "key=${ANTHROPIC_API_KEY:-none}" >> "$RELEVO_RUNS/.claude-args"
cat > /dev/null
case "${STUB_CLAUDE:-ok}" in
  quota) echo '{"type":"result","subtype":"success","is_error":true,"result":"You'"'"'ve hit your session limit · resets 5pm","session_id":"s-1"}'; exit 1 ;;
  login) echo '{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login","session_id":"s-1"}'; exit 1 ;;
  api) echo '{"type":"result","subtype":"success","is_error":true,"result":"API Error: 500 Internal server error","session_id":"s-1"}'; exit 1 ;;
esac
echo '{"type":"result","subtype":"success","is_error":false,"result":"Status: OK\nFiles: a.txt","session_id":"s-9","usage":{"input_tokens":5,"output_tokens":2}}'
EOF
cat > "$TMP/bin/agy" <<'EOF'
#!/usr/bin/env bash
echo "$*" > "$RELEVO_RUNS/.agy-args"
if [ "${STUB_AGY_DENIED:-0}" = 1 ]; then
  echo '{"conversation_id":"c-2","status":"SUCCESS","response":"","denied_actions":[{"action":"command","display_name":"RunCommand"}]}'
  exit 0
fi
if [ "${STUB_AGY_DENIED:-0}" = 2 ]; then
  echo '{"conversation_id":"c-3","status":"SUCCESS","response":"Status: OK\nI did most of it","denied_actions":[{"action":"command","display_name":"RunCommand"}]}'; exit 0
fi
if [ "${STUB_AGY_WAITING:-0}" = 1 ]; then
  echo '{"conversation_id":"c-4","status":"WAITING","response":"Plan: 1) ... Approve to continue?"}'; exit 0
fi
echo '{"conversation_id":"c-1","status":"SUCCESS","response":"Status: OK","usage":{"input_tokens":100,"output_tokens":5,"thinking_tokens":1,"cache_read_tokens":50}}'
EOF
chmod +x "$TMP/bin/codex" "$TMP/bin/agy" "$TMP/bin/claude"
export RELEVO_CODEX_BIN="$TMP/bin/codex" RELEVO_AGY_BIN="$TMP/bin/agy" RELEVO_CLAUDE_BIN="$TMP/bin/claude"

check "plan back/dificil prefers Opus on agy" "$("$SCRIPT" plan -k back -l dificil | head -1)" "agy claude-opus-5-5-high -"
check "plan back/normal prefers Codex" "$("$SCRIPT" plan -k back -l normal | head -1)" "codex gpt-reserve high"
check "plan mech ignores level" "$("$SCRIPT" plan -k mech -l dificil | head -1)" "agy gemini-4-hydrogen-low -"
check "plan has a relay row" "$("$SCRIPT" plan -k front -l normal | wc -l | tr -d ' ')" "2"
check "forced engine filters the table" "$("$SCRIPT" plan -k back -l dificil -E codex)" "codex gpt-6-astra high"
check "model override keeps the engine" "$("$SCRIPT" plan -k back -l normal -E agy -m x-model)" "agy x-model -"
"$SCRIPT" plan -k back -l normal -m x-model > /dev/null 2>&1
check "model without engine is refused" "$?" "2"
"$SCRIPT" plan -k nope -l normal > /dev/null 2>&1
check "unknown kind is refused" "$?" "2"

out=$("$SCRIPT" run -n uno -C "$TMP/work" -k back -l normal "do it")
run=$(ls -1d "$RELEVO_RUNS"/*-uno)
check "codex run succeeds" "$(cat "$run/exit")" "0"
check "codex got the table model" "$(grep -o -- '-m gpt-reserve' "$RELEVO_RUNS/.codex-args")" "-m gpt-reserve"
check "codex got the table effort" "$(grep -o 'model_reasoning_effort="high"' "$RELEVO_RUNS/.codex-args")" 'model_reasoning_effort="high"'
check "codex never asks for approval" "$(grep -o 'approval_policy="never"' "$RELEVO_RUNS/.codex-args")" 'approval_policy="never"'
check "meta records the model used" "$(grep '^model=' "$run/meta" | tail -1)" "model=gpt-reserve"
check "report is printed" "$(grep -c 'Status: OK' <<< "$out")" "1"

STUB_CODEX_QUOTA=1 "$SCRIPT" run -n dos -C "$TMP/work" -k back -l normal "do it" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-dos)
check "quota hands the task to agy" "$(grep '^engine=' "$run/meta" | tail -1)" "engine=agy"
check "agy got its relay model" "$(grep -o -- '--model claude-sonnet-5-5-medium' "$RELEVO_RUNS/.agy-args")" "--model claude-sonnet-5-5-medium"
check "codex goes on cooldown" "$("$SCRIPT" status | head -1 | cut -d: -f2 | cut -c2-9)" "cooldown"

dir=$("$SCRIPT" start -n tres -C "$TMP/work" -k front -l facil <<< "detached task")
for _ in $(seq 1 50); do [ -f "$dir/exit" ] && break; sleep 0.1; done
check "detached run writes exit" "$(cat "$dir/exit" 2>/dev/null)" "0"
check "detached run used agy flash" "$(grep '^model=' "$dir/meta" | tail -1)" "model=gemini-4-hydrogen-medium"
check "prompt holds the task" "$(tail -1 "$dir/prompt.md")" "detached task"

STUB_AGY_DENIED=1 "$SCRIPT" run -n cuatro -C "$TMP/work" -k read -l facil --ro "look" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-cuatro)
check "empty agy answer is a failure" "$(cat "$run/exit")" "1"
check "denied actions reach the report" "$(grep -c 'RunCommand' "$run/last.md")" "1"

# agy never plans-and-waits: read-only runs use accept-edits, and a denied action or a non-SUCCESS status is a failure
check "agy read-only run does not use plan mode" "$(grep -c -- '--mode plan' "$RELEVO_RUNS/.agy-args")" "0"
STUB_AGY_DENIED=2 "$SCRIPT" run -n diez -C "$TMP/work" -k mech -l facil "do it" > /dev/null
check "a denied action is not a success even with an answer" "$(cat "$(ls -1d "$RELEVO_RUNS"/*-diez)/exit")" "1"
STUB_AGY_WAITING=1 "$SCRIPT" run -n once -C "$TMP/work" -k mech -l facil "do it" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-once)
check "a plan waiting for approval is not a success" "$(cat "$run/exit")" "1"
check "the report says agy was waiting" "$(grep -c 'status WAITING' "$run/last.md")" "1"

# An approval rejection is not a quota problem: no cooldown, no relay to agy.
rm -f "$RELEVO_RUNS"/.cooldown-*
STUB_CODEX_APPROVAL=1 "$SCRIPT" run -n cinco -C "$TMP/work" -k back -l normal "do it" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-cinco)
check "approval rejection stays on codex" "$(grep '^engine=' "$run/meta" | tail -1)" "engine=codex"
check "approval rejection sets no cooldown" "$(ls "$RELEVO_RUNS"/.cooldown-codex 2>/dev/null | wc -l | tr -d ' ')" "0"
check "no model in the table is a retired gemini-3.8" "$(grep -c "gemini-3.8" "$HERE/../bin/models.conf")" "0"

# Claude como motor: solo con -E claude, Sonnet por defecto, suscripcion (sin API key), cuota != fallo
check "plan claude default is Sonnet" "$("$SCRIPT" plan -k back -l normal -E claude)" "claude claude-sonnet-5-6 -"
check "plan claude honours -m" "$("$SCRIPT" plan -k back -l normal -E claude -m claude-opus-5-6)" "claude claude-opus-5-6 -"
check "the table never picks claude by itself" "$("$SCRIPT" plan -k back -l dificil | grep -c claude\ )" "0"
rm -f "$RELEVO_RUNS"/.cooldown-*
ANTHROPIC_API_KEY=sk-x "$SCRIPT" run -n seis -C "$TMP/work" -k back -l normal -E claude "do it" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-seis)
check "claude run succeeds" "$(cat "$run/exit")" "0"
check "claude gets the model" "$(grep -o -- '--model claude-sonnet-5-6' "$RELEVO_RUNS/.claude-args")" "--model claude-sonnet-5-6"
check "claude has no sandbox of its own" "$(grep -c 'sandbox' "$RELEVO_RUNS/.claude-args")" "0"
check "claude may run shell commands" "$(grep -c -- '--allowedTools Bash' "$RELEVO_RUNS/.claude-args")" "1"
check "claude cannot push or sudo" "$(grep -c 'Bash(git push \*)' "$RELEVO_RUNS/.claude-args")" "1"
check "claude never sees the API key" "$(grep '^key=' "$RELEVO_RUNS/.claude-args")" "key=none"
check "claude report is the result text" "$(head -1 "$run/last.md")" "Status: OK"
check "claude session id is kept" "$(grep '^session=' "$run/meta" | tail -1)" "session=s-9"
STUB_CLAUDE=ok "$SCRIPT" run -n seisb -C "$TMP/work" -k read -l facil --ro -E claude "look" > /dev/null
check "claude read-only does not use plan mode" "$(grep -c 'permission-mode plan' "$RELEVO_RUNS/.claude-args")" "0"
STUB_CLAUDE=quota "$SCRIPT" run -n siete -C "$TMP/work" -k back -l normal -E claude "do it" > /dev/null
check "session limit puts claude on cooldown" "$("$SCRIPT" status | grep '^claude' | cut -d: -f2 | cut -c2-9)" "cooldown"
rm -f "$RELEVO_RUNS"/.cooldown-*
STUB_CLAUDE=login "$SCRIPT" run -n ocho -C "$TMP/work" -k back -l normal -E claude "do it" > /dev/null
check "not logged in is reported (cooldown, report says why)" "$(grep -c 'Please run /login' "$(ls -1d "$RELEVO_RUNS"/*-ocho)/last.md")" "1"
rm -f "$RELEVO_RUNS"/.cooldown-*
STUB_CLAUDE=api "$SCRIPT" run -n nueve -C "$TMP/work" -k back -l normal -E claude "do it" > /dev/null
check "a plain API error is a failure, not a quota" "$("$SCRIPT" status | grep '^claude' | cut -d: -f2 | cut -c2-10)" "available"
check "the failed run exits non-zero" "$(cat "$(ls -1d "$RELEVO_RUNS"/*-nueve)/exit")" "1"

# Read-only tasks: the report is the deliverable (rule in the prompt) and a long earlier report is not lost
STUB_CODEX_BIG=1 "$SCRIPT" run -n doce -C "$TMP/work" -k read -l facil -E codex --ro "audit" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-doce)
check "read-only prompt says the report is the deliverable" "$(grep -c 'report IS the deliverable' "$run/prompt.md")" "1"
check "a long earlier report replaces the closing phrase" "$(grep -c 'hallazgo largo' "$run/last.md" | awk '{print ($1>=400)}')" "1"
STUB_CODEX_BIG=1 "$SCRIPT" run -n trece -C "$TMP/work" -k back -l normal -E codex "do it" > /dev/null
run=$(ls -1d "$RELEVO_RUNS"/*-trece)
check "normal prompt keeps the 15-line report" "$(grep -c 'IS the deliverable' "$run/prompt.md")" "0"
check "a normal run keeps only the last message" "$(grep -c 'hallazgo largo' "$run/last.md")" "0"

[ "$fails" -eq 0 ] && echo "all relevo.sh tests passed" || { echo "$fails failed"; exit 1; }
