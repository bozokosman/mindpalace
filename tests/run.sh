#!/bin/bash
# Offline test suite. Installs into a throwaway HOME with fake claude/codex/gemini CLIs,
# then checks every adapter: transcript parsing, hooks, summaries, guard, idempotency, uninstall.
# No real model is called.  Usage: bash tests/run.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FX="$ROOT/tests/fixtures"
T=$(mktemp -d); export HOME="$T"; unset CLAUDE_CONFIG_DIR CODEX_HOME COPILOT_HOME MP_VAULT MP_STATE MP_HOME
export XDG_CONFIG_HOME="$T/.config"   # never write into the real ~/.config
# Safety: refuse to run if any tool path still points outside the throwaway HOME
case "$XDG_CONFIG_HOME" in "$T"/*) ;; *) echo "unsafe test env" >&2; exit 1 ;; esac
pass=0; failn=0
t() {  # t NAME COMMAND: on failure, show the last lines the command printed (so CI logs say why)
  if eval "$2" >"$T/t.out" 2>&1; then echo "  ✓ $1"; pass=$((pass+1))
  else echo "  ✗ $1"; failn=$((failn+1)); tail -n 12 "$T/t.out" 2>/dev/null | sed 's/^/      | /'; fi
}

# Fake AI CLIs: read the prompt from stdin, answer with a canned summary.
mkdir -p "$T/bin"
for c in claude codex gemini; do
  cat > "$T/bin/$c" <<EOF
#!/bin/bash
cat >/dev/null
printf 'TITLE: Stripe checkout ($c)\n- Done: created src/checkout.ts\nNOTE: knowledge | prices in integer cents\n'
EOF
  chmod +x "$T/bin/$c"
done
export PATH="$T/bin:$PATH"

mkdir -p "$T/.claude" "$T/.codex" "$T/.gemini"
echo '{"hooks":{"PreToolUse":[{"matcher":"Edit","hooks":[{"type":"command","command":"echo mine"}]}]}}' > "$T/.claude/settings.json"
echo '{"theme":"dark"}' > "$T/.gemini/settings.json"
echo "# my rules" > "$T/.claude/CLAUDE.md"
H="$T/.mindpalace"; V="$T/brain"

echo "install"
t "--check finds all 3 tools"  "bash '$ROOT/install.sh' --check | grep -q 'found: claude codex gemini'"
t "--plan changes nothing"     "bash '$ROOT/install.sh' --plan --vault brain='$V' --agents claude,codex,gemini && [ ! -e '$H' ] && [ ! -e '$V' ]"
t "unknown agent rejected"     "! bash '$ROOT/install.sh' --yes --vault brain='$V' --agents foo"
t "invalid vault name rejected" "! bash '$ROOT/install.sh' --plan --vault '9bad=$T/x' --agents claude"
t "install succeeds"           "bash '$ROOT/install.sh' --yes --vault brain='$V' --projects brain='$T/code' --name 'A/B & C' --lang English --agents claude,codex,gemini"
t "doctor healthy"             "bash '$H/doctor.sh'"
t "vault named by the user"    "head -1 '$V/AGENTS.md' | grep -qx '# brain'"
t "config has vault section"   "grep -qx 'VAULTS=\"brain\"' '$H/mindpalace.conf' && grep -q '^VAULT_brain=' '$H/mindpalace.conf'"
t "no placeholders left"       "! grep -rq --exclude-dir=.git '{{' '$V'"
t "name with / and & kept"     "grep -q 'The user is A/B & C' '$V/RULES.md'"
t "vault CLAUDE.md → AGENTS"   "grep -qx '@AGENTS.md' '$V/CLAUDE.md'"
t "vault GEMINI.md → AGENTS"   "grep -qx '@./AGENTS.md' '$V/GEMINI.md'"
t "claude: user hook kept"     "jq -e '.hooks.PreToolUse[] | select(.matcher==\"Edit\")' '$T/.claude/settings.json'"
t "gemini: other settings kept" "jq -e '.theme==\"dark\"' '$T/.gemini/settings.json'"
t "codex: 4 hooks"             "[ \$(jq '[.hooks[][].hooks[].command] | length' '$T/.codex/hooks.json') = 4 ]"
t "gemini: 4 hooks"            "[ \$(jq '[.hooks[][].hooks[].command | select(test(\"mindpalace\"))] | length' '$T/.gemini/settings.json') = 4 ]"
t "rules blocks (3 tools)"     "grep -q mindpalace:start '$T/.claude/CLAUDE.md' && grep -q mindpalace:start '$T/.codex/AGENTS.md' && grep -q mindpalace:start '$T/.gemini/GEMINI.md'"
bash "$ROOT/install.sh" --yes >/dev/null 2>&1
t "rerun: no duplicate hooks"  "[ \$(jq '[.hooks[][].hooks[].command | select(test(\"mindpalace\"))] | length' '$T/.claude/settings.json') = 4 ] && [ \$(jq '[.hooks[][].hooks[].command] | length' '$T/.codex/hooks.json') = 4 ]"
t "rerun: one rules block"     "[ \$(grep -c 'mindpalace:start' '$T/.claude/CLAUDE.md') = 1 ]"

sed -i.bak "s|^RETRY_WAIT=.*|RETRY_WAIT=\"0 0\"|" "$H/mindpalace.conf"
sed -i.bak "s|^MAINTAIN=.*|MAINTAIN=\"off\"|" "$H/mindpalace.conf"
echo "transcript parsing (normalized messages)"
for a in claude codex gemini; do
  f="$FX/$a.jsonl"; [ "$a" = gemini ] && f="$FX/gemini.json"
  out=$(MP_HOME="$H" bash -c "source '$H/core/common.sh'; mp_adapter $a; mp_agent_messages '$f'")
  t "$a: 3 real messages"          "[ \$(printf '%s\n' \"\$out\" | grep -c .) = 3 ]"
  t "$a: injected text filtered"   "! grep -qE 'injected|environment_context|subagent noise|system stuff|tool output|some info' <<<\"\$out\""
  t "$a: roles + timestamps"       "printf '%s\n' \"\$out\" | jq -se '.[0].role==\"user\" and .[1].role==\"assistant\" and (.[0].ts|length)>0'"
done
out=$(MP_HOME="$H" bash -c "source '$H/core/common.sh'; mp_adapter gemini; mp_agent_messages '$FX/gemini.jsonl'")
t "gemini .jsonl format too"     "[ \$(printf '%s\n' \"\$out\" | grep -c .) = 3 ]"

echo "session start (memory by location)"
mkdir -p "$T/code/app/src"
for a in claude codex gemini; do
  t "$a: vault loads memory"     "echo '{\"cwd\":\"$V\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/$a/hooks/session-start.sh' | grep -q 'MindPalace memory'"
  t "$a: project loads project"  "echo '{\"cwd\":\"$T/code/app/src\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/$a/hooks/session-start.sh' | grep -q 'Project memory: app'"
done
t "claude: elsewhere = nothing" "[ -z \"\$(echo '{\"cwd\":\"/\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/claude/hooks/session-start.sh')\" ]"
t "codex: JSON with RULES + memory" "echo '{\"cwd\":\"$V\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/codex/hooks/session-start.sh' | jq -e '.hookSpecificOutput.additionalContext | test(\"Shared rules\") and test(\"MindPalace memory\") and length < 9001'"
t "gemini: valid JSON context" "echo '{\"cwd\":\"$V\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/gemini/hooks/session-start.sh' | jq -e '.hookSpecificOutput.additionalContext | test(\"MindPalace memory\")'"
t "gemini: elsewhere = nothing" "[ -z \"\$(echo '{\"cwd\":\"/\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/gemini/hooks/session-start.sh')\" ]"

echo "guard"
for c in "rm -rf x" "git push --force" "git reset --hard" "cat .env" "ls $V/private/" "Remove-Item x -Recurse"; do
  t "claude asks: $c"  "jq -n --arg c '$c' '{tool_input:{command:\$c}}' | bash '$H/adapters/claude/hooks/guard.sh' | jq -e '.hookSpecificOutput.permissionDecision==\"ask\"'"
done
t "codex denies: rm -rf"       "jq -n '{tool_input:{command:\"rm -rf x\"}}' | bash '$H/adapters/codex/hooks/guard.sh' | jq -e '.hookSpecificOutput.permissionDecision==\"deny\"'"
t "codex: array command"       "jq -n '{tool_input:{command:[\"bash\",\"-lc\",\"rm -rf x\"]}}' | bash '$H/adapters/codex/hooks/guard.sh' | jq -e '.hookSpecificOutput.permissionDecision==\"deny\"'"
t "gemini denies: rm -rf"      "jq -n '{tool_input:{command:\"rm -rf x\"}}' | bash '$H/adapters/gemini/hooks/guard.sh' | jq -e '.decision==\"deny\"'"
for c in "ls -la" "git status" "rm file.txt" "cat env.txt"; do
  for a in claude codex gemini; do
    t "$a allows: $c" "[ -z \"\$(jq -n --arg c '$c' '{tool_input:{command:\$c}}' | bash '$H/adapters/$a/hooks/guard.sh')\" ]"
  done
done

echo "summaries (fake CLIs)"
sed -i.bak "s|^MIN_CONV_CHARS=.*|MIN_CONV_CHARS=50|" "$H/mindpalace.conf"
for a in claude codex gemini; do
  f="$FX/$a.jsonl"; [ "$a" = gemini ] && f="$FX/gemini.json"
  sed -i.bak "s|^SUMMARY_AGENT=.*|SUMMARY_AGENT=\"$a\"|" "$H/mindpalace.conf"
  MP_HOME="$H" bash "$H/core/summarize.sh" "$a" "$T/code/app" "$f" "s-$a" end >/dev/null 2>&1
  t "$a: journal entry"        "grep -q 'Stripe checkout ($a)' '$V/journal/'\$(date +%F).md"
  t "$a: time.csv row"         "grep -qE ',app,[45],3,s-$a,.*,$a\$' '$V/journal/time.csv'"
  t "$a: inbox candidate"      "grep -q 'prices in integer cents' '$V/inbox/candidates-'\$(date +%F).md"
done
MP_HOME="$H" bash "$H/core/summarize.sh" claude "$T/code/app" "$FX/claude.jsonl" s-claude end >/dev/null 2>&1
t "re-run: nothing new, one csv row" "[ \$(grep -c 's-claude' '$V/journal/time.csv') = 1 ]"
MP_HOME="$H" bash "$H/core/summarize.sh" codex "$T/code/xproj" "$FX/codex.jsonl" s-cross end >/dev/null 2>&1   # SUMMARY_AGENT is gemini now
t "cross-tool: codex session summarized by gemini" "grep -qF '[xproj] Stripe checkout (gemini) (codex)' '$V/journal/'\$(date +%F).md"

echo "resilience: retries"
cat > "$T/bin/claude-flaky" <<'X'
#!/bin/bash
cat >/dev/null
n=$(cat "$FLAKY_DIR/count" 2>/dev/null || echo 0); echo $((n+1)) >"$FLAKY_DIR/count"
if [ "$n" -lt "$FLAKY_FAILS" ]; then echo "${FLAKY_MSG:-529 overloaded_error}" >&2; exit 1; fi
printf 'TITLE: Flaky ok\n- Done: it worked\n'
X
chmod +x "$T/bin/claude-flaky"
mkdir -p "$T/flaky"
rl() { # run mp_llm_run with the flaky CLI as claude's model call; echo "rc|attempts"
  rm -f "$T/flaky/count"
  out=$(FLAKY_DIR="$T/flaky" FLAKY_FAILS="$1" FLAKY_MSG="${2:-}" MP_HOME="$H" TEST_RW="${3-0 0}" bash -c '
    source "$MP_HOME/core/common.sh"; RETRY_WAIT="$TEST_RW"
    mp_agent_llm() { claude-flaky; }
    mp_adapter() { :; }
    mp_llm_run claude "prompt" >/dev/null 2>&1; echo "$?"' )
  echo "$out|$(cat "$T/flaky/count" 2>/dev/null || echo 0)"
}
t "transient error: 2 failures then success"  "[ \"\$(rl 2)\" = '0|3' ]"
t "transient error: gives up after 2 retries" "[ \"\$(rl 5)\" = '1|3' ]"
t "no retries when RETRY_WAIT is empty"       "[ \"\$(rl 1 '' '')\" = '1|1' ]"
for m in "401 Unauthorized" "Error: 403 forbidden" "Not logged in. Run /login" "authentication_error" "claude: command not found"; do
  t "permanent error not retried: $m"          "[ \"\$(rl 5 '$m')\" = '1|1' ]"
done

echo "resilience: lock"
LK="$T/lock.pid"; rm -f "$LK"
lk() { MP_HOME="$H" bash -c 'source "$MP_HOME/core/common.sh"; '"$1" _ "$LK"; }
sleep 300 & LIVE=$!
( sleep 0 ) & DEAD=$!; wait $DEAD 2>/dev/null
LIVE_START=$(MP_HOME="$H" bash -c 'source "$MP_HOME/core/common.sh"; mp_proc_start '"$LIVE")
t "free lock is acquired"                     "lk 'mp_lock_acquire \"\$1\"' && grep -q . '$LK'"
t "lock held by a live process is respected"  "printf '%s %s\n' $LIVE '$LIVE_START' >'$LK'; ! lk 'mp_lock_acquire \"\$1\"'"
t "stale lock (dead PID) is taken over"       "printf '%s %s\n' $DEAD 'Mon Jan  1 00:00:00 2024' >'$LK'; lk 'mp_lock_acquire \"\$1\"'"
if [ -n "$LIVE_START" ]; then
  t "PID reuse: live PID, other start time = stale" "printf '%s %s\n' $LIVE 'Mon Jan  1 00:00:00 2001' >'$LK'; lk 'mp_lock_acquire \"\$1\"'"
else echo "  - skipped: PID reuse check (ps -o lstart= unavailable on this platform; falls back to lock age)"; fi
t "only the owner releases"                   "printf '%s x\n' $LIVE >'$LK'; lk 'mp_lock_release \"\$1\"'; [ -f '$LK' ]"
t "an unverifiable old lock expires"          "printf '%s\n' $LIVE >'$LK'; perl -e 'utime(1,1,\$ARGV[0])' '$LK'; lk 'mp_lock_acquire \"\$1\"'"
kill $LIVE 2>/dev/null; rm -f "$LK"

echo "resilience: summarize with retries and empty retry"
cat > "$T/bin/claude-seq" <<'X'
#!/bin/bash
cat >/dev/null
n=$(cat "$FLAKY_DIR/count" 2>/dev/null || echo 0); echo $((n+1)) >"$FLAKY_DIR/count"
if [ "$n" -lt 1 ]; then echo EMPTY; else printf 'TITLE: Second try\n- Done: x\n'; fi
X
chmod +x "$T/bin/claude-seq"
sed -i.bak "s|^SUMMARY_AGENT=.*|SUMMARY_AGENT=\"claude\"|; s|^RETRY_WAIT=.*|RETRY_WAIT=\"0 0\"|" "$H/mindpalace.conf"
mkdir -p "$T/seq"; rm -f "$T/seq/count"
cp "$T/bin/claude" "$T/bin/claude.orig"
cp "$T/bin/claude-seq" "$T/bin/claude"
sed -i.bak "s|^EMPTY_RETRY_MIN_CHARS=.*|EMPTY_RETRY_MIN_CHARS=10|" "$H/mindpalace.conf"
FLAKY_DIR="$T/seq" MP_HOME="$H" bash "$H/core/summarize.sh" claude "$T/code/app" "$FX/claude.jsonl" s-empty end >/dev/null 2>&1
t "EMPTY on a long conversation: one more try" "[ \"\$(cat '$T/seq/count')\" = 2 ] && grep -q 'Second try' '$V/journal/'\$(date +%F).md"
rm -f "$T/seq/count"
sed -i.bak "s|^EMPTY_RETRY_MIN_CHARS=.*|EMPTY_RETRY_MIN_CHARS=999999|" "$H/mindpalace.conf"
FLAKY_DIR="$T/seq" MP_HOME="$H" bash "$H/core/summarize.sh" claude "$T/code/app" "$FX/claude.jsonl" s-empty2 end >/dev/null 2>&1
t "EMPTY on a short conversation: no retry"    "[ \"\$(cat '$T/seq/count')\" = 1 ]"
cp "$T/bin/claude.orig" "$T/bin/claude"; rm -f "$T/bin/claude.orig"

echo "resilience: recovery at session start (background)"
hr() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
mkdir -p "$T/.claude/projects/p1"
cp "$FX/claude.jsonl" "$T/.claude/projects/p1/lost1.jsonl"
perl -e 'my $o=time-3600; utime($o,$o,$ARGV[0])' "$T/.claude/projects/p1/lost1.jsonl"
perl -e 'my $o=time-86400; utime($o,$o,$ARGV[0])' "$H/state/.installed"
sed -i.bak "s|^SUMMARY_AGENT=.*|SUMMARY_AGENT=\"claude\"|" "$H/mindpalace.conf"
FAST_MAX=1.0; case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) FAST_MAX=5.0 ;; esac   # process spawn is slow on Windows
t0=$(hr)
rec_out=$(echo "{\"cwd\":\"$V\",\"session_id\":\"cur\"}" | bash "$H/adapters/claude/hooks/session-start.sh")
t1=$(hr)
t "session start returns fast with recovery on" "perl -e 'exit(($t1 - $t0) < $FAST_MAX ? 0 : 1)'"
t "recovery adds at most 1 line to stdout"      "[ \$(printf '%s\n' \"\$rec_out\" | grep -c '^MindPalace health') -le 1 ]"
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do grep -qF '[x]' "$V/journal/$(date +%F).md" 2>/dev/null && break; sleep 0.5; done
t "unsummarized session recovered in background" "grep -q '\[x\] Stripe checkout' '$V/journal/'\$(date +%F).md"
t "recovery does nothing when RECOVER=off"       "sed -i.bak 's|^RECOVER=.*|RECOVER=\"off\"|' '$H/mindpalace.conf'; MP_HOME='$H' bash -c 'source \"\$MP_HOME/core/common.sh\"; mp_recover_start claude x; echo done' | grep -qx done; sed -i.bak 's|^RECOVER=.*|RECOVER=\"on\"|' '$H/mindpalace.conf'"
rm -rf "$T/.claude/projects/p1"

echo "maintainer"
cat > "$T/bin/claude-maint" <<'X'
#!/bin/bash
# Fake claude. With the maintainer's flags it plays the maintainer: checks off candidate lines and writes a note.
cat >/dev/null
if [[ "$*" == *"--permission-mode acceptEdits"* ]]; then
  echo "$*" >"$FAKE_ARGS"; echo "cwd=$PWD" >>"$FAKE_ARGS"
  [ -n "$FAKE_EDIT_FAIL" ] && { echo "529 overloaded" >&2; exit 1; }
  for f in inbox/candidates-*.md; do [ -f "$f" ] && perl -pi -e 's/^- \[ \]/- [x]/' "$f"; done
  mkdir -p knowledge; echo "# Prices in cents" >knowledge/prices.md
  [ -n "$FAKE_TOUCH_PRIVATE" ] && echo x >private/leak.md
  echo "processed 1 line"; exit 0
fi
printf 'TITLE: Stripe checkout (fake)\n- Done: x\n'
X
chmod +x "$T/bin/claude-maint"; cp "$T/bin/claude" "$T/bin/claude.keep"; cp "$T/bin/claude-maint" "$T/bin/claude"
export FAKE_ARGS="$T/maint-args"
sed -i.bak "s|^MAINTAIN=.*|MAINTAIN=\"on\"|; s|^MAINTAIN_AGENT=.*|MAINTAIN_AGENT=\"claude\"|" "$H/mindpalace.conf"
git init -q --bare "$T/remote.git"; git -C "$V" remote add origin "$T/remote.git"
ml() { MP_HOME="$H" bash "$H/core/maintain.sh" "$@" 2>&1; }
# fresh candidates for the test
mkdir -p "$V/inbox"; printf -- '---\ntype: knowledge\n---\n- [ ] knowledge | prices in integer cents\n' >"$V/inbox/candidates-2026-01-01.md"
head_before=$(git -C "$V" rev-parse HEAD)
ml brain >"$T/ml.out"
t "config enables maintainer for claude"   "grep -qx 'MAINTAIN_AGENT=\"claude\"' '$H/mindpalace.conf'"
t "maintainer wrote the note"              "[ -f '$V/knowledge/prices.md' ]"
t "sorted candidate file archived"         "[ ! -f '$V/inbox/candidates-2026-01-01.md' ] && [ -f '$V/archive/candidates-2026-01-01.md' ]"
t "committed locally, tree clean"          "[ \"\$(git -C '$V' rev-parse HEAD)\" != '$head_before' ] && git -C '$V' log -1 --format=%s | grep -q '^Maintainer: ' && [ -z \"\$(git -C '$V' status --porcelain)\" ]"
t "never pushed (remote stays empty)"      "[ -z \"\$(git -C '$T/remote.git' rev-list --all 2>/dev/null)\" ]"
t "no push command anywhere in core"       "! grep -rnE 'git +(-C +[^ ]+ +)?push( |$)' '$H/core/maintain.sh' '$H/core/recover.sh' '$H/core/summarize.sh' '$H/core/common.sh' '$H/core/lessons.sh'"
t "agent: file tools only, no Bash"        "grep -q -- '--tools Read,Edit,Write,Glob,Grep' '$FAKE_ARGS' && ! grep -q 'Bash' '$FAKE_ARGS'"
t "agent: runs inside the vault"           "grep -qx 'cwd=$V' '$FAKE_ARGS'"
t "agent: private folder forbidden"        "grep -q 'Read(./private/\*\*)' '$FAKE_ARGS' && grep -q 'Edit(./private/\*\*)' '$FAKE_ARGS'"
# private touched -> no commit
printf -- '- [ ] knowledge | another\n' >"$V/inbox/candidates-2026-01-02.md"; head_before=$(git -C "$V" rev-parse HEAD)
FAKE_TOUCH_PRIVATE=1 ml brain >"$T/ml.out"
t "private folder touched: error, no commit" "grep -q 'ERROR: files in private changed' '$T/ml.out' && [ \"\$(git -C '$V' rev-parse HEAD)\" = '$head_before' ]"
rm -f "$V/private/leak.md"
# model failure: no commit, retried
printf -- '- [ ] knowledge | third\n' >"$V/inbox/candidates-2026-01-03.md"; head_before=$(git -C "$V" rev-parse HEAD)
FAKE_EDIT_FAIL=1 ml brain >"$T/ml.out"
t "model failure: retried, then no commit"   "grep -q 'retry 2/2' '$T/ml.out' && grep -q 'ERROR: maintainer model call failed' '$T/ml.out' && [ \"\$(git -C '$V' rev-parse HEAD)\" = '$head_before' ]"
# AUTO_COMMIT off
sed -i.bak 's|^AUTO_COMMIT=.*|AUTO_COMMIT="off"|' "$H/mindpalace.conf"
ml brain >"$T/ml.out"
t "AUTO_COMMIT=off: files change, no commit" "grep -q 'AUTO_COMMIT is off' '$T/ml.out' && [ \"\$(git -C '$V' rev-parse HEAD)\" = '$head_before' ] && [ -n \"\$(git -C '$V' status --porcelain)\" ]"
git -C "$V" add -A >/dev/null; git -C "$V" -c user.name=t -c user.email=t@t commit -qm "test: settle" ; sed -i.bak 's|^AUTO_COMMIT=.*|AUTO_COMMIT="on"|' "$H/mindpalace.conf"
# not a git repo
mv "$V/.git" "$T/git.keep"; printf -- '- [ ] knowledge | fourth\n' >"$V/inbox/candidates-2026-01-04.md"
ml brain >"$T/ml.out"
t "vault without git: works, commit skipped" "grep -q 'not a git repository' '$T/ml.out' && [ -f '$V/archive/candidates-2026-01-04.md' ]"
mv "$T/git.keep" "$V/.git"
# off, unsupported, locked
sed -i.bak 's|^MAINTAIN=.*|MAINTAIN="off"|' "$H/mindpalace.conf"; printf -- '- [ ] knowledge | fifth\n' >"$V/inbox/candidates-2026-01-05.md"
ml brain >/dev/null
t "MAINTAIN=off: nothing happens"            "grep -q '^- \[ \]' '$V/inbox/candidates-2026-01-05.md'"
sed -i.bak 's|^MAINTAIN=.*|MAINTAIN="on"|; s|^MAINTAIN_AGENT=.*|MAINTAIN_AGENT="codex"|' "$H/mindpalace.conf"
ml brain >"$T/ml.out"
t "codex: unsupported, stays off"            "grep -q 'unsupported: codex' '$T/ml.out' && grep -q '^- \[ \]' '$V/inbox/candidates-2026-01-05.md'"
t "gemini: unsupported too"                  "! grep -q '^mp_agent_edit()' '$H/adapters/gemini/adapter.sh' '$H/adapters/codex/adapter.sh'"
sed -i.bak 's|^MAINTAIN_AGENT=.*|MAINTAIN_AGENT="claude"|' "$H/mindpalace.conf"
sleep 300 & LV=$!; LVS=$(MP_HOME="$H" bash -c 'source "$MP_HOME/core/common.sh"; mp_proc_start '"$LV")
printf '%s %s\n' "$LV" "$LVS" >"$H/state/maintain-brain.pid"
ml brain >"$T/ml.out"
t "second maintainer waits for the running one" "grep -q 'another maintainer is running' '$T/ml.out' && [ -e '$H/state/maintain-brain.again' ] && grep -q '^- \[ \]' '$V/inbox/candidates-2026-01-05.md'"
kill $LV 2>/dev/null; rm -f "$H/state/maintain-brain.pid" "$H/state/maintain-brain.again"
printf '999999 Mon Jan  1 00:00:00 2001\n' >"$H/state/maintain-brain.pid"
ml brain >"$T/ml.out"
t "stale maintainer lock is taken over"      "grep -q 'stale lock' '$T/ml.out' && [ -f '$V/archive/candidates-2026-01-05.md' ]"
# a finished summary starts the maintainer by itself
printf -- '- [ ] knowledge | sixth\n' >"$V/inbox/candidates-2026-01-06.md"
MP_HOME="$H" bash "$H/core/summarize.sh" claude "$T/code/app" "$FX/claude.jsonl" s-trigger end >/dev/null 2>&1
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -f "$V/archive/candidates-2026-01-06.md" ] && break; sleep 0.5; done
t "summary end triggers the maintainer"      "[ -f '$V/archive/candidates-2026-01-06.md' ]"
cp "$T/bin/claude.keep" "$T/bin/claude"; rm -f "$T/bin/claude.keep"
sed -i.bak "s|^MAINTAIN=.*|MAINTAIN=\"off\"|" "$H/mindpalace.conf"

echo "lessons cycle (fake dates)"
LV="$T/lessons-vault"; mkdir -p "$LV/memory"; cp "$V/memory/mistakes.md" "$LV/memory/mistakes.md"
perl -0pi -e 's/(## Active rules\n<!--[^\n]*-->\n)/$1- [c-trial] (trial) Always run the tests before saying done.\n- [d-rule] (rule) Never edit generated files.\n/; s/(## Records\n<!--[^\n]*-->\n)/$1### a-observed\n1 · observed · 2026-02-01\n- 2026-02-01: once\n\n### b-second\n2 · observed · 2026-02-01\n- 2026-02-01: twice\n\n### c-trial\n2 · trial · 2026-01-01\n- 2026-01-01: x\n\n### d-rule\n3 · rule · 2026-01-01\n- 2026-01-01: y\n/' "$LV/memory/mistakes.md"
lz() { MP_HOME="$H" MP_TODAY="$1" bash "$H/core/lessons.sh" "$LV"; }
lz 2026-02-05 >"$T/lz.out"
t "count 2 becomes trial + rule line"        "grep -q '^2 · trial · 2026-02-01' '$LV/memory/mistakes.md' && grep -q '^- \[b-second\] (trial)' '$LV/memory/mistakes.md'"
t "observed (count 1) stays observed"        "grep -q '^1 · observed · 2026-02-01' '$LV/memory/mistakes.md'"
t "trial 35 days without repeat becomes rule" "grep -q '^2 · rule · 2026-01-01' '$LV/memory/mistakes.md' && grep -q '^- \[c-trial\] (rule)' '$LV/memory/mistakes.md'"
t "trial under 30 days is kept"              "grep -q '^- \[b-second\] (trial)' '$LV/memory/mistakes.md'"
t "rule under 90 days is kept"               "grep -q '^### d-rule' '$LV/memory/mistakes.md' && [ ! -f '$LV/archive/mistakes-retired.md' ]"
sum1=$(cksum <"$LV/memory/mistakes.md"); lz 2026-02-05 >"$T/lz.out"
t "second run on the same day changes nothing" "[ \"\$(cksum <'$LV/memory/mistakes.md')\" = '$sum1' ] && grep -q '0 promoted, 0 retired' '$T/lz.out'"
lz 2026-04-10 >"$T/lz.out"
t "rule 99 days without repeat is retired"   "grep -q '^### d-rule' '$LV/archive/mistakes-retired.md' && ! grep -q 'd-rule' '$LV/memory/mistakes.md'"
t "retired rule keeps its text in the archive" "grep -q 'Rule was: Never edit generated files' '$LV/archive/mistakes-retired.md'"
t "promoted rule can retire in the same run"   "grep -q '^### c-trial' '$LV/archive/mistakes-retired.md' && grep -q '^2 · rule · 2026-02-01' '$LV/memory/mistakes.md'"
t "retired file has frontmatter"             "head -1 '$LV/archive/mistakes-retired.md' | grep -qx -- '---'"
# cap on active rules
cat >>"$LV/memory/mistakes.md" <<'X'

### e-new
2 · trial · 2026-04-01
- 2026-04-01: e

### f-newer
2 · trial · 2026-04-05
- 2026-04-05: f
X
perl -0pi -e 's/(## Active rules\n<!--[^\n]*-->\n)/$1- [e-new] (trial) Rule E.\n- [f-newer] (trial) Rule F.\n/' "$LV/memory/mistakes.md"
sed -i.bak 's|^LESSON_MAX_RULES=.*|LESSON_MAX_RULES=2|' "$H/mindpalace.conf"
lz 2026-04-10 >"$T/lz.out"
t "more than the cap: unused longest is retired" "grep -q '^### b-second' '$LV/archive/mistakes-retired.md' && grep -q '^### e-new' '$LV/memory/mistakes.md' && grep -q '^### f-newer' '$LV/memory/mistakes.md'"
sed -i.bak 's|^LESSON_MAX_RULES=.*|LESSON_MAX_RULES=15|' "$H/mindpalace.conf"
t "dates work without GNU date"              "[ \"\$(MP_HOME='$H' bash -c 'source \"\$MP_HOME/core/common.sh\"; mp_days_between 2026-01-01 2026-03-01')\" = 59 ]"

echo "session start waits for the previous session's end work"
WS="$H/state"; mkdir -p "$WS"; rm -f "$WS"/*.pid
sed -i.bak 's|^SESSION_WAIT_SEC=.*|SESSION_WAIT_SEC=3|' "$H/mindpalace.conf"; grep -q '^SESSION_WAIT_SEC=' "$H/mindpalace.conf" || echo 'SESSION_WAIT_SEC=3' >>"$H/mindpalace.conf"
ssw() { printf '{"cwd":"%s","session_id":"%s","transcript_path":"","source":"startup"}' "$V" "${1:-waitcur}" | bash "$H/adapters/claude/hooks/session-start.sh"; }
sleep 300 & WLIVE=$!; WLIVES=$(MP_HOME="$H" bash -c 'source "$MP_HOME/core/common.sh"; mp_proc_start '"$WLIVE")
s0=$(date +%s); ssw >"$T/ws.out"; s1=$(date +%s)
t "no lock: no wait, no warning"              "[ $((s1-s0)) -le 2 ] && ! grep -q 'still running' '$T/ws.out' && grep -q 'MindPalace memory' '$T/ws.out'"
printf '%s %s\n' "$WLIVE" "$WLIVES" >"$WS/maintain-brain.pid"
s0=$(date +%s); ssw >"$T/ws.out"; s1=$(date +%s)
t "held lock: waits, then warns first line"   "[ $((s1-s0)) -ge 3 ] && [ $((s1-s0)) -le 8 ] && head -1 '$T/ws.out' | grep -q 'still running' && grep -q 'MindPalace memory' '$T/ws.out'"
rm -f "$WS/maintain-brain.pid"
printf '%s %s\n' "$WLIVE" "$WLIVES" >"$WS/claude-prevsess.pid"
s0=$(date +%s); ssw >"$T/ws.out"; s1=$(date +%s)
t "held summary lock of another session waits" "[ $((s1-s0)) -ge 3 ] && grep -q 'still running' '$T/ws.out'"
rm -f "$WS/claude-prevsess.pid"
printf '%s %s\n' "$WLIVE" "$WLIVES" >"$WS/claude-waitcur.pid"
s0=$(date +%s); ssw >"$T/ws.out"; s1=$(date +%s)
t "own session lock is not waited for"        "[ $((s1-s0)) -le 2 ] && ! grep -q 'still running' '$T/ws.out'"
rm -f "$WS/claude-waitcur.pid"
printf '999999 Mon Jan  1 00:00:00 2001\n' >"$WS/maintain-brain.pid"
s0=$(date +%s); ssw >"$T/ws.out"; s1=$(date +%s)
t "stale PID lock does not block"             "[ $((s1-s0)) -le 2 ] && ! grep -q 'still running' '$T/ws.out'"
printf '%s %s\n' "$WLIVE" "$WLIVES" >"$WS/maintain-brain.pid"; ( sleep 1; rm -f "$WS/maintain-brain.pid" ) &
s0=$(date +%s); ssw >"$T/ws.out"; s1=$(date +%s)
t "lock released during the wait: no warning" "[ $((s1-s0)) -le 3 ] && ! grep -q 'still running' '$T/ws.out'"
printf '%s %s\n' "$WLIVE" "$WLIVES" >"$WS/maintain-brain.pid"
t "codex/gemini hooks wait and warn too"      "printf '{\"cwd\":\"%s\",\"session_id\":\"x\"}' '$V' | bash '$H/adapters/gemini/hooks/session-start.sh' | jq -e '.hookSpecificOutput.additionalContext | test(\"still running\")' && printf '{\"cwd\":\"%s\",\"session_id\":\"x\"}' '$V' | bash '$H/adapters/codex/hooks/session-start.sh' | jq -e '.hookSpecificOutput.additionalContext | test(\"still running\")'"
kill $WLIVE 2>/dev/null; rm -f "$WS"/*.pid
t "installers: SessionStart hook timeout >= 60 s"  "grep -q 'SessionStart\";{hooks:\[{type:\"command\", command:\$s, timeout:60' '$H/adapters/claude/install.sh' && grep -q 'timeout:60, statusMessage:\"Loading' '$H/adapters/codex/install.sh' && grep -q 'mindpalace-memory\", command:\$s, timeout:60000' '$H/adapters/gemini/install.sh'"

echo "unfinished sessions (all folders)"
sed -i.bak 's|^RECOVER=.*|RECOVER="off"|' "$H/mindpalace.conf"
OPEN="$H/state/open"; rm -rf "$OPEN"; mkdir -p "$T/elsewhere/a" "$T/elsewhere/b"
cp "$FX/claude.jsonl" "$T/tr-dead.jsonl"
ss() { printf '{"cwd":"%s","session_id":"%s","transcript_path":"%s","source":"%s"}' "$1" "$2" "${3:-}" "${4:-startup}" | bash "$H/adapters/claude/hooks/session-start.sh"; }
rec() { # rec <file name> <cwd> <transcript> <pid> <pid start>
  mkdir -p "$OPEN"; printf '%s\n%s\n%s\n%s\n%s\n' "$2" "$3" "$(date +%s)" "$4" "$5" >"$OPEN/$1"; }
( sleep 0 ) & DEADPID=$!; wait $DEADPID 2>/dev/null
sleep 300 & LIVEPID=$!; LIVEST=$(MP_HOME="$H" bash -c 'source "$MP_HOME/core/common.sh"; mp_proc_start '"$LIVEPID")

t "start writes an open record"            "ss '$T/elsewhere/a' cur1 '$T/tr-new.jsonl' >/dev/null; [ -f '$OPEN/claude-cur1' ] && [ \"\$(sed -n 1p '$OPEN/claude-cur1')\" = '$T/elsewhere/a' ]"
t "start outside vaults prints nothing"    "[ -z \"\$(ss '$T/elsewhere/a' cur1b '$T/tr-new.jsonl')\" ]"
rm -f "$OPEN"/*
rec claude-dead1 "$T/elsewhere/a" "$T/tr-dead.jsonl" "$DEADPID" "Mon Jan  1 00:00:00 2001"
out=$(ss "$T/elsewhere/a" new1 "$T/tr-new.jsonl")
t "dead record: warning block printed"     "grep -q '^## Unfinished session' <<<\"\$out\""
t "warning: last request + last state"     "grep -q -- '- Last request: ' <<<\"\$out\" && grep -q -- '- Last state: ' <<<\"\$out\""
t "warning: transcript path + digest command" "grep -qF '$T/tr-dead.jsonl' <<<\"\$out\" && grep -q 'core/session-digest.sh. claude' <<<\"\$out\""
t "warning: asks the user, no silent resume" "grep -q 'Do not continue without their approval' <<<\"\$out\" && grep -q 'Shall I continue' <<<\"\$out\""
t "warning: resume command only as footnote" "grep -q '^(Footnote.*claude --resume' <<<\"\$out\" && [ \$(grep -c 'claude --resume' <<<\"\$out\") = 1 ]"
t "warning is short"                       "[ \${#out} -lt 2500 ]"
t "warning is one-time (record consumed)"  "[ ! -f '$OPEN/claude-dead1' ] && [ -z \"\$(ss '$T/elsewhere/a' new2 '$T/tr-new.jsonl')\" ]"
rm -f "$OPEN"/*
rec claude-live1 "$T/elsewhere/a" "$T/tr-dead.jsonl" "$LIVEPID" "$LIVEST"
t "live PID: parallel session, no warning" "[ -z \"\$(ss '$T/elsewhere/a' new3 '$T/tr-new.jsonl')\" ] && [ -f '$OPEN/claude-live1' ]"
rm -f "$OPEN"/*
rec claude-recycled "$T/elsewhere/a" "$T/tr-dead.jsonl" "$LIVEPID" "Mon Jan  1 00:00:00 2001"
if [ -n "$LIVEST" ]; then t "PID reused by another process = dead" "grep -q Unfinished <<<\"\$(ss '$T/elsewhere/a' new3b '$T/tr-new.jsonl')\""
else echo "  - skipped: PID reuse (ps -o lstart= unavailable here)"; fi
rm -f "$OPEN"/*
rec claude-dead2 "$T/elsewhere/a" "$T/tr-dead.jsonl" "$DEADPID" "x"
t "other folder: no warning, record kept"  "[ -z \"\$(ss '$T/elsewhere/b' new4 '$T/tr-new.jsonl')\" ] && [ -f '$OPEN/claude-dead2' ]"
t "back in that folder: warning appears"   "grep -q Unfinished <<<\"\$(ss '$T/elsewhere/a' new5 '$T/tr-new.jsonl')\""
rm -f "$OPEN"/*
rec claude-dead3 "$T/elsewhere/a" "$T/tr-dead.jsonl" "$DEADPID" "x"
t "resume: no warning, record consumed"    "[ -z \"\$(ss '$T/elsewhere/a' new6 '$T/tr-new.jsonl' resume)\" ] && [ ! -f '$OPEN/claude-dead3' ]"
rec claude-dead4 "$T/elsewhere/a" "$T/tr-dead.jsonl" "$DEADPID" "x"
perl -e 'my $o=time-8*86400; utime($o,$o,$ARGV[0])' "$OPEN/claude-dead4"
t "record older than 7 days: dropped, no warning" "[ -z \"\$(ss '$T/elsewhere/a' new7 '$T/tr-new.jsonl')\" ] && [ ! -f '$OPEN/claude-dead4' ]"
rm -f "$OPEN"/*
rec claude-nopid "$T/elsewhere/a" "$T/tr-dead.jsonl" "" ""
perl -e 'my $o=time-86400; utime($o,$o,$ARGV[0])' "$T/tr-dead.jsonl"
t "no PID, transcript idle for a day: dead" "grep -q Unfinished <<<\"\$(ss '$T/elsewhere/a' new8 '$T/tr-new.jsonl')\""
rec claude-nopid2 "$T/elsewhere/a" "$T/tr-dead.jsonl" "" ""; touch "$T/tr-dead.jsonl"
t "no PID, transcript active just now: alive" "[ -z \"\$(ss '$T/elsewhere/a' new9 '$T/tr-new.jsonl')\" ] && [ -f '$OPEN/claude-nopid2' ]"
rm -f "$OPEN"/*
# end vs compact
ss "$T/elsewhere/a" endtest "$T/none.jsonl" >/dev/null
printf '{"cwd":"%s","session_id":"endtest","transcript_path":"%s"}' "$T/elsewhere/a" "$T/none.jsonl" | bash "$H/adapters/claude/hooks/session-end.sh" compact
t "compact does not delete the record"     "[ -f '$OPEN/claude-endtest' ]"
printf '{"cwd":"%s","session_id":"endtest","transcript_path":"%s"}' "$T/elsewhere/a" "$T/none.jsonl" | bash "$H/adapters/claude/hooks/session-end.sh" end
t "real end deletes the record"            "[ ! -f '$OPEN/claude-endtest' ]"
ss "$T/elsewhere/a" cmp1 "$T/none.jsonl" compact >/dev/null
t "start with source=compact: nothing recorded" "[ ! -f '$OPEN/claude-cmp1' ]"
# the tool's own PID is found through the parent processes
mkdir -p "$T/fakebin"; cat >"$T/fakebin/claude" <<X
#!/bin/bash
echo \$\$ >"$T/fakepid"
echo '{"cwd":"$T/elsewhere/a","session_id":"pidtest","transcript_path":"$T/none.jsonl"}' | bash "$H/adapters/claude/hooks/session-start.sh" >/dev/null
ps -o comm= -p \$\$ >"$T/fakecomm"
X
chmod +x "$T/fakebin/claude"; "$T/fakebin/claude"
if grep -q 'claude' "$T/fakecomm" 2>/dev/null; then
  t "tool PID recorded via parent walk"    "[ \"\$(sed -n 4p '$OPEN/claude-pidtest')\" = \"\$(cat '$T/fakepid')\" ]"
else echo "  - skipped: parent-process walk (this platform's ps shows the interpreter, not the script name)"; fi
rm -f "$OPEN"/*
# other tools: Codex and Gemini hooks show the warning too, cross-tool
cp "$FX/codex.jsonl" "$T/tr-codex.jsonl"; cp "$FX/gemini.json" "$T/tr-gemini.json"
rec codex-dc1 "$T/elsewhere/a" "$T/tr-codex.jsonl" "$DEADPID" "x"
gout=$(printf '{"cwd":"%s","session_id":"g1","transcript_path":"","source":"startup"}' "$T/elsewhere/a" | bash "$H/adapters/gemini/hooks/session-start.sh")
t "gemini hook: warning in valid JSON, codex session read" "jq -e '.hookSpecificOutput.additionalContext | test(\"Unfinished session\") and test(\"Stripe|checkout|stripe\") and test(\"session-digest.sh. codex\")' <<<\"\$gout\""
rec claude-dc2 "$T/elsewhere/a" "$T/tr-dead.jsonl" "$DEADPID" "x"
cout=$(printf '{"cwd":"%s","session_id":"c1","transcript_path":"","source":"startup"}' "$T/elsewhere/a" | bash "$H/adapters/codex/hooks/session-start.sh")
t "codex hook: warning, under the size cap" "jq -e '.hookSpecificOutput.additionalContext | test(\"Unfinished session\") and length < 9001' <<<\"\$cout\""
rec codex-dc3 "$T/elsewhere/a" "$T/tr-codex.jsonl" "$DEADPID" "x"
t "codex warning keeps the codex footnote"  "printf '{\"cwd\":\"%s\",\"session_id\":\"c2\",\"transcript_path\":\"\",\"source\":\"startup\"}' '$T/elsewhere/a' | bash '$H/adapters/codex/hooks/session-start.sh' | jq -e '.hookSpecificOutput.additionalContext | test(\"codex resume\")'"
# digest
t "digest: normalized, short"               "d=\$(bash '$H/core/session-digest.sh' claude '$FX/claude.jsonl' 50); grep -q '^USER: ' <<<\"\$d\" && [ \${#d} -le 4100 ]"
printf '{"type":"user","message":{"content":"my key is sk-abcdefghijklmnopqrstuvwxyz123456 ok"},"timestamp":"2026-01-01T00:00:00Z"}\n' >"$T/tr-secret.jsonl"
t "digest scrubs secrets"                   "d=\$(bash '$H/core/session-digest.sh' claude '$T/tr-secret.jsonl'); grep -q SECRET <<<\"\$d\" && ! grep -q abcdefghijklmnop <<<\"\$d\""
t "no Python anywhere in the package"       "! grep -rIlE 'python3? |\.py\b' '$ROOT/core' '$ROOT/adapters' '$ROOT/lib' '$ROOT/install.sh' '$ROOT/doctor.sh' '$ROOT/update.sh'"
# startup time with open-session bookkeeping
rec claude-x1 "$T/elsewhere/b" "$T/tr-dead.jsonl" "$LIVEPID" "$LIVEST"
t0=$(hr); ss "$T/elsewhere/b" timing "$T/none.jsonl" >/dev/null; t1=$(hr)
t "session start with bookkeeping is fast"  "perl -e 'exit(($t1 - $t0) < $FAST_MAX ? 0 : 1)'"
kill $LIVEPID 2>/dev/null; rm -rf "$OPEN"
sed -i.bak 's|^RECOVER=.*|RECOVER="on"|' "$H/mindpalace.conf"

echo "claude: long-lived token file"
cp "$T/bin/claude" "$T/bin/claude.keep"
cat >"$T/bin/claude" <<'X'
#!/bin/bash
cat >/dev/null
printf '%s' "$CLAUDE_CODE_OAUTH_TOKEN" >"$TOKEN_SEEN"
echo "request failed, token was $CLAUDE_CODE_OAUTH_TOKEN" >&2
exit 1
X
chmod +x "$T/bin/claude"
printf '  sk-ant-oat01-AbCdEf  \n\tGhIjKl123\r\n  \n' >"$T/tok"; chmod 600 "$T/tok"
sed -i.bak "s|^CLAUDE_OAUTH_TOKEN_FILE=.*|CLAUDE_OAUTH_TOKEN_FILE=\"$T/tok\"|; s|^SUMMARY_AGENT=.*|SUMMARY_AGENT=\"claude\"|" "$H/mindpalace.conf"
rm -f "$T/token-seen" "$H/state/hook.log"
TOKEN_SEEN="$T/token-seen" MP_HOME="$H" bash "$H/core/summarize.sh" claude "$T/code/app" "$FX/claude.jsonl" s-token end >>"$H/state/hook.log" 2>&1
t "token file: all whitespace removed"       "[ \"\$(cat '$T/token-seen')\" = 'sk-ant-oat01-AbCdEfGhIjKl123' ]"
t "token value never reaches the log"        "[ -s '$H/state/hook.log' ] && ! grep -q 'AbCdEf' '$H/state/hook.log' && ! grep -q 'GhIjKl123' '$H/state/hook.log'"
t "log still shows the failure (redacted)"   "grep -q 'token was .TOKEN.' '$H/state/hook.log'"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) WINTOK=1 ;; *) WINTOK=0 ;; esac
if [ "$WINTOK" = 1 ]; then
  t "doctor: token file accepted (Windows)"    "bash '$H/doctor.sh' | grep -q 'token file present'"
  echo "  - skipped: token file mode check (no permission bits on Windows)"
else
  t "doctor: mode 600 accepted"                "bash '$H/doctor.sh' | grep -q 'token file has mode 600'"
  chmod 644 "$T/tok"
  t "doctor: mode 644 rejected"              "out=\$(bash '$H/doctor.sh'); ! bash '$H/doctor.sh' >/dev/null && grep -q 'mode 644, must be 600' <<<\"\$out\""
  t "doctor never prints the token"          "! bash '$H/doctor.sh' | grep -q 'AbCdEf'"
  chmod 600 "$T/tok"
fi
t "maintainer also gets the token"           "grep -q 'mp_claude_run mp_timeout' '$H/adapters/claude/adapter.sh' && [ \$(grep -c 'mp_claude_run mp_timeout' '$H/adapters/claude/adapter.sh') = 2 ]"
sed -i.bak "s|^CLAUDE_OAUTH_TOKEN_FILE=.*|CLAUDE_OAUTH_TOKEN_FILE=\"\"|" "$H/mindpalace.conf"
cp "$T/bin/claude.keep" "$T/bin/claude"; rm -f "$T/bin/claude.keep"; rm -f "$H/state/hook.log"

echo "repository address"
cp -R "$ROOT" "$T/repo-copy" 2>/dev/null; rm -rf "$T/repo-copy/.git"
SLUG=$(tr -d "[:space:]" <"$ROOT/REPO")
t "README prompt points at the raw AGENT_INSTALL.md" "grep -qF \"https://raw.githubusercontent.com/$SLUG/main/AGENT_INSTALL.md\" '$ROOT/README.md'"
t "set-repo.sh rewrites every occurrence"           "bash '$T/repo-copy/scripts/set-repo.sh' someone/other-name >/dev/null && ! grep -rqF --exclude-dir=.git 'bozokosman/mindpalace' '$T/repo-copy' && grep -q 'raw.githubusercontent.com/someone/other-name/main' '$T/repo-copy/README.md' && [ \"\$(cat '$T/repo-copy/REPO')\" = someone/other-name ]"
rm -rf "$T/repo-copy"

echo "github layout"
t "test workflow: ubuntu, macos, windows"     "grep -q 'ubuntu-latest, macos-latest, windows-latest' '$ROOT/.github/workflows/test.yml' && grep -q 'bash tests/run.sh' '$ROOT/.github/workflows/test.yml'"
t "release workflow: v* tag, draft, checksum" "grep -q \"tags: \['v\*'\]\" '$ROOT/.github/workflows/release.yml' && grep -q -- '--draft' '$ROOT/.github/workflows/release.yml' && grep -q sha256sum '$ROOT/.github/workflows/release.yml'"
t "every action is version-pinned"            "! grep -hE 'uses: ' '$ROOT'/.github/workflows/*.yml | grep -vE '@v[0-9]+'"
t "issue and PR templates exist"              "[ -f '$ROOT/.github/PULL_REQUEST_TEMPLATE.md' ] && [ -f '$ROOT/.github/ISSUE_TEMPLATE/bug_report.md' ]"
t "LICENSE is MIT, README says so"            "head -1 '$ROOT/LICENSE' | grep -q 'MIT License' && grep -q 'Copyright (c) 2026 Osman Bozok' '$ROOT/LICENSE' && ! grep -qi 'all rights reserved' '$ROOT/README.md'"
t "gitattributes: sh/md LF, ps1 CRLF"         "grep -q '^\*.sh text eol=lf' '$ROOT/.gitattributes' && grep -q '^\*.md text eol=lf' '$ROOT/.gitattributes' && grep -q '^\*.ps1 text eol=crlf' '$ROOT/.gitattributes'"
t "no bash 4+ features in scripts"            "! grep -rnE 'declare -A|\\\$\{[A-Za-z_]+(,,|\^\^)\}|^[^#]*\b(mapfile|readarray)\b' '$ROOT/core' '$ROOT/lib' '$ROOT/adapters' '$ROOT/install.sh' '$ROOT/doctor.sh' '$ROOT/uninstall.sh' '$ROOT/update.sh' '$ROOT/scripts'"
t "no GNU-only date/stat/readlink/sed -i"     "! grep -rnE 'date -d|stat -c|readlink -f|sed -i [^.]|/proc/' '$ROOT/core' '$ROOT/lib' '$ROOT/adapters' '$ROOT/install.sh' '$ROOT/doctor.sh' '$ROOT/uninstall.sh' '$ROOT/update.sh' '$ROOT/scripts'"
t "every shell script passes bash -n"         "for f in \$(cd '$ROOT' && git ls-files '*.sh' 2>/dev/null || find . -name '*.sh'); do bash -n '$ROOT/'\$f || exit 1; done"
if command -v shellcheck >/dev/null; then t "shellcheck (errors only)" "shellcheck -S error -x \$(cd '$ROOT' && git ls-files '*.sh' 2>/dev/null)"; else echo "  - skipped: shellcheck not installed"; fi
t "no personal data in the repo"              "[ -z \"\$(grep -rIniE 'podgorica|vigrad|/home/[a-z]|@proton|@gmail|osman' --exclude-dir=.git --exclude=run.sh '$ROOT' | grep -v -e bozokosman -e 'Osman Bozok')\" ]"

echo "release metadata"
t "VERSION is 1.3.0 and CHANGELOG has the entry" "[ \"\$(tr -d '[:space:]' <'$ROOT/VERSION')\" = 1.3.0 ] && grep -q '^## 1.3.0 ' '$ROOT/CHANGELOG.md' && grep -q 'v1.3.0' '$ROOT/README.md'"
t "installed version matches the package"      "[ \"\$(cat '$H/VERSION')\" = \"\$(cat '$ROOT/VERSION')\" ]"
t "RULES.md: no-hooks section checks pending work" "grep -q 'in-progress.md' '$V/RULES.md' && grep -q 'candidates-' '$V/RULES.md' && grep -q 'Do not continue without a yes' '$V/RULES.md'"
t "AGENT_INSTALL: plan first, no implied consent" "grep -q 'install.sh --plan' '$ROOT/AGENT_INSTALL.md' && grep -q 'not permission to change anything' '$ROOT/AGENT_INSTALL.md' && grep -q 'Never install system packages' '$ROOT/AGENT_INSTALL.md'"

echo "rules-only tools (zed, qwen)"
mkdir -p "$T/.qwen"; echo "# my qwen notes" > "$T/.qwen/QWEN.md"
bash "$ROOT/install.sh" --yes --agents claude,codex,gemini,zed,qwen >/dev/null 2>&1
t "zed: rules block created"   "grep -q 'read $V/RULES.md' '$T/.config/zed/AGENTS.md'"
t "qwen: block appended, notes kept" "grep -q mindpalace:start '$T/.qwen/QWEN.md' && grep -q '# my qwen notes' '$T/.qwen/QWEN.md'"
t "doctor healthy with 5 tools" "bash '$H/doctor.sh'"
t "summarizer still a full adapter" "grep -qE '^SUMMARY_AGENT=\"(claude|codex|gemini)\"' '$H/mindpalace.conf'"
t "plan lists rules-only tools" "bash '$ROOT/install.sh' --plan --agents zed | grep -q 'Zed agent.*RULES.md'"

echo "multiple vaults"
bash "$ROOT/install.sh" --yes --vault work="$T/WorkBrain" --projects work="$T/work-code" >/dev/null 2>&1
W="$T/WorkBrain"; mkdir -p "$T/work-code/api/src"
t "second vault added, first kept" "grep -qx 'VAULTS=\"brain work\"' '$H/mindpalace.conf' && grep -qx 'DEFAULT_VAULT=\"brain\"' '$H/mindpalace.conf' && [ -f '$V/journal/time.csv' ]"
t "new vault created + named"  "head -1 '$W/AGENTS.md' | grep -qx '# work' && grep -q 'This vault: .work. at' '$W/RULES.md'"
t "pointer files in new vault" "grep -qx '@AGENTS.md' '$W/CLAUDE.md' && grep -qx '@./AGENTS.md' '$W/GEMINI.md'"
t "rules block lists vaults"   "grep -q 'work = $W (projects: $T/work-code)' '$T/.claude/CLAUDE.md' && [ \$(grep -c mindpalace:start '$T/.claude/CLAUDE.md') = 1 ]"
t "memory: work vault"         "echo '{\"cwd\":\"$W\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/claude/hooks/session-start.sh' | grep -q 'vault \"work\"'"
t "memory: work project"       "echo '{\"cwd\":\"$T/work-code/api/src\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/claude/hooks/session-start.sh' | grep -q 'Project memory: api (vault \"work\"'"
t "memory: brain still brain"  "echo '{\"cwd\":\"$V\"}' | MINDPALACE_DOCTOR=1 bash '$H/adapters/claude/hooks/session-start.sh' | grep -q 'vault \"brain\"'"
MP_HOME="$H" bash "$H/core/summarize.sh" claude "$T/work-code/api" "$FX/claude.jsonl" s-work end >/dev/null 2>&1
t "work session → work journal" "grep -q '\[api\]' '$W/journal/'\$(date +%F).md && ! grep -q 's-work' '$V/journal/time.csv'"
t "guard: private of 2nd vault" "jq -n --arg c 'cat $W/private/x' '{tool_input:{command:\$c}}' | bash '$H/adapters/claude/hooks/guard.sh' | jq -e '.hookSpecificOutput.permissionDecisionReason | test(\"vault .work.\")'"
t "doctor: both vaults"        "bash '$H/doctor.sh' | grep -q \"vault 'work'\""
t "--default switches default" "bash '$ROOT/install.sh' --yes --default work >/dev/null 2>&1 && grep -qx 'DEFAULT_VAULT=\"work\"' '$H/mindpalace.conf'"

echo "update (offline, fake releases)"
furl() {  # file:// URL; on Windows the native curl needs the drive form (file:///C:/...), not /tmp/...
  local p="$1"
  command -v cygpath >/dev/null && p=$(cygpath -m "$p")
  case "$p" in /*) printf 'file://%s' "$p" ;; *) printf 'file:///%s' "$p" ;; esac
}
fake_release() {  # fake_release VERSION: builds $T/rel/vVERSION/mindpalace.zip(+.sha256) from the current tree, like the release workflow
  local ver="$1" d="$T/rel/v$1" src="$T/relsrc-$1"
  rm -rf "$src"; mkdir -p "$d" "$src"
  ( cd "$ROOT" && tar -cf - --exclude=.git . ) | ( cd "$src" && tar -xf - )
  printf '%s\n' "$ver" > "$src/VERSION"
  ( cd "$src" && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm r \
      && git archive --format=zip --prefix="mindpalace-$ver/" -o "$d/mindpalace.zip" HEAD ) 2>/dev/null
  ( cd "$d" && { sha256sum mindpalace.zip 2>/dev/null || shasum -a 256 mindpalace.zip; } > mindpalace.zip.sha256 )
}
latest_json() { mkdir -p "$T/api"; printf '{"url":"x","tag_name":"%s","name":"x","draft":false}\n' "$1" > "$T/api/latest.json"; }
upd() { mkdir -p "$T/tmpd"; TMPDIR="$T/tmpd" MP_HOME="$H" MP_UPDATE_API_URL="$(furl "$T/api/latest.json")" MP_UPDATE_BASE_URL="$(furl "$T/rel")" bash "$H/update.sh" "$@"; }
t "install.sh puts update.sh in ~/.mindpalace"  "[ -x '$H/update.sh' ] && bash -n '$H/update.sh'"
INST=$(cat "$H/VERSION")
latest_json "v$INST"
t "update: up to date says so, exit 0"        "upd 2>&1 | grep -q 'already up to date'"
t "update --check: up to date, exit 0"        "upd --check >/dev/null"
fake_release 9.9.9
latest_json v9.9.9
t "update --check reports, installs nothing"  "out=\$(upd --check 2>&1) && grep -q \"v$INST → v9.9.9\" <<<\"\$out\" && [ \"\$(cat '$H/VERSION')\" = '$INST' ]"
t "update without --yes and no terminal refuses" "! upd </dev/null >/dev/null 2>&1 && [ \"\$(cat '$H/VERSION')\" = '$INST' ]"
cp "$T/rel/v9.9.9/mindpalace.zip.sha256" "$T/sha.good"
printf '%s  mindpalace.zip\n' 0000000000000000000000000000000000000000000000000000000000000000 > "$T/rel/v9.9.9/mindpalace.zip.sha256"
cp "$H/mindpalace.conf" "$T/conf.before"
t "checksum mismatch aborts, install unchanged" "out=\$(upd --yes 2>&1); [ \$? != 0 ] && grep -q 'checksum mismatch' <<<\"\$out\" && [ \"\$(cat '$H/VERSION')\" = '$INST' ] && cmp -s '$H/mindpalace.conf' '$T/conf.before'"
printf 'not a hash\n' > "$T/rel/v9.9.9/mindpalace.zip.sha256"
t "garbled checksum file aborts"              "! upd --yes >/dev/null 2>&1 && [ \"\$(cat '$H/VERSION')\" = '$INST' ]"
cp "$T/sha.good" "$T/rel/v9.9.9/mindpalace.zip.sha256"
t "missing release files abort cleanly"       "latest_json v9.9.8; ! upd --yes >/dev/null 2>&1 && [ \"\$(cat '$H/VERSION')\" = '$INST' ]"
latest_json v9.9.9
t "update from a newer release succeeds"      "upd --yes 2>&1 | tee '$T/upd.out' | grep -q 'MindPalace is now v9.9.9' && [ \"\$(cat '$H/VERSION')\" = 9.9.9 ]"
t "update ran the installer and doctor"       "grep -q 'updated ($INST → 9.9.9)' '$T/upd.out' && grep -q 'Healthy' '$T/upd.out'"
t "update keeps config, vaults and notes"     "grep -qx 'VAULTS=\"work brain\"' '$H/mindpalace.conf' && grep -qx 'DEFAULT_VAULT=\"work\"' '$H/mindpalace.conf' && [ -f '$V/journal/time.csv' ] && [ -f '$W/AGENTS.md' ]"
t "update leaves no temp dir behind"          "[ -z \"\$(ls -A '$T/tmpd')\" ]"
t "update again: now up to date"              "upd 2>&1 | grep -q 'already up to date'"
latest_json v0.1.0
t "downgrade refused, exit 0, nothing changed" "out=\$(upd --yes 2>&1) && grep -q 'never downgrades' <<<\"\$out\" && [ \"\$(cat '$H/VERSION')\" = 9.9.9 ]"
printf '{"message":"Not Found"}\n' > "$T/api/latest.json"
t "API without a release: clear error"        "out=\$(upd 2>&1); [ \$? != 0 ] && grep -q 'plain X.Y.Z tag' <<<\"\$out\""
rm -f "$T/api/latest.json"
t "API unreachable: clear error, no change"   "out=\$(upd 2>&1); [ \$? != 0 ] && grep -q 'could not ask GitHub' <<<\"\$out\" && [ \"\$(cat '$H/VERSION')\" = 9.9.9 ]"
t "update rejects unknown options"            "! upd --nope >/dev/null 2>&1"
t "update refuses when not installed"         "! MP_HOME='$T/nothing' bash '$ROOT/update.sh' --check >/dev/null 2>&1"
cp "$ROOT/VERSION" "$H/VERSION"   # back to the tree's version for the later checks

echo "uninstall"
bash "$H/uninstall.sh" --yes >/dev/null
t "claude hooks removed, user hook kept" "! grep -q mindpalace '$T/.claude/settings.json' && jq -e '.hooks.PreToolUse[0].matcher==\"Edit\"' '$T/.claude/settings.json'"
t "codex hooks removed"        "! grep -q mindpalace '$T/.codex/hooks.json'"
t "gemini hooks removed, settings kept" "! grep -q mindpalace '$T/.gemini/settings.json' && jq -e '.theme==\"dark\"' '$T/.gemini/settings.json'"
t "rules blocks removed"       "! grep -q mindpalace '$T/.claude/CLAUDE.md' '$T/.codex/AGENTS.md' '$T/.gemini/GEMINI.md' && grep -q '# my rules' '$T/.claude/CLAUDE.md'"
t "rules-only blocks removed" "! grep -q mindpalace '$T/.config/zed/AGENTS.md' '$T/.qwen/QWEN.md' && grep -q '# my qwen notes' '$T/.qwen/QWEN.md'"
t "vault untouched"            "[ -f '$V/INDEX.md' ] && [ -f '$V/journal/time.csv' ]"

rm -rf "$T"
echo "passed: $pass  failed: $failn"
[ "$failn" = 0 ]
