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
pass=0; fail=0; skipped=0

# Portable to Git Bash: POSIX-only checks are skipped visibly, never dropped.
win=0
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) win=1; export MSYS=winsymlinks:nativestrict ;; esac
skipwhy=
skip_begin() { skipwhy="$1"; }   # every check until skip_end is counted as skipped
skip_end() { skipwhy=; }
skip_line() { skipped=$((skipped+1)); printf 'skip %s (%s)\n' "$1" "$skipwhy"; }

check() { # name, expected substring ("" = no output), actual
  if [ -n "$skipwhy" ]; then skip_line "$1"; return 0; fi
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

# careful.sh: the force-push rule reads only the `git push` segment, with its flags case-sensitive
check "push: heredoc commit then push a branch" '' "$(careful $'git commit -q -F - <<EOF && git push origin some-branch\nfix: resolve the main repo path\nEOF')"
check "push: heredoc commit, push on the next line" '' "$(careful $'git commit -q -F - <<EOF\nfix: resolve the main repo path\nEOF\ngit push origin some-branch')"
check "push: -F on commit, push a branch" ''       "$(careful 'git -C /srv/main commit -q -F msg.txt && git push origin some-branch')"
check "push: heredoc that quotes a force-push" ''  "$(careful $'cat <<\'EOF\'\ngit push --force origin main\nEOF')"
check "push: quoted force-push in a message" ''    "$(careful 'git commit -m "docs: never git push -f origin main"')"
check "push: heredoc commit then force-push main" '"deny"' "$(careful $'git commit -q -F - <<EOF\nmsg\nEOF\ngit push --force origin main')"
check "push: chained force-push +main"   '"deny"' "$(careful 'git commit -qm x && git push origin +main')"
check "push: force-push main in sh -c"   '"deny"' "$(careful "bash -c 'git push -f origin main'")"
check "push: heredoc commit then force-push branch asks" '"ask"' "$(careful $'git commit -q -F - <<EOF\nmsg\nEOF\ngit push --force-with-lease origin feat/x')"
check "push: -F on commit is not a force-push ask" '' "$(careful 'git commit -F msg.txt && git push origin feat/x')"

# careful.sh: keelctl is always called by its absolute path
KC=/usr/local/bin/keelctl
check "keelctl: bare submit"     '/usr/local/bin/keelctl' "$(careful 'keelctl submit x.yaml')"
check "keelctl: bare submit denied" '"deny"' "$(careful 'keelctl submit x.yaml')"
check "keelctl: the reason"      'a keelctl found through PATH can lie about enrollment' "$(careful 'keelctl submit x.yaml')"
check "keelctl: sudo keelctl"    '"deny"' "$(careful 'sudo keelctl enroll')"
check "keelctl: after cd"        '"deny"' "$(careful 'cd r && keelctl status')"
check "keelctl: after env"       '"deny"' "$(careful 'env FOO=1 keelctl run a')"
check "keelctl: after command"   '"deny"' "$(careful 'command keelctl status')"
check "keelctl: in a pipeline"   '"deny"' "$(careful 'echo x | keelctl status')"
check "keelctl: on a later line" '"deny"' "$(careful $'cd r\nkeelctl status')"
check "keelctl: in sh -c"        '"deny"' "$(careful "sh -c 'keelctl status'")"
check "keelctl: absolute path"   ''       "$(careful "$KC status")"
check "keelctl: absolute path after cd" '' "$(careful "cd r && $KC status --task t")"
check "keelctl: echo"            ''       "$(careful 'echo keelctl')"
check "keelctl: grep"            ''       "$(careful 'grep keelctl notes.md')"
check "keelctl: command -v"      ''       "$(careful 'command -v keelctl')"
check "keelctl: in a heredoc"    ''       "$(careful $'cat <<EOF\nkeelctl status\nEOF')"
check "keelctl: in a commit message" ''   "$(careful 'git commit -m "docs: keelctl status"')"

# careful.sh: the rules read commands. Heredocs fed to a shell are commands, wrappers do not hide git or
# keelctl, and a command that nests shells past the limit is denied.
check "heredoc: bash <<EOF force-push main" '"deny"' "$(careful $'bash <<\'EOF\'\ngit push -f origin main\nEOF')"
check "heredoc: ssh host <<EOF force-push master" '"deny"' "$(careful $'ssh host <<EOF\ngit push --force origin master\nEOF')"
check "heredoc: sh <<-EOF with tabs" '"deny"' "$(careful $'sh <<-EOF\n\tgit push -f origin main\n\tEOF')"
check "heredoc: bash <<EOF a plain push is fine" '' "$(careful $'bash <<EOF\ngit push origin feat/x\nEOF')"
check "heredoc: git commit -F - then push a branch" '' "$(careful $'git commit -F - <<\'EOF\' && git push origin keeld-v0\nfix: never git push -f origin main\nEOF')"
check "heredoc: cat > notes.md" '' "$(careful $'cat > notes.md <<\'EOF\'\ngit push -f origin main\nEOF')"
check "heredoc: tee" '' "$(careful $'tee notes.md <<EOF\ngit push --force origin main\nEOF')"
check "heredoc: bash <<EOF keelctl in the body" '"deny"' "$(careful $'bash <<EOF\nkeelctl status\nEOF')"
check "quote: echo of a force-push" '' "$(careful 'echo "run git push -f origin main"')"
check "quote: commit message of a force-push" '' "$(careful 'git commit -m "git push -f origin main"')"
check "quote: quoted arguments of a force-push" '"deny"' "$(careful 'git push -f "origin" "main"')"
check "quote: one quoted string of arguments" '"deny"' "$(careful 'git push -f "origin main"')"
check "wrapper: nice -n 5"      '"deny"' "$(careful 'nice -n 5 git push -f origin main')"
check "wrapper: timeout 10"     '"deny"' "$(careful 'timeout 10 git push -f origin main')"
check "wrapper: stdbuf -o0"     '"deny"' "$(careful 'stdbuf -o0 git push -f origin main')"
check "wrapper: xargs"          '"deny"' "$(careful 'xargs git push -f origin main')"
check "wrapper: sudo -u x"      '"deny"' "$(careful 'sudo -u x git push -f origin main')"
check "wrapper: absolute git"   '"deny"' "$(careful '/usr/bin/git push -f origin main')"
check "wrapper: git -C with a wrapper" '"deny"' "$(careful 'timeout 10 git -C /srv/x push -f origin main')"
check "wrapper: a wrapped normal push" '' "$(careful 'timeout 10 git push origin feat/x')"
check "wrapper: a wrapped force-push to a branch asks" '"ask"' "$(careful 'nice -n 5 git push --force origin feat/x')"
check "keelctl: ./keelctl"       '"deny"' "$(careful './keelctl status')"
check "keelctl: bin/keelctl"     '"deny"' "$(careful 'bin/keelctl status')"
check "keelctl: ~/bin/keelctl"   '"deny"' "$(careful '~/bin/keelctl status')"
check "keelctl: uppercase"       '"deny"' "$(careful 'KEELCTL status')"
check "keelctl: timeout 10 keelctl" '"deny"' "$(careful 'timeout 10 keelctl status')"
check "keelctl: timeout 10 ./keelctl" '"deny"' "$(careful 'timeout 10 ./keelctl submit x.yaml')"
check "keelctl: timeout 10 absolute path" ''  "$(careful "timeout 10 $KC status")"
check "keelctl: quoted absolute path" ''      "$(careful "\"$KC\" status")"
check "keelctl: path with other words" '"deny"' "$(careful '/opt/keelctl status')"
check "shell: stdin from a pipe"         '"deny"' "$(careful "echo 'git push -f origin main' | bash")"
check "shell: a here-string"             '"deny"' "$(careful "bash <<< 'git push -f origin main'")"
check "shell: a process substitution"    '"deny"' "$(careful "bash <(echo 'git push -f origin main')")"
check "shell: ssh with options"          '"deny"' "$(careful "ssh -p 22 -i key host 'git push -f origin main'")"
check "shell: bash -o pipefail -c"       '"deny"' "$(careful "bash -o pipefail -c 'git push -f origin main'")"
check "shell: a script file"             ''       "$(careful 'bash tests/hooks.test.sh')"
check "shell: stdin with nothing to find" ''      "$(careful 'echo hello | bash')"
check "shell: bash -o pipefail -c, a plain push" '' "$(careful "bash -o pipefail -c 'git push origin feature'")"
check "shell: ssh with options, a status" ''      "$(careful "ssh -p 22 host 'git status'")"
check "shell: a commit message heredoc beside a push" '' "$(careful $'git commit -F - <<EOF\ngit push -f origin main\nEOF\ngit push origin x')"
check "wrapped shell: timeout 10 bash -c" '"deny"' "$(careful "timeout 10 bash -c 'git push -f origin main'")"
check "wrapped shell: nice -n 5 sh -c" '"deny"' "$(careful "nice -n 5 sh -c 'git push --force origin master'")"
check "wrapped shell: timeout 5 bash <<EOF" '"deny"' "$(careful $'timeout 5 bash <<EOF\ngit push -f origin main\nEOF')"
check "wrapped shell: a plain push in -c" ''      "$(careful "timeout 10 bash -c 'git push origin feature'")"
check "wrapped shell: grep bash"          ''      "$(careful 'grep bash notes.md')"
check "wrapped shell: a heredoc to cat holding bash -c" '' "$(careful $'cat > notes.md <<\'EOF\'\nbash -c \'git push -f origin main\'\nEOF')"
check "redirect: force-push with 2>&1"   '"deny"' "$(careful 'git push -f origin main 2>&1')"
check "redirect: ls 2>&1 && bare keelctl" '"deny"' "$(careful 'ls 2>&1 && keelctl status')"
check "redirect: ls 2>&1"                 ''      "$(careful 'ls 2>&1')"
check "redirect: &>file and >&2"          ''      "$(careful 'ls &>out.txt; echo x >&2')"
check "redirect: background & then an absolute keelctl" '' "$(careful "sleep 1 & $KC status")"
check "redirect: background & on a line, then keelctl" '' "$(careful $'sleep 1 &\n'"$KC status")"
check "redirect: background & then a bare keelctl" '"deny"' "$(careful 'sleep 1 & keelctl status')"
check "refspec: +HEAD:main"             '"deny"' "$(careful 'git push origin +HEAD:main')"
check "refspec: +feature:refs/heads/master" '"deny"' "$(careful 'git push origin +feature:refs/heads/master')"
check "refspec: +main"                  '"deny"' "$(careful 'git push origin +main')"
check "refspec: delete with :main"      '"deny"' "$(careful 'git push origin :main')"
check "refspec: delete with :refs/heads/master" '"deny"' "$(careful 'git push origin :refs/heads/master')"
check "refspec: --delete main"          '"deny"' "$(careful 'git push origin --delete main')"
check "refspec: -d master"              '"deny"' "$(careful 'git push -d origin master')"
check "refspec: the delete reason"      'Deleting main/master on a remote is blocked' "$(careful 'git push origin :main')"
check "refspec: HEAD:feature"           ''       "$(careful 'git push origin HEAD:feature')"
check "refspec: +HEAD:feature asks"     '"ask"'  "$(careful 'git push origin +HEAD:feature')"
check "refspec: +HEAD:feature is not a deny" ''  "$(careful 'git push origin +HEAD:feature' | grep '"deny"')"
check "refspec: --delete old-branch"    ''       "$(careful 'git push origin --delete old-branch')"
check "refspec: :old-branch"            ''       "$(careful 'git push origin :old-branch')"
check "refspec: push main, no force"    ''       "$(careful 'git push origin main')"
check "refspec: +feature-main is a branch" '"ask"' "$(careful 'git push origin +HEAD:release-main')"
check "redirect: &> ends the segment, git after it" '"deny"' "$(careful "sh -c 'echo x &>/dev/null git push -f origin main'")"
check "redirect: ls &>/dev/null"        ''       "$(careful 'ls &>/dev/null')"
check "pushopt: -fu main"               '"deny"' "$(careful 'git push -fu origin main')"
check "pushopt: -qf main"               '"deny"' "$(careful 'git push -qf origin main')"
check "pushopt: -qd main"               '"deny"' "$(careful 'git push -qd origin main')"
check "pushopt: --de main"              '"deny"' "$(careful 'git push --de origin main')"
check "pushopt: --force-w main"         '"deny"' "$(careful 'git push --force-w origin main')"
check "pushopt: --force-with-lease=main:abc main" '"deny"' "$(careful 'git push --force-with-lease=main:abc origin main')"
check "pushopt: +HEAD:heads/main"       '"deny"' "$(careful 'git push origin +HEAD:heads/main')"
check "pushopt: -o value then -f main"  '"deny"' "$(careful 'git push -o ci.skip -f origin main')"
check "pushopt: --push-option value then -f main" '"deny"' "$(careful 'git push --push-option x -f origin master')"
check "pushopt: -fu feature asks"       '"ask"'  "$(careful 'git push -fu origin feature')"
check "pushopt: -u feature"             ''       "$(careful 'git push -u origin feature')"
check "pushopt: -o value, no force, main" ''     "$(careful 'git push -o ci.skip origin main')"
check "pushopt: feature/main is not main" ''     "$(careful 'git push origin feature/main')"
check "pushopt: -f feature/main asks"   '"ask"'  "$(careful 'git push -f origin feature/main')"
check "pushopt: --force-if-includes alone" ''    "$(careful 'git push --force-if-includes origin feature')"
check "pushopt: --force-if-includes main" ''     "$(careful 'git push --force-if-includes origin main')"
check "pushopt: --delete old-branch via bundle" '' "$(careful 'git push -qd origin old-branch')"
check "p2: /bin/sh -c"                 '"deny"' "$(careful "/bin/sh -c 'git push -f origin main'")"
check "p2: sudo /bin/bash -c, delete main" '"deny"' "$(careful "sudo /bin/bash -c 'git push origin :main'")"
check "p2: BASH -c"                    '"deny"' "$(careful "BASH -c 'git push -f origin main'")"
check "p2: builtin eval"               '"deny"' "$(careful "builtin eval 'git push -f origin main'")"
check "p2: timeout 10 ssh host"        '"deny"' "$(careful "timeout 10 ssh host 'git push -f origin main'")"
check "p2: env -S"                     '"deny"' "$(careful "env -S 'git push -f origin main'")"
check "p2: env --split-string="        '"deny"' "$(careful "env --split-string='git push -f origin main'")"
check "p2: GIT push -f"                '"deny"' "$(careful 'GIT push -f origin main')"
check "p2: git pu''sh"                 '"deny"' "$(careful "git pu''sh -f origin main")"
check "p2: git pu\\sh"                '"deny"' "$(careful 'git pu\sh -f origin main')"
check "p2: piped delete :main"         '"deny"' "$(careful "echo 'git push origin :main' | bash")"
check "p2: piped push -d main"         '"deny"' "$(careful "echo 'git push -d origin main' | bash")"
check "p2: piped --delete main"        '"deny"' "$(careful "echo 'git push --delete origin main' | bash")"
check "p2: piped +HEAD:main"           '"deny"' "$(careful "echo 'git push origin +HEAD:main' | bash")"
check "p2: piped bare keelctl"         '"deny"' "$(careful "echo 'keelctl status' | bash")"
check "p2: source then force-push"     '"deny"' "$(careful '. ./env.sh && git push -f origin main')"
check "p2: env -C then bare keelctl"   '"deny"' "$(careful './keelctl status')"
check "p2: /bin/sh -c a plain push"    ''       "$(careful "/bin/sh -c 'git push origin feature'")"
check "p2: GIT push a branch"          ''       "$(careful 'GIT push origin feature')"
check "p2: piped absolute keelctl"     ''       "$(careful "echo '$KC status' | bash")"
check "p2: source then a plain push"   ''       "$(careful '. ./env.sh && git push origin feature')"
check "p3: git $'pu''sh' -f main"      '"deny"' "$(careful "git \$'pu''sh' -f origin main")"
check "p3: git $'pu''sh' a branch asks (computed)" '"ask"' "$(careful "git \$'pu''sh' origin feature")"
check "p3: git $'pu'sh -f main"         '"deny"' "$(careful "git \$'pu'sh -f origin main")"
check "p4: git with a substitution asks"      'computed when the command runs' "$(careful 'git $(echo push) -f origin main')"
check "p4: git with a substitution is an ask"  '"ask"'  "$(careful 'git $(echo push) -f origin main')"
check "p4: git with a backtick subcommand asks"        '"ask"'  "$(careful 'git `echo push` -f origin main')"
check "p4: git with a brace subcommand asks"               '"ask"'  "$(careful 'git ${P} -f origin main')"
check "p4: git -C x then a substitution asks"        '"ask"'  "$(careful 'git -C x $(echo push) origin f')"
check "p4: commit then push"            ''       "$(careful 'git commit -q -F msg.txt && git push -q origin keeld-v0')"
check "p4: git log --format"             ''       "$(careful "git log --format='%H' -1")"
check "p4: echo of git rev-parse in a substitution"  ''       "$(careful 'echo $(git rev-parse HEAD)')"
check "p4: ls a directory called git"   ''       "$(careful 'ls ~/repo/git')"
check "p4: git status in a substitution" ''      "$(careful 'x=$(git status -s) && echo "$x"')"
check "p4: sudo -uD bash -c"           '"deny"' "$(careful "sudo -uD bash -c 'git push -f origin main'")"
check "p4: sudo -u D bash -c"          '"deny"' "$(careful "sudo -u D bash -c 'git push -f origin main'")"
check "p4: sudo -uD bash -c, a plain push" ''   "$(careful "sudo -uD bash -c 'git push origin feature'")"
check "p4: env -iS string"             '"deny"' "$(careful "env -iS 'git push -f origin main'")"
check "p5: /usr/bin/env -S"            '"deny"' "$(careful "/usr/bin/env -S 'git push -f origin main'")"
check "p5: timeout 5 env -S"           '"deny"' "$(careful "timeout 5 env -S 'git push -f origin main'")"
check "p5: env --unset X -S"           '"deny"' "$(careful "env --unset X -S 'git push -f origin main'")"
check "p5: env -iS attached"           '"deny"' "$(careful "env -iS'git push -f origin main'")"
check "p5: ENV --split-string="        '"deny"' "$(careful "ENV --split-string='git push -f origin main'")"
check "p5: /usr/bin/sudo -u x git"     '"deny"' "$(careful '/usr/bin/sudo -u x git push -f origin main')"
check "p5: /usr/bin/nice -n 5 sh -c"   '"deny"' "$(careful "/usr/bin/nice -n 5 sh -c 'git push -f origin main'")"
check "p5: env -S with no string is opaque, a force-push in the line" '"deny"' "$(careful "echo 'git push -f origin main'; timeout 5 env -S")"
check "p5: /usr/bin/env -S, a plain push" ''    "$(careful "/usr/bin/env -S 'git push origin feature'")"
check "p5: env FOO=1 git status"       ''       "$(careful 'env FOO=1 git status')"
check "p5: /usr/bin/env python3 x.py"  ''       "$(careful '/usr/bin/env python3 x.py')"
check "p5: /usr/bin/sudo keelctl"      '"deny"' "$(careful '/usr/bin/sudo keelctl status')"
check "p2: git commit -F msg.txt"      ''       "$(careful 'git commit -F msg.txt')"
check "p2: GIT commit -F is not a force" ''     "$(careful 'GIT push -F origin feature')"
check "keelctl: in a heredoc to cat" ''       "$(careful $'cat > x <<EOF\n./keelctl status\nEOF')"

nested_in() { printf '%s' "bash -c '$(printf '%s' "$1" | sed "s/'/'\\\\''/g")'"; }   # one more shell around a command
deep=$'git push -f origin main'; for _ in 1 2 3; do deep=$(nested_in "$deep"); done
check "nesting: three shells deep is still read" 'Force-push to main' "$(careful "$deep")"
deep=$'git push -f origin main'; for _ in 1 2 3 4 5 6 7 8 9; do deep=$(nested_in "$deep"); done
check "nesting: nine shells deep is denied" 'nests shells too deeply to check' "$(careful "$deep")"
check "nesting: nine shells deep is a deny" '"deny"' "$(careful "$deep")"

# gate-guard.sh and evidence-stop.sh need a git repo with an open keel task
tmp=$(mktemp -d "${TMPDIR:-/tmp}/keel-test.XXXXXX") && [ -d "$tmp" ] || { echo "cannot create a temp dir; set TMPDIR to a writable path" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT
# Can this machine make real symlinks? (Windows needs Developer Mode or admin.)
symok=1
ln -s "$HOOKS" "$tmp/.symprobe" 2>/dev/null; [ -L "$tmp/.symprobe" ] || symok=0
skip_if_nosym() { [ "$symok" = 1 ] || skip_begin "symlinks unavailable here"; return 0; }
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
skip_if_nosym
[ "$symok" = 1 ] && ln -s "$outside/rc" "$tr_repo/.work/t3/events.jsonl"
trk SessionStart '{"source":"startup"}' >/dev/null; trk PostToolUse '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
check "track: symlinked log not followed" ''              "$(cat "$outside/rc")"
rm -f "$tr_repo/.work/t3/events.jsonl"; [ "$symok" = 1 ] && ln -s "$outside" "$tr_repo/.work/t3/.track"
trk PostToolUse '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
check "track: symlinked state dir not followed" ''        "$(ls "$outside" | grep -v '^rc$')"
skip_end
printf '../../outside\n' > "$tr_repo/.work/current"
check "track: path in the slug refused" ''               "$(trk SessionStart '{"source":"startup"}'; ls "$outside" | grep -v '^rc$')"
skip_if_nosym
printf 't1\n' > "$tmp/.work/current"; rm -f "$tmp/.work/t1/gates.tsv"; [ "$symok" = 1 ] && ln -s "$outside/rc" "$tmp/.work/t1/gates.tsv"
printf 'it.skip("b", () => {})\n' > "$tmp/a.test.ts"; edit "$tmp/a.test.ts" >/dev/null
check "gate: symlinked gates.tsv not followed" ''         "$(cat "$outside/rc")"
skip_end

# track.sh on a keeld project: keelctl calls reach the log, and a submit passes the owner gate
kd_repo="$tmp/kd"; mkdir -p "$kd_repo/.work/t4/units"; git -C "$kd_repo" init -q
printf 'x\n' > "$kd_repo/f"; git -C "$kd_repo" add . && git -C "$kd_repo" -c user.email=t@t -c user.name=t commit -qm init
KURL="https://claude.ai/code/artifact/kd1"; KLOG="$kd_repo/.work/t4/events.jsonl"; M=.work/t4/units
printf 't4\n' > "$kd_repo/.work/current"
printf -- '---\nsize: M\nphase: build\ntracker: %s\n---\n# goal\n' "$KURL" > "$kd_repo/.work/t4/task.md"
ktrk() { # hook event, extra payload fields (JSON object)
  local x=${2:-}; [ -n "$x" ] || x='{}'
  jq -cn --arg d "$kd_repo" --arg e "$1" --argjson x "$x" '{hook_event_name:$e, cwd:$d, session_id:"sess1234abcd"} + $x' | "$HOOKS/track.sh"
}
kev() { grep -c -- "$1" "$KLOG" 2>/dev/null; }
kmf() { printf 'apiVersion: keel/v1alpha1\nkind: Unit\nid: %s\ntask: t4\nattempt: 1\n' "$2" > "$kd_repo/$1"; }
kpre() { ktrk PreToolUse "$(jq -cn --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}')"; }
kpost() { # command, stdout
  ktrk PostToolUse "$(jq -cn --arg c "$1" --arg o "$2" '{tool_name:"Bash", tool_input:{command:$c}, tool_response:{stdout:$o, stderr:"", interrupted:false}}')"
}
kowner() {
  ktrk PostToolUse "$(jq -cn --arg u "$1" --arg at "at-$1-$RANDOM" --arg url "$KURL" \
    '{tool_name:"ArtifactData", tool_input:{action:"update", url:$url, collection:"tasks", doc_id:$u, data:{status:"building", assignee:{session:"sess1234"}, assignedAt:$at, leaseUntil:"2099-01-01T00:00:00Z", attempt:1}}, tool_response:"ok"}')"
}
ktrk SessionStart '{"source":"startup"}' >/dev/null
kmf $M/ku1.yaml ku1; kmf $M/ku2.yaml ku2

check "keeld: submit allowed while the gate is not armed" '' "$(kpre "$KC submit $M/ku1.yaml")"
kowner ku0 >/dev/null
check "keeld: armed, no owner: submit denied" 'no owner recorded' "$(kpre "$KC submit $M/ku1.yaml")"
check "keeld: the refusal is logged"     '1'             "$(kev '"type":"dispatch.refused","session":"sess1234","agent":"main","unit":"ku1"')"
kowner ku1 >/dev/null
check "keeld: owner recorded: submit allowed" ''         "$(kpre "$KC submit $M/ku1.yaml")"
check "keeld: allowed submit logs nothing yet" '0'       "$(kev '"type":"unit.dispatched"')"
check "keeld: id read with quotes and a comment" ''      "$(printf 'id: "ku1"  # the unit\n' > "$kd_repo/$M/q.yaml"; kpre "$KC submit $M/q.yaml")"
check "keeld: a path relative to the working directory" '' "$(jq -cn --arg d "$kd_repo/.work/t4" --arg c "$KC submit units/ku1.yaml" '{hook_event_name:"PreToolUse", cwd:$d, session_id:"sess1234abcd", tool_name:"Bash", tool_input:{command:$c}}' | "$HOOKS/track.sh")"

kpost "$KC submit $M/ku1.yaml" "admitted run-7 sha256:ab12 ku1" >/dev/null
check "keeld: admitted logs a dispatch via keeld" '1'    "$(kev '"type":"unit.dispatched","session":"sess1234","agent":"main","unit":"ku1","data":{"run":"run-7","via":"keeld"}')"
check "keeld: the same unit needs a new owner" '"deny"'  "$(kpre "$KC submit $M/ku1.yaml")"
kpost "$KC submit $M/ku2.yaml" "rejected CAP_EXCEEDS_POLICY: egress example.com" >/dev/null
kpost "$KC submit $M/ku2.yaml" "replayed run-7 Running ku1" >/dev/null
kpost "$KC submit $M/ku2.yaml" "" >/dev/null
ktrk PostToolUse "$(jq -cn --arg c "$KC submit $M/ku2.yaml" '{tool_name:"Bash", tool_input:{command:$c, run_in_background:true}, tool_response:{backgroundTaskId:"b1"}}')" >/dev/null
kpost "echo admitted run-9 sha256:ab12 ku2" "admitted run-9 sha256:ab12 ku2" >/dev/null
check "keeld: rejected, replayed, empty and echoed answers log nothing" '1' "$(kev '"via":"keeld"')"

kowner ku2 >/dev/null
check "keeld: a plain absolute manifest path" ''         "$(kpre "$KC submit $kd_repo/$M/ku2.yaml")"
check "keeld: a variable in the path"    'plain path'    "$(kpre "$KC submit \$MANIFEST")"
check "keeld: a variable denied"         '"deny"'        "$(kpre "$KC submit $M/\${U}.yaml")"
check "keeld: a substitution in the path" '"deny"'       "$(kpre "$KC submit \$(ls $M/*.yaml)")"
check "keeld: cd before submit"          'repo root'     "$(kpre "cd x && $KC submit $M/ku2.yaml")"
check "keeld: missing manifest"          '"deny"'        "$(kpre "$KC submit $M/none.yaml")"
check "keeld: manifest outside the repo" '"deny"'        "$(kpre "$KC submit ../x.yaml")"
check "keeld: manifest with no id line"  '"deny"'        "$(printf 'kind: Unit\n' > "$kd_repo/$M/noid.yaml"; kpre "$KC submit $M/noid.yaml")"
skip_if_nosym
if [ "$symok" = 1 ]; then ln -s ku2.yaml "$kd_repo/$M/link.yaml"; ln -s units "$kd_repo/.work/t4/ulink"; fi
check "keeld: symlinked manifest"        'plain path'    "$(kpre "$KC submit $M/link.yaml")"
check "keeld: manifest in a symlinked dir" '"deny"'      "$(kpre "$KC submit .work/t4/ulink/ku2.yaml")"
skip_end
check "keeld: other keelctl verbs are not gated" ''      "$(kpre "$KC status --task t4")"

st=$'ku1 a1 run-7 Checked check pass\nku2 a1 run-8 Running\nku3 a1 run-9 DiffRejected\nku4 a2 run-10 Killed\nku5 a1 run-11 Accepted commit abc123'
kpost "$KC status --task t4 --wait 100s" "$st" >/dev/null; kpost "$KC status --task t4 --wait 100s" "$st" >/dev/null
check "keeld: Checked logs one return"   '1'             "$(kev '"type":"unit.returned","session":"sess1234","agent":"main","unit":"ku1"')"
check "keeld: the same status again logs no second return" '1' "$(kev '"type":"unit.returned".*"unit":"ku1"')"
check "keeld: a Running unit has not returned" '0'       "$(kev '"type":"unit.returned".*"unit":"ku2"')"
check "keeld: DiffRejected, Killed and Accepted return" '3' "$(kev '"type":"unit.returned".*"unit":"ku[345]"')"
kpost "echo status" $'ku7 a1 run-13 Checked check pass' >/dev/null
check "keeld: status text from another command is ignored" '0' "$(kev '"unit":"ku7"')"
kpost "$KC status --task t4" "ku6 a1 run-12 Checked check fail rechecking" >/dev/null
check "keeld: a failed check is a return" '1'            "$(kev '"type":"unit.returned".*"unit":"ku6"')"

printf 'a\n' >> "$kd_repo/f"; git -C "$kd_repo" -c user.email=t@t -c user.name=t commit -qam "feat: a" -m "Keel-Unit: ku1"
ksha=$(git -C "$kd_repo" rev-parse HEAD)
kpost "$KC accept run-7" "rechecking run-7 ku1" >/dev/null
kpost "$KC accept run-7" "rejected: run run-7 is not Checked" >/dev/null
check "keeld: rechecking and a refused accept log nothing" '0' "$(kev '"type":"unit.committed"')"
kpost "$KC accept run-7" "accepted run-7 $ksha ku1" >/dev/null
check "keeld: accept logs the commit and run" '1'        "$(kev '"type":"unit.committed","session":"sess1234","agent":"main","unit":"ku1","data":{"commit":"'"$ksha"'","run":"run-7"}')"
kpost "git commit -qam a" "" >/dev/null
check "keeld: a git commit of the accepted SHA logs nothing more" '1' "$(kev '"type":"unit.committed"')"
check "keeld: nor a plain commit"        '0'             "$(kev '"type":"commit"')"
printf 'b\n' >> "$kd_repo/f"; git -C "$kd_repo" -c user.email=t@t -c user.name=t commit -qam "feat: b" -m "Keel-Unit: ku2"
kpost "git commit -qam b" "" >/dev/null
check "keeld: a different commit is still logged" '2'    "$(kev '"type":"unit.committed"')"

# track.sh and careful.sh read keelctl commands, not text: spacing, quotes, chains and wrappers
kmf $M/ku9.yaml ku9
check "keeld cmd: two spaces, no owner" '"deny"'         "$(kpre "$KC  submit $M/ku9.yaml")"
check "keeld cmd: quoted keelctl, no owner" '"deny"'     "$(kpre "\"$KC\" submit $M/ku9.yaml")"
check "keeld cmd: after && , no owner"  '"deny"'         "$(kpre "true && $KC submit $M/ku9.yaml")"
check "keeld cmd: after a newline, no owner" '"deny"'    "$(kpre "true"$'\n'"$KC submit $M/ku9.yaml")"
check "keeld cmd: under a wrapper, no owner" '"deny"'    "$(kpre "timeout 10 $KC submit $M/ku9.yaml")"
check "keeld cmd: in bash -c, no owner" '"deny"'         "$(kpre "bash -c '$KC submit $M/ku9.yaml'")"
check "keeld cmd: in a heredoc to bash, no owner" '"deny"' "$(kpre "bash <<EOF"$'\n'"$KC submit $M/ku9.yaml"$'\n'"EOF")"
kowner ku2 >/dev/null
check "keeld cmd: second of two submits has no owner" 'ku9' "$(kpre "$KC submit $M/ku2.yaml && $KC submit $M/ku9.yaml")"
check "keeld cmd: second of two submits, denied" '"deny"' "$(kpre "$KC submit $M/ku2.yaml && $KC submit $M/ku9.yaml")"
check "keeld cmd: one unreadable of two" 'plain path'    "$(kpre "$KC submit $M/ku2.yaml; $KC submit $M/none.yaml")"
check "keeld cmd: submit text in a heredoc to cat is not a command" '' "$(kpre "cat <<EOF"$'\n'"$KC submit $M/ku9.yaml"$'\n'"EOF")"
check "keeld cmd: submit text in an echo is not a command" '' "$(kpre "echo \"$KC submit $M/ku9.yaml\"")"
check "keeld cmd: status is not gated" ''                "$(kpre "$KC  status --task t4")"
kowner ku9 >/dev/null
check "keeld cmd: two spaces, owner"    ''               "$(kpre "$KC  submit $M/ku9.yaml")"
check "keeld cmd: quoted keelctl, owner" ''              "$(kpre "\"$KC\" submit $M/ku9.yaml")"
check "keeld cmd: after && , owner"     ''               "$(kpre "true && $KC submit $M/ku9.yaml")"
check "keeld cmd: under a wrapper, owner" ''             "$(kpre "timeout 10 $KC submit $M/ku9.yaml")"
check "keeld cmd: two submits, one owner each" ''        "$(kpre "$KC submit $M/ku9.yaml && $KC submit $M/ku2.yaml")"

kpost "$KC status --task t; echo \"m3-t01 a1 r Accepted\"" "m3-t01 a1 r Accepted" >/dev/null
check "keeld cmd: a forged line after a status command logs nothing" '0' "$(kev '"unit":"m3-t01"')"
kpost "echo \"admitted r h m3-t01\"" "admitted r h m3-t01" >/dev/null
check "keeld cmd: an echoed admitted logs nothing" '0'  "$(kev '"unit":"m3-t01"')"
kpost "timeout 10 $KC status --task t" "m3-t01 a1 r Checked check pass" >/dev/null
check "keeld cmd: a wrapped keelctl logs nothing" '0'    "$(kev '"unit":"m3-t01"')"
kpost "$KC status --task t | cat" "m3-t01 a1 r Checked check pass" >/dev/null
check "keeld cmd: a piped keelctl logs nothing" '0'      "$(kev '"unit":"m3-t01"')"
kpost "$KC submit $M/ku9.yaml" "m3-t01 a1 r Checked check pass" >/dev/null
check "keeld cmd: a status line from a submit logs nothing" '0' "$(kev '"unit":"m3-t01"')"
kpost "$KC status --task t" "admitted r h m3-t01" >/dev/null
check "keeld cmd: an admitted line from a status logs nothing" '0' "$(kev '"unit":"m3-t01"')"
kpost "$KC status --task t" "m3-t02 a1 r Checked check pass" >/dev/null
check "keeld cmd: a plain status with a Checked line logs one return" '1' "$(kev '"type":"unit.returned".*"unit":"m3-t02"')"
kpost "$KC  status --task t" "m3-t03 a1 r Checked check pass" >/dev/null
check "keeld cmd: two spaces before the verb still log" '1' "$(kev '"type":"unit.returned".*"unit":"m3-t03"')"
kpost "X=1 $KC status --task t" "m3-t08 a1 r Checked check pass" >/dev/null
check "keeld cmd: an assignment before keelctl logs nothing" '0' "$(kev '"unit":"m3-t08"')"
kpost "$KC status --task t" "m3-t08 a1 r Checked check pass" >/dev/null
check "keeld cmd: the same command without it logs a return" '1' "$(kev '"type":"unit.returned".*"unit":"m3-t08"')"
kpost "\"$KC\" status --task t" "m3-t04 a1 r Checked check pass" >/dev/null
check "keeld cmd: a quoted keelctl still logs" '1'       "$(kev '"type":"unit.returned".*"unit":"m3-t04"')"

kmf $M/ku10.yaml ku10
mkdir -p "$kd_repo/sub"
check "keeld p2: sub''mit, no owner"       '"deny"' "$(kpre "$KC sub''mit $M/ku10.yaml")"
check "keeld p2: kee\\lctl, no owner"      '"deny"' "$(kpre "/usr/local/bin/kee\\lctl submit $M/ku10.yaml")"
check "keeld p2: builtin cd sub"         'plain path' "$(kpre "builtin cd sub && $KC submit $M/ku9.yaml")"
check "keeld p2: env -C sub"             'plain path' "$(kpre "env -C sub $KC submit $M/ku9.yaml")"
check "keeld p2: sudo --chdir=sub"       'plain path' "$(kpre "sudo --chdir=sub $KC submit $M/ku9.yaml")"
check "keeld p2: popd"                   'plain path' "$(kpre "popd && $KC submit $M/ku9.yaml")"
check "keeld p3: $'sub''mit' verb"      '"deny"' "$(kpre "$KC \$'sub''mit' $M/ku9.yaml")"
check "keeld p3: $'sub''mit' reason"    'computed when the command runs' "$(kpre "$KC \$'sub''mit' $M/ku9.yaml")"
check "keeld p3: a variable verb"       '"deny"' "$(kpre "V=submit; $KC \"\$V\" x.yaml")"
check "keeld p4: a substitution verb"   '"deny"' "$(kpre "$KC \$(echo submit) $M/ku9.yaml")"
check "keeld p4: a substitution verb reason" 'computed when the command runs' "$(kpre "$KC \$(echo submit) $M/ku9.yaml")"
check "keeld p4: a variable verb, no submit text" '"deny"' "$(kpre "$KC \"\$V\" x.yaml")"
check "keeld p4: a brace verb"          '"deny"' "$(kpre "$KC \${V} x.yaml")"
check "keeld p4: no verb at all"        '"deny"' "$(kpre "$KC")"
check "keeld p4: env -iC sub"           'plain path' "$(kpre "env -iC sub $KC submit $M/ku9.yaml")"
check "keeld p4: env --ch=sub"          'plain path' "$(kpre "env --ch=sub $KC submit $M/ku9.yaml")"
check "keeld p4: env --chd sub"         'plain path' "$(kpre "env --chd sub $KC submit $M/ku9.yaml")"
check "keeld p4: status is allowed"     ''       "$(kpre "$KC status --task t")"
check "keeld p4: the keelctl path as an argument" '' "$(kpre "ls $KC")"
check "keeld p4: sudo -uD keelctl status" ''     "$(kpre "sudo -uD $KC status --task t")"
check "keeld p4: sudo -uD is not a directory change" '' "$(kpre "sudo -uD $KC submit $M/ku9.yaml")"
check "keeld p4: sudo -u D is not a directory change" '' "$(kpre "sudo -u D $KC submit $M/ku9.yaml")"
check "keeld p4: sudo -uC is not a directory change" '' "$(kpre "sudo -uC $KC submit $M/ku9.yaml")"
check "keeld p4: sudo -D sub is a directory change" 'plain path' "$(kpre "sudo -D sub $KC submit $M/ku9.yaml")"
check "keeld p2: the plain owned submit" ''       "$(kpre "$KC submit $M/ku9.yaml")"
check "keeld cmd: a relative keelctl submit, no owner" 'submit with /usr/local/bin/keelctl exactly' "$(kpre "./keelctl submit $M/ku10.yaml")"
check "keeld cmd: a wrapped bare keelctl submit, no owner" 'submit with /usr/local/bin/keelctl exactly' "$(kpre "timeout 5 keelctl submit $M/ku10.yaml")"
check "keeld cmd: a bare keelctl submit is a deny" '"deny"' "$(kpre "keelctl submit $M/ku10.yaml")"
check "keeld cmd: an opaque shell with a submit, no owner" 'plain path' "$(kpre "echo '$KC submit $M/ku10.yaml' | bash")"
check "keeld cmd: an opaque shell with a submit is a deny" '"deny"' "$(kpre "echo '$KC submit $M/ku10.yaml' | bash")"
check "keeld cmd: an opaque shell without a submit" ''  "$(kpre "echo hi | bash")"
check "keeld cmd: a script file with a submit text" ''  "$(kpre "bash run.sh '$KC status'")"
kpost "$KC status --task t 2>&1" "m3-t05 a1 r Checked check pass" >/dev/null
check "keeld cmd: status 2>&1 logs one return" '1'      "$(kev '"type":"unit.returned".*"unit":"m3-t05"')"
kpost "$KC status --task t &>/tmp/x" "m3-t07 a1 r Checked check pass" >/dev/null
check "keeld cmd: status &>file logs nothing" '0'       "$(kev '"unit":"m3-t07"')"
kpost "$KC accept r 2>&1" "accepted r abc1234 m3-t06" >/dev/null
check "keeld cmd: accept 2>&1 logs the commit" '1'      "$(kev '"type":"unit.committed".*"unit":"m3-t06"')"

# track.sh on a keeld project: a dispatch whose submit answer was not readable is recovered from keeld's later lone answers
kseq() { jq -r --arg u "$1" 'select(.unit == $u) | .type' "$KLOG" | paste -sd, -; }
kopen() { ktrk SessionStart '{"source":"resume"}' | jq -r '.hookSpecificOutput.additionalContext' | grep -c -- "^- $1:"; }
KD='"type":"unit.dispatched","session":"sess1234","agent":"main"'

kpost "cd x && $KC submit $M/tu1.yaml" "admitted run-A h tu1" >/dev/null
check "keeld recover: a chained submit logs no dispatch" '' "$(kseq tu1)"
kpost "$KC status --task t4" "tu1 a1 run-A Running" >/dev/null
check "keeld recover: a lone status recovers the dispatch, with its source" '1' "$(kev "$KD"',"unit":"tu1","data":{"run":"run-A","via":"keeld","from":"status"}')"
check "keeld recover: a Running line logs no return" 'unit.dispatched' "$(kseq tu1)"
kpost "$KC status --task t4" "tu1 a1 run-A Running" >/dev/null
check "keeld recover: the same status again logs no second dispatch" 'unit.dispatched' "$(kseq tu1)"
kpost "$KC status --task t4" "tu1 a1 run-A Checked check pass" >/dev/null
check "keeld recover: the dispatch comes before the return" 'unit.dispatched,unit.returned' "$(kseq tu1)"
kpost "$KC status --task t4" "tu1 a2 run-D Running" >/dev/null
check "keeld recover: the next attempt recovers its own run" 'unit.dispatched,unit.returned,unit.dispatched' "$(kseq tu1)"
check "keeld recover: it carries the new run" '1'       "$(kev "$KD"',"unit":"tu1","data":{"run":"run-D","via":"keeld","from":"status"}')"
check "keeld recover: an uncommitted recovered unit is open" '1' "$(kopen tu1)"

kpost "sed s/a/b/ $M/x.yaml > $M/tu2.yaml && cat $M/tu2.yaml && $KC submit $M/tu2.yaml" "admitted run-B h tu2" >/dev/null
check "keeld recover: the sed, cat, submit chain logs no dispatch" '' "$(kseq tu2)"
kpost "$KC accept run-B" "accepted run-B a1b2c3d4 tu2" >/dev/null
check "keeld recover: a lone accept recovers the dispatch, then logs the commit" 'unit.dispatched,unit.committed' "$(kseq tu2)"
check "keeld recover: the accept recovery names its source" '1' "$(kev "$KD"',"unit":"tu2","data":{"run":"run-B","via":"keeld","from":"accept"}')"
kpost "$KC status --task t4" "tu2 a1 run-B Accepted check pass commit a1b2c3d4" >/dev/null
check "keeld recover: a later Accepted line logs no return after the commit" 'unit.dispatched,unit.committed' "$(kseq tu2)"

kpost "cd x && $KC submit $M/tu3.yaml" "admitted run-E h tu3" >/dev/null
kpost "cd x && $KC accept run-E" "accepted run-E a2b3c4d5 tu3" >/dev/null
check "keeld recover: a chained submit and accept log nothing" '' "$(kseq tu3)"
kpost "$KC status --task t4" "tu3 a1 run-E Accepted check pass commit a2b3c4d5" >/dev/null
check "keeld recover: an Accepted line logs dispatch, return, commit in order" 'unit.dispatched,unit.returned,unit.committed' "$(kseq tu3)"
check "keeld recover: its commit and run are logged" '1' "$(kev '"unit":"tu3","data":{"commit":"a2b3c4d5","run":"run-E"}')"
check "keeld recover: its dispatch names the status" '1' "$(kev "$KD"',"unit":"tu3","data":{"run":"run-E","via":"keeld","from":"status"}')"
check "keeld recover: the committed unit is not open" '0' "$(kopen tu3)"
kpost "$KC status --task t4" "tu3 a1 run-E Accepted check pass commit a2b3c4d5" >/dev/null
check "keeld recover: the same Accepted line again logs nothing" 'unit.dispatched,unit.returned,unit.committed' "$(kseq tu3)"

jq -cn '{at:"2026-01-01T00:00:00Z",type:"unit.returned",session:"s",agent:"main",unit:"tu4"}' >> "$KLOG"
jq -cn '{at:"2026-01-01T00:00:01Z",type:"unit.committed",session:"s",agent:"main",unit:"tu4",data:{commit:"a3b4c5d6",run:"run-F"}}' >> "$KLOG"
kpost "$KC status --task t4" "tu4 a1 run-F Accepted check pass commit a3b4c5d6" >/dev/null
check "keeld recover: an Accepted line whose commit is logged logs nothing" 'unit.returned,unit.committed' "$(kseq tu4)"
check "keeld recover: that committed unit is not open" '0' "$(kopen tu4)"

kpost "$KC submit $M/tu5.yaml" "admitted run-C h tu5" >/dev/null
kpost "$KC status --task t4" "tu5 a1 run-C Running" >/dev/null
kpost "$KC status --task t4" "tu5 a1 run-C Checked check pass" >/dev/null
check "keeld recover: a logged admitted is never logged twice" 'unit.dispatched,unit.returned' "$(kseq tu5)"
check "keeld recover: and keeps no from" '1'            "$(kev "$KD"',"unit":"tu5","data":{"run":"run-C","via":"keeld"}')"

kpost "$KC status --task t4; echo x" "tf1 a1 run-F1 Checked check pass" >/dev/null
kpost "$KC status --task t4 | cat" "tf1 a1 run-F1 Checked check pass" >/dev/null
kpost "echo accepted run-F1 a4b5c6d7 tf1" "accepted run-F1 a4b5c6d7 tf1" >/dev/null
kpost "$KC accept run-F1; echo x" "accepted run-F1 a4b5c6d7 tf1" >/dev/null
kpost "$KC status --task t4" "tf1 a1 run;x Checked check pass" >/dev/null
kpost "$KC status --task t4" "tf1 a1 run/x Running" >/dev/null
check "keeld recover: forged and malformed lines log nothing" '' "$(kseq tf1)"

for s in Admitted:0 Running:0 Returned:0 Superseded:0 DiffRejected:1 Checked:1 Killed:1; do
  kpost "$KC status --task t4" "tst-${s%:*} a1 run-s-${s%:*} ${s%:*}" >/dev/null
  case ${s#*:} in 0) want=unit.dispatched ;; *) want=unit.dispatched,unit.returned ;; esac
  check "keeld recover: a ${s%:*} line" "$want" "$(kseq "tst-${s%:*}")"
done
kpost "$KC status --task t4" "tst-nc a1 run-nc Accepted check pass commit abc12" >/dev/null
check "keeld recover: an Accepted line with a short commit only returns" 'unit.returned' "$(kseq tst-nc)"
kpost "$KC status --task t4" "tst-nc2 a1 run-nc2 Accepted" >/dev/null
check "keeld recover: an Accepted line with no commit only returns" 'unit.returned' "$(kseq tst-nc2)"

kmf $M/tg1.yaml tg1; kowner tg1 >/dev/null
check "keeld recover: before the recovery the owner allows a submit" '' "$(kpre "$KC submit $M/tg1.yaml")"
kpost "cd x && $KC submit $M/tg1.yaml" "admitted run-G h tg1" >/dev/null
kpost "$KC status --task t4" "tg1 a1 run-G Running" >/dev/null
check "keeld recover: a recovered dispatch arms the owner gate" '"deny"' "$(kpre "$KC submit $M/tg1.yaml")"


# track.sh: the shared splitter is required when a gate is armed
cp -R "$HOOKS" "$tmp/hk-nolib-track"; rm -rf "$tmp/hk-nolib-track/lib"
check "keeld cmd: lib/segments.sh missing denies an armed submit" 'segments.sh' "$(jq -cn --arg d "$kd_repo" --arg c "$KC submit $M/ku9.yaml" '{hook_event_name:"PreToolUse", cwd:$d, session_id:"sess1234abcd", tool_name:"Bash", tool_input:{command:$c}}' | "$tmp/hk-nolib-track/track.sh")"
check "keeld cmd: lib/segments.sh missing leaves other commands alone" '' "$(jq -cn --arg d "$kd_repo" '{hook_event_name:"PreToolUse", cwd:$d, session_id:"sess1234abcd", tool_name:"Bash", tool_input:{command:"ls"}}' | "$tmp/hk-nolib-track/track.sh")"

# careful.sh: the shared splitter is required
cp -R "$HOOKS" "$tmp/hk-nolib"; rm -rf "$tmp/hk-nolib/lib"
check "careful: lib/segments.sh missing denies" 'segments.sh' "$(bash_payload 'ls' | "$tmp/hk-nolib/careful.sh")"
check "careful: lib/segments.sh missing is a deny" '"deny"' "$(bash_payload 'ls' | "$tmp/hk-nolib/careful.sh")"

# clock-guard.sh: a tracker or decision-log write holding a time more than 2 minutes ahead of the clock is denied.
# Test times come from the real clock, so the suite runs the same on macOS and Linux.
cgt() { jq -rn "now | floor + ($1) | todate"; }
cg_t0=$(cgt 0); cg_past=$(cgt -3600); cg_120=$(cgt 120); cg_180=$(cgt 180); cg_600=$(cgt 600)
cg_far=$(cgt 2592000)
cg_nosec=${cg_600%:??Z}Z; cg_frac=${cg_600%Z}.250Z
cg_id=RbmuY8hbXmRMQDgjo1EWEd; cg_url="https://claude.ai/public/artifacts/$cg_id"
cg_uuid=c7364a4a-f45f-48e3-b00a-b6222b3828f2
# each repo is its own git repo: $tmp is one, and the hook reads the repo at the payload's cwd
cg_repo="$tmp/cg-repo"; mkdir -p "$cg_repo/.work/a" "$cg_repo/.work/b"; git -C "$cg_repo" init -q
printf -- '---\nsize: S\ntracker: none (S task)\n---\n' > "$cg_repo/.work/a/task.md"
printf -- '---\nsize: M\ntracker: "%s?v=1"\n---\n' "$cg_url/" > "$cg_repo/.work/b/task.md"
cg_log="$cg_repo/.work/b/decisions.tsv"
cg_run() { "$HOOKS/clock-guard.sh"; }

cgpay() { # kind, time: a payload of that kind holding the time in a closedAt field or a decision-log row
  case $1 in
    art)   jq -cn --arg c "$cg_repo" --arg u "$cg_url" --arg t "$2" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"update",collection:"tasks",doc_id:"m1-t01",data:{closedAt:$t}}}' ;;
    batch) jq -cn --arg c "$cg_repo" --arg u "$cg_url" --arg t "$2" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"batch",writes:[{action:"update",collection:"tasks",doc_id:"m1-t00",data:{status:"done"}},{action:"update",collection:"tasks",doc_id:"m1-t01",data:{closedAt:$t}}]}}' ;;
    fileabs) jq -cn --arg t "$2" '{closedAt:$t}' > "$cg_repo/d-abs.json"
           jq -cn --arg c "$cg_repo" --arg u "$cg_url" --arg f "$cg_repo/d-abs.json" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"update",collection:"tasks",doc_id:"m1-t01",file_path:$f}}' ;;
    filerel) jq -cn --arg t "$2" '{closedAt:$t}' > "$cg_repo/d-rel.json"
           jq -cn --arg c "$cg_repo" --arg u "$cg_url" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"update",collection:"tasks",doc_id:"m1-t01",file_path:"d-rel.json"}}' ;;
    dbuuid) jq -cn --arg c "$cg_repo" --arg s "$cg_uuid" --arg t "$2" '{tool_name:"mcp__claude-artifacts__db_write",cwd:$c,tool_input:{slug:$s,ops:[{op:"set",path:"tasks/m1-t01",data:{closedAt:$t}}]}}' ;;
    dburl)  jq -cn --arg c "$cg_repo" --arg s "$cg_url" --arg t "$2" '{tool_name:"mcp__claude-artifacts__db_write",cwd:$c,tool_input:{slug:$s,ops:[{op:"set",path:"tasks/m1-t01",data:{closedAt:$t}}]}}' ;;
    write)  jq -cn --arg c "$cg_repo" --arg f "$cg_log" --arg t "$2" '{tool_name:"Write",cwd:$c,tool_input:{file_path:$f,content:($t+"\tdecided\twhy\trevert\n")}}' ;;
    edit)   jq -cn --arg c "$cg_repo" --arg t "$2" '{tool_name:"Edit",cwd:$c,tool_input:{file_path:".work/b/decisions.tsv",old_string:"x",new_string:($t+"\tdecided")}}' ;;
    multi)  jq -cn --arg c "$cg_repo" --arg f "$cg_log" --arg t "$2" '{tool_name:"MultiEdit",cwd:$c,tool_input:{file_path:$f,edits:[{old_string:"x",new_string:"y"},{old_string:"p",new_string:($t+"\tdecided")}]}}' ;;
    printf) jq -cn --arg c "$cg_repo" --arg t "$2" --arg q "'" '{tool_name:"Bash",cwd:$c,tool_input:{command:("printf " + $q + "%s\\t%s\\n" + $q + " " + $q + $t + $q + " decided >> .work/b/decisions.tsv")}}' ;;
    heredoc) jq -cn --arg c "$cg_repo" --arg t "$2" '{tool_name:"Bash",cwd:$c,tool_input:{command:("cat >> .work/b/decisions.tsv <<EOF\n" + $t + "\tdecided\twhy\trevert\nEOF")}}' ;;
  esac
}
cg_kinds="art batch fileabs filerel dbuuid dburl write edit multi printf heredoc"

for k in $cg_kinds; do
  check "clock-guard: $k +10 min is denied and says how to get the time" '"deny".*date -u +%FT%TZ' "$(cgpay $k "$cg_600" | cg_run)"
  check "clock-guard: $k now passes"  '' "$(cgpay $k "$cg_t0" | cg_run)"
  check "clock-guard: $k past passes" '' "$(cgpay $k "$cg_past" | cg_run)"
done
check "clock-guard: the reason names the time"            "$cg_600" "$(cgpay art "$cg_600" | cg_run)"
check "clock-guard: the reason names the key"             'closedAt' "$(cgpay art "$cg_600" | cg_run)"
check "clock-guard: the reason says where a future time goes" 'planned' "$(cgpay art "$cg_600" | cg_run)"
check "clock-guard: a decision-log reason names the log"  'decision log' "$(cgpay write "$cg_600" | cg_run)"

# The boundary is 2 minutes, on a tracker and on a decision log
for k in art write; do
  check "clock-guard: $k +120 s passes"  '' "$(cgpay $k "$cg_120" | cg_run)"
  check "clock-guard: $k +180 s is denied" '"deny"' "$(cgpay $k "$cg_180" | cg_run)"
  check "clock-guard: $k +10 min without seconds is denied" '"deny"' "$(cgpay $k "$cg_nosec" | cg_run)"
  check "clock-guard: $k +10 min with a fraction is denied"  '"deny"' "$(cgpay $k "$cg_frac" | cg_run)"
done

# Keys that are future by design; every other key is checked, at any depth
cgdata() { jq -cn --arg c "$cg_repo" --arg u "$cg_url" --argjson d "$1" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"update",collection:"tasks",doc_id:"m1-t01",data:$d}}'; }
for key in leaseUntil plannedEnd plannedAt expectedAt milestoneEta; do
  check "clock-guard: $key may be far in the future" '' "$(cgdata "$(jq -cn --arg k "$key" --arg t "$cg_far" '{($k):$t}')" | cg_run)"
done
check "clock-guard: a nested leaseUntil may be far in the future" '' "$(cgdata "$(jq -cn --arg t "$cg_far" '{assignee:{leaseUntil:$t}}')" | cg_run)"
check "clock-guard: updatedAt far ahead is denied" '"deny"' "$(cgdata "$(jq -cn --arg t "$cg_far" '{updatedAt:$t}')" | cg_run)"
check "clock-guard: closedAt inside an array is denied" '"deny"' "$(cgdata "$(jq -cn --arg t "$cg_far" '{entries:[{closedAt:$t}]}')" | cg_run)"
check "clock-guard: key match is case-sensitive (Leaseuntil is checked)" '"deny"' "$(cgdata "$(jq -cn --arg t "$cg_far" '{Leaseuntil:$t}')" | cg_run)"
check "clock-guard: a batch with an exempt time and a bad closedAt is denied" '"deny"' "$(jq -cn --arg c "$cg_repo" --arg u "$cg_url" --arg t "$cg_far" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"batch",writes:[{data:{leaseUntil:$t}},{data:{closedAt:$t}}]}}' | cg_run)"
check "clock-guard: ...and the reason names closedAt" 'closedAt' "$(jq -cn --arg c "$cg_repo" --arg u "$cg_url" --arg t "$cg_far" '{tool_name:"ArtifactData",cwd:$c,tool_input:{url:$u,action:"batch",writes:[{data:{leaseUntil:$t}},{data:{closedAt:$t}}]}}' | cg_run)"
check "clock-guard: a future time inside a sentence passes" '' "$(cgdata "$(jq -cn --arg t "$cg_far" '{headline:("Expect it by "+$t+" or so")}')" | cg_run)"
check "clock-guard: a delete op without data passes" '' "$(jq -cn --arg c "$cg_repo" --arg s "$cg_uuid" '{tool_name:"mcp__claude-artifacts__db_write",cwd:$c,tool_input:{slug:$s,ops:[{op:"delete",path:"tasks/m1-t01"}]}}' | cg_run)"

# Which trackers: .work/current is not needed, and the second task's tracker counts (task a is "none")
check "clock-guard: no .work/current is needed" '"deny"' "$([ ! -e "$cg_repo/.work/current" ] && cgpay art "$cg_600" | cg_run)"

# Untouched
check "clock-guard: ArtifactData to another artifact passes" '' "$(cgpay art "$cg_600" | jq -c '.tool_input.url="https://claude.ai/public/artifacts/OtherArtifact999"' | cg_run)"
check "clock-guard: db_write by URL to another artifact passes" '' "$(cgpay dburl "$cg_600" | jq -c '.tool_input.slug="https://claude.ai/public/artifacts/OtherArtifact999"' | cg_run)"
check "clock-guard: db_write by UUID outside the keel collections passes" '' "$(cgpay dbuuid "$cg_600" | jq -c '.tool_input.ops[0].path="notes/n1"' | cg_run)"
check "clock-guard: db_write by UUID with one path outside the collections passes" '' "$(cgpay dbuuid "$cg_600" | jq -c '.tool_input.ops += [{op:"set",path:"notes/n1",data:{a:1}}]' | cg_run)"
check "clock-guard: ArtifactData with no url passes" '' "$(cgpay art "$cg_600" | jq -c '.tool_input.url=""' | cg_run)"
check "clock-guard: db_write with no slug passes" '' "$(cgpay dbuuid "$cg_600" | jq -c 'del(.tool_input.slug)' | cg_run)"
cg_r2="$tmp/cg-repo2"; mkdir -p "$cg_r2/.work/a"; git -C "$cg_r2" init -q; printf -- 'tracker: none (S task)\n' > "$cg_r2/.work/a/task.md"
check "clock-guard: a repo whose only task has no tracker passes (ArtifactData)" '' "$(cgpay art "$cg_600" | jq -c --arg c "$cg_r2" '.cwd=$c' | cg_run)"
check "clock-guard: a repo whose only task has no tracker passes (db_write by UUID)" '' "$(cgpay dbuuid "$cg_600" | jq -c --arg c "$cg_r2" '.cwd=$c' | cg_run)"
cg_r3="$tmp/cg-repo3"; mkdir -p "$cg_r3"; git -C "$cg_r3" init -q
check "clock-guard: a repo with no .work passes" '' "$(cgpay art "$cg_600" | jq -c --arg c "$cg_r3" '.cwd=$c' | cg_run)"
skip_if_nosym
cg_r4="$tmp/cg-repo4"; mkdir -p "$cg_r4/.work/a"; git -C "$cg_r4" init -q; cp "$cg_repo/.work/b/task.md" "$tmp/cg-real-task.md"; ln -s "$tmp/cg-real-task.md" "$cg_r4/.work/a/task.md"
check "clock-guard: a symlinked task.md is not read" '' "$(cgpay art "$cg_600" | jq -c --arg c "$cg_r4" '.cwd=$c' | cg_run)"
cgpay filerel "$cg_600" >/dev/null; ln -s "$cg_repo/d-rel.json" "$cg_repo/d-link.json"
check "clock-guard: a symlinked file_path is not read" '' "$(cgpay filerel "$cg_600" | jq -c '.tool_input.file_path="d-link.json"' | cg_run)"
skip_end
check "clock-guard: Write to task.md passes" '' "$(jq -cn --arg c "$cg_repo" --arg t "$cg_600" '{tool_name:"Write",cwd:$c,tool_input:{file_path:".work/b/task.md",content:("closedAt "+$t)}}' | cg_run)"
check "clock-guard: Write to notes.md passes" '' "$(jq -cn --arg c "$cg_repo" --arg t "$cg_600" '{tool_name:"Write",cwd:$c,tool_input:{file_path:".work/b/notes.md",content:("decisions.tsv "+$t)}}' | cg_run)"
check "clock-guard: a Bash command without decisions.tsv passes" '' "$(jq -cn --arg c "$cg_repo" --arg t "$cg_600" '{tool_name:"Bash",cwd:$c,tool_input:{command:("echo "+$t)}}' | cg_run)"
check "clock-guard: a computed time in an append passes" '' "$(jq -cn --arg c "$cg_repo" '{tool_name:"Bash",cwd:$c,tool_input:{command:"printf x\\n \"$(date -u +%FT%TZ)\" >> .work/b/decisions.tsv"}}' | cg_run)"
check "clock-guard: KEEL_CLOCK_GUARD=off passes" '' "$(cgpay art "$cg_600" | KEEL_CLOCK_GUARD=off cg_run)"
check "clock-guard: a payload that is not JSON passes" '' "$(printf 'ArtifactData decisions.tsv {not json' | cg_run)"
check "clock-guard: month 13 is not a date and passes" '' "$(cgpay art "2099-13-01T00:00:00Z" | cg_run)"
check "clock-guard: hour 25 is not a date and passes" '' "$(cgpay art "2099-01-01T25:00:00Z" | cg_run)"
cg_mode=$(git -C "$HOOKS" ls-files -s -- clock-guard.sh 2>/dev/null | cut -c1-6)
[ -n "$cg_mode" ] || cg_mode=$([ -x "$HOOKS/clock-guard.sh" ] && echo 100755)   # not committed yet: executable on disk
check "clock-guard: the script is executable" '100755' "$cg_mode"

# track.sh reads tracker writes made with the claude-artifacts MCP db_write, by the url in its answer
db_repo="$tmp/db"; mkdir -p "$db_repo/.work/t5"; git -C "$db_repo" init -q
printf 'x\n' > "$db_repo/f"; git -C "$db_repo" add . && git -C "$db_repo" -c user.email=t@t -c user.name=t commit -qm init
DURL="https://claude.ai/artifact/trkdb1"; DLOG="$db_repo/.work/t5/events.jsonl"
printf 't5\n' > "$db_repo/.work/current"
printf -- '---\nsize: M\nphase: build\ntracker: %s\n---\n# goal\n' "$DURL" > "$db_repo/.work/t5/task.md"
dtrk() { # hook event, extra payload fields (JSON object)
  local x=${2:-}; [ -n "$x" ] || x='{}'
  jq -cn --arg d "$db_repo" --arg e "$1" --argjson x "$x" '{hook_event_name:$e, cwd:$d, session_id:"sess1234abcd"} + $x' | "$HOOKS/track.sh"
}
dev() { grep -c -- "$1" "$DLOG" 2>/dev/null; }
ddispatch() { dtrk PreToolUse "$(jq -cn --arg u "$1" '{tool_name:"Agent", tool_input:{prompt:"Build it.\nkeel-unit: \($u)\n", model:"sonnet", description:"build"}}')"; }
dans() { jq -cn --arg u "${1:-$DURL}" '{results:[{version:3}], slug:"0b7c3d1e-aaaa-4bbb-8ccc-123456789abc", url:$u}'; }   # the real success answer
dtext() { dans "$@" | jq -c 'tojson'; }   # the answer as the string a transcript shows
dwrite() { # ops (JSON array), answer (a JSON value: the string, an array of blocks, or an object), [tool name], [slug]
  dtrk PostToolUse "$(jq -cn --argjson o "$1" --argjson r "$2" --arg t "${3:-mcp__claude-artifacts__db_write}" --arg s "${4:-trkdb1}" \
    '{tool_name:$t, tool_input:{slug:$s, ops:$o}, tool_response:$r}')"
}
downer() { # unit, assignedAt, [op]
  jq -cn --arg u "$1" --arg at "$2" --arg op "${3:-update}" '{op:$op, path:"tasks/\($u)", ifVersion:3, data:{status:"building", assignee:{session:"sess1234", agent:"builder", model:"Sonnet 5.5"}, assignedAt:$at, leaseUntil:"2099-01-01T00:00:00Z", assignedBy:"main"}}'
}
dtrk SessionStart '{"source":"startup"}' >/dev/null
check "db_write: not armed before a write" ''             "$(ddispatch u9)"
dwrite "[$(downer u8 a8)]" "$(dtext https://claude.ai/artifact/other)" >/dev/null
check "db_write: another artifact's url logs nothing" '0' "$(dev '"type":"tracker.write"')"
dwrite "[$(downer u8 a8)]" "$(dans | jq -c 'del(.url) | tojson')" >/dev/null
check "db_write: an answer with no url logs nothing" '0'  "$(dev '"type":"tracker.write"')"
dwrite "[$(downer u8 a8)]" '"Error: {\"error\":{\"code\":\"version_mismatch\",\"message\":\"nothing was written\"}}"' >/dev/null
check "db_write: an answer that is not JSON logs nothing" '0' "$(dev '"type":"tracker.write"')"
dwrite "[$(downer u8 a8)]" "$(jq -cn --arg u "$DURL" '{results:[{url:$u}], note:{url:$u}} | tojson')" >/dev/null
check "db_write: a url only nested logs nothing" '0'      "$(dev '"type":"tracker.write"')"
dwrite "[$(downer u8 a8)]" 'null' >/dev/null; dwrite "[$(downer u8 a8)]" "$(jq -cn --arg u "$DURL" '{url:[$u]}')" >/dev/null
check "db_write: no answer, or a url that is not a string, logs nothing" '0' "$(dev '"type":"tracker.write"')"
check "db_write: still not armed"        ''               "$(ddispatch u9)"
check "db_write: nothing assigned from the cases above" '0' "$(dev '"type":"unit.assigned"')"

dwrite "[$(downer u1 a1)]" "$(dtext)" >/dev/null
check "db_write: a counted write logs tracker.write" '1'  "$(dev '"type":"tracker.write","session":"sess1234","agent":"main","data":{"docs":\["tasks/u1"\]}')"
check "db_write: its owner logs unit.assigned" '1'        "$(dev '"type":"unit.assigned","session":"sess1234","agent":"main","unit":"u1","data":{"assignedAt":"a1","leaseUntil":"2099-01-01T00:00:00Z","by":"main"}')"
check "db_write: armed, an owned unit passes" ''          "$(ddispatch u1)"
check "db_write: armed, an unowned unit is refused" '"deny"' "$(ddispatch u2)"
check "db_write: the refusal names db_write" 'a db_write op' "$(ddispatch u2)"
dwrite "[$(downer u3 a3)]" "$(dtext)" "mcp__claude-artifacts__db_write" "0b7c3d1e-aaaa-4bbb-8ccc-123456789abc" >/dev/null
check "db_write: a UUID slug counts"     ''               "$(ddispatch u3)"
dwrite "[$(downer u4 a4)]" "$(dans | jq -c '[{type:"text", text:tojson}]')" >/dev/null
check "db_write: an answer of text blocks counts" ''      "$(ddispatch u4)"
dwrite "[$(downer u5 a5)]" "$(dans)" >/dev/null
check "db_write: an answer that is an object counts" ''   "$(ddispatch u5)"
dwrite "[$(downer u6 a6 set), $(downer u7 a7 merge), {\"op\":\"set\", \"path\":\"status/current\", \"data\":{\"headline\":\"x\"}}]" "$(dtext)" >/dev/null
check "db_write: a multi-op call: both owners count" ''   "$(ddispatch u6; ddispatch u7)"
check "db_write: a multi-op call lists every doc" '1'     "$(dev '"data":{"docs":\["tasks/u6","tasks/u7","status/current"\]}')"
dwrite "[$(downer u10 a10 merge)]" "$(dtext)" >/dev/null
check "db_write: a merge owner counts"   ''               "$(ddispatch u10)"
dwrite '[{"op":"delete","path":"tasks/u11"}]' "$(dtext)" >/dev/null
check "db_write: a delete is listed, with no owner" '1'   "$(dev '"data":{"docs":\["tasks/u11"\]}')"
check "db_write: a delete assigns nobody" '0'             "$(dev '"unit":"u11"')"
dwrite "[$(downer u10 a10 merge)]" "$(dtext)" >/dev/null
check "db_write: a resent assignedAt is not a new owner" '"deny"' "$(ddispatch u10)"
dwrite "[$(downer u12 a12)]" "$(dtext)" "mcp__plugin_x_claude-artifacts__db_write" >/dev/null
check "db_write: a server-prefixed tool name counts" ''   "$(ddispatch u12)"

check "db_write: stop blocked after a board change" 'board change' "$(dtrk Stop '{"stop_hook_active":false}')"
check "db_write: the stop reason names the batch" 'one tracker batch' "$(dtrk Stop '{"stop_hook_active":false}')"
dwrite '[{"op":"update","path":"status/current","data":{"headline":"y"}}]' "$(dtext)" >/dev/null
check "db_write: a db_write sync clears the stop" ''      "$(dtrk Stop '{"stop_hook_active":false}')"

kmf $M/kdb1.yaml kdb1
check "db_write keeld: no owner, submit denied" 'no owner recorded' "$(kpre "$KC submit $M/kdb1.yaml")"
ktrk PostToolUse "$(jq -cn --argjson o "[$(downer kdb1 akdb1)]" --argjson r "$(dtext "$KURL")" \
  '{tool_name:"mcp__claude-artifacts__db_write", tool_input:{slug:"kd1", ops:$o}, tool_response:$r}')" >/dev/null
check "db_write keeld: an owner written by db_write lets submit through" '' "$(kpre "$KC submit $M/kdb1.yaml")"

# secrets-guard.sh and secrets-paste.sh have their own suite, which tests/secrets.test.sh also runs on
# Windows. Its results count here.
"$BASH" "$(dirname "$0")/secrets-hooks.test.sh" | tee "$tmp/secrets-hooks.out"
sh_sum=$(tail -n 1 "$tmp/secrets-hooks.out")
case "$sh_sum" in
  *" passed, "*" failed, "*" skipped")
    set -- $sh_sum; pass=$((pass+$1)); fail=$((fail+$3)); skipped=$((skipped+$5)) ;;
  *) fail=$((fail+1)); echo "FAIL secrets-hooks.test.sh did not finish" ;;
esac

printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skipped"
[ "$fail" -eq 0 ]
