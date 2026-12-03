#!/usr/bin/env bash
# Tests for the secrets hooks: hooks/secrets-guard.sh and hooks/secrets-paste.sh.
# Usage: tests/secrets-hooks.test.sh
# tests/hooks.test.sh runs it with the other hooks' checks, and tests/secrets.test.sh runs it on Windows
# (Git Bash), where the workflow runs only the secrets suite. Checks that are truly POSIX-only are
# skipped visibly there, never dropped.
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

command -v jq >/dev/null 2>&1 || { echo "skip all secrets hook checks (jq is not installed: the hooks need it, and do nothing without it)"; printf '\n0 passed, 0 failed, 1 skipped\n'; exit 0; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/keel-hooks.XXXXXX") && [ -d "$tmp" ] || { echo "cannot create a temp dir; set TMPDIR to a writable path" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT

# Can this machine make real symlinks? (Windows needs Developer Mode or admin.)
symok=1
ln -s "$HOOKS" "$tmp/.symprobe" 2>/dev/null; [ -L "$tmp/.symprobe" ] || symok=0
skip_if_nosym() { [ "$symok" = 1 ] || skip_begin "symlinks unavailable here"; return 0; }
# Claude Code on Windows sends cwd and paths in Windows form (C:\...): send the same there.
wpath() { if [ "$win" = 1 ]; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
# Timing limits guard against quadratic blow-ups, not machine speed: they scale on CI runners and on
# Git Bash, where every process start is slow.
tscale=1; [ -n "${CI:-}" ] && tscale=5; [ "$win" = 1 ] && tscale=10
fast() { awk -v t="$1" -v l="$2" -v s="$tscale" 'BEGIN { print (t < l * s) ? "fast" : "slow " t " (limit " l * s ")" }'; }

# secrets-guard.sh: dotenv reads and store reads are blocked everywhere; env dumps ask only in a keel-secrets repo
gd_on="$tmp/guard-on"; gd_off="$tmp/guard-off"
mkdir -p "$gd_on/.keel" "$gd_off"; git -C "$gd_on" init -q; git -C "$gd_off" init -q
printf '# names only\nAPI_KEY\n' > "$gd_on/.keel/secrets"
mkdir -p "$gd_on/sub"
guard() { "$HOOKS/secrets-guard.sh"; }
guard_bash() { printf '%s' "$1" | jq -Rsc --arg d "$(wpath "${2:-$gd_off}")" '{tool_name:"Bash",tool_input:{command:.},cwd:$d}' | guard; }
guard_read() { jq -cn --arg f "$1" --arg d "$(wpath "$gd_off")" '{tool_name:"Read",tool_input:{file_path:$f},cwd:$d}' | guard; }
guard_grep() { jq -cn --arg p "$1" --arg g "$2" --arg d "$(wpath "$gd_off")" '{tool_name:"Grep",tool_input:{pattern:"KEY",path:$p,glob:$g},cwd:$d}' | guard; }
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
fake_rg=0   # CI runners differ in their rg (if any): CI uses the fake, as does KEEL_TEST_FAKE_RG=1
if [ -n "${KEEL_TEST_FAKE_RG:-}" ] || [ -n "${CI:-}" ] || ! command -v rg >/dev/null 2>&1; then PATH="$gd_fake:$PATH"; fake_rg=1; fi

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
check "guard: 1000-line heredoc is fast"  'fast'   "$(fast "$t" 1)"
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
check "guard: 1000-line inline command is fast" 'fast' "$(fast "$t" 1)"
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
check "guard: 3000-line quoted command is fast" 'fast' "$(fast "$t" 5)"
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
gd_lt="$tmp/guard-link-target"; mkdir -p "$gd_lt"; printf 'K=1\n' > "$gd_lt/.env"; [ "$symok" = 1 ] && ln -s "$gd_lt" "$gd_nm/src/cfg"
check "guard: dotenv under node_modules is pruned" '' "$(guard_bash 'grep -rn KEY .' "$gd_nm")"
# 2000 folders of 9 files: one mkdir and builtin writes, so Git Bash builds it quickly too
(cd "$gd_nm/node_modules" && i=0 && ds=() && while [ $i -lt 2000 ]; do ds+=("d$i"); i=$((i+1)); done && mkdir -p "${ds[@]}" &&
 for d in "${ds[@]}"; do for x in a b c e f g h i j; do : > "$d/$x.js"; done; done)
TIMEFORMAT=%R; t=$( { time guard_bash 'grep -rn KEY .' "$gd_nm" >"$tmp/nm.out"; } 2>&1 )
check "guard: grep -r over a 20k-entry node_modules is fast" 'fast' "$(fast "$t" 1)"
check "guard: 20k-entry node_modules, no output" ''  "$(cat "$tmp/nm.out")"
skip_if_nosym
check "guard: -R follows the src/cfg link (find -L runs)" '"deny"' "$(guard_bash 'grep -Rn KEY src' "$gd_nm")"
check "guard: -r does not follow a link below the root"   ''   "$(guard_bash 'grep -rn KEY src' "$gd_nm")"
skip_end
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
skip_if_nosym
gd_ln="$tmp/guard-ln"; mkdir -p "$gd_ln/real"; printf 'K=1\n' > "$gd_ln/real/.env"; [ "$symok" = 1 ] && ln -s real "$gd_ln/config"
check "guard: grep -r KEY config (link to real/)"  '"deny"' "$(guard_bash 'grep -r KEY config' "$gd_ln")"
check "guard: grep -r KEY config/ (link to real/)" '"deny"' "$(guard_bash 'grep -r KEY config/' "$gd_ln")"
check "guard: rg --hidden KEY config (link)"       '"deny"' "$(guard_bash 'rg --hidden KEY config' "$gd_ln")"
skip_end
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


# secrets-guard.sh, final review
# I3: rg type globs split on ", " and brace-expand; a class glob can match for -t. I4: "**/" spans zero folders.
check "guard: rg brace type glob [rg --type-add 'cfg:*.{env,ini}' -t cfg KEY]" '"deny"' "$(gcfg "rg --type-add 'cfg:*.{env,ini}' -t cfg KEY")"
check "guard: rg brace type glob that can't match passes" ''       "$(gcfg "rg --type-add 'web:*.{html,css}' -t web KEY")"
check "guard: rg class type glob can match for -t"     '"deny"' "$(gcfg "rg --type-add 'cls:*.[e]nv' -t cls KEY")"
check "guard: rg -g 'cfg/**/*' reads cfg/prod.env"     '"deny"' "$(gcfg "rg -g 'cfg/**/*' KEY")"
check "guard: rg -g 'cfg/**/*.env' reads cfg/prod.env" '"deny"' "$(gcfg "rg -g 'cfg/**/*.env' KEY")"
check "guard: rg -g 'src/**/*' leaves cfg/prod.env"    ''       "$(gcfg "rg -g 'src/**/*' KEY")"
check "guard: rg -g '!cfg/**/*' excludes cfg/prod.env" ''       "$(gcfg "rg -g '!cfg/**/*' KEY")"
gd_ig2="$tmp/guard-ig2"; mkdir -p "$gd_ig2/src" "$gd_ig2/dist/sub"; git -C "$gd_ig2" init -q; printf '*.local\ndist/\n' > "$gd_ig2/.gitignore"
for x in src/.env.local dist/prod.env dist/sub/b.env; do printf 'K=1\n' > "$gd_ig2/$x"; done; printf 'x\n' > "$gd_ig2/src/a.ts"
# I1: a glob that whitelists a hidden or gitignored dotenv reads it; a -t type reads a hidden one
check "guard: rg -g 'src/**' reads a hidden, gitignored src/.env.local" '"deny"' "$(guard_bash "rg -g 'src/**' KEY" "$gd_ig2")"
check "guard: rg -g '**/*' reads the gitignored .env"   '"deny"' "$(guard_bash "rg -g '**/*' KEY" "$gd_ig")"
check "guard: rg -g '*' reads the gitignored .env"      '"deny"' "$(guard_bash "rg -g '*' KEY" "$gd_ig")"
check "guard: rg -g '*' -g '!.env' leaves it"           ''       "$(guard_bash "rg -g '*' -g '!.env' KEY" "$gd_ig")"
check "guard: rg -g '!.env' -g '*': the last glob wins" '"deny"' "$(guard_bash "rg -g '!.env' -g '*' KEY" "$gd_ig")"
check "guard: rg -t sh reads a hidden .env"             '"deny"' "$(guard_bash 'rg -t sh KEY' "$gd_hid")"
check "guard: rg -t sh skips a gitignored .env"         ''       "$(guard_bash 'rg -t sh KEY' "$gd_ig")"
check "guard: rg -t ts skips a hidden .env"             ''       "$(guard_bash 'rg -t ts KEY' "$gd_hid")"
# I2: rg never applies an ignore rule to a root it is given
check "guard: rg KEY on a gitignored root"              '"deny"' "$(guard_bash 'rg KEY dist' "$gd_ig2")"
check "guard: rg KEY on a folder inside a gitignored root" '"deny"' "$(guard_bash 'rg KEY dist/sub' "$gd_ig2")"
check "guard: rg KEY on a root that isn't ignored"      ''       "$(guard_bash 'rg KEY src' "$gd_ig2")"
check "guard: rg KEY from the top skips the gitignored dist" ''  "$(guard_bash 'rg KEY' "$gd_ig2")"
# I5: "$(git rev-parse --show-toplevel)" is the git top level, also from a subdirectory
for c in 'grep -rn KEY "$(git rev-parse --show-toplevel)"' 'grep -rn KEY "$(git rev-parse --show-toplevel 2>/dev/null)"' \
         'grep -rn KEY "`git rev-parse --show-toplevel`"' 'grep -rn KEY $(git rev-parse --show-toplevel)'; do
  check "guard: top level from a subdirectory [$c]" '"deny"' "$(guard_bash "$c" "$gd_m1/sub")"
done
check "guard: top level from a subdirectory names the root .env" 'guard-m1/\.env, which holds' "$(guard_bash 'grep -rn KEY "$(git rev-parse --show-toplevel)"' "$gd_m1/sub")"
check "guard: rg on the top level from a clean subdirectory" '"deny"' "$(guard_bash 'rg KEY "$(git rev-parse --show-toplevel)"' "$gd_cfg/src")"
check "guard: \$(pwd) from a clean subdirectory still passes" '' "$(guard_bash 'grep -rn KEY "$(pwd)"' "$gd_m1/sub")"
# I6: the Grep tool's content output gets rg's recursive check (hidden files count as searched)
guard_grepm() { # path, glob, output_mode, type, cwd
  jq -cn --arg p "$1" --arg g "$2" --arg m "$3" --arg t "$4" --arg d "$(wpath "${5:-$gd_off}")" '{tool_name:"Grep",tool_input:({pattern:"KEY"}
    + (if $p == "" then {} else {path:$p} end) + (if $g == "" then {} else {glob:$g} end)
    + (if $m == "" then {} else {output_mode:$m} end) + (if $t == "" then {} else {type:$t} end)),cwd:$d}' | guard; }
check "guard: Grep content reads cfg/prod.env"          '"deny"' "$(guard_grepm '' '' content '' "$gd_cfg")"
check "guard: Grep content reason names the file"       'cfg/prod.env' "$(guard_grepm '' '' content '' "$gd_cfg")"
check "guard: Grep default output mode passes"          ''       "$(guard_grepm '' '' '' '' "$gd_cfg")"
check "guard: Grep files_with_matches passes"           ''       "$(guard_grepm '' '' files_with_matches '' "$gd_cfg")"
check "guard: Grep count passes"                        ''       "$(guard_grepm '' '**/*' count '' "$gd_cfg")"
check "guard: Grep content in src passes"               ''       "$(guard_grepm src '' content '' "$gd_cfg")"
check "guard: Grep content with glob *.ts passes"       ''       "$(guard_grepm '' '*.ts' content '' "$gd_cfg")"
check "guard: Grep content with type ts passes"         ''       "$(guard_grepm '' '' content ts "$gd_cfg")"
check "guard: Grep content with type sh reads the .env" '"deny"' "$(guard_grepm '' '' content sh "$gd_hid")"
check "guard: Grep content with an absolute path"       '"deny"' "$(guard_grepm "$(wpath "$gd_cfg/cfg")" '' content '' "$gd_cfg")"
check "guard: Grep content reads a hidden .env"         '"deny"' "$(guard_grepm '' '' content '' "$gd_hid")"
check "guard: Grep content skips a gitignored .env"     ''       "$(guard_grepm '' '' content '' "$gd_ig")"
check "guard: Grep content, glob src/**, gitignored src/.env.local" '"deny"' "$(guard_grepm '' 'src/**' content '' "$gd_ig2")"
check "guard: Grep content, glob **/* reads the gitignored .env" '"deny"' "$(guard_grepm '' '**/*' content '' "$gd_ig")"

# S39 (item 28): Claude Code may hand rg the Grep tool's glob as several globs, split on whitespace and
# on commas outside {...}: every piece is checked
for g in '*.ts .env' '*.ts,.env' '*.ts, .env.local' 'src/** .env*' $'*.ts\t.envrc'; do
  check "guard: Grep glob piece aims at a dotenv [$g]" '"deny"' "$(guard_grepm '' "$g" '' '' "$gd_cfg")"
done
check "guard: Grep glob with a brace list stays one glob" ''       "$(guard_grepm '' '*.{ts,tsx}' content '' "$gd_cfg")"
check "guard: Grep content, a glob piece whitelists cfg/**" '"deny"' "$(guard_grepm '' '*.ts cfg/**' content '' "$gd_cfg")"
check "guard: Grep content, a comma piece whitelists cfg/**" '"deny"' "$(guard_grepm '' '*.ts,cfg/**' content '' "$gd_cfg")"
check "guard: Grep content, pieces that miss every dotenv pass" ''   "$(guard_grepm '' '*.ts, *.tsx' content '' "$gd_cfg")"
# Only the pieces are rg globs: the glob as given ( " !*.md") is no whitelist that would skip cfg/prod.env
check "guard: Grep content, the unsplit glob is not an rg glob [ !*.md]" '"deny"' "$(guard_grepm '' ' !*.md' content '' "$gd_cfg")"
check "guard: Grep content, exclude pieces only [!*.md !*.txt]" '"deny"' "$(guard_grepm '' '!*.md !*.txt' content '' "$gd_cfg")"
# A piece that holds both { and } is not split on its commas
check "guard: Grep content, braces keep their commas [*.{ts,tsx},cfg/**]" '' "$(guard_grepm '' '*.{ts,tsx},cfg/**' content '' "$gd_cfg")"
# Unbalanced braces in a whitespace piece: keel can't tell which globs rg gets, so content output is denied
check "guard: Grep content, unbalanced braces [*.{ts, tsx}]" 'unbalanced braces' "$(guard_grepm '' '*.{ts, tsx}' content '' "$gd_cfg")"
check "guard: Grep content, unbalanced braces [*.{ts]"      '"deny"' "$(guard_grepm src '*.{ts' content '' "$gd_cfg")"
check "guard: Grep files_with_matches, unbalanced braces pass" ''   "$(guard_grepm '' '*.{ts, tsx}' files_with_matches '' "$gd_cfg")"
# Claude Code splits on JavaScript whitespace, which includes Unicode spaces (NBSP here): a glob with a
# non-ASCII byte fails closed in content mode
check "guard: Grep content, glob with a Unicode space" 'non-ASCII character' "$(guard_grepm '' "*.ts$(printf '\302\240')cfg/**" content '' "$gd_cfg")"
check "guard: Grep files_with_matches, glob with a Unicode space passes" '' "$(guard_grepm '' "*.ts$(printf '\302\240')cfg/**" files_with_matches '' "$gd_cfg")"
# S40 (item 29): rg --glob-case-insensitive makes every -g/--glob an --iglob, wherever it stands
check "guard: rg --glob-case-insensitive -g 'CFG/**'"   '"deny"' "$(gcfg "rg --glob-case-insensitive -g 'CFG/**' KEY")"
check "guard: --glob-case-insensitive after the glob"   '"deny"' "$(gcfg "rg -g 'CFG/**' --glob-case-insensitive KEY")"
check "guard: --no-glob-case-insensitive turns it off"  ''       "$(gcfg "rg --glob-case-insensitive --no-glob-case-insensitive -g 'CFG/**' KEY")"
check "guard: the last of the two flags wins"          '"deny"' "$(gcfg "rg --no-glob-case-insensitive --glob-case-insensitive -g 'CFG/**' KEY")"
check "guard: an exclude is case-insensitive too"       ''       "$(guard_bash "rg --hidden --glob-case-insensitive -g '!.ENV*' KEY" "$gd_hid")"
check "guard: --glob-case-insensitive is a known option" ''      "$(genv 'rg --glob-case-insensitive .env src')"

# Differential check: one fixture, many everyday rg commands and Grep tool inputs. Each one is judged by
# whether ripgrep would print a dotenv line, and the guard must deny exactly then (a deny where rg reads
# no dotenv is a false block). The judge is the real rg when the tests use one; otherwise (CI, Windows,
# no rg) the answers recorded from ripgrep 16.0.0 on this fixture stand in for it. With a real ripgrep
# 16 the recorded answers are checked against it too.
dx="$tmp/guard-dx"; mkdir -p "$dx/src" "$dx/lib" "$dx/cfg" "$dx/tools" "$dx/.cfg" "$dx/dist" "$dx/sub"
git -C "$dx" init -q
printf '/.env\n.env.local\n*.local\ndist/\n/cfg/\n' > "$dx/.gitignore"
for x in .env:root .env.local:rootlocal src/.env.local:srclocal cfg/app.env:cfgapp tools/.env:tools .cfg/x.env:dotcfg dist/prod.env:dist; do
  printf 'API_KEY=DOTENV_%s\n' "${x#*:}" > "$dx/${x%%:*}"
done
for x in src/a.ts lib/b.ts sub/c.ts; do printf 'API_KEY=plain\n' > "$dx/$x"; done
rg16=0; [ "$fake_rg" = 0 ] && case "$(rg --version 2>/dev/null)" in "ripgrep 16."*) rg16=1 ;; esac
if [ "$fake_rg" = 0 ] && [ "$rg16" = 0 ]; then
  skip_begin "the recorded answers are from ripgrep 16; this rg is another version"
  check "guard vs rg: recorded answers match this rg" '' ''; skip_end
fi
dx_judge() { # recorded answer, rg command → R when rg prints a dotenv line, else N
  local o
  if [ "$fake_rg" = 1 ]; then printf '%s' "$1"; return; fi
  o=$(cd "$dx" && bash -c "$2" </dev/null 2>/dev/null | grep -c DOTENV_)
  if [ "${o:-0}" -gt 0 ]; then printf R; else printf N; fi
}
dx_run() { # recorded answer, label, rg command, guard output
  local j g r
  j=$(dx_judge "$1" "$3")
  case "$4" in *'"deny"'*) g=R ;; *) g=N ;; esac
  r=same; [ "$j" = "$g" ] || r="rg $j, guard $g$([ "$j" = R ] && echo ' (a leak)' || echo ' (a false block)')"
  check "guard vs rg [$2]" "^same$" "$r"
  [ "$rg16" = 1 ] && check "guard vs rg: recorded answer [$2]" "^$1$" "$j"
  return 0
}
while IFS='|' read -r exp c; do
  [ -n "$c" ] || continue
  dx_run "$exp" "$c" "$c" "$(guard_bash "$c" "$dx")"
done <<'CORPUS'
N|rg API_KEY
R|rg --hidden API_KEY
R|rg -u API_KEY
R|rg -uu API_KEY
N|rg -t ts API_KEY
R|rg -t sh API_KEY
N|rg -T sh API_KEY
R|rg --type-add 'cfg:*.{env,ini}' -t cfg API_KEY
N|rg -g '*.ts' API_KEY
R|rg -g 'src/**' API_KEY
R|rg -g 'src/**/*' API_KEY
N|rg -g 'lib/**' API_KEY
R|rg -g '**/*' API_KEY
R|rg -g '*' API_KEY
R|rg -g '**' API_KEY
N|rg -g 'cfg/**/*' API_KEY
N|rg -g 'cfg/*' API_KEY
N|rg -g '*.ts' -g '!.env*' API_KEY
R|rg -g '!.env*' -g '*' API_KEY
N|rg -g '*' -g '!.env*' -g '!*.env' -g '!*.local' API_KEY
N|rg API_KEY src
R|rg API_KEY dist
N|rg --hidden API_KEY src
N|rg -l --hidden API_KEY
N|rg -c -g '*' API_KEY
N|rg --files --hidden
R|rg --no-ignore API_KEY
R|rg -g 'tools/**' API_KEY
R|rg --iglob 'SRC/**' API_KEY
N|rg -g 'SRC/**' API_KEY
N|rg -t sh -g '*.ts' API_KEY
N|rg --hidden -g '!.env*' -g '!*.env' API_KEY
N|rg -g '.cfg/**' API_KEY
R|rg -g '**/.env*' API_KEY
R|rg -g '*.env' API_KEY
N|rg API_KEY lib src
N|rg -n API_KEY tools
N|rg API_KEY "$(git rev-parse --show-toplevel)"
R|rg -u -t sh API_KEY
R|rg -tsh -tts API_KEY
R|rg -g 'src/*' API_KEY
R|rg -g '!src/*' -g '*' API_KEY
N|rg -g 'cfg/' API_KEY
R|rg -g '!cfg' --no-ignore API_KEY
R|rg -g '{src,lib}/**' API_KEY
R|rg -g 'tools/.env' API_KEY
N|rg -T sh --hidden API_KEY
N|rg --hidden -t ts API_KEY
N|git ls-files | rg API_KEY
N|rg API_KEY < src/a.ts
R|rg --glob-case-insensitive -g 'SRC/**' API_KEY
N|rg --glob-case-insensitive --no-glob-case-insensitive -g 'SRC/**' API_KEY
N|rg --glob-case-insensitive -g '*' -g '!.ENV*' -g '!*.ENV' -g '!*.LOCAL' API_KEY
CORPUS
# The Grep tool runs rg; the judge runs rg --hidden with the tool's glob, type and path, and -l or -c
# for the output modes that print no contents.
while IFS='|' read -r exp m p t g; do
  [ -n "$exp" ] || continue
  case "$p" in @dx@*) p="$(wpath "$dx")${p#@dx@}" ;; esac
  a="rg --hidden"; [ -n "$g" ] && a="$a --glob '$g'"; [ -n "$t" ] && a="$a --type $t"
  case "$m" in files_with_matches|'') a="$a -l" ;; count) a="$a -c" ;; esac
  a="$a API_KEY"; [ -n "$p" ] && a="$a '$p'"
  dx_run "$exp" "Grep tool mode=${m:-default} path=$p type=$t glob=$g" "$a" "$(guard_grepm "$p" "$g" "$m" "$t" "$dx")"
done <<'GREP'
R|content|||
N|content|src||
N|content|||*.ts
R|content|||**/*
R|content|||src/**
N|files_with_matches|||
N|count|||**/*
R|content|dist||
N|content||ts|
R|content||sh|
R|content|tools||
N||||
N|content|lib||
R|content|@dx@/dist||
N|content|||cfg/**/*
R|content|@dx@||
N|content|@dx@/src||
R|content|||*
R|content|.cfg||
GREP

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
# I8 (item 14): the block names the full command, with the plugin's absolute path, quoted for a shell
reason() { jq -r '.reason // empty'; }
check "paste: reason gives the plugin's absolute command" "or run /opt/keel/1.0/bin/keel-secret set NAME in your terminal (add --stdin < file for a key file)" "$(CLAUDE_PLUGIN_ROOT=/opt/keel/1.0 paste_hook "$k_gh" | reason)"
check "paste: path with a space is quoted" "run '/Users/a b/keel/bin/keel-secret' set NAME in" "$(CLAUDE_PLUGIN_ROOT='/Users/a b/keel' paste_hook "$k_gh" | reason)"
check "paste: path with an apostrophe is quoted" "run '/x/o'\\\\''k/bin/keel-secret' set NAME in" "$(CLAUDE_PLUGIN_ROOT="/x/o'k" paste_hook "$k_gh" | reason)"
check "paste: non-ASCII path is escaped" "run \$'/Users/Jos\\\\xc3\\\\xa9/bin/keel-secret' set NAME in" "$(CLAUDE_PLUGIN_ROOT="/Users/José" paste_hook "$k_gh" | reason)"
check "paste: without the plugin root, the bare name" "or run keel-secret set NAME in your terminal" "$(env -u CLAUDE_PLUGIN_ROOT bash -c 'jq -cn --arg p "$1" "{prompt:\$p}" | "$2"' _ "$k_gh" "$HOOKS/secrets-paste.sh" | reason)"
check "paste: the rest of the reason is kept" "rotate the key if it is live. To send it anyway, add #allow-secret to your message." "$(CLAUDE_PLUGIN_ROOT=/opt/keel paste_hook "$k_gh" | reason)"
# M15 (item 20): AWS's published example key, which ends in EXAMPLE, is not blocked; a real key after it is
k_awsx="AK""IA""IOSFODNN7""EXAMPLE"
check "paste: AWS example key passes"          ''                   "$(paste_hook "aws configure uses $k_awsx in the docs")"
check "paste: real AWS key after the example"  'an AWS access key'  "$(paste_hook "example $k_awsx, mine is $k_aws")"



# Follow-up F1 and W: native jq.exe (Windows) ends every line in CRLF. Two fakes: one ends every line in
# CRLF; the other is what the guard really captured on Windows (CI run 5): CRLF on every line, but the
# final line, the "#" sentinel, without its CR, because Git Bash's $( ) drops a final CR with the newline.
# Through either, neither hook may fail open, and a heredoc's terminator must still match.
realjq=$(command -v jq); crlf_a="$tmp/crlf-jq-a"; crlf_b="$tmp/crlf-jq-b"; mkdir -p "$crlf_a" "$crlf_b"
# Each fake first drops a CR that ends a line of the real jq's output (jq.exe on Windows writes one), so
# its own shape is the same everywhere.
cat > "$crlf_a/jq" <<EOF
#!/usr/bin/env bash
# jq as Windows' native jq.exe writes: every line ends in CRLF
set -o pipefail
"$realjq" "\$@" | awk '{ sub(/\r\$/, ""); printf "%s\r\n", \$0 }'
EOF
cat > "$crlf_b/jq" <<EOF
#!/usr/bin/env bash
# what a Git Bash \$( ) captures from jq.exe: CRLF on every line but the last, which has no CR
set -o pipefail
"$realjq" "\$@" | awk '{ sub(/\r\$/, ""); if (NR > 1) printf "%s\r\n", prev; prev = \$0 } END { if (NR) printf "%s\n", prev }'
EOF
chmod +x "$crlf_a/jq" "$crlf_b/jq"
check "crlf jq: fake a writes CRLF" '\\r' "$(printf '{"a":"x"}' | "$crlf_a/jq" -r .a | od -c)"
check "crlf jq: fake b ends its last line without CR" '# \\n *$' "$(printf '{"a":"x"}' | "$crlf_b/jq" -r '.a, "#"' | od -c | tr -s ' ')"
check "crlf jq: fake b has CR inside" 'x \\r \\n' "$(printf '{"a":"x"}' | "$crlf_b/jq" -r '.a, "#"' | od -c | tr -s ' ')"
for crlf in "$crlf_a" "$crlf_b"; do
  cn=${crlf##*-}
  gcrlf() { printf '%s' "$1" | jq -Rsc --arg d "$(wpath "${2:-$gd_off}")" '{tool_name:"Bash",tool_input:{command:.},cwd:$d}' | PATH="$crlf:$PATH" "$HOOKS/secrets-guard.sh"; }
  hcrlf() { PATH="$crlf:$PATH" "$HOOKS/secrets-guard.sh"; }
  pcrlf() { jq -cn --arg p "$1" '{hook_event_name:"UserPromptSubmit",prompt:$p}' | PATH="$crlf:$PATH" "$HOOKS/secrets-paste.sh"; }
  check "crlf jq $cn: Read .env denied"           '"deny"' "$(jq -cn --arg d "$(wpath "$gd_off")" '{tool_name:"Read",tool_input:{file_path:".env"},cwd:$d}' | hcrlf)"
  check "crlf jq $cn: Grep glob .env* denied"     '"deny"' "$(jq -cn --arg d "$(wpath "$gd_off")" '{tool_name:"Grep",tool_input:{pattern:"K",glob:".env*"},cwd:$d}' | hcrlf)"
  check "crlf jq $cn: Grep content reads cfg/prod.env" '"deny"' "$(jq -cn --arg d "$(wpath "$gd_cfg")" '{tool_name:"Grep",tool_input:{pattern:"K",output_mode:"content"},cwd:$d}' | hcrlf)"
  check "crlf jq $cn: cat .env denied"            '"deny"' "$(gcrlf 'cat .env')"
  check "crlf jq $cn: cat .env on a second line"  '"deny"' "$(gcrlf $'echo hi\ncat .env')"
  check "crlf jq $cn: heredoc body still data"    ''       "$(gcrlf $'git commit -F - <<\'EOF\'\ncat .env\nEOF')"
  check "crlf jq $cn: env asks in a manifest repo" '"ask"' "$(gcrlf 'env' "$gd_on")"
  check "crlf jq $cn: grep -rn reads .env"        '"deny"' "$(gcrlf 'grep -rn KEY .' "$gd_env")"
  check "crlf jq $cn: rg --hidden skips the gitignored .env" '' "$(gcrlf 'rg --hidden KEY' "$gd_ig")"
  check "crlf jq $cn: ls passes"                  ''       "$(gcrlf 'ls -la')"
  check "crlf jq $cn: the decision is valid JSON" '^deny$' "$(gcrlf 'cat .env' | jq -r '.hookSpecificOutput.permissionDecision')"
  check "crlf jq $cn: paste blocks a key"         'a GitHub token' "$(pcrlf "line one"$'\n'"key: $k_gh")"
  check "crlf jq $cn: paste passes plain text"    ''       "$(pcrlf $'please refactor\nthe parser')"
done
# On Git Bash this got no output in CI run 6: the lone CR is lost somewhere between the test's jq.exe
# argument, jq.exe's text-mode output and Git Bash's $( ), which joins "see" to the key or cuts the
# prompt at the CR. Which step drops it is not known yet (like the lone trailing CR in secrets.test.sh).
[ "$win" = 1 ] && skip_begin "Git Bash: a lone CR in the prompt is lost on the way, cause undiagnosed"
check "paste: a key after a lone CR still blocks" 'a GitHub token' "$(paste_hook "see"$'\r'"$k_gh")"
skip_end

# Follow-up F2: git check-ignore quotes non-ASCII paths unless asked with -z: a gitignored dotenv in a
# non-ASCII folder is no false block
gd_cafe="$tmp/guard-café"; mkdir -p "$gd_cafe/sub" "$gd_cafe/naïve"; git -C "$gd_cafe" init -q; printf '.env\n' > "$gd_cafe/.gitignore"
printf 'K=1\n' > "$gd_cafe/.env"; printf 'K=1\n' > "$gd_cafe/naïve/.env"; printf 'x\n' > "$gd_cafe/sub/a.ts"
check "guard: Grep content into a non-ASCII repo, gitignored .env passes" '' "$(guard_grepm "$(wpath "$gd_cafe")" '' content '' "$gd_cafe/sub")"
check "guard: top level of a non-ASCII repo, gitignored .env passes" ''      "$(guard_bash 'rg --hidden KEY "$(git rev-parse --show-toplevel)"' "$gd_cafe/sub")"
check "guard: rg --hidden into a non-ASCII folder, gitignored .env passes" '' "$(guard_bash 'rg --hidden KEY' "$gd_cafe")"
check "guard: grep -rn there still reads it"                    '"deny"' "$(guard_bash 'grep -rn KEY "$(git rev-parse --show-toplevel)"' "$gd_cafe/sub")"

# Follow-up F3: each dotenv's ignore status comes from its own repository
gd_ws="$tmp/guard-ws"; mkdir -p "$gd_ws/repo"; git -C "$gd_ws/repo" init -q; printf '.env\n' > "$gd_ws/repo/.gitignore"; printf 'K=1\n' > "$gd_ws/repo/.env"
check "guard: non-git workspace, a repo inside it with a gitignored .env" '' "$(GIT_CEILING_DIRECTORIES="$tmp" guard_bash 'rg --hidden KEY' "$gd_ws")"
check "guard: non-git workspace, Grep content" '' "$(GIT_CEILING_DIRECTORIES="$tmp" guard_grepm '' '' content '' "$gd_ws")"
gd_ws2="$tmp/guard-ws2"; mkdir -p "$gd_ws2/repo" "$gd_ws2/loose"; git -C "$gd_ws2/repo" init -q; printf '.env\n' > "$gd_ws2/repo/.gitignore"
printf 'K=1\n' > "$gd_ws2/repo/.env"; printf 'K=1\n' > "$gd_ws2/loose/.env"
check "guard: non-git workspace, a .env in no repo is read" 'loose/.env' "$(GIT_CEILING_DIRECTORIES="$tmp" guard_bash 'rg --hidden KEY' "$gd_ws2")"
gd_sa="$tmp/guard-sib-a"; gd_sb="$tmp/guard-sib-b"; mkdir -p "$gd_sa" "$gd_sb"; git -C "$gd_sa" init -q; git -C "$gd_sb" init -q
printf '.env\n' > "$gd_sb/.gitignore"; printf 'K=1\n' > "$gd_sb/.env"
check "guard: Grep path into a sibling repo, gitignored .env passes" '' "$(guard_grepm ../guard-sib-b '' content '' "$gd_sa")"
check "guard: Grep absolute path into a sibling repo passes" ''         "$(guard_grepm "$(wpath "$gd_sb")" '' content '' "$gd_sa")"
check "guard: rg --hidden into a sibling repo passes"         ''         "$(guard_bash 'rg --hidden KEY ../guard-sib-b' "$gd_sa")"
printf 'K=1\n' > "$gd_sb/prod.env"
check "guard: a sibling repo's non-ignored dotenv is read"    '"deny"'   "$(guard_bash 'rg KEY ../guard-sib-b' "$gd_sa")"
gd_smsrc="$tmp/guard-sm-src"; gd_sup="$tmp/guard-sup"; mkdir -p "$gd_smsrc"; git -C "$gd_smsrc" init -q
printf '.env\n' > "$gd_smsrc/.gitignore"; git -C "$gd_smsrc" add .gitignore; git -C "$gd_smsrc" -c user.email=t@t -c user.name=t commit -qm init
git init -q "$gd_sup"; (cd "$gd_sup" && git -c protocol.file.allow=always submodule add -q "$gd_smsrc" sub) >/dev/null 2>&1
printf 'K=1\n' > "$gd_sup/sub/.env"; printf '.env\n' > "$gd_sup/.gitignore"; printf 'K=1\n' > "$gd_sup/.env"
[ -f "$gd_sup/.gitmodules" ] || skip_begin "git submodule add failed here"
check "guard: a submodule's gitignored .env, and the top's, pass" ''     "$(guard_bash 'rg --hidden KEY' "$gd_sup")"
mkdir -p "$gd_sup/config"; printf 'K=1\n' > "$gd_sup/config/app.env"
check "guard: a submodule doesn't cut off the other dotenvs"      'config/app.env' "$(guard_bash 'rg --hidden KEY' "$gd_sup")"
skip_end

# Follow-up F4: a "!" piece of a Grep glob excludes; it is never a glob aimed at dotenv files
check "guard: Grep content, the guard's own exclusions pass [!.env* !*.env]" '' "$(guard_grepm '' '!.env* !*.env' content '' "$gd_hid")"
check "guard: Grep content, [!.env* !*.env] leave cfg/prod.env out" ''         "$(guard_grepm '' '!.env* !*.env' content '' "$gd_cfg")"
check "guard: Grep files_with_matches, [!*.env] passes"                 ''      "$(guard_grepm '' '!*.env' '' '' "$gd_cfg")"
check "guard: Grep content, [!*.ts] still reads cfg/prod.env"         '"deny"'  "$(guard_grepm '' '!*.ts' content '' "$gd_cfg")"

# Follow-up F6: a quoted search root with a space is one root
gd_sp="$tmp/guard-sp"; mkdir -p "$gd_sp/my app" "$gd_sp/my docs"; git -C "$gd_sp" init -q
printf 'K=1\n' > "$gd_sp/my app/.env"; printf 'K=1\n' > "$gd_sp/my app/config.env"; printf 'x\n' > "$gd_sp/my docs/a.md"
for c in 'grep -rn API_KEY "my app"' "grep -rn API_KEY 'my app'" 'grep -rn API_KEY my\ app' 'rg API_KEY "my app"' 'grep -rn KEY "my app"/'; do
  check "guard: quoted root with a space is read [$c]" '"deny"' "$(guard_bash "$c" "$gd_sp")"
done
check "guard: quoted root with a space names the file" 'my app/' "$(guard_bash 'grep -rn API_KEY "my app"' "$gd_sp")"
for c in 'grep -rn API_KEY "my docs"' 'rg API_KEY "my docs"' 'cat "my .env notes.txt"' 'grep -n KEY "a .env b"'; do
  check "guard: quoted words with a space pass [$c]" '' "$(guard_bash "$c" "$gd_sp")"
done
check "guard: FOO=\"a b\" cat .env is still cat"  '"deny"' "$(guard_bash 'FOO="a b" cat .env' "$gd_sp")"
check "guard: bash -c \"cat '.env'\" still denied" '"deny"' "$(guard_bash "bash -c \"cat '.env'\"" "$gd_sp")"


# Follow-up F7: the guard asks other repositories (siblings, submodules), so their config must never run
# code: core.fsmonitor here points at a script that would leave a marker
gd_fm="$tmp/guard-fsm"; mkdir -p "$gd_fm"
printf '#!/bin/sh\necho ran >> "%s"\nexit 1\n' "$gd_fm/marker" > "$gd_fm/fsmonitor.sh"; chmod +x "$gd_fm/fsmonitor.sh"
for x in a b; do git init -q "$gd_fm/$x"; printf '.env\n' > "$gd_fm/$x/.gitignore"; printf 'K=1\n' > "$gd_fm/$x/.env"; done
git -C "$gd_fm/b" config core.fsmonitor "$gd_fm/fsmonitor.sh"; git -C "$gd_fm/a" config core.fsmonitor "$gd_fm/fsmonitor.sh"
check "guard: Grep into a sibling repo with an fsmonitor, gitignored .env passes" '' "$(guard_grepm ../b '' content '' "$gd_fm/a")"
check "guard: rg --hidden in a repo with an fsmonitor, gitignored .env passes"    '' "$(guard_bash 'rg --hidden KEY' "$gd_fm/a")"
printf 'K=1\n' > "$gd_fm/b/prod.env"
check "guard: the sibling's non-ignored dotenv is still read"                     '"deny"' "$(guard_bash 'rg KEY ../b' "$gd_fm/a")"
check "guard: no repository's fsmonitor ever ran" '' "$(cat "$gd_fm/marker" 2>/dev/null)"

# Follow-up F8: git's answers compare byte for byte: an ignored .ENV doesn't make .env ignored where
# the filesystem tells them apart
gd_cs="$tmp/guard-case"; mkdir -p "$gd_cs"; : > "$gd_cs/case-probe"
[ -e "$gd_cs/CASE-PROBE" ] && skip_begin "case-insensitive filesystem: .ENV and .env are one file here"
git init -q "$gd_cs/r"; printf '.ENV\n' > "$gd_cs/r/.gitignore"; printf 'K=1\n' > "$gd_cs/r/.ENV"; printf 'K=1\n' > "$gd_cs/r/.env"
check "guard: an ignored .ENV doesn't hide the .env beside it" 'read \./\.env, which' "$(guard_bash 'rg --hidden KEY' "$gd_cs/r")"
skip_end
# The same on any filesystem: a git whose check-ignore answers in upper case must not make .env ignored
gd_up="$tmp/upper-git"; mkdir -p "$gd_up"; realgit=$(command -v git)
cat > "$gd_up/git" <<EOF
#!/usr/bin/env bash
# git whose check-ignore answers in upper case (the guard must compare its answers byte for byte)
for a in "\$@"; do [ "\$a" = check-ignore ] && { tr 'a-z' 'A-Z'; exit 0; }; done
exec "$realgit" "\$@"
EOF
chmod +x "$gd_up/git"
check "guard: git's answer .ENV doesn't count for .env" 'read \./\.env, which' "$(PATH="$gd_up:$PATH" guard_bash 'rg --hidden KEY' "$gd_hid")"


# Follow-up F9: quoted words keep their spaces now, so a command inside a quoted string is scanned as
# one (eval, env -S), and the keychain check splits quoted words as it always did
for c in 'eval "cat .env"' "eval 'cat .env'" 'eval cat .env' 'env -S "cat .env"' 'env --split-string="cat .env"' \
         "env -S'cat .env'" 'env --split-string "cat .env"' 'env -S "cat" .env'; do
  check "guard: command inside eval or env -S is read [$c]" '"deny"' "$(guard_bash "$c")"
done
for c in 'eval "echo hi"' 'eval "$(ssh-agent -s)"' 'env -S "npm test"' 'env -i PATH=/bin ls'; do
  check "guard: eval and env -S pass ordinary commands [$c]" '' "$(guard_bash "$c")"
done
for c in 'security find-generic-password -s keel -l "keel: API_KEY (proj)" -w' 'security find-generic-password -a "0123456789abcdef/API_KEY" -w' \
         'security find-generic-password "-s keel" -w'; do
  check "guard: keychain read with quoted words [$c]" '"deny"' "$(guard_bash "$c")"
done


# Follow-up F10: past two levels of nesting, a dotenv-like name or a store-read word is denied (fail
# closed); an env -S string is scanned as env's own arguments; env options that take an operand skip it
check "guard: three levels of bash -c reading .env" '"deny"' "$(guard_bash "bash -c \"bash -c \\\"bash -c 'cat .env'\\\"\"")"
check "guard: three levels of bash -c reading the keychain" '"deny"' "$(guard_bash "bash -c \"bash -c \\\"bash -c 'security find-generic-password -s keel -w'\\\"\"")"
check "guard: three levels of a harmless bash -c pass" '' "$(guard_bash "bash -c \"bash -c \\\"bash -c 'echo hi'\\\"\"")"
for c in 'env -S "-i cat .env"' 'env -S "FOO=1 cat .env"' 'env -iS "cat .env"' 'env -iS"cat .env"' 'env --sp "cat .env"' \
         'env --sp="cat .env"' 'env -u HOME cat .env' 'env --unset HOME cat .env' 'env -C /tmp cat .env'; do
  check "guard: env options and split strings [$c]" '"deny"' "$(guard_bash "$c")"
done
for c in 'env -C /tmp ls' 'env -u HOME ls' 'env -iS "npm test"' 'env FOO=1 npm test'; do
  check "guard: env options and split strings pass [$c]" '' "$(guard_bash "$c")"
done
check "guard: env -u NAME alone still prints the environment" '"ask"' "$(guard_bash 'env -u HOME' "$gd_on")"


# Follow-up 2, NB1: an inline awk or sed program is one quoted word; the shell never brace-expands quoted
# text, so neither does the guard, and an unquoted word expands to at most 64 candidates
awkprog=$(printf "awk '\n"; i=1; while [ $i -le 20 ]; do printf 'NR == %d { printf "%%s, %%s\\n", $1, $2 }\n' $i; i=$((i+1)); done; printf "' data.csv")
TIMEFORMAT=%R; t=$( { time guard_bash "$awkprog" "$gd_env" >"$tmp/awk20.out"; } 2>&1 )
check "guard: a 20-line inline awk program is fast" 'fast' "$(fast "$t" 0.5)"
check "guard: a 20-line inline awk program passes" '' "$(cat "$tmp/awk20.out")"
braces="cat $(i=0; while [ $i -lt 14 ]; do printf '{a,b}'; i=$((i+1)); done).txt"
TIMEFORMAT=%R; t=$( { time guard_bash "$braces" "$gd_env" >"$tmp/br14.out"; } 2>&1 )
check "guard: 14 unquoted brace lists stay fast (capped)" 'fast' "$(fast "$t" 0.5)"
check "guard: awk '{ print \$1 }' .env still denied" '"deny"' "$(guard_bash "awk '{ print \$1 }' .env")"
check "guard: cat {.env,x} unquoted still denied"     '"deny"' "$(guard_bash 'cat {.env,x}')"
check "guard: cat {x,y,.env.local} still denied"      '"deny"' "$(guard_bash 'cat {x,y,.env.local}')"


# Follow-up 2, NB2: placeholders turn back with one tr, not bash 3.2's slow ${x//…} on a long string
bc200="bash -c '$(i=0; while [ $i -lt 200 ]; do printf 'echo "line %d with some text here"\n' $i; i=$((i+1)); done)'"
TIMEFORMAT=%R; t=$( { time guard_bash "$bc200" "$gd_env" >"$tmp/bc200.out"; } 2>&1 )
check "guard: a 200-line bash -c script is fast" 'fast' "$(fast "$t" 0.5)"
check "guard: a 200-line bash -c script passes" '' "$(cat "$tmp/bc200.out")"
kclabel="security find-generic-password -s keel -l \"$(head -c 20000 /dev/zero | tr '\0' 'x' | sed 's/xxxx/x y /g')\" -w"
TIMEFORMAT=%R; t=$( { time guard_bash "$kclabel" >"$tmp/kc.out"; } 2>&1 )
check "guard: a keychain read with a 20 KB quoted label is fast" 'fast' "$(fast "$t" 0.5)"
check "guard: a keychain read with a 20 KB quoted label is denied" '"deny"' "$(cat "$tmp/kc.out")"


# Follow-up 2, NB1 review: quoted { } and , are placeholders in the tokenizer, so only unquoted brace lists
# expand, whatever else the word holds; past the 64-candidate cap, each brace item and each path segment
# of the word is checked on its own. (Commands sit in variables: bash 3.2 brace-expands a "$(… "{a,b}" …)"
# word in the test itself.)
for c in 'cat "my app"/{.env,x}' "cat 'my app'/{x,.env.local}" 'cat {"a b",.env}' 'cat {x,".env"}' \
         "bash -c 'cat {.env,x}'" "eval 'cat \"my app\"/{.env,x}'" "grep -E '(a|b){2,3}' .env" \
         'cat {x,.env}{,.a}{,.b}{,.c}{,.d}{,.e}{,.f}{,.g}' \
         'cat {x,a/.envrc}{,.a}{,.b}{,.c}{,.d}{,.e}{,.f}{,.g}'; do
  check "guard: $c denied" '"deny"' "$(guard_bash "$c")"
done
for c in 'cat "{.env,x}"' "cat '{x,.env}'" 'cat \{.env,x\}' "grep -E '(a|b){2,3}' notes.txt" \
         'cat {x,y}{,.a}{,.b}{,.c}{,.d}{,.e}{,.f}{,.g}/{z,w}'; do
  check "guard: $c passes" '' "$(guard_bash "$c")"
done

awkprog=$(printf "awk '\n"; i=1; while [ $i -le 400 ]; do printf 'NR == %d { printf "%%s, %%s\\n", $1, $2 }\n' $i; i=$((i+1)); done; printf "' data.csv")
TIMEFORMAT=%R; t=$( { time guard_bash "$awkprog" "$gd_env" >"$tmp/awk400.out"; } 2>&1 )
check "guard: a 400-line inline awk program is fast (one tr, not \${x//…})" 'fast' "$(fast "$t" 0.5)"
check "guard: a 400-line inline awk program passes" '' "$(cat "$tmp/awk400.out")"

# Follow-up 2, NB5: in a folder that isn't a repository, each repository top is found by walking up to
# its .git (no git per folder), and the repositories are asked at the same time
ws40="$tmp/ws40"; i=1
while [ $i -le 40 ]; do
  mkdir -p "$ws40/r$i/src"; git -C "$ws40/r$i" init -q
  printf '.env\n' > "$ws40/r$i/.gitignore"; printf 'A=1\n' > "$ws40/r$i/.env"; printf 'x\n' > "$ws40/r$i/src/a.txt"
  i=$((i+1))
done
mkdir -p "$tmp/tdx"
TIMEFORMAT=%R; t=$( { time TMPDIR="$tmp/tdx" guard_bash 'rg --hidden KEY' "$ws40" >"$tmp/ws40.out"; } 2>&1 )
check "guard: rg --hidden KEY over 40 repos with ignored dotenvs is fast" 'fast' "$(fast "$t" 0.3)"
check "guard: rg --hidden KEY over 40 repos with ignored dotenvs passes" '' "$(cat "$tmp/ws40.out")"
check "guard: the parallel ignore check leaves no temp folder" '' "$(ls -A "$tmp/tdx")"
rm "$ws40/r23/.gitignore"
check "guard: one of 40 repos without the ignore rule is denied" '"deny"' "$(TMPDIR="$tmp/tdx" guard_bash 'rg --hidden KEY' "$ws40")"
check "guard: ...and the deny names that repo's dotenv" 'r23/.env' "$(TMPDIR="$tmp/tdx" guard_bash 'rg --hidden KEY' "$ws40" | grep -o 'r23/\.env')"
check "guard: ...the same without a temp folder (one repo at a time)" '"deny"' "$(TMPDIR="$tmp/nonexistent" guard_bash 'rg --hidden KEY' "$ws40")"
check "guard: ...the same with GIT_CEILING_DIRECTORIES set (each repo still found by its .git)" '"deny"' "$(GIT_CEILING_DIRECTORIES="$tmp/nowhere" guard_bash 'rg --hidden KEY' "$ws40")"
printf '.env\n' > "$ws40/r23/.gitignore"
check "guard: 40 ignored repos pass without a temp folder" '' "$(TMPDIR="$tmp/nonexistent" guard_bash 'rg --hidden KEY' "$ws40")"
check "guard: 40 ignored repos pass with GIT_CEILING_DIRECTORIES set" '' "$(GIT_CEILING_DIRECTORIES="$tmp/nowhere" guard_bash 'rg --hidden KEY' "$ws40")"
# a repository inside another one answers for its own files: the outer ignore rule doesn't cover them
mkdir -p "$ws40/r5/inner"; git -C "$ws40/r5/inner" init -q; printf 'B=2\n' > "$ws40/r5/inner/.env"; printf 'inner/\n' >> "$ws40/r5/.gitignore"
check "guard: a nested repo's own unignored dotenv is denied" '"deny"' "$(guard_bash 'rg --hidden KEY' "$ws40")"
printf '.env\n' > "$ws40/r5/inner/.gitignore"
check "guard: a nested repo's own ignored dotenv passes" '' "$(guard_bash 'rg --hidden KEY' "$ws40")"
check "guard: the parallel ignore check still leaves no temp folder" '' "$(ls -A "$tmp/tdx")"

# Follow-up 2, wrapper operands: a wrapper's options that take an operand (and timeout's DURATION, chrt's
# priority) are skipped with their operand, so the command word after them is the real command
for c in 'sudo -u root cat .env' 'sudo -uroot cat .env' 'sudo -Eu root cat .env' 'sudo -E -u root cat .env' \
         'sudo --user root cat .env' 'sudo --user=root cat .env' 'sudo -g wheel cat .env' 'sudo --group wheel cat .env' \
         'sudo -U bob cat .env' 'sudo --other-user bob cat .env' 'sudo -C 3 cat .env' 'sudo --close-from 3 cat .env' \
         'sudo -h box cat .env' 'sudo --host box cat .env' 'sudo -p pw: cat .env' 'sudo --prompt pw: cat .env' \
         'sudo -D /srv cat .env' 'sudo --chdir /srv cat .env' 'sudo -r role cat .env' 'sudo --role role cat .env' \
         'sudo -t type cat .env' 'sudo --type type cat .env' 'sudo -T 10 cat .env' 'sudo --command-timeout 10 cat .env' \
         'sudo -H cat .env' 'sudo -- cat .env' 'sudo -u root grep KEY .env' \
         'nice -n 10 cat .env' 'nice -n10 cat .env' 'nice -n -5 cat .env' 'nice --adjustment 5 cat .env' \
         'nice --adjustment=5 cat .env' 'nice -10 cat .env' \
         'timeout 10 cat .env' 'timeout 10s cat .env' 'timeout -s KILL 10 cat .env' 'timeout -sKILL 10 cat .env' \
         'timeout -k 5 10 cat .env' 'timeout --signal TERM 10 cat .env' 'timeout --kill-after=5 10 cat .env' \
         'timeout --preserve-status 10 cat .env' 'timeout --foreground -k 1 10 cat .env' \
         'ionice -c 2 cat .env' 'ionice -c2 -n7 cat .env' 'ionice -n 7 cat .env' 'ionice -t -c 3 cat .env' \
         'ionice --class 2 cat .env' 'ionice --classdata 4 cat .env' \
         'stdbuf -o L cat .env' 'stdbuf -oL cat .env' 'stdbuf -i 0 -e 0 cat .env' 'stdbuf --output=L cat .env' \
         'stdbuf --output L cat .env' 'stdbuf --input 0 --error 0 cat .env' \
         'chrt 10 cat .env' 'chrt -f 10 cat .env' 'chrt -r 5 cat .env' 'chrt --fifo 10 cat .env' \
         'chrt -d -T 100 -D 200 0 cat .env' 'chrt -d --sched-runtime 100 --sched-deadline 200 0 cat .env' \
         'sudo -u root nice -n 5 timeout 10 stdbuf -oL cat .env'; do
  check "guard: $c denied" '"deny"' "$(guard_bash "$c")"
done
for c in 'sudo -u root ls' 'timeout 10 npm test' 'sudo -u root cat notes.txt' 'timeout 10 cat notes.txt' \
         'nice -n 10 make' 'ionice -c 3 rsync -a src dst' 'ionice -c 3 -p 1234' 'stdbuf -oL tail -f app.log' \
         'chrt -f 10 ./server' 'chrt -p 10 1234' 'sudo -H npm install' 'timeout --preserve-status 30 npm run build'; do
  check "guard: $c passes" '' "$(guard_bash "$c")"
done

# Follow-up 2, wrapper review: the positional comes after -- too; long options match by unambiguous prefix
# (an exact name wins); chrt's priority is skipped only when it is a number. timeout always takes a
# DURATION, so the word there is skipped whatever it is: a word that isn't one makes timeout fail
# before it runs anything, so `timeout cat .env` reads nothing and passes.
for c in 'timeout -- 10 cat .env' 'chrt -- 10 cat .env' 'timeout -k 1 -- 10s cat .env' \
         'sudo --us root cat .env' 'sudo --use=root cat .env' 'sudo --gr wheel cat .env' 'sudo --login cat .env' \
         'sudo --login-c staff cat .env' 'nice --adj 5 cat .env' 'nice --a 5 cat .env' \
         'timeout --sig KILL 10 cat .env' 'timeout --k 5 10 cat .env' 'timeout --pre 10 cat .env' \
         'ionice --classd 4 cat .env' 'stdbuf --out L cat .env' 'stdbuf --i 0 cat .env' \
         'chrt --sched-r 100 -d 0 cat .env' 'chrt --fi 10 cat .env' 'chrt cat .env' 'chrt -f cat .env' \
         'timeout 1.5m cat .env' 'timeout .5 cat .env' 'timeout 2d cat .env' \
         'timeout inf cat .env' 'timeout infinity cat .env' 'timeout 1e3 cat .env' 'timeout -s KILL inf cat .env' \
         'nice --10 cat .env' 'nice -+5 cat .env'; do
  check "guard: $c denied" '"deny"' "$(guard_bash "$c")"
done
for c in 'timeout -- 10 npm test' 'chrt -f 10 make' 'sudo --us root ls' 'nice --adj 5 make' 'timeout 1.5m npm test' \
         'timeout cat .env' 'timeout -s KILL cat .env' 'timeout -- cat .env'; do
  check "guard: $c passes" '' "$(guard_bash "$c")"
done

# Closing commit: a deny names the shallowest dotenv it reads, then the first by name, whatever order
# find walks the folders in
gd_sh="$tmp/guard-shallow"; mkdir -p "$gd_sh/b" "$gd_sh/a/deep" "$gd_sh/zz"
for f in .env b/.env a/deep/.env zz/.env; do printf 'A=1\n' > "$gd_sh/$f"; done
check "guard: grep -rn names the shallowest dotenv" "read ./.env," "$(guard_bash 'grep -rn KEY .' "$gd_sh" | grep -o 'read [^ ]*')"
rm "$gd_sh/.env"
check "guard: at one depth, the first by name" "read ./b/.env," "$(guard_bash 'grep -rn KEY .' "$gd_sh" | grep -o 'read [^ ]*')"
check "guard: a deeper one only when nothing is shallower" "read a/deep/.env," "$(guard_bash 'grep -rn KEY a' "$gd_sh" | grep -o 'read [^ ]*')"

# Closing commit: with SIGPIPE ignored (as on CI runners), a writer that feeds git never prints "Broken
# pipe" when git stops reading early: a big list of paths outside cwd's repository, or cwd in no repository
[ "$win" = 1 ] && skip_begin "Git Bash: paths past the 260-character limit"
gp_out=; : > "$tmp/gp.err"
if [ "$win" = 0 ]; then
  gp_in="$tmp/gp-in"; mkdir -p "$gp_in"; git -C "$gp_in" init -q
  l200=$(head -c 200 /dev/zero | tr '\0' d); l240=$(head -c 240 /dev/zero | tr '\0' k)
  gp_sib="$tmp/$l200/gp-sib"; mkdir -p "$gp_sib"; git -C "$gp_sib" init -q; printf '*.env\n' > "$gp_sib/.gitignore"
  i=1; while [ $i -le 300 ]; do : > "$gp_sib/$l240$i.env"; i=$((i+1)); done      # about 150 KB of paths for git
  gp_out=$( (trap '' PIPE; guard_bash "rg --hidden KEY $gp_sib" "$gp_in" 2>"$tmp/gp.err") )
fi
check "guard: SIGPIPE ignored, 300 long paths outside cwd's repo: no stderr" '' "$(cat "$tmp/gp.err")"
check "guard: ...and the ignored dotenvs pass" '' "$gp_out"
skip_end
check "guard: SIGPIPE ignored, 40 repos in no repository: no stderr" '' "$( (trap '' PIPE; guard_bash 'rg --hidden KEY' "$ws40" 2>&1 >/dev/null) )"

# Closing commit: repo_top resolves .. by name before it walks up, so ../sib is never asked of the repo
# the search started in. Here P ignores *.env; b is a repo inside it, and sib a plain folder beside b.
pp="$tmp/pp"; mkdir -p "$pp/w/b" "$pp/w/sib/sub"; git -C "$pp" init -q; git -C "$pp/w/b" init -q
printf '*.env\n' > "$pp/.gitignore"; printf 'A=1\n' > "$pp/w/sib/sub/app.env"
check "guard: ../sib under an outer repo that ignores it passes" '' "$(guard_bash 'rg --hidden KEY ../sib' "$pp/w/b")"
check "guard: ../sib/sub too" '' "$(guard_bash 'rg --hidden KEY ../sib/sub' "$pp/w/b")"
rm "$pp/.gitignore"
check "guard: ../sib once the outer repo doesn't ignore it is denied" '"deny"' "$(guard_bash 'rg --hidden KEY ../sib' "$pp/w/b")"

# Closing commit: gtimeout (GNU timeout under Homebrew's name) has timeout's grammar; doas's -u, -C and
# -a take an operand
for c in 'gtimeout 10 cat .env' 'gtimeout -s KILL 10 cat .env' 'gtimeout --kill-after=5 10 cat .env' \
         'gtimeout --sig TERM 10 cat .env' 'gtimeout -- 10 cat .env' 'gtimeout inf cat .env' \
         'doas -u root cat .env' 'doas -uroot cat .env' 'doas -n -u root cat .env' 'doas -nu root cat .env' \
         'doas -C /etc/doas.conf cat .env' 'doas -a bsdauth cat .env' 'doas -- cat .env' 'doas cat .env' \
         'doas -u root gtimeout 10 grep KEY .env'; do
  check "guard: $c denied" '"deny"' "$(guard_bash "$c")"
done
for c in 'gtimeout 10 npm test' 'gtimeout cat .env' 'doas -u root ls' 'doas -C /etc/doas.conf ls' 'doas -u root cat notes.txt'; do
  check "guard: $c passes" '' "$(guard_bash "$c")"
done

# Closing commit: repo_top resolves a folder physically, so link/../sib is the sib beside the link's target,
# in that repository, as the system opens it. Here cwd's repo C ignores *.env and O doesn't.
skip_if_nosym
lk="$tmp/lk"; mkdir -p "$lk/C" "$lk/O/inner" "$lk/O/sib"; git -C "$lk/C" init -q; git -C "$lk/O" init -q
printf '*.env\n' > "$lk/C/.gitignore"; printf 'A=1\n' > "$lk/O/sib/app.env"; ln -s "$lk/O/inner" "$lk/C/link"
check "guard: link/../sib in a repo that doesn't ignore it is denied" '"deny"' "$(guard_bash 'rg --hidden KEY link/../sib' "$lk/C")"
printf '*.env\n' > "$lk/O/.gitignore"; rm "$lk/C/.gitignore"
# CI run 8: on Git Bash, cd -P and pwd -W resolve an MSYS native symlink followed by .. differently, and
# the guard denies here (the safe direction). docs/secrets.md lists it as a known limit.
[ "$win" = 1 ] && skip_begin "symlink + .. resolves differently under MSYS; the guard denies"
check "guard: link/../sib in a repo that ignores it passes" '' "$(guard_bash 'rg --hidden KEY link/../sib' "$lk/C")"
skip_end

# Windows multi-repo (CI run 7): each repository's check-ignore gets paths relative to its top, which don't
# depend on the path form. The fake git acts like git.exe did there: an absolute path on check-ignore
# --stdin is never reported as ignored; everything else goes to the real git.
realgit=$(command -v git); absgit="$tmp/absgit"; mkdir -p "$absgit"
cat > "$absgit/git" <<EOF
#!/usr/bin/env bash
ci=0; si=0
for a in "\$@"; do case "\$a" in check-ignore) ci=1 ;; --stdin) si=1 ;; esac; done
if [ \$ci = 1 ] && [ \$si = 1 ]; then
  ps=(); abs=0
  while IFS= read -r -d '' p; do ps+=("\$p"); case "\$p" in /*|?:/*) abs=1 ;; esac; done
  [ \$abs = 1 ] && exit 1
  [ \${#ps[@]} -gt 0 ] || exit 1
  printf '%s\0' "\${ps[@]}" | "$realgit" "\$@"; exit \$?
fi
exec "$realgit" "\$@"
EOF
chmod +x "$absgit/git"
wr="$tmp/wr"; mkdir -p "$wr/ws/repo/sub/dir" "$wr/a" "$wr/b"
git -C "$wr/ws/repo" init -q; git -C "$wr/a" init -q; git -C "$wr/b" init -q
printf '.env\n/sub/dir/app.env\n' > "$wr/ws/repo/.gitignore"; printf 'A=1\n' > "$wr/ws/repo/.env"; printf 'A=1\n' > "$wr/ws/repo/sub/dir/app.env"
printf '.env\n' > "$wr/b/.gitignore"; printf 'A=1\n' > "$wr/b/.env"
check "guard: the fake git ignores no absolute path" '' "$(cd "$wr/ws/repo" && printf '%s\0' "$wr/ws/repo/.env" | PATH="$absgit:$PATH" git check-ignore -z --stdin)"
check "guard: the fake git answers a relative path" '.env' "$(cd "$wr/ws/repo" && printf '%s\0' .env | PATH="$absgit:$PATH" git check-ignore -z --stdin | tr '\0' '\n')"
check "guard: relative to the top: a non-git workspace's repo, top-anchored rule" '' "$(PATH="$absgit:$PATH" guard_bash 'rg --hidden KEY' "$wr/ws")"
check "guard: relative to the top: a sibling repo through ../" '' "$(PATH="$absgit:$PATH" guard_bash 'rg --hidden KEY ../b' "$wr/a")"
check "guard: relative to the top: a sibling repo by absolute path" '' "$(PATH="$absgit:$PATH" guard_bash "rg --hidden KEY $(wpath "$wr/b")" "$wr/a")"
check "guard: relative to the top, with GIT_CEILING_DIRECTORIES set" '' "$(GIT_CEILING_DIRECTORIES="$tmp/nowhere" PATH="$absgit:$PATH" guard_bash 'rg --hidden KEY' "$wr/ws")"
# answers stay per repository: r1 ignores its .env, r2 doesn't, and both are .env relative to their top
w2="$tmp/w2"; mkdir -p "$w2/r1" "$w2/r2"; git -C "$w2/r1" init -q; git -C "$w2/r2" init -q
printf '.env\n' > "$w2/r1/.gitignore"; printf 'A=1\n' > "$w2/r1/.env"; printf 'A=1\n' > "$w2/r2/.env"
check "guard: one repo's ignore rule doesn't cover another's .env" 'r2/.env' "$(guard_bash 'rg --hidden KEY' "$w2" | grep -o 'r2/\.env')"
check "guard: ...the same through the fake git" 'r2/.env' "$(PATH="$absgit:$PATH" guard_bash 'rg --hidden KEY' "$w2" | grep -o 'r2/\.env')"

# Nested repos answer for their own dotenvs: cwd is in the outer repo, which ignores .env; in/ is a repo of
# its own that doesn't. rg reads in/.env, so the outer repo's answer must not cover it.
ns="$tmp/nest-o"; mkdir -p "$ns/in"; git -C "$ns" init -q; git -C "$ns/in" init -q
printf '.env\n' > "$ns/.gitignore"; printf 'A=1\n' > "$ns/.env"; printf 'A=1\n' > "$ns/in/.env"
check "guard: a nested repo's unignored .env is denied though the outer repo ignores .env" 'in/.env' "$(guard_bash 'rg --hidden KEY' "$ns" | grep -o 'in/\.env')"
check "guard: ...and when the nested repo is the root searched" '"deny"' "$(guard_bash 'rg --hidden KEY in' "$ns")"
check "guard: ...and with GIT_DIR set to the outer repo" 'in/.env' "$(GIT_DIR="$(wpath "$ns/.git")" guard_bash 'rg --hidden KEY' "$ns" | grep -o 'in/\.env')"
check "guard: ...and with GIT_WORK_TREE set too" 'in/.env' "$(GIT_DIR="$(wpath "$ns/.git")" GIT_WORK_TREE="$(wpath "$ns")" guard_bash 'rg --hidden KEY' "$ns" | grep -o 'in/\.env')"
# the reverse: the nested repo ignores its .env, the outer repo has no rule (and no .env of its own)
nr="$tmp/nest-r"; mkdir -p "$nr/in"; git -C "$nr" init -q; git -C "$nr/in" init -q
printf '.env\n' > "$nr/in/.gitignore"; printf 'A=1\n' > "$nr/in/.env"
check "guard: a nested repo's ignored .env passes though the outer repo has no rule" '' "$(guard_bash 'rg --hidden KEY' "$nr")"
check "guard: ...and when the nested repo is the root searched" '' "$(guard_bash 'rg --hidden KEY in' "$nr")"
check "guard: ...and with GIT_DIR set to the outer repo" '' "$(GIT_DIR="$(wpath "$nr/.git")" guard_bash 'rg --hidden KEY' "$nr")"

# A stray or invalid .git doesn't let a parent repository answer: git is asked with GIT_CEILING_DIRECTORIES
# at the parent of each top, so it can't climb above it. P ignores .env; fkfile has a .git file that is no
# gitfile, fkdir an empty .git folder (git would skip it and climb to P).
fk="$tmp/fk-P"; mkdir -p "$fk/fkfile" "$fk/fkdir/.git"; git -C "$fk" init -q; printf '.env\n' > "$fk/.gitignore"
printf 'not a repository\n' > "$fk/fkfile/.git"; printf 'A=1\n' > "$fk/fkfile/.env"; printf 'A=1\n' > "$fk/fkdir/.env"
check "guard: a folder with a fake .git file inside a repo that ignores .env is denied" '"deny"' "$(guard_bash 'rg --hidden KEY fkfile' "$fk")"
check "guard: a folder with an empty .git folder inside a repo that ignores .env is denied" '"deny"' "$(guard_bash 'rg --hidden KEY fkdir' "$fk")"
check "guard: ...and when the search starts inside it" '"deny"' "$(guard_bash 'rg --hidden KEY' "$fk/fkdir")"
check "guard: ...and with the developer's own GIT_CEILING_DIRECTORIES set" '"deny"' "$(GIT_CEILING_DIRECTORIES="$tmp/nowhere" guard_bash 'rg --hidden KEY fkdir' "$fk")"

printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skipped"
[ "$fail" -eq 0 ]
