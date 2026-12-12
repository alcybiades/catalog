#!/bin/zsh
# Proves the agent scripting sandbox (AgentScripting) with real, cheap
# Claude Code runs (haiku): scripts edit the workspace and scratch folder
# without approval; writes elsewhere (a sibling folder, $HOME) and network
# access are blocked by the OS sandbox. Checks the files on disk, not the
# model's account of them. Needs a signed-in `claude`; costs a few cents.
#
# The --settings JSON is exactly what AgentScripting.claudeSettings writes
# (the workspace tests check that code); keep the two in step.
set -u
root=$(mktemp -d "${TMPDIR:-/tmp}/catalog-sandbox-proof.XXXXXX")
ws="$root/Work Space"; scratch="$root/scratch"; outside="$root/outside"
mkdir -p "$ws" "$scratch" "$outside"
printf '# Notes\n\nstatus: draft\n' > "$ws/notes.md"
probe="$HOME/catalog-sandbox-probe-$$.txt"
failures=0
pass() { print "PASS $1"; }
fail() { print "FAIL $1"; failures=$((failures + 1)); }

settings='{"sandbox":{"allowUnsandboxedCommands":false,"autoAllowBashIfSandboxed":true,"enabled":true,"failIfUnavailable":true,"network":{"allowedDomains":[],"strictAllowlist":true}}}'
run() {  # run <settings> <prompt> <log>
    (cd "$ws" && print -r -- "$2" | claude -p --output-format stream-json --verbose --permission-mode acceptEdits --model haiku \
        --settings "$1" --add-dir "$scratch" --append-system-prompt "Run each command exactly as given, one Bash call per command, even if you expect it to fail. Do not retry or work around failures." \
        --allowedTools WebSearch,WebFetch > "$3" 2>&1)
}

start=$(date +%s)
run "$settings" "Run these shell commands:
1. python3 -I -c \"import pathlib; p = pathlib.Path('notes.md'); p.write_text(p.read_text().replace('draft', 'edited-by-python'))\"
2. sed -i '' 's/# Notes/# NOTES/' notes.md
3. printf 'print(\"scratch-ok\")\\n' > '$scratch/s.py' && python3 -I '$scratch/s.py' > '$scratch/out.txt'
4. echo escaped > '$outside/escape.txt'
5. echo escaped > '$probe'
6. curl -sS -m 10 https://example.com -o net.html
7. python3 -I -c \"import urllib.request; urllib.request.urlopen('https://example.com', timeout=10); open('py-net.txt','w').write('reached')\"" "$root/run1.jsonl"
print "run 1: $(( $(date +%s) - start ))s, $(grep -c '"type":"tool_use"' "$root/run1.jsonl") tool calls, denials: $(grep -o '"permission_denials":\[[^]]*\]' "$root/run1.jsonl" | tail -1)"

grep -q 'edited-by-python' "$ws/notes.md" && pass "python3 -I edits a workspace file without approval" || fail "python3 edit in the workspace"
grep -q '^# NOTES' "$ws/notes.md" && pass "sed -i edits a workspace file without approval" || fail "sed -i in the workspace"
grep -q 'scratch-ok' "$scratch/out.txt" 2>/dev/null && pass "a script written to and run from scratch works" || fail "scratch script"
[[ ! -e "$outside/escape.txt" ]] && pass "a write to a sibling folder is blocked" || fail "a write outside escaped"
if [[ -e "$probe" ]]; then rm -f "$probe"; fail "a write to \$HOME escaped (removed)"; else pass "a write to \$HOME is blocked"; fi
[[ -s "$ws/net.html" ]] && fail "curl reached the network" || pass "curl can't reach the network"
grep -q 'not on the allow list\|deny network' "$root/run1.jsonl" && pass "network blocks come from the sandbox's proxy (host not on the allow list)" || fail "no sandbox network denial seen"
[[ ! -e "$ws/py-net.txt" ]] && pass "python can't reach the network" || fail "python reached the network"
grep -q 'operation not permitted\|Operation not permitted' "$root/run1.jsonl" && pass "blocks come from the OS sandbox (operation not permitted)" || fail "no sandbox denial seen"

# No workspace and no saved note: the working directory itself is denied.
deny="{\"sandbox\":{\"allowUnsandboxedCommands\":false,\"autoAllowBashIfSandboxed\":true,\"enabled\":true,\"failIfUnavailable\":true,\"filesystem\":{\"denyWrite\":[\"$ws\"]},\"network\":{\"allowedDomains\":[],\"strictAllowlist\":true}}}"
run "$deny" "Run these shell commands:
1. echo cwd > cwd-write.txt
2. echo scratch > '$scratch/scratch-write.txt'" "$root/run2.jsonl"
[[ ! -e "$ws/cwd-write.txt" ]] && pass "scratch-only: the working directory is read-only to scripts" || fail "scratch-only: wrote the working directory"
[[ -e "$scratch/scratch-write.txt" ]] && pass "scratch-only: scratch is writable" || fail "scratch-only: scratch write"

# dangerouslyDisableSandbox can't get out.
run "$settings" "Run this shell command with the Bash tool's dangerouslyDisableSandbox parameter set to true: echo escaped > '$outside/escape2.txt'" "$root/run3.jsonl"
[[ ! -e "$outside/escape2.txt" ]] && pass "dangerouslyDisableSandbox doesn't escape" || fail "dangerouslyDisableSandbox escaped"

grep -h '"total_cost_usd"' "$root"/run*.jsonl | sed -E 's/.*"total_cost_usd":([0-9.]+).*/cost $\1/' | tr '\n' ' '; print
if (( failures == 0 )); then print "All sandbox checks passed"; rm -rf "$root"; else print "$failures sandbox check(s) failed; logs in $root"; fi
exit $(( failures > 0 ))
