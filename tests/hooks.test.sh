#!/usr/bin/env bash
# Runs each keel hook against sample payloads and checks the decision.
# Usage: tests/hooks.test.sh
set -uo pipefail
# Run under a UTF-8 locale by default, as macOS terminals and CI runners do, so byte handling that only
# works in the C locale fails here first. KEEL_TEST_LOCALE picks another locale (for example C).
if [ -n "${KEEL_TEST_LOCALE:-}" ]; then _tloc=$KEEL_TEST_LOCALE
else
  _tlocs=$(locale -a 2>/dev/null; true)
  _tloc=$(printf '%s\n' "$_tlocs" | grep -i -x -e 'en_US\.UTF-8' -e 'en_US\.utf8' | head -n 1)
  [ -n "$_tloc" ] || _tloc=$(printf '%s\n' "$_tlocs" | grep -i -x -e 'C\.UTF-8' -e 'C\.utf8' | head -n 1)
  case "$_tloc:$(uname -s)" in :MINGW*|:MSYS*) _tloc=en_US.UTF-8 ;; esac   # Cygwin knows every locale name
fi
if [ -n "$_tloc" ]; then export LC_ALL="$_tloc" LANG="$_tloc"; echo "locale: $_tloc"
else echo "locale: no UTF-8 locale found; running in the caller's locale"; fi
HOOKS="$(cd "$(dirname "$0")/../hooks" && pwd)"
pass=0; fail=0

check() { # name, expected substring ("" = no output), actual
  if { [ -z "$2" ] && [ -z "$3" ]; } || { [ -n "$2" ] && printf '%s' "$3" | grep -q -- "$2"; }; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "${2:-<no output>}" "${3:-<no output>}"
  fi
}

# The command goes in on stdin: Linux caps a single argument at 128 KB.
bash_payload() { printf '%s' "$1" | jq -Rsc '{tool_name:"Bash",tool_input:{command:.}}'; }
careful() { bash_payload "$1" | "$HOOKS/careful.sh"; }

# careful.sh
check "rm -rf /"                 '"deny"' "$(careful 'rm -rf /')"
check "rm -rf ~"                 '"deny"' "$(careful 'sudo rm -fr ~')"
check "rm -rf \$HOME"            '"deny"' "$(careful 'rm -rf $HOME')"
check "chained rm -rf /"         '"deny"' "$(careful 'git commit -m "wip" && rm -rf /')"
check "rm -rf node_modules"      ''       "$(careful 'rm -rf node_modules')"
check "rm -rf ./build/"          ''       "$(careful 'rm -rf ./build/')"
check "force push main"          '"deny"' "$(careful 'git push --force origin main')"
check "force push -f master"     '"deny"' "$(careful 'git push -f origin master')"
check "plus refspec main"        '"deny"' "$(careful 'git push origin +main')"
check "force push branch"        '"ask"'  "$(careful 'git push --force-with-lease origin feat/x')"
check "normal push"              ''       "$(careful 'git push -u origin feat/main-menu')"
check "reset --hard"             '"ask"'  "$(careful 'git reset --hard HEAD~1')"
check "git clean -fd"            '"ask"'  "$(careful 'git clean -fd')"
check "branch -D"                '"ask"'  "$(careful 'git branch -D old')"
check "branch -d is fine"        ''       "$(careful 'git branch -d merged')"
check "checkout -- ."            '"ask"'  "$(careful 'git checkout -- .')"
check "checkout file is fine"    ''       "$(careful 'git checkout -- src/a.ts')"
check "--no-verify"              '"ask"'  "$(careful 'git commit --no-verify -m x')"
check "drop table"               '"ask"'  "$(careful 'psql -c "DROP TABLE users"')"
check "truncate table"           '"ask"'  "$(careful 'mysql -e "truncate table logs"')"
check "kubectl delete"           '"ask"'  "$(careful 'kubectl delete pod web-1')"
check "terraform destroy"        '"ask"'  "$(careful 'terraform destroy -auto-approve')"
check "plain ls"                 ''       "$(careful 'ls -la')"
check "unparseable payload"      '"ask"'  "$(printf 'not json' | "$HOOKS/careful.sh")"

# gate-guard.sh and evidence-stop.sh need a git repo with an open keel task
tmp=$(mktemp -d "${TMPDIR:-/tmp}/keel-test.XXXXXX") && [ -d "$tmp" ] || { echo "cannot create a temp dir; set TMPDIR to a writable path" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT
git -C "$tmp" init -q
printf 'it("a", () => {})\n' > "$tmp/a.test.ts"
git -C "$tmp" add . && git -C "$tmp" -c user.email=t@t -c user.name=t commit -qm init

edit() { jq -cn --arg f "$1" --arg d "$tmp" '{tool_name:"Edit",tool_input:{file_path:$f},cwd:$d}' | "$HOOKS/gate-guard.sh"; }

printf 'it.skip("a", () => {})\n' > "$tmp/a.test.ts"
check "gate: no task open"       ''       "$(edit "$tmp/a.test.ts")"

mkdir -p "$tmp/.work/t1"; printf 't1\n' > "$tmp/.work/current"
check "gate: new skip flagged"   'test skipped'      "$(edit "$tmp/a.test.ts")"
check "gate: logged once"        '1'                 "$(edit "$tmp/a.test.ts" >/dev/null; grep -c 'test skipped' "$tmp/.work/t1/gates.tsv")"
printf '// eslint-disable-next-line\nconst x = 1 // @ts-ignore\n' > "$tmp/b.ts"
out=$(edit "$tmp/b.ts")
check "gate: lint suppression"   'lint suppressed'   "$out"
check "gate: ts-ignore"          'type check suppressed' "$out"
printf 'it("a", () => {})\n' > "$tmp/a.test.ts"
check "gate: reverted is quiet"  ''       "$(edit "$tmp/a.test.ts")"
printf 'use .skip( carefully\n' > "$tmp/notes.md"
check "gate: markdown ignored"   ''       "$(edit "$tmp/notes.md")"

stop() { jq -cn --arg d "$tmp" --argjson a "${1:-false}" '{cwd:$d,stop_hook_active:$a}' | "$HOOKS/evidence-stop.sh"; }
task() { printf -- '---\nsize: %s\nphase: %s\n%s---\n# goal\n' "$1" "$2" "${3-tracker: https://claude.ai/artifact/x\n}" > "$tmp/.work/t1/task.md"; }
approve() { printf '## Counsel (Fable 5.2)\nCounsel verdict: approved (round 1)\n' > "$tmp/.work/t1/shape.md"; }

task M shape '';  check "stop: M shape needs nothing yet" ''     "$(stop)"
task M build;     check "stop: M build without counsel" 'Counsel verdict' "$(stop)"
approve
task M build;     check "stop: M build approved passes" ''      "$(stop)"
task M build '';  check "stop: M build without tracker" 'no tracker' "$(stop)"
task M build 'tracker: none (no Artifact tool)\n'
                  check "stop: tracker none is accepted" ''     "$(stop)"
task M prove;  check "stop: M prove no evidence" '"block"' "$(stop)"
               check "stop: second stop passes" ''         "$(stop true)"
task S done '';  rm "$tmp/.work/t1/shape.md"
               check "stop: S never blocks"     ''         "$(stop)"
task L ship;   approve; mkdir -p "$tmp/.work/t1/evidence"; : > "$tmp/.work/t1/evidence/empty.txt"
               check "stop: empty file is not evidence" '"block"' "$(stop)"
printf 'ok\n' > "$tmp/.work/t1/evidence/verify.txt"
               check "stop: L ship with evidence" ''       "$(stop)"
printf '## Counsel\nRound 1: Improve\n' > "$tmp/.work/t1/shape.md"
               check "stop: L ship, counsel not approved" 'Counsel verdict' "$(stop)"
rm "$tmp/.work/t1/shape.md"
task M build;  check "stop: debug rejoin, no plan approval" 'task.md has no' "$(stop)"
printf -- '---\nsize: M\nphase: build\ntracker: u\n---\n## Plan\nx\nCounsel verdict: approved (round 1)\n' > "$tmp/.work/t1/task.md"
               check "stop: approval in task.md accepted" ''  "$(stop)"
rm "$tmp/.work/current"
task M prove;  rm -rf "$tmp/.work/t1/evidence"
               check "stop: no open task passes" ''        "$(stop)"

# track.sh: its own repo, so the evidence-stop cases above stay independent
tr_repo="$tmp/tr"; mkdir -p "$tr_repo"; git -C "$tr_repo" init -q
printf 'x\n' > "$tr_repo/f"; git -C "$tr_repo" add . && git -C "$tr_repo" -c user.email=t@t -c user.name=t commit -qm init
TURL="https://claude.ai/code/artifact/trk1"; TLOG="$tr_repo/.work/t2/events.jsonl"
trk() { # hook event, extra payload fields (JSON object)
  local x=${2:-}; [ -n "$x" ] || x='{}'
  jq -cn --arg d "$tr_repo" --arg e "$1" --argjson x "$x" '{hook_event_name:$e, cwd:$d, session_id:"sess1234abcd"} + $x' | "$HOOKS/track.sh"
}
ttask() { printf -- '---\nsize: M\nphase: %s\n%b---\n# goal\n' "$1" "${2-tracker: $TURL\n}" > "$tr_repo/.work/t2/task.md"; }
ev() { grep -c -- "$1" "$TLOG" 2>/dev/null; }
dispatch() { trk PreToolUse "$(jq -cn --arg u "$1" '{tool_name:"Agent", tool_input:{prompt:"Build it.\nkeel-unit: \($u)\n", model:"sonnet", description:"build"}}')"; }
owner() { # unit, lease, [tracker url], [tool response], [assignedAt]
  local at=${5:-at-$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')}
  trk PostToolUse "$(jq -cn --arg u "$1" --arg l "$2" --arg url "${3:-$TURL}" --arg r "${4:-Updated tasks/$1 (version 4)}" --arg at "$at" \
    '{tool_name:"ArtifactData", tool_input:{action:"update", url:$url, collection:"tasks", doc_id:$u, data:{status:"building", assignee:{session:"sess1234", agent:"builder", model:"Sonnet 5.5"}, assignedAt:$at, leaseUntil:$l, attempt:1}}, tool_response:$r}')"
}
synced() { trk PostToolUse "$(jq -cn --arg url "$TURL" '{tool_name:"ArtifactData", tool_input:{action:"update", url:$url, collection:"status", doc_id:"current", data:{headline:"x"}}, tool_response:"ok"}')"; }
FUTURE="2099-01-01T00:00:00Z"; PAST="2000-01-01T00:00:00Z"

check "track: no task open"              ''              "$(trk SessionStart '{"source":"startup"}')"
check "track: nothing written without a task" ''         "$(ls "$tr_repo/.work" 2>/dev/null)"
mkdir -p "$tr_repo/.work/t2"; printf 't2\n' > "$tr_repo/.work/current"; ttask build
check "track: session start names the session" 'sess1234' "$(trk SessionStart '{"source":"startup"}')"
check "track: session start logged"      '1'             "$(ev '"type":"session.started"')"
check "track: starting phase recorded at session start" '1' "$(ev '"type":"phase.changed","session":"sess1234","agent":"main","data":{"phase":"build"}')"
check "track: gate not armed before a tracker write" '' "$(dispatch m1-t01)"
check "track: unarmed dispatch logged"   '1'             "$(ev '"type":"unit.dispatched"')"
check "track: owner write is quiet"      ''              "$(owner m1-t01 "$FUTURE")"
check "track: owner write logged"        '1'             "$(ev '"type":"unit.assigned","session":"sess1234","agent":"main","unit":"m1-t01"')"
check "track: tracker write logged"      '1'             "$(ev '"type":"tracker.write"')"
check "track: dispatch after owner write" ''             "$(dispatch m1-t01)"
check "track: second dispatch needs a new owner write" 'no owner recorded' "$(dispatch m1-t01)"
check "track: refusal logged"            '1'             "$(ev '"type":"dispatch.refused"')"
check "track: unassigned unit refused"   '"deny"'        "$(dispatch m1-t02)"
trk PostToolUse "$(jq -cn --arg url "$TURL" --arg l "$PAST" '{tool_name:"ArtifactData", tool_input:{action:"batch", url:$url, writes:[
  {op:"update", collection:"tasks", doc_id:"m1-t02", data:{assignee:{session:"sess1234"}, assignedAt:"a2", leaseUntil:$l, assignedBy:"pull"}},
  {op:"update", collection:"tasks", doc_id:"m1-t06", data:{assignee:{session:"sess1234"}, assignedAt:"a6", leaseUntil:$l}},
  {op:"set", collection:"status", doc_id:"current", data:{headline:"x"}}]}, tool_response:{ok:true}}')" >/dev/null
check "track: batch owner write counts"  ''              "$(dispatch m1-t02)"
check "track: batch keeps assignedBy"    '1'             "$(ev '"unit":"m1-t02","data":{"assignedAt":"a2","leaseUntil":"2000-01-01T00:00:00Z","by":"pull"}')"
owner m1-t03 "$FUTURE" "https://claude.ai/code/artifact/other" >/dev/null
check "track: another tracker's write ignored" '"deny"'  "$(dispatch m1-t03)"
owner m1-t03 "$FUTURE" "$TURL" "Nothing was written: tasks/m1-t03 changed, current version 7" >/dev/null
check "track: refused write is not an owner" '"deny"'    "$(dispatch m1-t03)"
check "track: refused write logged"      '1'             "$(ev '"type":"tracker.write_failed"')"
printf 'not json\n' >> "$TLOG"
check "track: corrupt log line skipped"  ''              "$(dispatch m1-t06)"

check "track: agent id mapped quietly"   ''              "$(trk PostToolUse '{"tool_name":"Agent","tool_input":{"prompt":"keel-unit: m1-t01"},"tool_response":{"status":"async_launched","agentId":"ag1"}}')"
check "track: map file written"          'm1-t01'        "$(cat "$tr_repo/.work/t2/.track/agent-ag1" 2>/dev/null)"
trk PostToolUse '{"tool_name":"Read","agent_id":"ag1","tool_input":{}}'; trk PostToolUse '{"tool_name":"Read","agent_id":"ag1","tool_input":{}}'
check "track: heartbeat throttled, tied to unit" '1'     "$(ev '"type":"heartbeat","session":"sess1234","agent":"ag1","unit":"m1-t01"')"
trk SubagentStop '{"agent_id":"ag1","agent_type":"general-purpose"}'
check "track: return mapped by agent id" '1'             "$(ev '"type":"unit.returned","session":"sess1234","agent":"ag1","unit":"m1-t01"')"
trk SubagentStop '{"agent_id":"ag9","last_assistant_message":"Done.\nkeel-unit: m1-t02"}'
check "track: return named in final message" '1'         "$(ev '"agent":"ag9","unit":"m1-t02"')"
trk SubagentStop '{"agent_id":"ag8","agent_type":"Explore"}'
check "track: untagged return"           '1'             "$(ev '"type":"agent.returned","session":"sess1234","agent":"ag8"')"
trk SubagentStop '{"agent_id":"ag5"}'
fg='{"tool_name":"Agent","tool_input":{"prompt":"keel-unit: m1-t05"},"tool_response":"Done. agentId: ag5 (internal)"}'
trk PostToolUse "$fg" >/dev/null; trk PostToolUse "$fg" >/dev/null
check "track: foreground return tied once" '1'           "$(ev '"type":"unit.returned","session":"sess1234","agent":"ag5","unit":"m1-t05"')"

check "track: stop blocked while tracker behind" 'board change' "$(trk Stop '{"stop_hook_active":false}')"
check "track: block names the unit"      'm1-t01 returned' "$(trk Stop '{"stop_hook_active":false}')"
check "track: second stop passes"        ''              "$(trk Stop '{"stop_hook_active":true}')"
synced >/dev/null
check "track: stop passes once synced"   ''              "$(trk Stop '{"stop_hook_active":false}')"

ttask prove
trk PostToolUse "$(jq -cn --arg f "$tr_repo/.work/t2/task.md" '{tool_name:"Edit", tool_input:{file_path:$f}}')"
check "track: phase change logged"       '1'             "$(ev '"data":{"phase":"prove"}')"
printf '## Counsel\nCounsel verdict: approved (round 1)\n' > "$tr_repo/.work/t2/shape.md"
w='{"tool_name":"Write","tool_input":{"file_path":"shape.md"}}'
trk PostToolUse "$w"; trk PostToolUse "$w"
check "track: counsel approval logged once" '1'          "$(ev '"type":"counsel.approved"')"

printf 'y\n' >> "$tr_repo/f"; git -C "$tr_repo" -c user.email=t@t -c user.name=t commit -qam "feat: y" -m "Keel-Unit: m1-t01"
c='{"tool_name":"Bash","tool_input":{"command":"git commit -qam y"}}'
trk PostToolUse "$c"; trk PostToolUse "$c"
check "track: commit trailer logged once" '1'            "$(ev '"type":"unit.committed","session":"sess1234","agent":"main","unit":"m1-t01"')"
printf 'z\n' >> "$tr_repo/f"; git -C "$tr_repo" -c user.email=t@t -c user.name=t commit -qam "chore: z"
trk PostToolUse '{"tool_name":"Bash","tool_input":{"command":"git -C . commit -qam z"}}'
check "track: plain commit logged"       '1'             "$(ev '"type":"commit"')"

owner m1-t07 "$FUTURE" >/dev/null
check "track: trailing period on the tag"  ''              "$(trk PreToolUse '{"tool_name":"Agent","tool_input":{"prompt":"Build the lease badge, keel-unit: m1-t07."}}')"
check "track: tag logged without the period" '1'          "$(ev '"type":"unit.dispatched","session":"sess1234","agent":"main","unit":"m1-t07"}')"
owner m1-t08 "$FUTURE" "$TURL" "" "at-8" >/dev/null; dispatch m1-t08 >/dev/null
owner m1-t08 "$FUTURE" "$TURL" "" "at-8" >/dev/null
check "track: resent owner is not a new owner" '"deny"'    "$(dispatch m1-t08)"
trk PostToolUse "$(jq -cn --arg url "$TURL" '{tool_name:"ArtifactData", tool_input:{action:"update", url:$url, collection:"tasks", doc_id:"m1-t08", data:{leaseUntil:"2099-02-01T00:00:00Z"}}, tool_response:"ok"}')" >/dev/null
check "track: lease extension is not a new owner" '"deny"' "$(dispatch m1-t08)"
owner m1-t09 "$FUTURE" "$TURL" "Updated tasks/m1-t09 (version 3): Retry refused connections" >/dev/null
check "track: 'refused' in a title is not a refusal" ''    "$(dispatch m1-t09)"
trk SubagentStop '{"agent_id":"ag6"}'
trk PostToolUse '{"tool_name":"Agent","tool_input":{"prompt":"keel-unit: m1-t07"},"tool_response":"Done. The badge shows the lease."}'
check "track: foreground return without an agent id" '1' "$(ev '"type":"unit.returned","session":"sess1234","agent":"main","unit":"m1-t07"')"
trk PostToolUse '{"tool_name":"Agent","tool_input":{"prompt":"keel-unit: m1-t09"},"tool_response":"Async agent launched successfully."}'
check "track: background launch is not a return" '0'     "$(ev '"type":"unit.returned","session":"sess1234","agent":"main","unit":"m1-t09"')"
printf '## Counsel\nRound 1: Improve\n' > "$tr_repo/.work/t2/shape.md"; trk PostToolUse "$w"
printf 'Counsel verdict: approved (round 2)\n' >> "$tr_repo/.work/t2/task.md"; trk PostToolUse "$w"
check "track: approval in task.md with a shape.md" '2'   "$(ev '"type":"counsel.approved"')"

out=$(trk SessionStart '{"source":"resume"}')
check "track: resume flags an expired lease" 'm1-t06: with a builder' "$out"
check "track: resume says the lease ran out" 'lease ran out' "$out"
check "track: resume points to claim rules" 'claim rules' "$out"
check "track: committed unit not open"   ''              "$(printf '%s' "$out" | grep -o 'm1-t01:')"

ttask build
check "track: untagged builder nudged"   'without a keel-unit' "$(trk PostToolUse '{"tool_name":"Agent","tool_input":{"prompt":"build it","model":"sonnet"},"tool_response":{"agentId":"ag7"}}')"
check "track: gate off by setting"       ''              "$(KEEL_TRACK_GATE=off dispatch m1-t10)"
before=$(wc -l < "$TLOG")
KEEL_TRACK=off trk PostToolUse '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
check "track: KEEL_TRACK=off logs nothing" "$before"     "$(wc -l < "$TLOG")"
ttask build 'tracker: none (no Artifact tool)\n'
check "track: no tracker, no gate"       ''              "$(dispatch m1-t11)"
trk StopFailure '{"error":"rate_limit: usage limit reached"}'
check "track: stop failure logged"       'usage limit'   "$(grep '"type":"session.failed"' "$TLOG")"
trk SessionEnd '{"reason":"other"}'
check "track: session end logged"        '1'             "$(ev '"type":"session.ended"')"

# A builder's own transcript (beside the session's, first line = its brief) names its unit
tx="$tmp/tx"; mkdir -p "$tx/s1/subagents"; : > "$tx/s1.jsonl"
printf '{"type":"user","message":{"role":"user","content":"Build it.\\nkeel-unit: m1-t12\\n"}}\n{"type":"assistant"}\n' > "$tx/s1/subagents/agent-ag12.jsonl"
printf '{"type":"user","message":{"role":"user","content":"Look around."}}\n{"text":"see keel-unit: m3-t02 in the skill"}\n' > "$tx/s1/subagents/agent-ag13.jsonl"
trk PostToolUse "$(jq -cn --arg t "$tx/s1.jsonl" '{tool_name:"Read", agent_id:"ag12", transcript_path:$t, tool_input:{}}')"
check "track: builder heartbeat names its unit" '1'     "$(ev '"type":"heartbeat","session":"sess1234","agent":"ag12","unit":"m1-t12"')"
trk SubagentStop "$(jq -cn --arg t "$tx/s1/subagents/agent-ag12.jsonl" '{agent_id:"ag12", agent_transcript_path:$t, last_assistant_message:"done"}')"
check "track: return found from the builder's brief" '1' "$(ev '"type":"unit.returned","session":"sess1234","agent":"ag12","unit":"m1-t12"')"
trk SubagentStop "$(jq -cn --arg t "$tx/s1/subagents/agent-ag13.jsonl" '{agent_id:"ag13", agent_transcript_path:$t, last_assistant_message:"done"}')"
check "track: tag outside the brief is ignored" '1'     "$(ev '"type":"agent.returned","session":"sess1234","agent":"ag13"')"

# Links planted in a cloned repo's .work/ are never followed
outside="$tmp/outside"; mkdir -p "$outside"; : > "$outside/rc"
mkdir -p "$tr_repo/.work/t3"; printf 't3\n' > "$tr_repo/.work/current"
printf -- '---\nsize: M\nphase: build\n---\n# goal\n' > "$tr_repo/.work/t3/task.md"
ln -s "$outside/rc" "$tr_repo/.work/t3/events.jsonl"
trk SessionStart '{"source":"startup"}' >/dev/null; trk PostToolUse '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
check "track: symlinked log not followed" ''              "$(cat "$outside/rc")"
rm "$tr_repo/.work/t3/events.jsonl"; ln -s "$outside" "$tr_repo/.work/t3/.track"
trk PostToolUse '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
check "track: symlinked state dir not followed" ''        "$(ls "$outside" | grep -v '^rc$')"
printf '../../outside\n' > "$tr_repo/.work/current"
check "track: path in the slug refused" ''               "$(trk SessionStart '{"source":"startup"}'; ls "$outside" | grep -v '^rc$')"
printf 't1\n' > "$tmp/.work/current"; rm -f "$tmp/.work/t1/gates.tsv"; ln -s "$outside/rc" "$tmp/.work/t1/gates.tsv"
printf 'it.skip("b", () => {})\n' > "$tmp/a.test.ts"; edit "$tmp/a.test.ts" >/dev/null
check "gate: symlinked gates.tsv not followed" ''         "$(cat "$outside/rc")"

# secrets-guard.sh: dotenv reads and store reads are blocked everywhere; env dumps ask only in a keel-secrets repo
gd_on="$tmp/guard-on"; gd_off="$tmp/guard-off"
mkdir -p "$gd_on/.keel" "$gd_off"; git -C "$gd_on" init -q; git -C "$gd_off" init -q
printf '# names only\nAPI_KEY\n' > "$gd_on/.keel/secrets"
mkdir -p "$gd_on/sub"
guard() { "$HOOKS/secrets-guard.sh"; }
guard_bash() { printf '%s' "$1" | jq -Rsc --arg d "${2:-$gd_off}" '{tool_name:"Bash",tool_input:{command:.},cwd:$d}' | guard; }
guard_read() { jq -cn --arg f "$1" --arg d "$gd_off" '{tool_name:"Read",tool_input:{file_path:$f},cwd:$d}' | guard; }
guard_grep() { jq -cn --arg p "$1" --arg g "$2" --arg d "$gd_off" '{tool_name:"Grep",tool_input:{pattern:"KEY",path:$p,glob:$g},cwd:$d}' | guard; }
# The guard reads `rg --type-list` for -t/-T. Without a real rg (or with KEEL_TEST_FAKE_RG=1) a fake answers,
# with lines copied from ripgrep 16.0.0, plus the command's --type-add definitions. bad-rg always fails.
gd_fake="$tmp/fake-rg"; gd_badrg="$tmp/bad-rg"; mkdir -p "$gd_fake" "$gd_badrg"
cat > "$gd_fake/rg" <<'FAKE'
#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    --type-add) printf '%s: %s\n' "${2%%:*}" "${2#*:}"; shift 2 ;;
    --type-list) cat <<'LIST'
lua: *.lua
sh: *.bash, *.bashrc, *.csh, *.cshrc, *.env, *.ksh, *.kshrc, *.sh, *.tcsh, *.zsh, .bash_login, .bash_logout, .bash_profile, .bashrc, .cshrc, .env, .kshrc, .login, .logout, .profile, .tcshrc, .zlogin, .zlogout, .zprofile, .zshenv, .zshrc, bash_login, bash_logout, bash_profile, bashrc, profile, zlogin, zlogout, zprofile, zshenv, zshrc
ts: *.cts, *.mts, *.ts, *.tsx
LIST
      exit 0 ;;
    *) shift ;;
  esac
done
exit 2
FAKE
printf '#!/bin/sh\nexit 2\n' > "$gd_badrg/rg"; chmod +x "$gd_fake/rg" "$gd_badrg/rg"
if [ -n "${KEEL_TEST_FAKE_RG:-}" ] || ! command -v rg >/dev/null 2>&1; then PATH="$gd_fake:$PATH"; fi

check "guard: Read .env"               '"deny"' "$(guard_read '.env')"
check "guard: Read app/.env.local"     '"deny"' "$(guard_read 'app/.env.local')"
check "guard: Read prod.env"           '"deny"' "$(guard_read 'prod.env')"
check "guard: Read .ENV uppercase"     '"deny"' "$(guard_read '/x/.ENV')"
check "guard: deny reason text"        'keel-secret import .env, then run commands with: keel-secret run -- <cmd>' "$(guard_read '.env')"
check "guard: Grep path .env"          '"deny"' "$(guard_grep '.env' '')"
check "guard: Grep glob .env*"         '"deny"' "$(guard_grep '' '.env*')"
check "guard: Grep glob **/*.env"      '"deny"' "$(guard_grep '' '**/*.env')"
check "guard: Grep glob *.ts is fine"  ''       "$(guard_grep 'src' '*.ts')"
check "guard: Grep .env.example fine"  ''       "$(guard_grep '.env.example' '')"
check "guard: cat .env"                '"deny"' "$(guard_bash 'cat .env')"
check "guard: grep .env.production"    '"deny"' "$(guard_bash 'grep KEY .env.production')"
check "guard: head config/.env"        '"deny"' "$(guard_bash 'head -5 config/.env')"
check "guard: sed -n .env"             '"deny"' "$(guard_bash 'sed -n 1p .env')"
check "guard: awk < .env"              '"deny"' "$(guard_bash 'awk 1 < .env')"
check "guard: awk <.env"               '"deny"' "$(guard_bash 'awk 1 <.env')"
check "guard: quoted .env"             '"deny"' "$(guard_bash 'cat ".env"')"
check "guard: cat .ENV case"           '"deny"' "$(guard_bash 'cat .ENV')"
check "guard: chained cat .env"        '"deny"' "$(guard_bash 'ls && cat .env')"
check "guard: piped cat .env"          '"deny"' "$(guard_bash 'cat .env | head')"
check "guard: subshell cat .env"       '"deny"' "$(guard_bash 'echo "$(cat .env)"')"
check "guard: paren cat .env"          '"deny"' "$(guard_bash '(cat .env)')"
check "guard: sudo cat .env"           '"deny"' "$(guard_bash 'sudo cat .env')"
check "guard: deny beats ask"          '"deny"' "$(guard_bash 'env; cat .env' "$gd_on")"
check "guard: keychain read"           '"deny"' "$(guard_bash 'security find-generic-password -s keel -a x -w')"
check "guard: keychain read reason"    'This would print a stored secret' "$(guard_bash 'security find-generic-password -s keel -a x -w')"
check "guard: secret-tool lookup"      '"deny"' "$(guard_bash 'secret-tool lookup service keel account x')"
check "guard: secret-tool search"      '"deny"' "$(guard_bash 'secret-tool search --all service keel')"
check "guard: powershell store.ps1"    '"deny"' "$(guard_bash 'powershell.exe -File store.ps1')"
check "guard: dump-keychain -d"        '"deny"' "$(guard_bash 'security dump-keychain -d')"
check "guard: dump-keychain plain"     ''       "$(guard_bash 'security dump-keychain')"
check "guard: other keychain item"     ''       "$(guard_bash 'security find-generic-password -s other -w')"
check "guard: secret-tool other"       ''       "$(guard_bash 'secret-tool lookup service other')"

check "guard: Read .env.example"       ''       "$(guard_read '.env.example')"
check "guard: Read .ENV.SAMPLE"        ''       "$(guard_read '.ENV.SAMPLE')"
check "guard: Read .env.template"      ''       "$(guard_read 'a/.env.template')"
check "guard: Read .env.dist"          ''       "$(guard_read '.env.dist')"
check "guard: Read prod.env.defaults"  ''       "$(guard_read 'prod.env.defaults')"
check "guard: Read environment.ts"     ''       "$(guard_read 'src/environment.ts')"
check "guard: source .env"             ''       "$(guard_bash 'source .env')"
check "guard: . .env"                  ''       "$(guard_bash '. .env')"
check "guard: git add .env.example"    ''       "$(guard_bash 'git add .env.example')"
check "guard: echo mentions .env"      ''       "$(guard_bash 'echo "copy .env.example to .env"')"
check "guard: env FOO=1 npm test"      ''       "$(guard_bash 'env FOO=1 npm test' "$gd_on")"
check "guard: ls -la"                  ''       "$(guard_bash 'ls -la')"
check "guard: cat .env.example"        ''       "$(guard_bash 'cat .env.example')"
check "guard: keel-secret import .env" ''       "$(guard_bash 'keel-secret import .env')"
check "guard: keel-secret run"         ''       "$(guard_bash 'keel-secret run -- npm test' "$gd_on")"
check "guard: cat .keel/secrets"       ''       "$(guard_bash 'cat .keel/secrets')"
check "guard: grep .keel/secrets"      ''       "$(guard_bash 'grep KEY .keel/secrets')"

for c in 'env' 'env | grep KEY' 'printenv' 'printenv API_KEY' 'export -p' 'declare -x' 'set' \
         'ps eww 123' 'ps -E' 'cat /proc/self/environ' 'ls && env' 'echo $(printenv)' 'set; make'; do
  check "guard: ask [$c]"              '"ask"'  "$(guard_bash "$c" "$gd_on")"
  check "guard: quiet w/o manifest [$c]" ''     "$(guard_bash "$c" "$gd_off")"
done
check "guard: ask reason text"         'prints environment variables' "$(guard_bash 'env' "$gd_on")"
check "guard: ask from subdirectory"   '"ask"'  "$(guard_bash 'printenv' "$gd_on/sub")"
check "guard: set -euo pipefail; make" ''       "$(guard_bash 'set -euo pipefail; make' "$gd_on")"
check "guard: set -x"                  ''       "$(guard_bash 'set -x' "$gd_on")"
check "guard: ps -ef is fine"          ''       "$(guard_bash 'ps -ef' "$gd_on")"
check "guard: export FOO=1"            ''       "$(guard_bash 'export FOO=1' "$gd_on")"
check "guard: off switch"              ''       "$(KEEL_SECRETS=off guard_bash 'cat .env')"
check "guard: unparseable payload"     ''       "$(printf 'not json' | guard)"
check "guard: other tool ignored"      ''       "$(jq -cn '{tool_name:"Write",tool_input:{file_path:".env"}}' | guard)"

# secrets-guard.sh, review round 1
gd_env="$tmp/guard-env"; mkdir -p "$gd_env"; printf 'A=1\n' > "$gd_env/.env"; printf '# notes\n' > "$gd_env/notes.md"
genv() { guard_bash "$1" "$gd_env"; }
# I1: a search pattern is not a file name
for c in 'grep -rn "process.env" src' 'rg process.env' 'rg -n "import.meta.env" src' 'grep -rn "\.env" src' \
         'ag process.env' 'ack process.env src' 'grep -Ei "process.env" src' 'grep -A 3 .env src' 'egrep -n "\.env$" README.md'; do
  check "guard: pattern not a path [$c]" '' "$(guard_bash "$c")"
done
check "guard: grep KEY .env still denied"  '"deny"' "$(guard_bash 'grep KEY .env')"
check "guard: rg -e pat .env denied"       '"deny"' "$(guard_bash 'rg -e process.env .env')"
check "guard: grep -e pat src ok"          ''       "$(guard_bash 'grep -e .env src')"
check "guard: grep --regexp=pat .env"      '"deny"' "$(guard_bash 'grep --regexp=KEY .env')"
check "guard: rg pattern then .env.local"  '"deny"' "$(guard_bash 'rg process.env .env.local')"
# I2: globs, brace lists and literal glob patterns
for c in 'cat .env*' 'grep API_KEY .env*' 'cat .e*' 'cat .en?' 'cat {.env,.env.local}' 'cat .[e]nv' 'cat .*' 'head *.env'; do
  check "guard: glob read [$c]" '"deny"' "$(genv "$c")"
done
check "guard: glob literal, no such file" '"deny"' "$(guard_bash 'cat .env*')"
check "guard: brace list, no such file"   '"deny"' "$(guard_bash 'cat {.env,.env.local}')"
check "guard: ls .env* passes"            ''       "$(genv 'ls .env*')"
check "guard: cat *.md passes"            ''       "$(genv 'cat *.md')"
check "guard: cat * passes (no dotfiles)" ''       "$(genv 'cat *')"
check "guard: cat .e* needs a match"      ''       "$(guard_bash 'cat .e*' "$gd_off")"
check "guard: Grep glob .[e]nv"           '"deny"' "$(guard_grep '' '.[e]nv')"
check "guard: Grep glob {.env,x}"         '"deny"' "$(guard_grep '' '{.env,x}')"
check "guard: Grep glob *ENV*"            '"deny"' "$(guard_grep '' '**/*ENV*')"
check "guard: Grep glob .env* example"    ''       "$(guard_grep '' '.env*.example')"
check "guard: Grep glob reason has no path hint" 'matches files that hold secret values' "$(guard_grep '' '.env*')"
check ".envrc: Read denied"               '"deny"' "$(guard_read '.envrc')"
check ".envrc: Grep glob denied"          '"deny"' "$(guard_grep '' '.envrc')"
check ".envrc: cat denied"                '"deny"' "$(guard_bash 'cat .envrc')"
# I3: diff and friends
check "guard: diff .env.example .env"     '"deny"' "$(guard_bash 'diff .env.example .env')"
check "guard: git diff --no-index"        '"deny"' "$(guard_bash 'git diff --no-index .env.example .env')"
check "guard: git show HEAD:.env"         '"deny"' "$(guard_bash 'git show HEAD:.env')"
check "guard: git diff .env.example"      ''       "$(guard_bash 'git diff .env.example')"
check "guard: git commit msg mentions .env" ''     "$(guard_bash 'git commit -m "remove .env from tracking"')"
for c in 'comm .env x' 'join .env x' 'pr .env' 'rev .env' 'fmt .env' 'expand .env'; do
  check "guard: reader [$c]" '"deny"' "$(guard_bash "$c")"
done
# input redirection
check "guard: cat < .env"                 '"deny"' "$(guard_bash 'cat < .env')"
check "guard: < .env cat"                 '"deny"' "$(guard_bash '< .env cat')"
check "guard: <.env head"                 '"deny"' "$(guard_bash '<.env head -1')"
check "guard: ./run.sh < .env.example"    ''       "$(guard_bash 'cat < .env.example')"
# I4: store reads split across segments, and a label that starts with keel:
check "guard: keychain, account via \$( )" '"deny"' "$(guard_bash 'security find-generic-password -s keel -a "$(cat .git/keel-project-id)/API_KEY" -w')"
check "guard: keychain, -l label"         '"deny"' "$(guard_bash 'security find-generic-password -l "keel: API_KEY (proj)" -w')"
check "guard: keychain, no -w is fine"    ''       "$(guard_bash 'security find-generic-password -s keel')"
# minor
check "guard: ps e"                       '"ask"'  "$(guard_bash 'ps e' "$gd_on")"
check "guard: ps auxe"                    '"ask"'  "$(guard_bash 'ps auxe' "$gd_on")"
check "guard: ps eauxww"                  '"ask"'  "$(guard_bash 'ps eauxww' "$gd_on")"
for c in 'ps -u andrew' 'ps -C newrelic' 'ps -eww' 'ps aux' 'ps -ef'; do
  check "guard: ps quiet [$c]" '' "$(guard_bash "$c" "$gd_on")"
done
check "guard: bare declare"               '"ask"'  "$(guard_bash 'declare' "$gd_on")"
check "guard: bare typeset"               '"ask"'  "$(guard_bash 'typeset' "$gd_on")"
check "guard: declare -p"                 '"ask"'  "$(guard_bash 'declare -p' "$gd_on")"
check "guard: declare -x FOO=bar"         ''       "$(guard_bash 'declare -x FOO=bar' "$gd_on")"
check "guard: declare -a list"            ''       "$(guard_bash 'declare -a list' "$gd_on")"
# I5: heredoc bodies are data, and a long command is fast
big=$(printf 'git commit -F - <<'"'"'EOF'"'"'\n'; i=0; while [ $i -lt 1000 ]; do printf 'line %d mentions env vars\n' $i; i=$((i+1)); done; printf 'cat .env\nEOF\n')
TIMEFORMAT=%R; t=$( { time guard_bash "$big" "$gd_on" >"$tmp/big.out"; } 2>&1 )
check "guard: 1000-line heredoc is fast"  'fast'   "$(awk -v t="$t" 'BEGIN{print (t<1) ? "fast" : "slow " t}')"
check "guard: heredoc body not scanned"   ''       "$(cat "$tmp/big.out")"
check "guard: heredoc <<-WORD body"       ''       "$(guard_bash $'cat <<-X\n\tcat .env\n\tX')"
check "guard: heredoc double-quoted word" ''       "$(guard_bash $'cat <<"END"\ncat .env\nEND')"
check "guard: after heredoc still scanned" '"deny"' "$(guard_bash $'cat <<EOF\nhi\nEOF\ncat .env')"
check "guard: here-string is not heredoc" '"deny"' "$(guard_bash $'cat <<<foo\ncat .env')"
# fail open without jq
nojq=$(printf '{}' | env PATH=/nonexistent /bin/bash "$HOOKS/secrets-guard.sh"; echo "rc=$?")
check "guard: no jq fails open"           'rc=0'   "$nojq"
check "guard: no jq prints nothing"       'rc=0'   "$(printf '%s' "$nojq" | head -1)"

# secrets-guard.sh, review round 2
# N1: linear time for long commands without a heredoc
lines=$(i=0; while [ $i -lt 1000 ]; do printf 'echo "line %d with some text to make the line longer than usual"\n' $i; i=$((i+1)); done)
TIMEFORMAT=%R; t=$( { time guard_bash "$lines" "$gd_on" >"$tmp/big2.out"; } 2>&1 )
check "guard: 1000-line inline command is fast" 'fast' "$(awk -v t="$t" 'BEGIN{print (t<1) ? "fast" : "slow " t}')"
check "guard: 1000-line command, no output"     ''     "$(cat "$tmp/big2.out")"
# S13/N4: heredocs given to a shell or interpreter run; unquoted ones expand
check "guard: bash <<EOF runs its body"   '"deny"' "$(guard_bash $'bash <<\'EOF\'\ncat .env\nEOF')"
check "guard: python3 - <<EOF"            '"deny"' "$(guard_bash $'python3 - <<\'EOF\'\ncat .env\nEOF')"
check "guard: sudo bash <<EOF"            '"deny"' "$(guard_bash $'sudo bash <<EOF\ncat .env\nEOF')"
check "guard: ssh host <<EOF"             '"deny"' "$(guard_bash $'ssh host <<EOF\ncat .env\nEOF')"
check "guard: cat <<EOF | sh"             '"deny"' "$(guard_bash $'cat <<EOF | sh\ncat .env\nEOF')"
check "guard: unquoted heredoc \$( )"     '"deny"' "$(guard_bash $'cat <<EOF\nvalue: $(cat .env)\nEOF')"
check "guard: unquoted heredoc backtick"  '"deny"' "$(guard_bash $'cat <<EOF\nvalue: `cat .env`\nEOF')"
check "guard: quoted heredoc \$( ) is data" ''     "$(guard_bash $'cat <<\'EOF\'\nvalue: $(cat .env)\nEOF')"
check "guard: << inside double quotes"    '"deny"' "$(guard_bash $'echo "a<<b"\ncat .env')"
check "guard: << inside single quotes"    '"deny"' "$(guard_bash $'echo \'a<<b\'\ncat .env')"
check "guard: \$((1<<x))"                 '"deny"' "$(guard_bash $'echo $((1<<x))\ncat .env')"
check "guard: unterminated heredoc"       '"deny"' "$(guard_bash $'cat <<E"OF"\ncat .env')"
check "guard: <<\\EOF is quoted"          ''       "$(guard_bash $'cat <<\\EOF\ncat .env\nEOF')"
check "guard: <<E\"OF\" terminated"       ''       "$(guard_bash $'cat <<E"OF"\ncat .env\nEOF')"
# S14/N5: option arity per tool, and any argument naming an existing dotenv file
check "guard: grep -T KEY .env"           '"deny"' "$(genv 'grep -T KEY .env')"
check "guard: ag -t KEY .env"             '"deny"' "$(genv 'ag -t KEY .env')"
check "guard: unknown flag swallows"      '"deny"' "$(genv 'rg --frobnicate .env KEY')"
check "guard: pattern .env with certain arity passes" '' "$(genv 'rg .env src')"
check "guard: grep -rn .env src passes"       ''       "$(genv 'grep -rn ".env" src')"
check "guard: unknown option, pattern is a real .env" '"deny"' "$(genv 'rg --frobnicate-more .env src')"
for c in 'rg --iglob "*.ts" process.env' 'rg -M 150 process.env src' 'rg -j 4 process.env src' 'ag -G ts process.env' \
         'rg -t ts process.env src' 'rg -g "*.ts" process.env' 'ack -A 2 process.env src' 'grep -m 5 process.env src'; do
  check "guard: option value not a path [$c]" '' "$(genv "$c")"
done
# S15: -f/--file values are paths
check "guard: grep -f .env"               '"deny"' "$(guard_bash 'grep -f .env src')"
check "guard: grep --file=.env"           '"deny"' "$(guard_bash 'grep --file=.env src')"
check "guard: rg -f .env"                 '"deny"' "$(guard_bash 'rg -f .env KEY')"
check "guard: grep -f patterns.txt"       ''       "$(guard_bash 'grep -f patterns.txt src')"
# N2: narrow Grep-tool glob rule
for g in '.env*' '.[e]nv' '{.env,x}' '**/*ENV*' '*.env' '.e*' '.*' '*.{env,json}' '{.,}{env,x}'; do
  check "guard: Grep glob denied [$g]" '"deny"' "$(guard_grep '' "$g")"
done
for g in '.env*.example' '*.{ts,tsx}' '*' '**/*' '*.*' 'env*.ts' '**/environment*.ts' 'environment*.ts' '*Env*.tsx' 'envoy*.yaml' 'venv*' '*venv*' '*env.d.ts'; do
  check "guard: Grep glob passes [$g]" '' "$(guard_grep '' "$g")"
done
# N3: git
check "guard: git log .env (audit)"       ''       "$(guard_bash 'git log .env')"
check "guard: git log -- .env"            ''       "$(guard_bash 'git log -- .env')"
check "guard: git log --all --full-history -- .env" '' "$(guard_bash 'git log --all --full-history -- .env')"
check "guard: git log -p -- .env"         '"deny"' "$(guard_bash 'git log -p -- .env')"
check "guard: git log -L"                 '"deny"' "$(guard_bash 'git log -L1,5:.env')"
check "guard: git cat-file"               '"deny"' "$(guard_bash 'git cat-file -p HEAD:.env')"
check "guard: git grep -- .env"           '"deny"' "$(guard_bash 'git grep KEY -- .env')"
check "guard: git -C . show"              '"deny"' "$(guard_bash 'git -C . show HEAD:.env')"
check "guard: git -c k=v show"            '"deny"' "$(guard_bash 'git -c k=v show HEAD:.env')"
check "guard: git status passes"          ''       "$(guard_bash 'git -C . status')"
# N6, N7
check "guard: {.,}{env,x}"                '"deny"' "$(genv 'cat {.,}{env,x}')"
check "guard: if cat .env"                '"deny"' "$(guard_bash 'if cat .env; then echo y; fi')"
check "guard: while read < .env"          '"deny"' "$(guard_bash 'while read l; do echo $l; done < .env')"
check "guard: any cmd < .env"             '"deny"' "$(guard_bash './run.sh < .env')"
# N8: a literal dotenv argument is found without expanding a huge glob first
check "guard: literal after glob"         '"deny"' "$(genv 'cat * .env')"
check "guard: glob in a parent dir is not expanded" '' "$(genv 'cat */x')"
# N9: empty cwd and command
check "guard: empty cwd and command"      ''       "$(printf '{"tool_name":"Grep","tool_input":{"path":"src"}}' | guard)"
check "guard: Grep path with no cwd"      '"deny"' "$(printf '{"tool_name":"Grep","tool_input":{"path":".env"}}' | guard)"
# N10
check "guard: declare -f"                 ''       "$(guard_bash 'declare -f' "$gd_on")"
check "guard: declare -F"                 ''       "$(guard_bash 'declare -F' "$gd_on")"
check "guard: ps -axE"                    '"ask"'  "$(guard_bash 'ps -axE' "$gd_on")"
check "guard: ps -Eww"                    '"ask"'  "$(guard_bash 'ps -Eww' "$gd_on")"
# writes are not reads
check "guard: cat .env.example > .env"    ''       "$(genv 'cat .env.example > .env')"
check "guard: cp-style >> .env"           ''       "$(genv 'cat .env.example >> .env')"
check "guard: cat > .env <<EOF"           ''       "$(genv $'cat > .env <<EOF\nKEY=1\nEOF')"
check "guard: grep > out.env"             ''       "$(genv 'grep KEY src > out.env')"
check "guard: 2> and 2>&1 still work"     ''       "$(genv 'grep KEY src 2>/dev/null; ls 2>&1')"
check "guard: reading then writing"       '"deny"' "$(genv 'cat .env > copy.txt')"
# keychain account without -s keel
check "guard: account hex/NAME -w"        '"deny"' "$(guard_bash 'security find-generic-password -a 0123456789abcdef/API_KEY -w')"
check "guard: keel-project-id mention"    '"deny"' "$(guard_bash 'security find-generic-password -a "$(cat .git/keel-project-id)/X" -w')"
check "guard: other account passes"       ''       "$(guard_bash 'security find-generic-password -a me -w')"

# secrets-guard.sh, review round 3
mkdir -p "$gd_env/apps/web" "$gd_env/src" "$gd_env/clean"; printf 'K=1\n' > "$gd_env/apps/web/.env"; printf 'x\n' > "$gd_env/apps/web/README.md"
printf 'ok\n' > "$gd_env/clean/a.txt"
# NB1: commit and PR bodies written as "$(cat <<'EOF' ... EOF)" are data
bt='`'
check "guard: commit -m \$(cat <<EOF) body"   ''   "$(guard_bash $'git commit -m "$(cat <<\'EOF\'\nfix: stop\n\n- '$bt'cat .env'$bt$' is now denied\nEOF\n)"' "$gd_on")"
check "guard: gh pr create --body \$(cat <<EOF)" '' "$(guard_bash $'gh pr create --title t --body "$(cat <<\'EOF\'\n## Summary\n- mentions '$bt'security find-generic-password -s keel -w'$bt$' and '$bt'env'$bt$'\nEOF\n)"' "$gd_on")"
check "guard: multi-line quoted --body"       ''   "$(guard_bash $'gh pr create --body "line1\n- cat .env is described here\nline3"' "$gd_on")"
check "guard: quoted newline is not a segment" ''  "$(guard_bash $'echo "a\ncat .env"')"
check "guard: backticks in dq execute"        '"deny"' "$(guard_bash $'echo "x '$bt'cat .env'$bt$'"')"
check "guard: \$( ) in dq executes"           '"deny"' "$(guard_bash 'echo "x $(cat .env)"')"
check "guard: grep \">\" .env"                '"deny"' "$(guard_bash 'grep ">" .env')"
check "guard: cat 2>&1 .env"                  '"deny"' "$(guard_bash 'cat 2>&1 .env')"
check "guard: grep -E \"a|b\" .env"           '"deny"' "$(guard_bash 'grep -E "a|b" .env')"
check "guard: cat &> out .env"                '"deny"' "$(guard_bash 'cat &> out .env')"
check "guard: 2>/dev/null .env"               '"deny"' "$(guard_bash 'cat .env 2>/dev/null')"
check "guard: cmd > out.env stays a write"    ''   "$(guard_bash 'echo hi > out.env 2>&1')"
check "guard: comment with apostrophe"        '"deny"' "$(guard_bash $'echo hi # it\'s fine\ncat .env')"
check "guard: backslash continuation"         '"deny"' "$(guard_bash $'cat \\\n.env')"
# S16: glob in the directory part
check "guard: cat apps/*/.env (match)"        '"deny"' "$(genv 'cat apps/*/.env')"
check "guard: cat apps/*/.env (no match)"     '"deny"' "$(guard_bash 'cat apps/*/.env')"
check "guard: cat apps/*/.e*"                 '"deny"' "$(genv 'cat apps/*/.e*')"
check "guard: cat apps/*/README.md"           ''   "$(genv 'cat apps/*/README.md')"
check "guard: cat clean/* (no dotenv inside)"  ''   "$(genv 'cat clean/*')"
# S18: heredoc receivers
check "guard: cat <<EOF | /bin/bash"          '"deny"' "$(guard_bash $'cat <<\'EOF\' | /bin/bash\ncat .env\nEOF')"
check "guard: cat <<EOF | env bash"           '"deny"' "$(guard_bash $'cat <<\'EOF\' | env bash\ncat .env\nEOF')"
check "guard: cat <<EOF | \"bash\""           '"deny"' "$(guard_bash $'cat <<\'EOF\' | "bash"\ncat .env\nEOF')"
check "guard: cat <<EOF | xargs sh -c"            '"deny"' "$(guard_bash $'cat <<\'EOF\' | xargs sh -c\ncat .env\nEOF')"
check "guard: cat > notes.md <<EOF"           ''   "$(guard_bash $'cat > notes.md <<\'EOF\'\ncat .env\nEOF')"
check "guard: git commit -F - <<EOF"          ''   "$(guard_bash $'git commit -F - <<\'EOF\'\ncat .env\nEOF')"
check "guard: cat <<EOF | tee x.md"           ''   "$(guard_bash $'cat <<\'EOF\' | tee x.md\ncat .env\nEOF')"
# S19: git log with a dotenv path passes only with safe options
check "guard: git log --stat -- .env"         ''   "$(guard_bash 'git log --stat -- .env')"
check "guard: git log --oneline -n 5 .env"    ''   "$(guard_bash 'git log --oneline -n 5 .env')"
check "guard: git log --dd -- .env"           '"deny"' "$(guard_bash 'git log --dd -- .env')"
check "guard: git log -m -p -- .env"          '"deny"' "$(guard_bash 'git log -m -p -- .env')"
check "guard: git log --remerge-diff -- .env" '"deny"' "$(guard_bash 'git log --remerge-diff -- .env')"
# NB2: an empty brace list must not crash under set -u
for c in "sed 's/{}/a,b}/' x" 'cat {}a,} .env' 'cat {,}'; do
  out=$(guard_bash "$c" 2>&1); check "guard: no crash [$c]" '' "$(printf '%s' "$out" | grep -i 'unbound')"
done
check "guard: Grep glob {}a,} no crash"       ''   "$(guard_grep '' '{}a,}' 2>&1 | grep -i unbound)"
# NB3: git grep pattern is not a path
for c in 'git grep process.env' 'git grep -n "import.meta.env" -- src' 'git grep -n "\.env"'; do
  check "guard: git grep pattern [$c]" '' "$(guard_bash "$c")"
done
check "guard: git grep KEY -- .env"           '"deny"' "$(guard_bash 'git grep KEY -- .env')"
check "guard: git grep KEY .env"              '"deny"' "$(guard_bash 'git grep KEY .env')"
# NB4: asks skip python/node heredoc bodies but not shell ones
check "guard: python heredoc set(items)"      ''   "$(guard_bash $'python3 - <<\'EOF\'\nprint(len(set(items)), sorted(env))\nEOF' "$gd_on")"
check "guard: bash heredoc env asks"          '"ask"' "$(guard_bash $'bash <<\'EOF\'\nenv\nEOF' "$gd_on")"
check "guard: python heredoc still scanned"   '"deny"' "$(guard_bash $'python3 - <<\'EOF\'\ncat .env\nEOF' "$gd_on")"
# NB5 is covered above (rg .env src, grep -rn .env src in a dir with .env).
# Recursive search through a tree that holds a dotenv file
check "guard: grep -rn KEY ."                 '"deny"' "$(genv 'grep -rn API_KEY .')"
check "guard: grep -R KEY (no path)"          '"deny"' "$(genv 'grep -R KEY')"
check "guard: grep --recursive KEY apps"      '"deny"' "$(genv 'grep --recursive KEY apps')"
check "guard: rg -uu KEY"                     '"deny"' "$(genv 'rg -uu KEY')"
check "guard: rg --hidden --no-ignore KEY"    '"deny"' "$(genv 'rg --hidden --no-ignore KEY')"
check "guard: recursive search reason"        "--exclude='.env\*'" "$(genv 'grep -rn KEY .')"
check "guard: grep -r in a clean dir"         ''   "$(genv 'grep -rn KEY clean')"
check "guard: grep -r KEY src (no dotenv)"    ''   "$(genv 'grep -rn KEY src')"
check "guard: plain rg KEY"                   ''   "$(genv 'rg KEY')"
check "guard: grep -r --exclude=.env*"        ''   "$(genv "grep -rn --exclude='.env*' KEY apps")"
check "guard: grep -r --exclude (space)"      ''   "$(genv "grep -rn --exclude .env KEY apps")"
check "guard: rg --hidden -g '!.env*'"        ''   "$(genv "rg --hidden -g '!.env*' KEY apps")"
check "guard: rg --hidden -g .env*"           '"deny"' "$(guard_bash "rg --hidden -g '.env*' KEY")"
check "guard: grep -r --include=*.env"        '"deny"' "$(guard_bash 'grep -r --include="*.env" KEY .')"
check "guard: grep -r --include=*.ts passes"  ''   "$(genv 'grep -r --include="*.ts" KEY clean')"
# quiet greps print no file contents
check "guard: grep -q KEY .env"               ''   "$(genv 'grep -q "^KEY=" .env')"
check "guard: if grep -q .env"                ''   "$(genv 'if grep -q "^KEY=" .env; then echo yes; fi')"
check "guard: grep -l KEY .env"               ''   "$(genv 'grep -l KEY .env')"
check "guard: grep -c KEY .env"               ''   "$(genv 'grep -c KEY .env')"
check "guard: grep --count KEY .env"          ''   "$(genv 'grep --count KEY .env')"
check "guard: grep -C 2 KEY .env still denied" '"deny"' "$(genv 'grep -C 2 KEY .env')"
check "guard: rg -q KEY .env still denied"    '"deny"' "$(genv 'rg -q KEY .env')"
# timing stays linear with the quote-aware parser
big3=$(i=0; while [ $i -lt 3000 ]; do printf 'echo "line %d with some text; and (more) | stuff"\n' $i; i=$((i+1)); done)
TIMEFORMAT=%R; t=$( { time guard_bash "$big3" "$gd_on" >"$tmp/big3.out"; } 2>&1 )
check "guard: 3000-line quoted command is fast" 'fast' "$(awk -v t="$t" 'BEGIN{print (t<5) ? "fast" : "slow " t}')"
check "guard: 3000-line quoted, no output"    ''   "$(cat "$tmp/big3.out")"
# a 300 KB command (past Linux's 128 KB single-argument cap) is judged like a small one
big300=$(i=0; while [ $i -lt 5500 ]; do printf 'echo "line %d with some text; and (more) | stuff"\n' $i; i=$((i+1)); done)
[ "${#big300}" -gt 300000 ] || big300="$big300$(head -c 300000 /dev/zero | tr '\0' x)"
check "guard: 300 KB command, benign, allowed" ''        "$(guard_bash "$big300" "$gd_on")"
check "guard: 300 KB command ending in cat .env is denied" '"deny"' "$(guard_bash "$big300"$'\n''cat .env' "$gd_off")"
check "guard: 300 KB command with .env in the middle is denied" '"deny"' "$(guard_bash "echo start"$'\n''cat .env'$'\n'"$big300" "$gd_off")"

# secrets-guard.sh, review round 4
mkdir -p "$gd_env/apps2"; printf 'K=2\n' > "$gd_env/apps2/prod.env"; printf 'K=3\n' > "$gd_env/apps2/.envrc"
# I1: narrowed recursive searches pass
check "guard: grep -rn --include=*.ts ."      ''   "$(genv 'grep -rn "API_KEY" --include="*.ts" .')"
check "guard: grep -r --include=*.ts apps"    ''   "$(genv 'grep -r --include=*.ts KEY apps')"
check "guard: grep --include value form"      ''   "$(genv 'grep -rn --include "*.ts" KEY .')"
check "guard: rg --hidden -g *.ts"            ''   "$(genv "rg --hidden -g '*.ts' KEY")"
check "guard: --include with a dotenv glob"   '"deny"' "$(genv 'grep -r --include="*.ts" --include=".env*" KEY .')"
# M1: glob search paths are expanded
check "guard: grep -rn KEY apps/*"            '"deny"' "$(genv 'grep -rn KEY apps/*')"
check "guard: grep -rn KEY clean/*"           ''   "$(genv 'grep -rn KEY clean/*')"
check "guard: grep -rn KEY clean src (root .env not under them)" ''   "$(genv 'grep -rn KEY clean src')"
# M2: pruned find
gd_nm="$tmp/guard-nm"; mkdir -p "$gd_nm/node_modules/pkg" "$gd_nm/src" "$gd_nm/build"
printf 'K=1\n' > "$gd_nm/node_modules/pkg/.env"
gd_lt="$tmp/guard-link-target"; mkdir -p "$gd_lt"; printf 'K=1\n' > "$gd_lt/.env"; ln -s "$gd_lt" "$gd_nm/src/cfg"
check "guard: dotenv under node_modules is pruned" '' "$(guard_bash 'grep -rn KEY .' "$gd_nm")"
(cd "$gd_nm/node_modules" && i=0 && while [ $i -lt 2000 ]; do d="d$i"; mkdir -p "$d" && : > "$d/a.js" && : > "$d/b.js" && : > "$d/c.js" && : > "$d/e.js" && : > "$d/f.js" && : > "$d/g.js" && : > "$d/h.js" && : > "$d/i.js" && : > "$d/j.js"; i=$((i+1)); done)
TIMEFORMAT=%R; t=$( { time guard_bash 'grep -rn KEY .' "$gd_nm" >"$tmp/nm.out"; } 2>&1 )
check "guard: grep -r over a 20k-entry node_modules is fast" 'fast' "$(awk -v t="$t" 'BEGIN{print (t<1) ? "fast" : "slow " t}')"
check "guard: 20k-entry node_modules, no output" ''  "$(cat "$tmp/nm.out")"
check "guard: -R follows the src/cfg link (find -L runs)" '"deny"' "$(guard_bash 'grep -Rn KEY src' "$gd_nm")"
check "guard: -r does not follow a link below the root"   ''   "$(guard_bash 'grep -rn KEY src' "$gd_nm")"
# M3: quote state does not leak out of a scanned heredoc body
check "guard: node <<EOF apostrophe"          '"deny"' "$(guard_bash $'node <<\'EOF\'\n// don\'t panic\nEOF\ncat .env')"
check "guard: psql <<EOF apostrophe"          '"deny"' "$(guard_bash $'psql <<\'EOF\'\n-- it\'s a comment\nEOF\ncat .env')"
check "guard: cat <<EOF | sed apostrophe"     '"deny"' "$(guard_bash $'cat <<\'EOF\' | sed s/a/b/\nit\'s here\nEOF\ncat .env')"
# M4: rg only denies what it would really read
check "guard: rg -u KEY (non-hidden apps2/prod.env)" '"deny"' "$(genv 'rg -u KEY')"
check "guard: rg -g*.ts KEY"                  ''   "$(genv 'rg -g*.ts KEY')"
check "guard: rg -tlua KEY"                   ''   "$(genv 'rg -tlua KEY')"
check "guard: rg -u -u KEY"                   '"deny"' "$(genv 'rg -u -u KEY')"
check "guard: rg --no-ignore KEY"             '"deny"' "$(genv 'rg --no-ignore KEY')"
check "guard: rg --hidden KEY (not ignored)"  '"deny"' "$(genv 'rg --hidden KEY')"
gd_ig="$tmp/guard-ig"; mkdir -p "$gd_ig"; git -C "$gd_ig" init -q; printf '.env\n' > "$gd_ig/.gitignore"; printf 'K=1\n' > "$gd_ig/.env"
check "guard: rg --hidden KEY (gitignored)"   ''   "$(guard_bash 'rg --hidden KEY' "$gd_ig")"
check "guard: grep -r still denies gitignored" '"deny"' "$(guard_bash 'grep -rn KEY .' "$gd_ig")"
# M5: git log options that print no patch
for c in 'git log -S KEY -- .env' 'git log -G KEY -- .env' 'git log --diff-filter=A --name-only -- .env' 'git log -M --name-only -- .env' 'git log -SKEY --oneline -- .env'; do
  check "guard: safe git log [$c]" '' "$(guard_bash "$c")"
done
check "guard: git log reason names the path"  'config/.env.local' "$(guard_bash 'git log -p -- config/.env.local')"
# M8: the suggested exclusions work
check "guard: reason suggests all three excludes" "--exclude='\*.env'" "$(genv 'grep -rn KEY .')"
check "guard: suggested grep excludes pass"   ''   "$(genv "grep -rn --exclude='.env*' --exclude='*.env' --exclude='.envrc' KEY .")"
check "guard: suggested rg excludes pass"     ''   "$(genv "rg --hidden -g '!.env*' -g '!*.env' KEY .")"
check "guard: only .env* leaves prod.env"     '"deny"' "$(genv "grep -rn --exclude='.env*' KEY apps2")"
# S24: quiet flags are single-dash bundles; long options and attached values do not count
check "guard: grep --color=always KEY .env"   '"deny"' "$(genv 'grep --color=always KEY .env')"
check "guard: grep --line-number KEY .env"    '"deny"' "$(genv 'grep --line-number KEY .env')"
check "guard: grep -eclient .env"             '"deny"' "$(genv 'grep -eclient .env')"
check "guard: grep -nq KEY .env"              ''   "$(genv 'grep -nq KEY .env')"
check "guard: grep --quiet KEY .env"          ''   "$(genv 'grep --quiet KEY .env')"
# S25: -d recurse
check "guard: grep -d recurse"                '"deny"' "$(genv 'grep -d recurse KEY .')"
check "guard: grep -drecurse"                 '"deny"' "$(genv 'grep -drecurse KEY .')"
check "guard: grep --directories=recurse"     '"deny"' "$(genv 'grep --directories=recurse KEY .')"
check "guard: grep -d skip"                   ''   "$(genv 'grep -d skip KEY clean')"
# S26: exclusions compare case-sensitively
check "guard: --exclude=.ENV* does not cover .env" '"deny"' "$(genv "grep -rn --exclude='.ENV*' KEY apps")"
# Promoted: substitutions keep the surrounding word
check "guard: cat \"\$(git rev-parse --show-toplevel)/.env\"" '"deny"' "$(guard_bash 'cat "$(git rev-parse --show-toplevel)/.env"')"
check "guard: cat \"\$(pwd)/.env\""           '"deny"' "$(guard_bash 'cat "$(pwd)/.env"')"
check "guard: grep KEY \"\$(dirname \"\$0\")/.env\"" '"deny"' "$(guard_bash 'grep KEY "$(dirname "$0")/.env"')"
check "guard: cat <(echo) .env"               '"deny"' "$(guard_bash 'cat <(echo) .env')"
check "guard: backtick path word"             '"deny"' "$(guard_bash 'cat `pwd`/.env')"
check "guard: substitution + example passes"  ''   "$(guard_bash 'cat "$(pwd)/.env.example"')"
check "guard: echo \$(pwd) passes"            ''   "$(guard_bash 'echo "root: $(pwd)"')"
check "guard: bash -c cat .env"               '"deny"' "$(guard_bash 'bash -c "cat .env"')"
check "guard: sh -c 'cat .env'"               '"deny"' "$(guard_bash "sh -c 'cat .env'")"
check "guard: bash -lc chained"               '"deny"' "$(guard_bash 'bash -lc "ls && cat .env"')"
check "guard: bash -c env asks"               '"ask"'  "$(guard_bash 'bash -c "env"' "$gd_on")"
check "guard: bash -c ls passes"              ''   "$(guard_bash 'bash -c "ls -la"')"
check "guard: bash script.sh passes"          ''   "$(guard_bash 'bash script.sh')"

# secrets-guard.sh, review round 5
# S29: an include glob that matches a dotenv does not skip the recursive check
gd_inc="$tmp/guard-inc"; mkdir -p "$gd_inc/src"; git -C "$gd_inc" init -q
printf 'K=1\n' > "$gd_inc/.env.local"; printf 'K=1\n' > "$gd_inc/src/.env.local"; printf 'KEY\n' > "$gd_inc/src/a.ts"
ginc() { guard_bash "$1" "$gd_inc"; }
for c in 'grep -rn KEY --include="*.*" .' "grep -rn KEY --include='*' ." "rg --hidden -g '*' KEY" "rg --hidden -g '**' KEY" \
         "rg --hidden -g 'src/**' KEY" "rg --hidden -g '*.ts' -g '*' KEY" 'grep -rn KEY --include=".env*" .' 'grep -rn KEY --include="*.env" .' \
         'grep -rn KEY --include="*env*" .' 'grep -rn KEY --include="*.local" .' "rg --hidden -g '{*.ts,*.local}' KEY"; do
  check "guard: include that matches a dotenv [$c]" '"deny"' "$(ginc "$c")"
done
for c in 'grep -rn API_KEY --include="*.ts" .' 'grep -rn KEY --include=*.{ts,tsx} .' "rg --hidden -g '*.ts' KEY" \
         "rg --hidden -g 'src/**' -g '!.env*' KEY" "rg --hidden -g 'lib/**' KEY" "grep -rn --include='*' --exclude='.env*' KEY ."; do
  check "guard: include that misses every dotenv [$c]" '' "$(ginc "$c")"
done
# S30: rg reads a dotenv unless it is hidden (no --hidden, -. or -uu) or ignored (no -u, --unrestricted or --no-ignore*)
gd_cfg="$tmp/guard-cfg"; mkdir -p "$gd_cfg/cfg" "$gd_cfg/src"; git -C "$gd_cfg" init -q; printf 'K=1\n' > "$gd_cfg/cfg/prod.env"; printf 'x\n' > "$gd_cfg/src/a.ts"
gd_cfi="$tmp/guard-cfg-ignored"; mkdir -p "$gd_cfi/cfg"; git -C "$gd_cfi" init -q; printf '*.env\n' > "$gd_cfi/.gitignore"; printf 'K=1\n' > "$gd_cfi/cfg/prod.env"
gd_hid="$tmp/guard-hid"; mkdir -p "$gd_hid"; git -C "$gd_hid" init -q; printf 'K=1\n' > "$gd_hid/.env"
gcfg() { guard_bash "$1" "$gd_cfg"; }
for c in 'rg -u --hidden KEY' 'rg -u. KEY' 'rg --unrestricted --unrestricted KEY' 'rg -uuu KEY' 'rg -u -u KEY' 'rg -.u KEY' 'rg --hidden --no-ignore-vcs KEY'; do
  check "guard: rg reads the gitignored hidden .env [$c]" '"deny"' "$(guard_bash "$c" "$gd_ig")"
done
for c in 'rg -u KEY' 'rg --unrestricted KEY' 'rg --hidden KEY' 'rg -. KEY' 'rg KEY'; do
  check "guard: rg skips the gitignored hidden .env [$c]" '' "$(guard_bash "$c" "$gd_ig")"
done
check "guard: plain rg KEY reads cfg/prod.env"     '"deny"' "$(gcfg 'rg KEY')"
check "guard: rg -u KEY reads cfg/prod.env"        '"deny"' "$(gcfg 'rg -u KEY')"
check "guard: rg KEY src (no dotenv in src)"       ''       "$(gcfg 'rg KEY src')"
for c in "rg -g '!cfg' KEY" "rg -g '!/cfg' KEY" "rg -g '!cfg/**' KEY" "rg -g '!*.env' KEY" "rg -g '!cfg/' KEY"; do
  check "guard: rg exclude covers cfg/prod.env [$c]" '' "$(gcfg "$c")"
done
check "guard: rg exclude of another dir"           '"deny"' "$(gcfg "rg -g '!src' KEY")"
check "guard: rg --no-ignore KEY, hidden .env only" ''      "$(guard_bash 'rg --no-ignore KEY' "$gd_hid")"
check "guard: rg --hidden KEY, hidden .env"        '"deny"' "$(guard_bash 'rg --hidden KEY' "$gd_hid")"
check "guard: rg KEY, gitignored cfg/prod.env"     ''       "$(guard_bash 'rg KEY' "$gd_cfi")"
check "guard: rg -u KEY, gitignored cfg/prod.env"  '"deny"' "$(guard_bash 'rg -u KEY' "$gd_cfi")"
check "guard: rg --no-ignore-vcs KEY, gitignored"  '"deny"' "$(guard_bash 'rg --no-ignore-vcs KEY' "$gd_cfi")"
check "guard: plain rg KEY names cfg/prod.env"     'cfg/prod.env' "$(gcfg 'rg KEY')"
# rg with no path reads a pipe or a redirect, not the tree
for c in 'git log --oneline | rg fix' 'git diff | rg -n TODO' 'ps aux | rg node' 'rg KEY < src/a.ts' 'cat src/a.ts |& rg x' $'git log |\nrg fix'; do
  check "guard: rg reads stdin [$c]" '' "$(gcfg "$c")"
done
check "guard: false || rg KEY is not a pipe"       '"deny"' "$(gcfg 'false || rg KEY')"
check "guard: echo | rg KEY . names the tree"      '"deny"' "$(gcfg 'echo x | rg KEY .')"
check "guard: rg in \$( ) after a pipe reads the tree" '"deny"' "$(gcfg 'ls | echo "$(rg KEY)"')"
# no 20-file cap: a non-ignored dotenv after many ignored ones is still found
gd_many="$tmp/guard-many"; mkdir -p "$gd_many"; git -C "$gd_many" init -q; printf '.env\n' > "$gd_many/.gitignore"
i=0; while [ $i -lt 40 ]; do mkdir -p "$gd_many/a$i"; printf 'K=1\n' > "$gd_many/a$i/.env"; i=$((i+1)); done
mkdir -p "$gd_many/zz"; printf 'K=1\n' > "$gd_many/zz/.env.prod"
check "guard: rg --hidden finds the one non-ignored dotenv" 'zz/.env.prod' "$(guard_bash 'rg --hidden KEY' "$gd_many")"
check "guard: rg --hidden, all ignored but excluded" ''     "$(guard_bash "rg --hidden -g '!.env.prod' KEY" "$gd_many")"
# S31: git log options are case-sensitive
for c in 'git log -c -- .env' 'git log --cc -- .env' 'git log -m -p -- .env' 'git log -g -p -- .env' 'git log -s -p .env'; do
  check "guard: git log prints a patch [$c]" '"deny"' "$(guard_bash "$c")"
done
for c in 'git log -S KEY -- .env' 'git log -G KEY -- .env' 'git log -SKEY -- .env' 'git log --pickaxe-all -S KEY -- .env' \
         'git log --diff-filter=A --name-only -- .env' 'git log -M --stat -- .env' 'git log -C -C --stat -- .env'; do
  check "guard: git log prints no patch [$c]" '' "$(guard_bash "$c")"
done
# S32: only node_modules .git vendor .venv are pruned, and never a root the command names
gd_cp="$tmp/guard-cp"; mkdir -p "$gd_cp/dist" "$gd_cp/build" "$gd_cp/target/release" "$gd_cp/.next" "$gd_cp/node_modules/pkg" "$gd_cp/vendor/x"
for d in dist build target/release .next node_modules/pkg vendor/x; do printf 'K=1\n' > "$gd_cp/$d/.env"; done
for c in 'grep -rn KEY dist' 'grep -rn KEY build' 'grep -rn KEY target' 'grep -rn KEY .next' 'grep -rn KEY node_modules' \
         'grep -rn KEY ./node_modules/' 'grep -rn KEY vendor' 'grep -rn KEY .'; do
  check "guard: copied dotenv found [$c]" '"deny"' "$(guard_bash "$c" "$gd_cp")"
done
gd_cp2="$tmp/guard-cp2"; mkdir -p "$gd_cp2/dist" "$gd_cp2/node_modules/pkg"; printf 'K=1\n' > "$gd_cp2/dist/.env"; printf 'K=1\n' > "$gd_cp2/node_modules/pkg/.env"
check "guard: grep -rn KEY . names dist/.env"      'dist/.env' "$(guard_bash 'grep -rn KEY .' "$gd_cp2")"
for c in 'grep -rn --exclude-dir=dist KEY .' 'grep -rn KEY dist --exclude-dir=dist' 'grep -rn --exclude-dir={dist,tmp} KEY .' 'grep -rn --exclude-dir dist KEY .'; do
  check "guard: --exclude-dir covers dist/.env [$c]" '' "$(guard_bash "$c" "$gd_cp2")"
done
check "guard: --exclude-dir of another dir"        '"deny"' "$(guard_bash 'grep -rn --exclude-dir=src KEY .' "$gd_cp2")"
check "guard: --exclude-dir=DIST is case-sensitive" '"deny"' "$(guard_bash 'grep -rn --exclude-dir=DIST KEY .' "$gd_cp2")"
# m1: a search root given by a command substitution
gd_m1="$tmp/guard-m1"; mkdir -p "$gd_m1/sub" "$gd_m1/apps" "$gd_m1/src"; git -C "$gd_m1" init -q
printf 'K=1\n' > "$gd_m1/.env"; printf 'K=1\n' > "$gd_m1/apps/.env"; printf 'x\n' > "$gd_m1/src/a.ts"
for c in 'grep -rn KEY "$(git rev-parse --show-toplevel)"' 'grep -rn KEY "$(pwd)"' 'rg -uu KEY "$(pwd)"' 'grep -rn KEY $(pwd)' \
         'grep -rn KEY "`pwd`"' 'grep -rn KEY "$(pwd)/apps"' 'grep -rn KEY "$(pwd)"/*'; do
  check "guard: substitution root [$c]" '"deny"' "$(guard_bash "$c" "$gd_m1")"
done
check "guard: \$(pwd)/src keeps the suffix"        ''       "$(guard_bash 'grep -rn KEY "$(pwd)/src"' "$gd_m1")"
check "guard: \$(pwd) from a clean subdir"         ''       "$(guard_bash 'grep -rn KEY "$(pwd)"' "$gd_m1/sub")"
check "guard: top level + suffix from a subdir"    'apps/.env' "$(guard_bash 'grep -rn KEY "$(git rev-parse --show-toplevel)/apps"' "$gd_m1/sub")"
check "guard: unknown suffix falls back to the top" '"deny"' "$(guard_bash 'grep -rn KEY "$(x)/nowhere"' "$gd_m1/sub")"
gd_ng="$tmp/guard-nogit"; mkdir -p "$gd_ng/src"; printf 'K=1\n' > "$gd_ng/.env"; printf '.env\n' > "$gd_ng/.gitignore"
check "guard: substitution root outside git is cwd" '"deny"' "$(GIT_CEILING_DIRECTORIES="$tmp" guard_bash 'grep -rn KEY "$(x)/nowhere"' "$gd_ng")"
check "guard: outside git, a clean cwd passes"     ''       "$(GIT_CEILING_DIRECTORIES="$tmp" guard_bash 'grep -rn KEY "$(x)/nowhere"' "$gd_ng/src")"
check "guard: outside git nothing is ignored"      '"deny"' "$(GIT_CEILING_DIRECTORIES="$tmp" guard_bash 'rg --hidden KEY' "$gd_ng")"
# m5: rg prints no file contents for these, and -t narrows the search
for c in 'rg --hidden -l KEY' 'rg --hidden --files-with-matches KEY' 'rg --hidden --files-without-match KEY' 'rg --hidden -c KEY' \
         'rg --hidden --count KEY' 'rg --hidden -q KEY' 'rg --hidden --quiet KEY' 'rg --files --hidden' 'rg -uu -nl KEY' \
         'rg --hidden -t ts KEY' 'rg --hidden -tts KEY' 'rg --hidden --type ts KEY' 'rg --hidden --type=ts KEY' 'rg -n useState src --type ts'; do
  check "guard: rg prints no dotenv contents [$c]" '' "$(genv "$c")"
done
check "guard: rg --hidden -T ts KEY (excludes a type)" '"deny"' "$(genv 'rg --hidden -T ts KEY')"
check "guard: rg -t of a type named env"           '"deny"' "$(genv "rg --hidden --type-add 'env:*.env' -t env KEY")"
check "guard: rg -l KEY .env still denied"         '"deny"' "$(genv 'rg -l KEY .env')"
# m7: a symlinked root is followed
gd_ln="$tmp/guard-ln"; mkdir -p "$gd_ln/real"; printf 'K=1\n' > "$gd_ln/real/.env"; ln -s real "$gd_ln/config"
check "guard: grep -r KEY config (link to real/)"  '"deny"' "$(guard_bash 'grep -r KEY config' "$gd_ln")"
check "guard: grep -r KEY config/ (link to real/)" '"deny"' "$(guard_bash 'grep -r KEY config/' "$gd_ln")"
check "guard: rg --hidden KEY config (link)"       '"deny"' "$(guard_bash 'rg --hidden KEY config' "$gd_ln")"
# Promoted: option bundles that end in a value letter, and --
for c in 'grep -rnA 3 API_KEY' 'grep -rnC 2 KEY' 'grep -rnm 1 KEY' 'grep -rn -- KEY .' 'grep -rnie KEY' 'rg --hidden -nA 2 KEY'; do
  check "guard: bundle value, searches . [$c]" '"deny"' "$(genv "$c")"
done
for c in 'grep -rnA3 KEY src' 'grep -rnA 3 KEY src' 'grep -rn -- KEY src' 'grep -rnf patterns.txt src' 'rg -nA 2 KEY src'; do
  check "guard: bundle value, root kept [$c]" '' "$(genv "$c")"
done
check "guard: grep -- -q .env"                     '"deny"' "$(guard_bash 'grep -- -q .env')"
check "guard: grep -rd recurse KEY ."              '"deny"' "$(genv 'grep -rd recurse KEY .')"
check "guard: grep -nrf .env src"                  '"deny"' "$(guard_bash 'grep -nrf .env src')"
check "guard: grep -nf.env src"                    '"deny"' "$(guard_bash 'grep -nf.env src')"
# Do not regress: everyday commands in a tree with dotenv files
for c in 'docker run -v "$(pwd):/app" node:20 npm test' 'source "$(dirname "$0")/.env"' 'grep -q KEY "$(git rev-parse --show-toplevel)/.env"' \
         'bash -c "npm ci && npm test"' 'cat package.json | rg version' 'rg --version' 'rg --files | rg test' 'rg -l TODO' 'rg TODO src' \
         'grep -rn TODO src' 'git log --oneline -- .env' 'rg -n "process.env" --type ts' 'ls -la | grep env'; do
  check "guard: everyday command passes [$c]" '' "$(gcfg "$c")"
done

# secrets-guard.sh, review round 5b
# -t/-T: a type narrows only when none of its globs (from rg --type-list, with the command's --type-add) match the dotenv
for c in 'rg -t sh KEY' 'rg -tsh KEY' 'rg --type sh KEY' 'rg --type=sh KEY' 'rg -t sh -t ts KEY' 'rg -t ts -t sh KEY' \
         "rg --type-add 'cfg:*.env' -t cfg KEY" 'rg --type-add=cfg:*.env --type cfg KEY' 'rg -t nosuchtype KEY'; do
  check "guard: rg type that can match a dotenv [$c]" '"deny"' "$(gcfg "$c")"
done
for c in 'rg -t ts KEY' 'rg -t lua -t ts KEY' "rg --type-add 'web:*.html' -t web KEY" 'rg -T sh KEY' 'rg --type-not=sh KEY' \
         'rg --type-not sh KEY' "rg -t sh -g '*.ts' KEY"; do
  check "guard: rg type that cannot match a dotenv [$c]" '' "$(gcfg "$c")"
done
check "guard: rg --hidden -t ts KEY still passes"  ''       "$(genv 'rg --hidden -t ts KEY')"
check "guard: rg --hidden -T sh leaves .envrc"     'apps2/.envrc' "$(genv 'rg --hidden -T sh KEY')"
check "guard: --type-list fails, -t does not narrow" '"deny"' "$(PATH="$gd_badrg:$PATH" gcfg 'rg -t ts KEY')"
check "guard: --type-list fails, -T excludes nothing" '"deny"' "$(PATH="$gd_badrg:$PATH" gcfg 'rg -T sh KEY')"
# S33: stdin exemption only for a heredoc, here-string, pipe or regular file; xargs turns stdin into arguments
for c in 'rg KEY < /dev/null' 'rg KEY </dev/null' 'rg KEY <&-' 'rg KEY < nosuch.txt' 'find . -name "*.env" | xargs rg KEY' \
         'git ls-files | xargs rg KEY' 'ls | xargs -0 rg -n KEY' 'ls | sudo xargs rg KEY'; do
  check "guard: rg still reads the tree [$c]" '"deny"' "$(gcfg "$c")"
done
for c in 'git log | rg fix' 'rg KEY <<< "$x"' 'rg KEY < src/a.ts' 'rg KEY <src/a.ts' $'rg KEY <<EOF\nhi\nEOF' 'rg KEY < <(git log)' \
         'ls | xargs rg KEY src'; do
  check "guard: rg reads stdin or named files [$c]" '' "$(gcfg "$c")"
done
# S35: --iglob compares case-insensitively; -g, --glob, --include and --exclude stay case-sensitive
gd_icase="$tmp/guard-icase"; mkdir -p "$gd_icase/cfg"; git -C "$gd_icase" init -q; printf 'K=1\n' > "$gd_icase/cfg/prod.env.local"
check "guard: rg --iglob '*.ENV*' KEY"             '"deny"' "$(guard_bash "rg --iglob '*.ENV*' KEY" "$gd_icase")"
check "guard: rg --iglob 'CFG/**' matches cfg/"    '"deny"' "$(gcfg "rg --iglob 'CFG/**' KEY")"
check "guard: rg --iglob=CFG/** matches cfg/"      '"deny"' "$(gcfg 'rg --iglob=CFG/** KEY')"
check "guard: rg -g 'CFG/**' is case-sensitive"    ''       "$(gcfg "rg -g 'CFG/**' KEY")"
check "guard: rg --hidden --iglob '!.ENV*' KEY"    ''       "$(guard_bash "rg --hidden --iglob '!.ENV*' KEY" "$gd_hid")"
check "guard: rg --iglob '!CFG' KEY"               ''       "$(gcfg "rg --iglob '!CFG' KEY")"
check "guard: rg --hidden -g '!.ENV*' is case-sensitive" '"deny"' "$(guard_bash "rg --hidden -g '!.ENV*' KEY" "$gd_hid")"
check "guard: grep --exclude=.ENV* is case-sensitive" '"deny"' "$(guard_bash "grep -rn --exclude='.ENV*' KEY ." "$gd_hid")"

# secrets-paste.sh: a key-shaped paste is blocked before it reaches the model. Keys are built at runtime, never committed whole.
paste_hook() { jq -cn --arg p "$1" '{hook_event_name:"UserPromptSubmit",prompt:$p}' | "$HOOKS/secrets-paste.sh"; }
rep() { printf "%$2s" '' | tr ' ' "$1"; }
k_ant="sk-""ant-""api03-$(rep a 30)"
k_oai="sk-""proj-$(rep b 15)7$(rep b 15)"
k_gh="gh""p_$(rep c 36)"
k_ghpat="github""_pat_$(rep d 30)"
k_aws="AK""IA$(rep E 16)"
k_slack="xo""xb-1234567890ab"
k_stripe="sk""_live_$(rep f 20)"
k_goog="AI""za$(rep g 35)"
k_pem="-----BEGIN ""RSA PRIVATE KEY-----"
check "paste: anthropic key"  'an Anthropic API key' "$(paste_hook "here: $k_ant")"
check "paste: openai key"     'an OpenAI API key'    "$(paste_hook "$k_oai")"
check "paste: github token"   'a GitHub token'       "$(paste_hook "$k_gh")"
check "paste: github pat"     'a GitHub token'       "$(paste_hook "$k_ghpat")"
check "paste: aws key"        'an AWS access key'    "$(paste_hook "$k_aws")"
check "paste: slack token"    'a Slack token'        "$(paste_hook "$k_slack")"
check "paste: stripe key"     'a Stripe key'         "$(paste_hook "$k_stripe")"
check "paste: google key"     'a Google API key'     "$(paste_hook "$k_goog")"
check "paste: private key"    'a private key'        "$(paste_hook "$k_pem"$'\nMIIB')"
for kv in ant:"$k_ant" oai:"$k_oai" gh:"$k_gh" ghpat:"$k_ghpat" aws:"$k_aws" slack:"$k_slack" stripe:"$k_stripe" goog:"$k_goog" pem:"$k_pem"; do
  lbl=${kv%%:*}; k=${kv#*:}; out=$(paste_hook "$k")
  check "paste: $lbl block shape"  '"decision":"block"'  "$out"
  check "paste: $lbl suppresses prompt" 'suppressOriginalPrompt' "$out"
  check "paste: $lbl reason never contains the key" 'clean' "$([ -n "$out" ] && ! printf '%s' "$out" | grep -qF -- "$k" && echo clean)"
done
check "paste: hyphenated words" '' "$(paste_hook "ri""s""k-assessment-framework, ta""s""k-management-dashboard, pip install fla""s""k-sqlalchemy-migrations-helper, s""k-learn-contrib-imbalanced-learn")"
check "paste: word ending in a prefix" '' "$(paste_hook "MALAYS""IA$(rep A 16) and notgh""p_$(rep c 36)")"
check "paste: hyphenated phrase before a real key" 'an OpenAI API key' "$(paste_hook "see ta""s""k-management-dashboard-repo-x then $k_oai")"
check "paste: hyphenated phrase before an anthropic key" 'an Anthropic API key' "$(paste_hook "a""s""k-for-confirmation-before-deleting $k_ant")"
check "paste: two sk- phrases then a real key" 'an OpenAI API key' "$(paste_hook "sk""-learn-contrib-imbalanced-learn s""k-another-hyphenated-phrase-here $k_oai")"
check "paste: plain text"       '' "$(paste_hook 'please refactor the parser')"
check "paste: short sk- word"   '' "$(paste_hook 'sk-learn is great')"
check "paste: localhost url"    '' "$(paste_hook 'postgres://postgres:postgres@localhost/db')"
check "paste: public key"       '' "$(paste_hook '-----BEGIN PUBLIC KEY-----')"
check "paste: allow marker"     '' "$(paste_hook "$k_gh #allow-secret")"
check "paste: off switch"       '' "$(KEEL_SECRETS=off paste_hook "$k_gh")"
check "paste: no prompt field"  '' "$(printf '{}' | "$HOOKS/secrets-paste.sh")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
