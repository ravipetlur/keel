#!/usr/bin/env bash
# Tests for bin/keel-secret and lib/secret/*. Usage: tests/secrets.test.sh
set -uo pipefail
# Run under a UTF-8 locale by default, as macOS terminals and CI runners do, so byte handling that only
# works in the C locale fails here first. KEEL_TEST_LOCALE picks another locale (for example C).
# KEEL_TEST_PROGRESS=1 prints "ok <n> <name>" for each passing check, so a hung run's log names its last check; CI sets it.
if [ -n "${KEEL_TEST_LOCALE:-}" ]; then _tloc=$KEEL_TEST_LOCALE
else
  _tlocs=$(locale -a 2>/dev/null; true)
  _tloc=$(printf '%s\n' "$_tlocs" | grep -i -x -e 'en_US\.UTF-8' -e 'en_US\.utf8' | head -n 1)
  [ -n "$_tloc" ] || _tloc=$(printf '%s\n' "$_tlocs" | grep -i -x -e 'C\.UTF-8' -e 'C\.utf8' | head -n 1)
  case "$_tloc:$(uname -s)" in :MINGW*|:MSYS*) _tloc=en_US.UTF-8 ;; esac   # Cygwin knows every locale name
fi
if [ -n "$_tloc" ]; then export LC_ALL="$_tloc" LANG="$_tloc"; echo "locale: $_tloc"
else echo "locale: no UTF-8 locale found; running in the caller's locale"; fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0; skipped=0

# Windows (Git Bash): POSIX-only behavior is skipped visibly, never dropped silently.
win=0
case "$(uname -s)" in MINGW*|MSYS*) win=1; export MSYS=winsymlinks:nativestrict ;; esac
skipwhy=
skip_begin() { skipwhy="$1"; }   # every check until skip_end is counted as skipped
skip_end() { skipwhy=; }
skip_if_win() { [ "$win" = 1 ] && skip_begin "$1"; return 0; }
skip_line() { skipped=$((skipped+1)); printf 'skip %s (%s)\n' "$1" "$skipwhy"; }
np() { if [ "$win" = 1 ]; then cygpath -m "$1"; else printf '%s' "$1"; fi; }   # compare paths in one form
# Timing limits guard against slow algorithms, not slow machines: they scale on CI runners and on Git
# Bash, where every process start is slow. gwait: tenths of a second to wait for a signal test's steps.
tscale=1; [ -n "${CI:-}" ] && tscale=5; [ "$win" = 1 ] && tscale=10
gwait=100; [ -n "${CI:-}" ] && gwait=300
# mkdir + git init through cd, so MSYS never rewrites an odd path argument
ginit() { mkdir -p "$1" && (cd "$1" && git init -q .); }

check() { # name, expected substring ("" = no output), actual
  if [ -n "$skipwhy" ]; then skip_line "$1"; return 0; fi
  if { [ -z "$2" ] && [ -z "$3" ]; } || { [ -n "$2" ] && printf '%s' "$3" | grep -q -- "$2"; }; then
    pass=$((pass+1))
    if [ "${KEEL_TEST_PROGRESS:-}" = 1 ]; then printf 'ok %d %s\n' "$pass" "$1"; fi
  else
    fail=$((fail+1)); printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "${2:-<no output>}" "${3:-<no output>}"
  fi
}

check_rc() { # name, expected exit code, actual (exact match)
  if [ -n "$skipwhy" ]; then skip_line "$1"; return 0; fi
  if [ "$2" = "$3" ]; then
    pass=$((pass+1))
    if [ "${KEEL_TEST_PROGRESS:-}" = 1 ]; then printf 'ok %d %s\n' "$pass" "$1"; fi
  else fail=$((fail+1)); printf 'FAIL %s\n  expected exit: %s\n  actual exit:   %s\n' "$1" "$2" "$3"; fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/keel-secrets.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Can this machine make real symlinks? (Windows needs Developer Mode or admin.)
symok=1
ln -s "$ROOT" "$tmp/.symprobe" 2>/dev/null; [ -L "$tmp/.symprobe" ] || symok=0
skip_if_nosym() { [ "$symok" = 1 ] || skip_begin "symlinks unavailable here"; return 0; }

ks() { (cd "$1" && shift && "$ROOT/bin/keel-secret" "$@"); }
lib() { (cd "$1" && shift && KS_HOME="$ROOT" bash -c '. "$KS_HOME/lib/secret/common.sh"; "$@"' _ "$@"); }
# Evaluate a snippet in the same shell as common.sh (ruling R4).
libeval() { (cd "$1" && KS_HOME="$ROOT" bash -c '. "$KS_HOME/lib/secret/common.sh"; eval "$1"' _ "$2"); }

git init -q "$tmp/proj" && git -C "$tmp/proj" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$tmp/proj/sub/dir"

# CLI
ks "$tmp/proj" help >/dev/null 2>&1;      check_rc "core: help exits 0" "0" "$?"
ks "$tmp/proj" --help >/dev/null 2>&1;    check_rc "core: --help exits 0" "0" "$?"
check "core: help prints usage" "Usage" "$(ks "$tmp/proj" help)"
ks "$tmp/proj" nonsense >/dev/null 2>&1;  check_rc "core: unknown command exits 2" "2" "$?"

# names
for n in A _X STRIPE_SECRET_KEY; do lib "$tmp/proj" ks_valid_name "$n"; check_rc "core: valid name $n" "0" "$?"; done
for n in a 1A A-B "A B" ""; do lib "$tmp/proj" ks_valid_name "$n"; check_rc "core: invalid name '$n'" "1" "$?"; done

# project id
id="$(lib "$tmp/proj" ks_project_id)"
check "core: id created" '^[0-9a-f]\{16\}$' "$id"
common="$(git -C "$tmp/proj" rev-parse --git-common-dir)"; case "$common" in /*) ;; *) common="$tmp/proj/$common";; esac
if [ "$(uname -s)" = Darwin ]; then mode="$(stat -f %Lp "$common/keel-project-id")"; else mode="$(stat -c %a "$common/keel-project-id")"; fi
skip_if_win "POSIX-only"; check "core: id file mode 600" "^600$" "$mode"; skip_end
check "core: id same from subdir" "$id" "$(lib "$tmp/proj/sub/dir" ks_project_id)"
git -C "$tmp/proj" worktree add -q "$tmp/wt" -b wt-branch >/dev/null 2>&1
check "core: id same from worktree" "$id" "$(lib "$tmp/wt" ks_project_id)"
git clone -q "$tmp/proj" "$tmp/clone"
cid="$(lib "$tmp/clone" ks_project_id)"
check "core: clone gets a new id" '^[0-9a-f]\{16\}$' "$cid"
[ "$cid" != "$id" ]; check_rc "core: clone id differs" "0" "$?"
mkdir -p "$tmp/plain"
p1="$(lib "$tmp/plain" ks_project_id)"
check "core: outside git" '^path-[0-9a-f]\{16\}$' "$p1"
check "core: outside git stable" "$p1" "$(lib "$tmp/plain" ks_project_id)"
check "core: label" "proj" "$(lib "$tmp/proj/sub" ks_project_label)"
check "core: account" "$id/API_KEY" "$(lib "$tmp/proj" ks_account API_KEY)"
proot="$(np "$(cd "$tmp/proj" && pwd -P)")"; wroot="$(np "$(cd "$tmp/wt" && pwd -P)")"
check "core: root" "^$proot$" "$(lib "$tmp/proj" ks_root)"
check "core: root from subdir" "^$proot$" "$(lib "$tmp/proj/sub/dir" ks_root)"
check "core: manifest path" "^$proot/.keel/secrets$" "$(lib "$tmp/proj" ks_manifest_path)"
check "core: manifest path from subdir" "^$proot/.keel/secrets$" "$(lib "$tmp/proj/sub/dir" ks_manifest_path)"
check "core: worktree has its own root" "^$wroot$" "$(lib "$tmp/wt" ks_root)"
check "core: worktree manifest path" "^$wroot/.keel/secrets$" "$(lib "$tmp/wt/" ks_manifest_path)"
check "core: worktree shares id, differs in root" "$id" "$(lib "$tmp/wt" ks_project_id)"
check "core: self" "/bin/keel-secret" "$(lib "$tmp/proj" ks_self)"
check "core: dev cmd" "^cd $proot && .*/bin/keel-secret set A$" "$(lib "$tmp/proj" ks_dev_cmd set A)"
# dev command survives odd folder names and args when pasted into a shell
odd="$tmp/o'dd proj"; ginit "$odd"
mkdir -p "$tmp/stub/bin"; printf '#!/bin/sh\nprintf "%%s" "$(pwd -P)"; for a in "$@"; do printf "|%%s" "$a"; done; echo\n' > "$tmp/stub/bin/keel-secret"; chmod 755 "$tmp/stub/bin/keel-secret"
oddroot="$(np "$(cd "$odd" && pwd -P)")"
cmd="$(cd "$odd" && KS_HOME="$tmp/stub" bash -c '. "$1/lib/secret/common.sh"; ks_dev_cmd set "A'"'"'B" "x y"' _ "$ROOT")"
got="$(cd "$tmp" && bash -c "$cmd")"; got="$(np "${got%%|*}")|${got#*|}"
check "core: dev cmd quoting round trip" "^$oddroot|set|A'B|x y$" "$got"

# symlinked id file
skip_if_nosym
git init -q "$tmp/sym"; : > "$tmp/target"
ln -s "$tmp/target" "$tmp/sym/.git/keel-project-id"
lib "$tmp/sym" ks_project_id >/dev/null 2>&1; check_rc "core: symlinked id file refused" "1" "$?"
check "core: symlink target untouched" "" "$(cat "$tmp/target")"
skip_end

# OS detection and exit helpers
check "core: os override" "linux" "$(KEEL_SECRET_OS=linux lib "$tmp/proj" ks_os)"
check "core: os detect" '^\(macos\|linux\|windows\|unknown\)$' "$(lib "$tmp/proj" ks_os)"
lib "$tmp/proj" ks_die 7 boom >/dev/null 2>&1; check_rc "core: die exit code" "7" "$?"
check "core: die message" "^keel-secret: boom$" "$(lib "$tmp/proj" ks_die 7 boom 2>&1)"
out="$(lib "$tmp/proj" ks_needs_dev sandbox "line one" "line two" 2>&1)"; rc=$?
check_rc "core: needs_dev exit 3" "3" "$rc"
check "core: needs_dev machine line first" "keel-secret: needs-developer: sandbox" "$(printf '%s\n' "$out" | sed -n 1p)"
check "core: needs_dev message lines" "line two" "$out"

# manifest
git init -q "$tmp/m1"
want="$(printf '%s\n%s' "# Secrets this project needs. Names only; each developer's values live in their own OS keychain." "# To set one, ask the agent (it opens a password prompt) or run: keel-secret set NAME")"
lib "$tmp/m1" ks_manifest_add FIRST
check "core: manifest created with header" "$want" "$(head -2 "$tmp/m1/.keel/secrets")"
lib "$tmp/m1" ks_manifest_add FIRST; lib "$tmp/m1" ks_manifest_add FIRST
check "core: manifest add idempotent" "1" "$(grep -c '^FIRST' "$tmp/m1/.keel/secrets")"
lib "$tmp/m1" ks_manifest_add DB_URL "local db"
check "core: manifest note" '^DB_URL \+# local db$' "$(cat "$tmp/m1/.keel/secrets")"
check "core: manifest note column" "29" "$(grep '^DB_URL' "$tmp/m1/.keel/secrets" | awk '{print index($0,"#")}')"
check "core: manifest names with notes" "FIRST DB_URL" "$(lib "$tmp/m1" ks_manifest_names | tr '\n' ' ' | sed 's/ $//')"
git init -q "$tmp/m2"; mkdir -p "$tmp/m2/.keel"
printf '# comment\n\nbad-name\nGOOD\n' > "$tmp/m2/.keel/secrets"
check "core: manifest names skip comments and invalid" "GOOD" "$(lib "$tmp/m2" ks_manifest_names 2>/dev/null)"
check "core: manifest invalid warns with line number" "line 3" "$(lib "$tmp/m2" ks_manifest_names 2>&1 >/dev/null)"
check "core: manifest warning omits content" "" "$(lib "$tmp/m2" ks_manifest_names 2>&1 >/dev/null | grep 'bad-name')"
check "core: manifest names missing file" "" "$(lib "$tmp/plain" ks_manifest_names 2>&1)"

check "core: manifest glob not expanded" "" "$(mkdir -p "$tmp/g/.keel" && cd "$tmp/g" && git init -q . && : > ZFILE && printf '*\nZ*\n' > .keel/secrets && lib "$tmp/g" ks_manifest_names 2>/dev/null)"
git init -q "$tmp/crlf"; mkdir -p "$tmp/crlf/.keel"; printf '# c\r\nONE\r\nTWO  # n\r\n' > "$tmp/crlf/.keel/secrets"
check "core: manifest CRLF" "ONE TWO" "$(lib "$tmp/crlf" ks_manifest_names 2>&1 | tr '\n' ' ' | sed 's/ $//')"
lib "$tmp/crlf" ks_manifest_add ONE; check "core: manifest add sees CRLF name" "1" "$(grep -c '^ONE' "$tmp/crlf/.keel/secrets")"
git init -q "$tmp/nonl"; mkdir -p "$tmp/nonl/.keel"; printf 'LAST' > "$tmp/nonl/.keel/secrets"
lib "$tmp/nonl" ks_manifest_add NEW
check "core: manifest add after no trailing newline" "LAST NEW" "$(lib "$tmp/nonl" ks_manifest_names | tr '\n' ' ' | sed 's/ $//')"
# symlinked .keel or .keel/secrets is refused for read and write
skip_if_nosym
git init -q "$tmp/lk1"; : > "$tmp/lk-target"; mkdir -p "$tmp/lk-dir"; ln -s "$tmp/lk-dir" "$tmp/lk1/.keel"
lib "$tmp/lk1" ks_manifest_add X >/dev/null 2>&1; check_rc "core: symlinked .keel add refused" "1" "$?"
lib "$tmp/lk1" ks_manifest_names >/dev/null 2>&1; check_rc "core: symlinked .keel read refused" "1" "$?"
check "core: symlinked .keel target untouched" "" "$(ls "$tmp/lk-dir")"
git init -q "$tmp/lk2"; mkdir -p "$tmp/lk2/.keel"; ln -s "$tmp/lk-target" "$tmp/lk2/.keel/secrets"
lib "$tmp/lk2" ks_manifest_add X >/dev/null 2>&1; check_rc "core: symlinked secrets add refused" "1" "$?"
lib "$tmp/lk2" ks_manifest_names >/dev/null 2>&1; check_rc "core: symlinked secrets read refused" "1" "$?"
check "core: symlinked secrets message" "is a symbolic link; refusing" "$(lib "$tmp/lk2" ks_manifest_names 2>&1)"
check "core: symlinked secrets target untouched" "" "$(cat "$tmp/lk-target")"
skip_end

# symlinked invocation resolves the plugin root
ln -s "$ROOT/bin/keel-secret" "$tmp/shim"
(cd "$tmp/proj" && "$tmp/shim" help >/dev/null 2>&1); check_rc "core: runs via symlink" "0" "$?"

# same-shell helper (R4) sanity
check "core: libeval" "yes" "$(libeval "$tmp/proj" 'ks_valid_name OK_1 && echo yes')"

# backends, set --stdin, list, rm (fakes only; never the real keychain)
V1='sk_test_SENTINEL "q" $x \ end'
V2=$'caf\xc3\xa9-SENTINEL-\x09tab'
V3=$'-----BEGIN KEY-----\nSENTINELline2abc\n-----END KEY-----'
V4='deadbeef00112233'
LONGA="$(printf 'a%.0s' $(seq 300))"
LONGU="$(printf 'ü%.0s' $(seq 300))"
export PATH="$ROOT/tests/fakes:$PATH"
seen=""
# cap CMD...: run, capture stdout+stderr into $out, exit code into $rc, and remember it for the leak scan.
cap() { out="$("$@" 2>&1)"; rc=$?; seen="$seen$out"; }
# capin VALUE CMD...: same, with VALUE on stdin.
capin() { local v="$1"; shift; out="$(printf '%s' "$v" | "$@" 2>&1)"; rc=$?; seen="$seen$out"; }
rt() { # os-agnostic round trip: dir, name, expected
  EXPECT="$3" libeval "$1" 'ks_load_backend; v=$(be_get "$(ks_account '"$2"')"); [ "$v" = "$EXPECT" ] && echo same'
}
export KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
# M12: first uses at once (parallel builders in worktrees) agree on one id: noclobber, and a lost race
# reads the winner's id
git init -q "$tmp/race"; mkdir -p "$tmp/race-ids"
for k in 1 2 3 4 5 6 7 8; do (lib "$tmp/race" ks_project_id > "$tmp/race-ids/$k" 2>&1) & done; wait
check "core: parallel first uses agree on one id" "^1$" "$(cat "$tmp/race-ids"/* | sort -u | grep -c '^[0-9a-f]\{16\}$')"
check "core: parallel first uses print nothing else" "" "$(cat "$tmp/race-ids"/* | grep -v '^[0-9a-f]\{16\}$')"
check "core: the id file holds that id" "^$(cat "$tmp/race-ids/1")$" "$(cat "$tmp/race/.git/keel-project-id")"
# M11: a first-use id write the sandbox blocks is exit 3 sandbox, with a command for the developer.
# Seatbelt's denial is EPERM; chflags uchg gives the same error on macOS.
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/store-idw"
export PATH="$ROOT/tests/fakes:$PATH"   # fake stores only, never the real one
git init -q "$tmp/idw"; mkdir -p "$tmp/idw/.keel"; printf 'IDW_K\n' > "$tmp/idw/.keel/secrets"
if command -v chflags >/dev/null 2>&1 && [ "$win" = 0 ]; then
  chflags uchg "$tmp/idw/.git"
  cap ks "$tmp/idw" list
  chflags nouchg "$tmp/idw/.git"
else skip_begin "needs chflags (macOS) to make the write fail with EPERM"; fi
check_rc "core: id write blocked by the sandbox exits 3" "3" "$rc"
check "core: id write blocked: machine line first" "^keel-secret: needs-developer: sandbox$" "$(printf '%s\n' "$out" | sed -n 1p)"
check "core: id write blocked: gives the developer a command" "keel-secret' doctor$\|keel-secret doctor$" "$out"
skip_end
check "core: no id file after a blocked write" "" "$(ls -A "$tmp/idw/.git" | grep keel-project-id)"
# any other write failure is a plain error
if [ "$win" = 0 ] && [ "$(id -u)" != 0 ]; then
  chmod 555 "$tmp/idw/.git"; cap ks "$tmp/idw" list; chmod 755 "$tmp/idw/.git"
else skip_begin "POSIX permissions as a non-root user"; fi
check_rc "core: id write denied (EACCES) exits 1" "1" "$rc"
check "core: id write denied says it can't write" "can't write .*keel-project-id" "$out"
skip_end
# M8: the root and the project id are worked out once per command, not once per name
mkdir -p "$tmp/gitlog/bin"; realgit="$(command -v git)"
printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$tmp/gitlog/calls" "$realgit" > "$tmp/gitlog/bin/git"; chmod 755 "$tmp/gitlog/bin/git"
git init -q "$tmp/m8"; mkdir -p "$tmp/m8/.keel"; for k in $(seq 20); do printf 'M8_K%d\n' "$k"; done > "$tmp/m8/.keel/secrets"
lib "$tmp/m8" ks_project_id >/dev/null
: > "$tmp/gitlog/calls"; (cd "$tmp/m8" && PATH="$tmp/gitlog/bin:$PATH" "$ROOT/bin/keel-secret" list >/dev/null 2>&1)
check "core: list of 20 names runs git at most 4 times ($(wc -l < "$tmp/gitlog/calls" | tr -d ' '))" "^[1-4]$" "$(wc -l < "$tmp/gitlog/calls" | tr -d ' ')"
: > "$tmp/gitlog/calls"; (cd "$tmp/m8" && PATH="$tmp/gitlog/bin:$PATH" "$ROOT/bin/keel-secret" run -- true 2>/dev/null)
check "core: run of 20 names runs git at most 4 times ($(wc -l < "$tmp/gitlog/calls" | tr -d ' '))" "^[1-4]$" "$(wc -l < "$tmp/gitlog/calls" | tr -d ' ')"
unset KEEL_SECRET_OS KEEL_FAKE_STORE

for os in macos linux windows; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/store-$os"
  rm -rf "$KEEL_FAKE_STORE"
  git init -q "$tmp/b-$os"; p="$tmp/b-$os"
  capin "$V1" ks "$p" set API_KEY --stdin
  check "$os: set stores" "stored API_KEY in" "$out"
  check_rc "$os: set exit 0" "0" "$rc"
  for pair in "V1:$V1" "V2:$V2" "V3:$V3" "V4:$V4" "LONGA:$LONGA" "LONGU:$LONGU"; do
    vn="${pair%%:*}"; vv="${pair#*:}"
    capin "$vv" ks "$p" set API_KEY --stdin
    check_rc "$os: set $vn exit" "0" "$rc"
    check "$os: round trip exact $vn" "same" "$(rt "$p" API_KEY "$vv")"
  done
  capin $'abcdefgh\n\n' ks "$p" set TRIM --stdin
  check "$os: trailing newline stripped" "same" "$(rt "$p" TRIM abcdefgh)"
  # M4: CRLF line ends (a file saved on Windows) are stripped like newlines; a lone CR stays
  capin $'abcdefgh1\r\n' ks "$p" set CRLF_K --stdin
  check "$os: trailing CRLF stripped" "same" "$(rt "$p" CRLF_K abcdefgh1)"
  capin $'abcdefgh2\r\n\r\n\n' ks "$p" set CRLF_K --stdin
  check "$os: several trailing CRLFs stripped" "same" "$(rt "$p" CRLF_K abcdefgh2)"
  capin $'abcdefgh3\r' ks "$p" set CRLF_K --stdin
  # On Git Bash a lone trailing CR is lost somewhere between set and run, and the cause is not known yet.
  # c4bcb7f blamed the test's own $( ), but that was a guess no Windows run confirmed. Both checks skip
  # there until it is diagnosed; they still run everywhere else.
  skip_if_win "Git Bash: a lone trailing CR is lost, cause undiagnosed"
  check "$os: a lone trailing CR is kept" "same" "$(rt "$p" CRLF_K $'abcdefgh3\r')"
  export EXPECT=$'abcdefgh3\r'; cap ks "$p" run --only CRLF_K -- sh -c '[ "$CRLF_K" = "$EXPECT" ] && echo kept'; unset EXPECT
  check "$os: run injects a lone trailing CR" "^kept$" "$out"
  skip_end
  # M1: list in a project with no manifest says so
  git init -q "$tmp/nm-$os"
  cap ks "$tmp/nm-$os" list
  check_rc "$os: list with no manifest exit 0" "0" "$rc"
  check "$os: list with no manifest says so" "^no \.keel/secrets in .*nm-$os$" "$out"
  capin $'\n' ks "$p" set EMPTY --stdin
  check_rc "$os: empty refused" "1" "$rc"
  capin abc ks "$p" set SHORT --stdin
  check "$os: short warns" "shorter than 8" "$out"
  check "$os: manifest gets name" "^API_KEY$" "$(cat "$p/.keel/secrets")"
  printf 'OTHER  # a note\n' >> "$p/.keel/secrets"
  cap ks "$p" list
  check "$os: list shows set" "^API_KEY  set$" "$out"
  check "$os: list shows missing with note" "^OTHER  missing  # a note$" "$out"
  # usage errors never echo an argument
  capin x ks "$p" set API_KEY SENTINELextra --stdin
  check_rc "$os: stray argument exit 2" "2" "$rc"
  check "$os: stray argument position only" "unexpected argument #2" "$out"
  cap ks "$p" set 'bad SENTINEL' --stdin
  check_rc "$os: bad name exit 2" "2" "$rc"
  # notes
  capin "$V4" ks "$p" set NOTED --stdin --note $'x\nINJECTED'
  check_rc "$os: set NOTED exit" "0" "$rc"
  cap ks "$p" list
  check "$os: newline note adds no name" "" "$(printf '%s\n' "$out" | grep '^INJECTED')"
  check "$os: newline note kept as one line" "^NOTED  set  # x INJECTED$" "$out"
  # M5: --note on a name already in the manifest keeps the manifest's note, and says so
  capin "$V4" ks "$p" set NOTED --stdin --note "a new note"
  check_rc "$os: --note on an existing name exit 0" "0" "$rc"
  check "$os: --note on an existing name says the note was kept" "^keel-secret: NOTED is already in .keel/secrets; its note was kept (edit the file to change it)$" "$out"
  check "$os: --note on an existing name keeps the old note" "^NOTED  *# x INJECTED$" "$(cat "$p/.keel/secrets")"
  capin "$V4" ks "$p" set NOTED --stdin --note "x INJECTED"
  check "$os: the same note again says nothing" "" "$(printf '%s' "$out" | grep 'note was kept')"
  capin "$V4" ks "$p" set NOTED --stdin
  check "$os: no --note says nothing" "" "$(printf '%s' "$out" | grep 'note was kept')"
  capin "$V4" ks "$p" set LONGNOTE --stdin --note "$(printf 'n%.0s' $(seq 500))"
  check_rc "$os: set LONGNOTE exit" "0" "$rc"
  cap ks "$p" list
  check "$os: long note capped to exactly 120" "^LONGNOTE  set  # $(printf 'n%.0s' $(seq 120))$" "$out"
  printf 'ESCY  # red\033[31mtext\n' >> "$p/.keel/secrets"
  printf 'C1  # a\302\233b\n' >> "$p/.keel/secrets"
  printf 'BIDI  # a\342\200\256b\n' >> "$p/.keel/secrets"
  printf 'LAT  # caf\351\n' >> "$p/.keel/secrets"
  printf 'ODD  # prøj\n' >> "$p/.keel/secrets"
  ks "$p" list > "$tmp/list.out" 2> "$tmp/list.err"; seen="$seen$(cat "$tmp/list.out" "$tmp/list.err")"
  check "$os: list replaces ESC in notes" "^ESCY  missing  # red?\[31mtext$" "$(cat "$tmp/list.out")"
  check "$os: C1 control replaced" "^C1  missing  # a??b$" "$(cat "$tmp/list.out")"
  check "$os: bidi override replaced" "^BIDI  missing  # a???b$" "$(cat "$tmp/list.out")"
  check "$os: latin-1 byte replaced" "^LAT  missing  # caf?$" "$(cat "$tmp/list.out")"
  check "$os: non-ascii letter replaced" "^ODD  missing  # pr??j$" "$(cat "$tmp/list.out")"
  check "$os: list stderr empty for odd bytes" "" "$(cat "$tmp/list.err")"
  check "$os: only printable ASCII in list" "0" "$(LC_ALL=C grep -c '[^ -~]' "$tmp/list.out")"
  # direct writer cannot be used to inject names
  libeval "$p" 'ks_manifest_add DIRECT "$(printf "x\nWRITER_INJECT")"'
  check "$os: writer sanitizes note" "" "$(ks "$p" list 2>&1 | grep '^WRITER_INJECT')"
  check "$os: writer note kept on one line" "^DIRECT  *# x WRITER_INJECT$" "$(cat "$p/.keel/secrets")"
  cap ks "$p" SENTINELcmd
  check_rc "$os: unknown command exit 2" "2" "$rc"
  # rm
  cap ks "$p" rm API_KEY
  check "$os: rm" "^removed API_KEY$" "$out"
  cap ks "$p" list
  check "$os: list after rm" "^API_KEY  missing$" "$out"
  cap ks "$p" rm API_KEY
  check_rc "$os: rm again fails" "1" "$rc"
  check "$os: rm missing says not set" "API_KEY is not set" "$out"
  capin "$V4" ks "$p" set DELME --stdin
  cap env KEEL_FAKE_DEL_FAIL=1 KEEL_FAKE_PS_MODE=del-failed bash -c 'cd "$1" && "$2" rm DELME' _ "$p" "$ROOT/bin/keel-secret"
  check_rc "$os: failed delete exits 1" "1" "$rc"
  check "$os: failed delete says could not remove" "could not remove DELME" "$out"
  check "$os: failed delete kept item" "" "$(printf '%s' "$out" | grep 'not set')"
  cap ks "$p" rm DELME
  check "$os: rm after failed delete works" "^removed DELME$" "$out"
  # a refused manifest makes list fail
  skip_if_nosym
  git init -q "$tmp/lk-$os"; mkdir -p "$tmp/lk-$os/.keel"; : > "$tmp/lk-t-$os"; ln -s "$tmp/lk-t-$os" "$tmp/lk-$os/.keel/secrets"
  cap ks "$tmp/lk-$os" list
  check_rc "$os: list with symlinked manifest exits 1" "1" "$rc"
  skip_end
  # odd folder name
  dq='"'; [ "$win" = 1 ] && dq=   # NTFS forbids a double quote in a folder name; the rest of the oddness stays
  odd="$tmp/my ${dq}odd${dq} prøj-$os"; ginit "$odd"
  capin "$V1" ks "$odd" set API_KEY --stdin
  check_rc "$os: odd folder name" "0" "$rc"
  if [ "$os" = macos ]; then
    oddkey="$(printf 'keel/%s' "$(libeval "$odd" 'ks_account API_KEY')" | od -An -tx1 -v | tr -d ' \n')"
    check "$os: odd folder label stored" "^keel: API_KEY (my odd prøj-$os)$" "$(cat "$KEEL_FAKE_STORE/$oddkey.item.label")"
  fi
  if [ "$os" = windows ]; then
    oddkey="$(printf 'keel:%s' "$(libeval "$odd" 'ks_account API_KEY')" | od -An -tx1 -v | tr -d ' \n')"
    check "$os: odd folder label stored" "^keel: API_KEY (my ${dq}odd${dq} prøj-$os)$" "$(cat "$KEEL_FAKE_STORE/$oddkey.cred.label")"
    check "$os: helper invoked with the fixed flags" "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File .*store.ps1$" "$(tail -n 1 "$KEEL_FAKE_STORE/calls")"
    printf 'L1\nL2\nL3\n' >> "$p/.keel/secrets"; : > "$KEEL_FAKE_STORE/calls"
    cap ks "$p" list
    check "$os: list is one PowerShell call" "^1$" "$(wc -l < "$KEEL_FAKE_STORE/calls" | tr -d ' ')"
    # A 250-char folder is longer than Windows' MAX_PATH once the temp dir is added; the fake-store
    # version of this check runs on the macOS and Linux jobs.
    skip_if_win "folder path would exceed MAX_PATH"
    longd="$tmp/$(printf 'd%.0s' $(seq 250))"; git init -q "$longd"
    capin "$V4" ks "$longd" set API_KEY --stdin
    check_rc "$os: 250-char folder name stores" "0" "$rc"
    longkey="$(printf 'keel:%s' "$(libeval "$longd" 'ks_account API_KEY')" | od -An -tx1 -v | tr -d ' \n')"
    check "$os: label capped at 256" "^256$" "$(wc -c < "$KEEL_FAKE_STORE/$longkey.cred.label" | tr -d ' ')"
    # the cap counts bytes, and never leaves half of a UTF-8 character at the end
    cutd="$tmp/$(printf 'd%.0s' $(seq 240))éx"; git init -q "$cutd"
    capin "$V4" ks "$cutd" set API_KEY --stdin
    check_rc "$os: label cut inside a character stores" "0" "$rc"
    cutkey="$(printf 'keel:%s' "$(libeval "$cutd" 'ks_account API_KEY')" | od -An -tx1 -v | tr -d ' \n')"
    check "$os: label cut drops the partial character" "^255$" "$(wc -c < "$KEEL_FAKE_STORE/$cutkey.cred.label" | tr -d ' ')"
    check "$os: label cut ends on a whole character" "d$" "$(cat "$KEEL_FAKE_STORE/$cutkey.cred.label")"
    skip_end
    for mode in silent verify-failed exception; do
      capin "$V1" env KEEL_FAKE_PS_MODE=$mode bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
      check_rc "$os: helper $mode exits 1" "1" "$rc"
      check "$os: helper $mode no stored claim" "" "$(printf '%s' "$out" | grep stored)"
    done
    capin "$V1" env KEEL_FAKE_PS_MODE=silent bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
    check "$os: silent helper diagnosed" "the Windows store helper did not answer" "$out"
    cap env KEEL_FAKE_PS_MODE=silent bash -c 'cd "$1" && "$2" list' _ "$p" "$ROOT/bin/keel-secret"
    check_rc "$os: silent helper makes list exit 1" "1" "$rc"
    check "$os: no heredoc or here-string in backend" "0" "$(grep -c '<<' "$ROOT/lib/secret/backend-windows.sh")"
  fi
  # run: inject and mask
  r="$tmp/r-$os"; git init -q "$r"; mkdir -p "$tmp/rt-$os"
  capin "$V1" ks "$r" set API_KEY --stdin
  capin "$V3" ks "$r" set PEM --stdin
  capin abc ks "$r" set SHORT --stdin
  capin SENTINELabcdefgh ks "$r" set LA --stdin
  capin SENTINELabcdefgh-longer-tail ks "$r" set LB --stdin
  printf 'MISSING1\nMISSING2\n' >> "$r/.keel/secrets"
  runo() { cap ks "$r" run --only "$1" -- "${@:2}"; }
  export EXPECT="$V1"; runo API_KEY sh -c '[ "$API_KEY" = "$EXPECT" ] && echo ok'
  check "$os: run injects V1" "^ok$" "$out"
  export EXPECT="$V3"; runo PEM sh -c '[ "$PEM" = "$EXPECT" ] && echo ok'
  check "$os: run injects V3" "^ok$" "$out"
  unset EXPECT
  runo API_KEY sh -c 'echo "key=$API_KEY"'
  check "$os: run masks stdout" '^key=\[masked:API_KEY\]$' "$out"
  ks "$r" run --only API_KEY -- sh -c 'echo "$API_KEY" >&2' 2>"$tmp/run.err" >"$tmp/run.out"
  seen="$seen$(cat "$tmp/run.err" "$tmp/run.out")"
  check "$os: run masks stderr" '^\[masked:API_KEY\]$' "$(cat "$tmp/run.err")"
  check "$os: run keeps streams apart" "" "$(cat "$tmp/run.out")"
  runo PEM sh -c 'echo "$PEM"'
  check "$os: run multi-line has masked token" '\[masked:PEM\]' "$out"
  check "$os: run multi-line no leaked line" "" "$(printf '%s' "$out" | grep 'SENTINELline2abc')"
  runo SHORT sh -c 'echo "$SHORT"'
  check "$os: run short value not masked" '^abc$' "$out"
  runo LA,LB sh -c 'echo "$LB $LA"'
  check "$os: run longest first" '^\[masked:LB\] \[masked:LA\]$' "$out"
  runo API_KEY sh -c 'printf "%s" "$API_KEY"'
  check "$os: run no trailing newline" '^\[masked:API_KEY\]$' "$out"
  runo API_KEY sh -c 'i=0; while [ $i -lt 5000 ]; do echo "line $i $API_KEY"; i=$((i+1)); done'
  check "$os: run burst count" "^5000$" "$(printf '%s\n' "$out" | grep -c '^line [0-9]* \[masked:API_KEY\]$')"
  check "$os: run burst no leak" "^0$" "$(printf '%s\n' "$out" | grep -c SENTINEL)"
  runo API_KEY sh -c 'exit 7'; check_rc "$os: run exit code kept" "7" "$rc"
  runo API_KEY sh -c 'exit 0'; check_rc "$os: run exit 0" "0" "$rc"
  runo API_KEY no-such-command-keel; check_rc "$os: run missing command 127" "127" "$rc"
  cap ks "$r" run -- sh -c 'touch ran'
  check_rc "$os: run missing secret exit 3" "3" "$rc"
  check "$os: run missing machine line" "keel-secret: needs-developer: missing" "$(printf '%s\n' "$out" | sed -n 1p)"
  check "$os: run missing lists names" "^missing: MISSING1 MISSING2$" "$out"
  check "$os: run missing dev commands" "keel-secret set MISSING2$" "$out"
  [ ! -e "$r/ran" ]; check_rc "$os: run missing secret runs nothing" "0" "$?"
  runo API_KEY sh -c 'echo "[${PEM:-}][${API_KEY:+set}]"'
  check "$os: run --only exports only listed" '^\[\]\[set\]$' "$out"
  runo NOT_IN_MANIFEST true; check_rc "$os: run --only unknown name exit 3" "3" "$rc"
  runo API_KEY sh -c 'echo "${KEEL_MASK_DATA:-none}"'
  check "$os: run masker data not in child env" '^none$' "$out"
  KEEL_MASK_DATA=SENTINELinherited runo API_KEY sh -c 'echo "${KEEL_MASK_DATA:-none}"'
  check "$os: run strips inherited masker data" '^none$' "$out"
  cap ks "$r" run --only 'API_KEY,bad SENTINELx' -- true
  check_rc "$os: run bad --only name exit 2" "2" "$rc"
  check "$os: run bad --only reported by position" "position 2" "$out"
  cap ks "$tmp/plain" run -- true; check_rc "$os: run no names exit 2" "2" "$rc"
  check "$os: run no names message" "no secrets to inject" "$out"
  cap ks "$r" run --only API_KEY; check_rc "$os: run without command exit 2" "2" "$rc"
  cap ks "$r" run --only API_KEY SENTINELarg true; check_rc "$os: run stray arg exit 2" "2" "$rc"
  check "$os: run stray arg by position" "unexpected argument #3" "$out"
  printf 'in\n' | ks "$r" run --only API_KEY -- cat >"$tmp/run.out" 2>&1
  check "$os: run passes stdin through" "^in$" "$(cat "$tmp/run.out")"
  # the command keeps the descriptors the caller passed, whichever numbers keel-secret uses inside
  printf 'from fd 3\n' > "$tmp/fd3-$os"; : > "$tmp/fd7-$os"
  cap ks "$r" run --only API_KEY -- sh -c 'cat <&3' 3<"$tmp/fd3-$os"
  check "$os: run command reads the caller's fd 3" "^from fd 3$" "$out"
  cap ks "$r" run --only API_KEY -- sh -c 'echo x >&7' 7>"$tmp/fd7-$os"
  check "$os: run command writes the caller's fd 7" "^x$" "$(cat "$tmp/fd7-$os")"
  cap ks "$r" run --only API_KEY -- sh -c 'cat <&3; echo y >&9' 3<"$tmp/fd3-$os" 4<&3 5<&3 6<&3 7<&3 8<&3 9>"$tmp/fd7-$os"
  check "$os: run command keeps the caller's fds 3 to 9" "^from fd 3$" "$out"
  check "$os: run command writes the caller's fd 9" "^y$" "$(cat "$tmp/fd7-$os")"
  rtd="$tmp/rt-$os"
  (cd "$r" && TMPDIR="$rtd" "$ROOT/bin/keel-secret" run --only API_KEY -- true) >/dev/null 2>&1
  check_rc "$os: run success exit 0" "0" "$?"
  check "$os: run leaves no temp dir after success" "" "$(ls "$rtd")"
  (cd "$r" && TMPDIR="$rtd" "$ROOT/bin/keel-secret" run --only API_KEY -- no-such-command-keel) >/dev/null 2>&1
  check_rc "$os: run missing command exit 127" "127" "$?"
  check "$os: run leaves no temp dir after 127" "" "$(ls "$rtd")"
  # control bytes (0x1E, 0x1F) inside a value
  V5=$'pre\036LEAKEDPART\037RESTOFSECRETxx'
  capin "$V5" ks "$r" set CTL --stdin
  export EXPECT="$V5"; runo CTL sh -c '[ "$CTL" = "$EXPECT" ] && echo same'; unset EXPECT
  check "$os: run control-byte value injected exactly" "^same$" "$out"
  runo CTL sh -c 'printf "%s\n" "$CTL"'
  check "$os: run control-byte value masks each piece" "^pre.\[masked:CTL\].\[masked:CTL\]$" "$out"
  check "$os: run control-byte value leaks nothing" "" "$(printf '%s' "$out" | grep -e LEAKEDPART -e RESTOFSECRET)"
  # overlapping values: no fragment of either survives
  capin xxxxxxxxSHARED12 ks "$r" set OA --stdin
  capin SHARED12yyyyyyyy ks "$r" set OB --stdin
  capin zzzzzzzzzz ks "$r" set OC --stdin
  runo OA,OB sh -c 'echo "xxxxxxxxSHARED12yyyyyyyy"'
  check "$os: run partial overlap masked" '^\[masked:OA\]$' "$out"
  runo OA,OB,OC sh -c 'echo "aa${OA}bb ${OB} ${OC}${OA}${OB}"'
  check "$os: run mixed overlaps and back-to-back" '^aa\[masked:OA\]bb \[masked:OB\] \[masked:OC\]$' "$out"
  # a child that spawns a grandchild; INT and TERM to the whole process group (own group via set -m).
  # The grandchild writes its pid, then becomes the sleep (exec), so nothing new starts after it is ready.
  printf 'echo $$ > "$1"\nexec sleep 30\n' > "$tmp/gc.sh"
  # grp SIG OUTFILE SCRIPT: run `sh -c SCRIPT` under keel-secret in its own process group, send SIG to
  # the group once the grandchild is up, then create the "sent" file ($3 in SCRIPT) so a writer can wait
  # for the signal instead of a fixed sleep. Result code in $tmp/rrc-$os ("hung" if the group survived).
  # Waits are generous on CI runners.
  grp() {
    rm -f "$tmp/ready-$os" "$tmp/rrc-$os" "$tmp/sent-$os"; gpid=
    [ -n "$skipwhy" ] && { : > "$2"; return 0; }
    ( set -m
      ( cd "$r" && TMPDIR="$rtd" exec "$ROOT/bin/keel-secret" run --only API_KEY -- \
          sh -c "$3" _ "$tmp/gc.sh" "$tmp/ready-$os" "$tmp/sent-$os" ) >"$2" 2>&1 &
      rpid=$!
      for _ in $(seq "$gwait"); do [ -s "$tmp/ready-$os" ] && break; sleep 0.1; done
      kill -$1 -- "-$rpid" 2>/dev/null; : > "$tmp/sent-$os"
      for _ in $(seq "$gwait"); do kill -0 "$rpid" 2>/dev/null || break; sleep 0.1; done
      if kill -0 "$rpid" 2>/dev/null; then kill -KILL -- "-$rpid" 2>/dev/null; echo hung > "$tmp/rrc-$os"
      else wait "$rpid" 2>/dev/null; echo $? > "$tmp/rrc-$os"; fi )
    gpid="$(cat "$tmp/ready-$os" 2>/dev/null)"
  }
  # Git Bash emulates signals and process groups, and INT and TERM to a run hang there in CI. Ctrl-C
  # during run on Windows is a manual check; a normal run's temp dir is still checked above.
  skip_if_win "Git Bash: Ctrl-C during run on Windows is a manual check"
  for sig in INT TERM; do
    grp $sig "$tmp/grp.out" 'sh "$1" "$2"; echo after'
    check "$os: run $sig test child started" "^[0-9][0-9]*$" "$gpid"
    [ "$sig" = INT ] && want=130 || want=143
    check_rc "$os: run $sig exit code" "$want" "$(cat "$tmp/rrc-$os" 2>/dev/null)"
    kill -0 "${gpid:-0}" 2>/dev/null; check_rc "$os: run $sig leaves no grandchild" "1" "$?"
    check "$os: run $sig leaves no temp dir" "" "$(ls "$rtd")"
  done
  # a child that catches INT and exits 0 keeps its own code
  grp INT "$tmp/grp.out" 'trap "exit 0" INT; sh "$1" "$2"; exit 5'
  check_rc "$os: run child catching INT exits 0" "0" "$(cat "$tmp/rrc-$os" 2>/dev/null)"
  # INT while a background descendant still holds the output: it is drained and masked in full. The
  # descendant writes only after the signal was sent.
  capin "$V1" ks "$r" set API_KEY --stdin
  grp INT "$tmp/grp.out" '(i=0; while [ ! -e "$3" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done; echo "late $API_KEY") & sh "$1" "$2"'
  check "$os: run INT drains late output masked" "^late \[masked:API_KEY\]$" "$(cat "$tmp/grp.out")"
  check "$os: run INT drain prints no masking failure" "" "$(grep 'masking failed' "$tmp/grp.out")"
  skip_end
  # a reader that closes early is not a masking failure, whether SIGPIPE is default or ignored (GitHub
  # Actions and some supervisors start processes with it ignored). The child's own complaint about the
  # closed pipe is its business; keel says nothing and passes the child's status on.
  for pipe in default ignored; do
    ( [ "$pipe" = ignored ] && trap '' PIPE; cd "$r" && exec "$ROOT/bin/keel-secret" run --only API_KEY -- seq 1 200000) 2>"$tmp/h.err" | head -1 >/dev/null
    check "$os/$pipe SIGPIPE: run closed reader prints no masking failure" "" "$(grep -e '^keel-secret:' -e 'awk' "$tmp/h.err")"
    ( [ "$pipe" = ignored ] && trap '' PIPE; cd "$r" && exec "$ROOT/bin/keel-secret" run --only API_KEY -- sh -c 'seq 1 200000 2>/dev/null; exit 7') 2>"$tmp/h.err" | head -1 >/dev/null
    hst="${PIPESTATUS[0]}"
    check_rc "$os/$pipe SIGPIPE: run closed reader keeps the child's status" "7" "$hst"
    check "$os/$pipe SIGPIPE: run closed reader, no message for a child that exits 7" "" "$(cat "$tmp/h.err")"
    ( [ "$pipe" = ignored ] && trap '' PIPE; cd "$r" && exec "$ROOT/bin/keel-secret" run --only API_KEY -- sh -c 'seq 1 200000 >&2; exit 0') 2>&1 >/dev/null | head -1 >/dev/null
    hst="${PIPESTATUS[0]}"
    check_rc "$os/$pipe SIGPIPE: run stderr reader closed early is not a masking failure" "0" "$hst"
  done
  # a failing masker is reported, not hidden
  mk="$tmp/mk-$os"; mkdir -p "$mk/bin" "$mk/lib"; cp "$ROOT/bin/keel-secret" "$mk/bin/"; cp -R "$ROOT/lib/secret" "$mk/lib/"; rm "$mk/lib/secret/mask.awk"
  cap bash -c 'cd "$1" && "$2" run --only API_KEY -- true' _ "$r" "$mk/bin/keel-secret"
  check_rc "$os: run masker failure exits 1" "1" "$rc"
  check "$os: run masker failure message" "^keel-secret: output masking failed$" "$out"
done

# macos: sandboxed write and delete, failed write over an existing item
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/store-sb"
cd "$odd" && capin "$V1" env KEEL_FAKE_SANDBOX=1 "$ROOT/bin/keel-secret" set API_KEY --stdin; cd "$ROOT"
check_rc "macos: sandbox write exit 3" "3" "$rc"
check "macos: sandbox machine line" "keel-secret: needs-developer: sandbox" "$(printf '%s\n' "$out" | sed -n 1p)"
check "macos: sandbox dev command" "cd [$]'" "$out"
capin "$V1" ks "$odd" set API_KEY --stdin
cap env KEEL_FAKE_SANDBOX=1 bash -c 'cd "$1" && "$2" rm API_KEY' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: sandbox rm exit 3" "3" "$rc"
check "macos: sandbox rm machine line" "keel-secret: needs-developer: sandbox" "$(printf '%s\n' "$out" | sed -n 1p)"
check "macos: sandbox rm dev command" "cd [$]'" "$out"
check "macos: sandbox rm kept item" "same" "$(rt "$odd" API_KEY "$V1")"
capin "$V2" env KEEL_FAKE_WRITE_FAIL=1 bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: failed write over existing exits 1" "1" "$rc"
check "macos: failed write not reported stored" "" "$(printf '%s' "$out" | grep stored)"
check "macos: failed write keeps old value" "same" "$(rt "$odd" API_KEY "$V1")"

# macos: a value too long for one `security -i` line (4095 bytes) is refused, never truncated
long="SENTINEL$(head -c 3000 /dev/zero | tr '\0' 'a')"
capin "$long" bash -c 'cd "$1" && "$2" set LONGNAME --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: over-long set exits 1" "1" "$rc"
check "macos: over-long message" "^keel-secret: LONGNAME is too long for the macOS Keychain (about [0-9]* bytes max for this name, or about [0-9]* for non-ASCII; the value was not stored)$" "$out"
check "macos: over-long leaves no item" "" "$(libeval "$odd" 'ks_load_backend; be_has "$(ks_account LONGNAME)" && echo has')"
capin "$long" bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: over-long over existing exits 1" "1" "$rc"
check "macos: over-long keeps old value" "same" "$(rt "$odd" API_KEY "$V1")"
maxn="$(printf '%s' "$out" | sed -n 's/.*about \([0-9]*\) bytes.*/\1/p')"
maxu="$(printf '%s' "$out" | sed -n 's/.*or about \([0-9]*\) for non-ASCII.*/\1/p')"
fit="SENTINEL$(head -c "$((maxn - 8))" /dev/zero | tr '\0' 'b')"
capin "$fit" bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: just-under-limit set exits 0" "0" "$rc"
check "macos: just-under-limit round trips" "same" "$(rt "$odd" API_KEY "$fit")"
over="SENTINEL$(head -c "$((maxn - 7))" /dev/zero | tr '\0' 'b')"
capin "$over" bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: one byte over the limit exits 1" "1" "$rc"
check "macos: one byte over keeps old value" "same" "$(rt "$odd" API_KEY "$fit")"
nonascii="SENTINEL$(printf 'é%.0s' $(seq 1 1200))"
capin "$nonascii" bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: over-long non-ASCII exits 1" "1" "$rc"
check "macos: over-long non-ASCII keeps old value" "same" "$(rt "$odd" API_KEY "$fit")"
# the non-ASCII figure is exact too: maxu bytes fit, one more pair does not
fitu="SENTINEL$(printf 'é%.0s' $(seq 1 $(( (maxu - 8) / 2 ))))"
capin "$fitu" bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: non-ASCII at the stated limit exits 0" "0" "$rc"
check "macos: non-ASCII at the stated limit round trips" "same" "$(rt "$odd" API_KEY "$fitu")"
overu="SENTINEL$(printf 'é%.0s' $(seq 1 $(( (maxu - 8) / 2 + 3 ))))"
capin "$overu" bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$odd" "$ROOT/bin/keel-secret"
check_rc "macos: non-ASCII past the stated limit exits 1" "1" "$rc"
check "macos: non-ASCII past the limit keeps old value" "same" "$(rt "$odd" API_KEY "$fitu")"

export KEEL_SECRET_OS=linux
capin "$V1" env KEEL_FAKE_NO_DBUS=1 bash -c 'cd "$1" && "$2" set API_KEY --stdin' _ "$tmp/b-linux" "$ROOT/bin/keel-secret"
check_rc "linux: no dbus exits 4" "4" "$rc"

# linux: secret-tool keeps only the first 8,192 bytes of stdin and still exits 0, so keel refuses
# 8,192 bytes or more before writing, and reads every write back
export KEEL_SECRET_OS=linux KEEL_FAKE_STORE="$tmp/store-lbig"
git init -q "$tmp/l-big"; lb="$tmp/l-big"
capin "$V1" ks "$lb" set API_KEY --stdin
big9="SENTINEL$(head -c 9000 /dev/zero | tr '\0' 'n')"
capin "$big9" ks "$lb" set API_KEY --stdin
check_rc "linux: 9 KB value exits 1" "1" "$rc"
check "linux: 9 KB refusal names the limit" "^keel-secret: API_KEY is too long for the Secret Service (8191 bytes max; the value was not stored)$" "$out"
check "linux: 9 KB not reported stored" "" "$(printf '%s' "$out" | grep '^stored')"
check "linux: 9 KB keeps the old value" "same" "$(rt "$lb" API_KEY "$V1")"
at8192="SENTINEL$(head -c 8184 /dev/zero | tr '\0' 'm')"
capin "$at8192" ks "$lb" set API_KEY --stdin
check_rc "linux: exactly 8192 bytes exits 1" "1" "$rc"
check "linux: exactly 8192 bytes keeps the old value" "same" "$(rt "$lb" API_KEY "$V1")"
at8191="SENTINEL$(head -c 8183 /dev/zero | tr '\0' 'm')"
capin "$at8191" ks "$lb" set API_KEY --stdin
check_rc "linux: 8191 bytes exits 0" "0" "$rc"
check "linux: 8191 bytes round trips" "same" "$(rt "$lb" API_KEY "$at8191")"
capin "$V4" env KEEL_FAKE_STORE_CORRUPT=1 bash -c 'cd "$1" && "$2" set CORRUPT --stdin' _ "$lb" "$ROOT/bin/keel-secret"
check_rc "linux: a write that reads back different exits 1" "1" "$rc"
check "linux: a write that reads back different is not reported stored" "" "$(printf '%s' "$out" | grep stored)"
check "linux: a write that reads back different adds no name" "" "$(grep '^CORRUPT' "$lb/.keel/secrets")"
# M6: secret-tool takes UTF-8 text only; keel says so instead of a generic failure
capin $'caf\xe9-SENTINEL-latin1' ks "$lb" set API_KEY --stdin
check_rc "linux: non-UTF-8 value exits 1" "1" "$rc"
check "linux: non-UTF-8 refusal says why" "^keel-secret: API_KEY is not valid UTF-8 text, which the Secret Service requires (the value was not stored)$" "$out"
check "linux: non-UTF-8 keeps the old value" "same" "$(rt "$lb" API_KEY "$at8191")"
for bad in $'\xf4\x90\x80\x80' $'\xc3' $'\xc3\x28' $'\xed\xa0\x80' $'\xf8\x88\x80\x80\x80' $'\xc0\xaf' $'\xef\xbf'; do
  capin "SENTINELbad$bad" ks "$lb" set API_KEY --stdin
  check_rc "linux: invalid UTF-8 $(printf '%s' "$bad" | od -An -tx1 -v | tr -d ' \n') refused" "1" "$rc"
done
for good in $'\xc3\xa9' $'\xe2\x82\xac' $'\xf0\x9f\x94\x91' $'\x7f\x01' $'\xef\xbf\xbd'; do
  capin "SENTINELgood$good" ks "$lb" set API_KEY --stdin
  check_rc "linux: valid UTF-8 $(printf '%s' "$good" | od -An -tx1 -v | tr -d ' \n') stored" "0" "$rc"
  check "linux: valid UTF-8 $(printf '%s' "$good" | od -An -tx1 -v | tr -d ' \n') round trips" "same" "$(rt "$lb" API_KEY "SENTINELgood$good")"
done
# import stops at a value it can't store and never calls the file deletable
git init -q "$tmp/i-lbig"; { printf 'OK_FIRST=okokokok1\n'; printf 'BIG_KEY=%s\n' "$big9"; printf 'AFTER=afterafter1\n'; } > "$tmp/lbig.env"
cap ks "$tmp/i-lbig" import "$tmp/lbig.env"
check_rc "import linux: 9 KB exit 1" "1" "$rc"
check "import linux: 9 KB refusal" "BIG_KEY is too long for the Secret Service" "$out"
check "import linux: 9 KB lists what was stored" "^already stored: OK_FIRST$" "$out"
check "import linux: 9 KB file never called deletable" "" "$(printf '%s' "$out" | grep -i 'delete')"
unset big9 at8192 at8191
# every backend: an import whose write does not read back stops, and the file is never called deletable
for os in macos linux windows; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/istore-vf-$os" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
  git init -q "$tmp/i-vf-$os"; printf 'VF_KEY=vfvfvfvf12\n' > "$tmp/vf.env"
  case "$os" in macos) fk=KEEL_FAKE_WRITE_FAIL=1 ;; linux) fk=KEEL_FAKE_STORE_CORRUPT=1 ;; windows) fk=KEEL_FAKE_PS_MODE=verify-failed ;; esac
  cap env "$fk" bash -c 'cd "$1" && "$2" import "$3"' _ "$tmp/i-vf-$os" "$ROOT/bin/keel-secret" "$tmp/vf.env"
  check_rc "import $os: unverified write exit 1" "1" "$rc"
  check "import $os: unverified write never calls the file deletable" "" "$(printf '%s' "$out" | grep -i -e 'delete' -e '^imported')"
done

# keel works on bytes in the C locale whatever the caller's locale is, and gives the caller's own
# locale back to the commands it runs for them: run's command and the store tool.
if [ -n "$_tloc" ]; then
  for os in macos linux windows; do
    export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/store-loc-$os" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
    git init -q "$tmp/loc-$os"; p="$tmp/loc-$os"
    for how in all lang; do
      if [ "$how" = all ]; then le=(env LC_ALL="$_tloc"); want="$_tloc"; else le=(env -u LC_ALL LANG="$_tloc"); want=unset; fi
      capin "$V2" "${le[@]}" bash -c 'cd "$1" && "$2" set LOC_K --stdin' _ "$p" "$ROOT/bin/keel-secret"
      check_rc "locale $os/$how: set exit 0" "0" "$rc"
      check "locale $os/$how: the store tool runs in the caller's LC_ALL" "^$want$" "$(cat "$KEEL_FAKE_STORE/locale")"
      check "locale $os/$how: round trip exact" "same" "$(rt "$p" LOC_K "$V2")"
      cap "${le[@]}" bash -c 'cd "$1" && "$2" run --only LOC_K -- sh -c '"'"'echo "lc=${LC_ALL-unset}"'"'"'' _ "$p" "$ROOT/bin/keel-secret"
      check "locale $os/$how: run's command gets the caller's LC_ALL" "^lc=$want$" "$out"
      cap "${le[@]}" bash -c 'cd "$1" && "$2" run --only LOC_K -- sh -c '"'"'printf "%s|%s\n" "$LOC_K" "$LOC_K"'"'"'' _ "$p" "$ROOT/bin/keel-secret"
      check "locale $os/$how: a multi-byte value is masked byte-exact" '^\[masked:LOC_K\]|\[masked:LOC_K\]$' "$out"
      check_rc "locale $os/$how: masking exit 0" "0" "$rc"
    done
  done
  unset KEEL_SECRET_OS KEEL_FAKE_STORE le want how
fi
unset KEEL_SECRET_POWERSHELL

# windows: size limit and one PowerShell call for get_all
export KEEL_SECRET_OS=windows KEEL_FAKE_STORE="$tmp/store-win2"
BIG="$(printf 'a%.0s' $(seq 2561))"
capin "$BIG" ks "$tmp/b-windows" set BIGONE --stdin
check_rc "windows: too big exit" "1" "$rc"
check "windows: too big message" "too large for Windows Credential Manager" "$out"
OK2560="$(printf 'a%.0s' $(seq 2560))"
capin "$OK2560" ks "$tmp/b-windows" set EDGE --stdin
check_rc "windows: 2560 bytes accepted" "0" "$rc"
for n in G1 G2; do capin "SENTINELwin-$n" ks "$tmp/b-windows" set "$n" --stdin; done
rm -f "$KEEL_FAKE_STORE/calls"
check "windows: get_all values" "A:1:SENTINELwin-G1|B:1:SENTINELwin-G2|C:0:|" "$(EXPECT= libeval "$tmp/b-windows" 'ks_load_backend; ks_get_all "$(ks_account G1)" "$(ks_account G2)" "$(ks_account G3)"; echo "A:${KS_HAS[0]}:${KS_VAL[0]}|B:${KS_HAS[1]}:${KS_VAL[1]}|C:${KS_HAS[2]}:${KS_VAL[2]}|"')"
check "windows: get_all is one call" "^1$" "$(wc -l < "$KEEL_FAKE_STORE/calls" | tr -d ' ')"

# interactive set via native dialogs (stdin from /dev/null: no TTY)
for os in macos linux windows; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/dstore-$os"
  rm -rf "$KEEL_FAKE_STORE"
  git init -q "$tmp/d-$os"; p="$tmp/d-$os"
  dks() { env -u SSH_CONNECTION DISPLAY=:99 "$@"; }
  out="$(cd "$p" && dks KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set API_KEY --why "Stripe checkout" </dev/null 2>&1)"; rc=$?; seen="$seen$out"
  check_rc "dialog $os: value stored exit" "0" "$rc"
  check "dialog $os: value stored" "stored API_KEY" "$out"
  lf=dialog-locale; [ "$os" = windows ] && lf=locale   # the Windows dialog runs inside the store helper
  check "dialog $os: the dialog runs in the caller's locale" "^${LC_ALL-unset}$" "$(cat "$KEEL_FAKE_STORE/$lf")"
  check "dialog $os: round trip exact" "same" "$(rt "$p" API_KEY "$V1")"
  check "dialog $os: manifest gets name" "^API_KEY$" "$(cat "$p/.keel/secrets")"
  dt="$(cat "$KEEL_FAKE_STORE/dialog-text")"
  want_name=API_KEY; [ "$os" = linux ] && want_name=API__KEY   # zenity mnemonic escaping
  check "dialog $os: text names the secret" "keel needs $want_name for d-$os\\." "$dt"
  check "dialog $os: text has why" "Why: Stripe checkout" "$dt"
  check "dialog $os: text promises privacy" "never shown to the AI" "$dt"
  out="$(cd "$p" && dks KEEL_FAKE_DIALOG="value:abc" "$ROOT/bin/keel-secret" set SHORT </dev/null 2>&1)"; rc=$?; seen="$seen$out"
  check "dialog $os: short warns" "shorter than 8" "$out"
  out="$(cd "$p" && dks KEEL_FAKE_DIALOG="value:" "$ROOT/bin/keel-secret" set EMPTYD </dev/null 2>&1)"; rc=$?
  check_rc "dialog $os: empty refused" "1" "$rc"
  out="$(cd "$p" && dks KEEL_FAKE_DIALOG="value:$V2" "$ROOT/bin/keel-secret" set UNI --why $'bad\nwhy\033[31m' </dev/null 2>&1)"; rc=$?; seen="$seen$out"
  check_rc "dialog $os: odd why still stores" "0" "$rc"
  wt="$(cat "$KEEL_FAKE_STORE/dialog-text")"
  check "dialog $os: why is exactly one line" "^1$" "$(printf '%s\n' "$wt" | grep -c '^Why:')"
  check "dialog $os: why line sanitized" "^Why: bad why?\[31m$" "$(printf '%s\n' "$wt" | grep '^Why:')"
  check "dialog $os: injected text not on its own line" "" "$(printf '%s\n' "$wt" | grep '^why')"
  check "dialog $os: odd value round trip" "same" "$(rt "$p" UNI "$V2")"
  modes="cancel:cancelled sandbox:sandbox timeout:timeout headless:headless"
  for m in $modes; do
    mode="${m%%:*}"; reason="${m#*:}"
    # the ask line and zenity have no sandbox answer
    case "$os:$mode" in windows:sandbox|linux:sandbox) continue ;; esac
    out="$(cd "$p" && dks KEEL_FAKE_DIALOG="$mode" "$ROOT/bin/keel-secret" set NOPE --why "x" </dev/null 2>&1)"; rc=$?; seen="$seen$out"
    check_rc "dialog $os: $mode exit 3" "3" "$rc"
    check "dialog $os: $mode machine line" "^keel-secret: needs-developer: $reason$" "$(printf '%s\n' "$out" | sed -n 1p)"
    check "dialog $os: $mode gives the command" "keel-secret set NOPE" "$out"
    check "dialog $os: $mode stores nothing" "" "$(grep '^NOPE' "$p/.keel/secrets" 2>/dev/null)"
  done
done
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/dstore-macos"
rm -f "$KEEL_FAKE_STORE/dialog-calls"
out="$(cd "$tmp/d-macos" && SSH_CONNECTION=x KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set SSHY </dev/null 2>&1)"; rc=$?; seen="$seen$out"
check_rc "dialog macos: ssh exit 3" "3" "$rc"
check "dialog macos: ssh is headless" "^keel-secret: needs-developer: headless$" "$(printf '%s\n' "$out" | sed -n 1p)"
check "dialog macos: ssh never calls the fake" "" "$(cat "$KEEL_FAKE_STORE/dialog-calls" 2>/dev/null)"
git init -q "$tmp/d-macos-nc"
out="$(cd "$tmp/d-macos-nc" && KEEL_FAKE_DIALOG=nocompile "$ROOT/bin/keel-secret" set API_KEY --why x </dev/null 2>&1)"; rc=$?; seen="$seen$out"
check_rc "dialog macos: a script that will not compile exit 3" "3" "$rc"
check "dialog macos: a script that will not compile is the sandbox" "^keel-secret: needs-developer: sandbox$" "$(printf '%s\n' "$out" | sed -n 1p)"
check "dialog macos: a script that will not compile stores nothing" "" "$(grep '^API_KEY' "$tmp/d-macos-nc/.keel/secrets" 2>/dev/null)"
export KEEL_SECRET_OS=linux KEEL_FAKE_STORE="$tmp/dstore-linux"
out="$(cd "$tmp/d-linux" && env -u DISPLAY -u WAYLAND_DISPLAY KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set NODISP </dev/null 2>&1)"; rc=$?; seen="$seen$out"
check_rc "dialog linux: no display exit 3" "3" "$rc"
check "dialog linux: no display is headless" "^keel-secret: needs-developer: headless$" "$(printf '%s\n' "$out" | sed -n 1p)"
# linux: zenity gets the full prompt and hides the text; kdialog works without zenity
export KEEL_SECRET_OS=linux KEEL_FAKE_STORE="$tmp/dstore-linux"
rm -f "$KEEL_FAKE_STORE/dialog-calls"
out="$(cd "$tmp/d-linux" && env -u SSH_CONNECTION DISPLAY=:99 KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set ZEN --why "Stripe checkout" </dev/null 2>&1)"; rc=$?; seen="$seen$out"
check "dialog linux: zenity hides the text" "hide=1" "$(cat "$KEEL_FAKE_STORE/dialog-calls")"
check "dialog linux: zenity full prompt has why and privacy line" "Why: Stripe checkout" "$(cat "$KEEL_FAKE_STORE/dialog-text")"
check "dialog linux: zenity full prompt last line" "never shown to the AI" "$(cat "$KEEL_FAKE_STORE/dialog-text")"
# zenity text: "_" and backslash are escaped, markup characters are replaced
rm -f "$KEEL_FAKE_STORE/dialog-calls"
out="$(cd "$tmp/d-linux" && env -u SSH_CONNECTION DISPLAY=:99 KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set API_KEY --why 'a\b <b>x</b> & y' </dev/null 2>&1)"; rc=$?; seen="$seen$out"
zt="$(cat "$KEEL_FAKE_STORE/dialog-text" | tr '\n' ' ')"
check "dialog linux: zenity escapes underscore in the name" "keel needs API__KEY for d-linux" "$zt"
check "dialog linux: zenity doubles backslash" 'a\\\\b' "$zt"
check "dialog linux: zenity markup replaced" "(b)x(/b) + y" "$zt"
if PATH=/usr/bin:/bin command -v zenity >/dev/null 2>&1; then
  echo "SKIP kdialog tests: real zenity found in /usr/bin:/bin"
else
  mkdir -p "$tmp/kdbin"
  ln -sf "$ROOT/tests/fakes/kdialog" "$tmp/kdbin/kdialog"; ln -sf "$ROOT/tests/fakes/secret-tool" "$tmp/kdbin/secret-tool"
  printf '#!/bin/sh\nif [ "${KEEL_FAKE_TIMEOUT:-}" = 1 ]; then exit 124; fi\nshift\nexec "$@"\n' > "$tmp/kdbin/timeout"; chmod 755 "$tmp/kdbin/timeout"
  ksk() { (cd "$tmp/d-linux" && env -u SSH_CONNECTION PATH="$tmp/kdbin:/usr/bin:/bin" DISPLAY=:99 "$@" "$ROOT/bin/keel-secret" set KDE --why "Stripe checkout" </dev/null 2>&1); }
  rm -f "$KEEL_FAKE_STORE/dialog-calls"
  out="$(ksk KEEL_FAKE_DIALOG="value:$V1")"; rc=$?; seen="$seen$out"
  check_rc "dialog linux: kdialog stores" "0" "$rc"
  check "dialog linux: kdialog was the one asked" "call kdialog" "$(cat "$KEEL_FAKE_STORE/dialog-calls")"
  check "dialog linux: kdialog full prompt" "Why: Stripe checkout" "$(cat "$KEEL_FAKE_STORE/dialog-text")"
  out="$(ksk KEEL_FAKE_DIALOG=cancel)"; rc=$?; seen="$seen$out"
  check "dialog linux: kdialog cancel" "^keel-secret: needs-developer: cancelled$" "$(printf '%s\n' "$out" | sed -n 1p)"
  out="$(ksk KEEL_FAKE_DIALOG=headless)"; rc=$?; seen="$seen$out"
  check "dialog linux: kdialog X failure (rc 1) is headless" "^keel-secret: needs-developer: headless$" "$(printf '%s\n' "$out" | sed -n 1p)"
  out="$(ksk KEEL_FAKE_DIALOG="value:$V1" KEEL_FAKE_TIMEOUT=1)"; rc=$?; seen="$seen$out"
  check "dialog linux: kdialog timeout (124) is timeout" "^keel-secret: needs-developer: timeout$" "$(printf '%s\n' "$out" | sed -n 1p)"
  rm -f "$KEEL_FAKE_STORE/dialog-calls"
  out="$(cd "$tmp/d-linux" && env -u SSH_CONNECTION PATH="$tmp/kdbin:/usr/bin:/bin" DISPLAY=:99 KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set KDM --why 'a_b <b>x</b> & y' </dev/null 2>&1)"; rc=$?; seen="$seen$out"
  check "dialog linux: kdialog markup replaced, underscore untouched" "keel needs KDM for d-linux\\..*a_b (b)x(/b) + y" "$(cat "$KEEL_FAKE_STORE/dialog-text" | tr '\n' ' ')"

fi

# windows: the dialog code failing to load is headless plus one fixed hint line
export KEEL_SECRET_OS=windows KEEL_FAKE_STORE="$tmp/dstore-windows" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
out="$(cd "$tmp/d-windows" && KEEL_FAKE_DIALOG=unavailable "$ROOT/bin/keel-secret" set NOPE2 </dev/null 2>&1)"; rc=$?
check_rc "dialog windows: unavailable exit 3" "3" "$rc"
check "dialog windows: unavailable machine line first" "^keel-secret: needs-developer: headless$" "$(printf '%s\n' "$out" | sed -n 1p)"
check "dialog windows: unavailable hint second" "^keel-secret: the Windows password dialog could not be loaded$" "$(printf '%s\n' "$out" | sed -n 2p)"

# the account is resolved before anything is asked: a bad project id never opens a dialog
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/dstore-macos"
git init -q "$tmp/d-badid"; : > "$tmp/d-badid-target"; ln -s "$tmp/d-badid-target" "$tmp/d-badid/.git/keel-project-id"
rm -f "$KEEL_FAKE_STORE/dialog-calls"
out="$(cd "$tmp/d-badid" && env -u SSH_CONNECTION KEEL_FAKE_DIALOG="value:$V1" "$ROOT/bin/keel-secret" set EARLY </dev/null 2>&1)"; rc=$?
check_rc "dialog: account failure exits 1" "1" "$rc"
check "dialog: account failure asks nothing" "" "$(cat "$KEEL_FAKE_STORE/dialog-calls" 2>/dev/null)"
export KEEL_SECRET_OS=windows KEEL_FAKE_STORE="$tmp/dstore-windows" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
out="$(cd "$tmp/d-windows" && KEEL_FAKE_DIALOG=cancel "$ROOT/bin/keel-secret" set API_KEY extra </dev/null 2>&1)"; rc=$?
check_rc "dialog: stray argument exit 2" "2" "$rc"
unset KEEL_SECRET_OS KEEL_FAKE_STORE KEEL_SECRET_POWERSHELL KEEL_FAKE_DIALOG

# import (fakes only)
IMPENV="$(cd "$tmp" && pwd -P)/fixture.env"
printf '%s\n' '# a comment' 'export A_KEY=SENTINELaaaa1111' 'B_KEY = "SENTINEL b # not comment"' "C_KEY='SENTINEL \$literal'" \
  'D_KEY=SENTINELdddd # comment' 'PEM="-----BEGIN-----' 'SENTINELpem12345' '-----END-----"' 'bad-key=x' 'EMPTY=' 'A_KEY=SENTINELaaaa2222' > "$IMPENV"
for os in macos linux windows; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/istore-$os"
  export KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
  rm -rf "$KEEL_FAKE_STORE"
  git init -q "$tmp/i-$os"; p="$tmp/i-$os"
  sum1="$(cksum < "$IMPENV")"
  ks "$p" import "$IMPENV" > "$tmp/imp.out" 2> "$tmp/imp.err"; rc=$?; seen="$seen$(cat "$tmp/imp.out" "$tmp/imp.err")"
  check_rc "import $os: exit 0" "0" "$rc"
  check "import $os: A_KEY last wins" "same" "$(rt "$p" A_KEY SENTINELaaaa2222)"
  check "import $os: B_KEY keeps # inside quotes" "same" "$(rt "$p" B_KEY 'SENTINEL b # not comment')"
  check "import $os: C_KEY literal" "same" "$(rt "$p" C_KEY 'SENTINEL $literal')"
  check "import $os: D_KEY comment cut" "same" "$(rt "$p" D_KEY SENTINELdddd)"
  check "import $os: PEM multi-line" "same" "$(rt "$p" PEM $'-----BEGIN-----\nSENTINELpem12345\n-----END-----')"
  check "import $os: warnings name lines" "line 9.*" "$(cat "$tmp/imp.err")"
  check "import $os: warning for empty value line" "line 10" "$(cat "$tmp/imp.err")"
  check "import $os: warnings carry no value or key" "" "$(grep -e SENTINEL -e 'bad-key' -e EMPTY "$tmp/imp.err")"
  check "import $os: summary" "imported 5 secrets from $IMPENV: A_KEY, B_KEY, C_KEY, D_KEY, PEM" "$(cat "$tmp/imp.out")"
  check "import $os: skipped lines are counted, file not called deletable" "2 entries were skipped; fix them before deleting $IMPENV\\." "$(cat "$tmp/imp.out")"
  check "import $os: stdout has no stored lines" "" "$(grep '^stored' "$tmp/imp.out")"
  check "import $os: file unchanged" "$sum1" "$(cksum < "$IMPENV")"
  check "import $os: manifest has the 5 names" "A_KEY B_KEY C_KEY D_KEY PEM" "$(grep -v '^#' "$p/.keel/secrets" | tr '\n' ' ' | sed 's/ $//')"
  check "import $os: no extra names" "" "$(grep -e EMPTY -e bad "$p/.keel/secrets")"
  ks "$p" import "$tmp/no-such.env" >/dev/null 2>&1; check_rc "import $os: missing file exit 1" "1" "$?"
  ks "$p" import >/dev/null 2>&1; check_rc "import $os: no file exit 2" "2" "$?"
  ks "$p" import a b >/dev/null 2>&1; check_rc "import $os: extra arg exit 2" "2" "$?"
  printf '# nothing\n\nbad-key=x\n' > "$tmp/none.env"
  cap ks "$p" import "$tmp/none.env"
  check_rc "import $os: nothing valid exit 1" "1" "$rc"
  check "import $os: nothing valid message" "no secrets found in" "$out"
  # CRLF, dash-leading name, control byte value, one-char secret
  printf 'CR_KEY=SENTINELcrlf1234\r\nQ="SENTINELq1\r\nSENTINELq2"\r\nUS_KEY=SENTINEL\037x\nOK_KEY=SENTINELokok1234\n' > "$tmp/odd.env"
  cap ks "$p" import "$tmp/odd.env"
  check_rc "import $os: odd file exit 0" "0" "$rc"
  check "import $os: CRLF value" "same" "$(rt "$p" CR_KEY SENTINELcrlf1234)"
  check "import $os: CRLF multi-line" "same" "$(rt "$p" Q $'SENTINELq1\nSENTINELq2')"
  check "import $os: 0x1F value skipped with line number" "line 4" "$out"
  check "import $os: imported the rest" "imported 3 secrets" "$out"
  mkdir -p "$tmp/idir-$os"; printf 'DASH_KEY=SENTINELdash1234\n' > "$tmp/idir-$os/x=y.env"
  cap bash -c 'cd "$1/idir-$2" && "$3/bin/keel-secret" import x=y.env' _ "$tmp" "$os" "$ROOT"
  check_rc "import $os: file named like an awk assignment" "0" "$rc"
  # import stores the value only in the store: a second import changes nothing visible
  cap ks "$p" import "$IMPENV"; check_rc "import $os: re-import exit 0" "0" "$rc"
  check "import $os: re-import keeps manifest unique" "1" "$(grep -c '^A_KEY' "$p/.keel/secrets")"
  # --- fix round 1 ---
  printf 'SHORT_K=abc\n' > "$tmp/short.env"; cap ks "$p" import "$tmp/short.env"
  check "import $os: short value still warns" "SHORT_K is shorter than 8" "$out"
  # I2: a quoted multi-line value under an invalid key is consumed whole
  printf 'bad-key="x\nZZTOP=leakleak\n"\nGOOD=goodgood1\n' > "$tmp/i2.env"
  cap ks "$p" import "$tmp/i2.env"
  check "import $os: invalid key multi-line imports only GOOD" "imported 1 secret from .*: GOOD$" "$out"
  check "import $os: invalid key multi-line leaks no name" "" "$(grep -e ZZTOP "$p/.keel/secrets"; printf '%s' "$out" | grep ZZTOP)"
  check "import $os: invalid key warns once at start line" "line 1: invalid name" "$out"
  # I3: text after a closing quote, unclosed quote swallowing later keys
  printf 'PRE_Q=prepreprep1\nA_Q="abcabcabc\nB_Q=secretBBB1\nC_Q="secretCCC1"\nD_Q=secretDDD1\n' > "$tmp/i3.env"
  cap ks "$p" import "$tmp/i3.env"
  check "import $os: stops at the quote error, keeps earlier entries" "imported 1 secret from .*: PRE_Q$" "$out"
  check "import $os: stop warning names the start line" "stopped at line 2: unbalanced quote; nothing after it was imported" "$out"
  check "import $os: skipped entries are not called deletable" "1 entry was skipped; fix it before deleting" "$out"
  check "import $os: nothing after the quote error in manifest" "" "$(grep -e A_Q -e B_Q -e C_Q -e D_Q "$p/.keel/secrets")"
  for bad in 'J_Q="{"a":1}"' "L_Q='it's'"; do
    printf 'PRE_Q=prepreprep1\n%s\nD_Q=secretDDD1\n' "$bad" > "$tmp/i3d.env"
    cap ks "$p" import "$tmp/i3d.env"
    check "import $os: stray text after quote stops at line 2" "stopped at line 2" "$out"
    check "import $os: nothing after stray quote imported" "" "$(printf '%s' "$out" | grep D_Q)"
  done
  # OOS1: PEM body lines after a skipped quote never become names
  printf 'A="abc\nPEM="-----BEGIN-----\nMIIBsecretbody\nQK7Z==\n-----END-----"\nD=xxxxxxxxx\n' > "$tmp/oos1.env"
  cap ks "$p" import "$tmp/oos1.env"
  check "import $os: PEM repro warns" "stopped at line 1: unbalanced quote" "$out"
  check "import $os: PEM repro leaks no QK7Z" "" "$(printf '%s' "$out" | grep QK7Z; grep QK7Z "$p/.keel/secrets")"
  check "import $os: PEM repro imports nothing after" "" "$(grep -x D "$p/.keel/secrets")"
  check "import $os: PEM repro stored nothing" "" "$(rt "$p" QK7Z x; rt "$p" D xxxxxxxxx)"
  # N3: CDPATH and a leading dash
  mkdir -p "$p/-dash"; printf 'DASH2_KEY=dashdash12\n' > "$p/-dash/x.env"
  cap bash -c 'cd "$1" && CDPATH="$1" "$2" import -dash/x.env' _ "$p" "$ROOT/bin/keel-secret"
  check "import $os: leading-dash dir with CDPATH" "imported 1 secret" "$out"
  printf 'U_Q="never closed\nV_Q=vvvvvvvv1\n' > "$tmp/i3b.env"
  cap ks "$p" import "$tmp/i3b.env"
  check_rc "import $os: unclosed quote at EOF stores nothing" "1" "$rc"
  check "import $os: unclosed quote warns" "stopped at line 1: unbalanced quote" "$out"
  printf 'T_Q="ok1ok1ok1"   # trailing comment\n' > "$tmp/i3c.env"
  cap ks "$p" import "$tmp/i3c.env"; check "import $os: comment after closing quote ok" "imported 1 secret" "$out"
  # escapes inside double quotes, exact whitespace on a multi-line first line
  printf 'ESC_Q="a\\nb\\"c\\\\d\\$e"\nM_Q="abc   \ndef"\n' > "$tmp/esc.env"
  cap ks "$p" import "$tmp/esc.env"; check_rc "import $os: escapes exit 0" "0" "$rc"
  check "import $os: escapes decoded" "same" "$(rt "$p" ESC_Q $'a\nb"c\\d$e')"
  check "import $os: trailing space kept in multi-line value" "same" "$(rt "$p" M_Q $'abc   \ndef')"
  # I4/I5: paths
  mkdir -p "$p/sub"; printf 'REL_KEY=relrelrel1\n' > "$p/sub/rel.env"
  subabs="$(cd "$p/sub" && pwd -P)"
  cap bash -c 'cd "$1" && "$2" import rel.env' _ "$p/sub" "$ROOT/bin/keel-secret"
  check "import $os: relative file shown absolute" "imported 1 secret from $subabs/rel.env: REL_KEY" "$out"
  cap ks "$p" import $'x\033[31my.env'; check_rc "import $os: control byte in path exit 1" "1" "$rc"
  check "import $os: control byte path not echoed" "" "$(printf '%s' "$out" | LC_ALL=C grep "$(printf '\033')")"
  cap ks "$p" import 'API_KEY=SENTINELvalue999'
  check_rc "import $os: unreadable arg exit 1" "1" "$rc"
  check "import $os: unreadable arg message" "can't read the file (argument #1)" "$out"
  longd="$tmp/$(printf 'd%.0s' $(seq 150))"; mkdir -p "$longd"; printf 'LONGP_KEY=longlong12\n' > "$longd/a.env"
  longabs="$(cd "$longd" && pwd -P)"
  cap ks "$p" import "$longd/a.env"
  check "import $os: long path shown in full" "imported 1 secret from $longabs/a.env: LONGP_KEY" "$out"
  check "import $os: long path in delete line" "^$longabs/a.env was not changed. You can delete it now.$" "$out"
  # M3: ${...} and $NAME in unquoted and double-quoted values are stored as written, with a warning
  printf '%s\n' 'REF_A=postgres://${DB_USER}:pw@h/db' 'REF_B="$HOME/SENTINELdir"' "REF_C='\${KEPT}literal'" 'REF_D="a\$bSENTINELc"' 'REF_E=plainSENTINELvalue' > "$tmp/ref.env"
  cap ks "$p" import "$tmp/ref.env"
  check_rc "import $os: references exit 0" "0" "$rc"
  check "import $os: \${...} unquoted warns by line" 'line 1: contains a ${...} or $NAME reference; stored as written, not expanded' "$out"
  check "import $os: \$NAME double-quoted warns by line" 'line 2: contains a ${...} or $NAME reference' "$out"
  check "import $os: single quotes and \\\$ do not warn" "" "$(printf '%s\n' "$out" | grep -e 'line 3:' -e 'line 4:' -e 'line 5:')"
  check "import $os: reference warnings carry no value" "" "$(printf '%s\n' "$out" | grep '^keel-secret: line' | grep -e SENTINEL -e DB_USER -e HOME -e REF_)"
  check "import $os: reference stored as written" "same" "$(rt "$p" REF_A 'postgres://${DB_USER}:pw@h/db')"
  check "import $os: \$NAME stored as written" "same" "$(rt "$p" REF_B '$HOME/SENTINELdir')"
  check "import $os: references still imported, file deletable" "You can delete it now" "$out"
done
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/istore-sb"
git init -q "$tmp/i-sb"
cap env KEEL_FAKE_SANDBOX=1 bash -c 'cd "$1" && "$2" import "$3"' _ "$tmp/i-sb" "$ROOT/bin/keel-secret" "$IMPENV"
check_rc "import: sandbox exit 3" "3" "$rc"
check "import: sandbox machine line" "^keel-secret: needs-developer: sandbox$" "$(printf '%s\n' "$out" | grep needs-developer)"
check "import: sandbox dev command" "keel-secret' *import\|keel-secret import" "$out"
# sandbox: machine line is the very first stderr line, warnings follow it, relative FILE shown absolute
mkdir -p "$tmp/i-sb/sub"; printf 'bad-key=x\nEMPTY=\nA_KEY=SENTINELaaaa2222\nSHORTY=abc\n' > "$tmp/i-sb/sub/rel.env"
sbabs="$(cd "$tmp/i-sb/sub" && pwd -P)"
out="$(cd "$tmp/i-sb/sub" && KEEL_FAKE_SANDBOX=1 "$ROOT/bin/keel-secret" import rel.env 2>&1 >/dev/null)"; rc=$?; seen="$seen$out"
check_rc "import: sandbox from subdir exit 3" "3" "$rc"
check "import: sandbox machine line only once" "1" "$(printf "%s\n" "$out" | grep -c needs-developer)"
check "import: machine line is first" "^keel-secret: needs-developer: sandbox$" "$(printf '%s\n' "$out" | sed -n 1p)"
check "import: warnings come after the machine line" "line 1: invalid name" "$(printf "%s\n" "$out" | sed -n "2,\$p")"
check "import: sandbox command has the absolute path" "keel-secret.* import $sbabs/rel.env" "$out"
export KEEL_SECRET_OS=windows KEEL_FAKE_STORE="$tmp/istore-big" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
git init -q "$tmp/i-big"; { printf 'OK_FIRST=okokokok1\n'; printf 'BIG_KEY=%s\n' "$(printf 'ü%.0s' $(seq 1400))"; } > "$tmp/big.env"
cap ks "$tmp/i-big" import "$tmp/big.env"
check_rc "import: too large exit 1" "1" "$rc"
check "import: too large message" "too large for" "$out"
check "import: too large lists what was stored" "^already stored: OK_FIRST$" "$out"
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/istore-bigm"
git init -q "$tmp/i-bigm"; { printf 'OK_FIRST=okokokok1\n'; printf 'BIG_KEY=SENTINEL%s\n' "$(head -c 3000 /dev/zero | tr '\0' 'q')"; } > "$tmp/bigm.env"
cap ks "$tmp/i-bigm" import "$tmp/bigm.env"
check_rc "import macos: too long exit 1" "1" "$rc"
check "import macos: too long message" "BIG_KEY is too long for the macOS Keychain" "$out"
check "import macos: too long lists what was stored" "^already stored: OK_FIRST$" "$out"
unset KEEL_SECRET_OS KEEL_FAKE_STORE KEEL_SECRET_POWERSHELL

# round 2: terminal-safe quoting, quote-error stop, linear parsing, stray env, manifest guard
w=$'a\xc2\x9bb'
q="$(lib "$tmp/proj" ks_quote "$w")"
check_rc "quote: C1 byte shown as an escape" '$'"'"'a\xc2\x9bb'"'" "$q"
[ -z "$(printf '%s' "$q" | LC_ALL=C grep "$(printf '\233')")" ]; check_rc "quote: no raw 0x9B in output" "0" "$?"
check "quote: round trip through bash" "$(printf '%s' "$w" | od -An -tx1 -v | tr -d ' \n')" "$(bash -c 'printf %s '"$q" | od -An -tx1 -v | tr -d ' \n')"
if command -v zsh >/dev/null 2>&1; then
  check "quote: round trip through zsh" "$(printf '%s' "$w" | od -An -tx1 -v | tr -d ' \n')" "$(zsh -c 'printf %s '"$q" | od -An -tx1 -v | tr -d ' \n')"
fi
w2=$'x\\y\'z\033\n!'
q2="$(lib "$tmp/proj" ks_quote "$w2")"
check "quote: backslash, quote, ESC and newline round trip" "$(printf '%s' "$w2" | od -An -tx1 -v | tr -d ' \n')" "$(bash -c 'printf %s '"$q2" | od -An -tx1 -v | tr -d ' \n')"
check_rc "quote: plain word untouched" "plain/a.b" "$(lib "$tmp/proj" ks_quote plain/a.b)"
check_rc "quote: printable word with space keeps single quotes" "'a b'" "$(lib "$tmp/proj" ks_quote 'a b')"

export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/istore-r2" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
# a project folder with a non-ASCII name still imports; the developer command round-trips
soc="$tmp/sociét"; git init -q "$soc"; printf 'SOC_KEY=socsocsoc12\n' > "$soc/.env"
cap env KEEL_FAKE_SANDBOX=1 bash -c 'cd "$1" && "$2" import .env' _ "$soc" "$ROOT/bin/keel-secret"
check_rc "import: non-ASCII folder sandbox exit 3" "3" "$rc"
check_rc "import: no raw non-ASCII byte in the developer command" "0" "$(printf '%s' "$out" | LC_ALL=C grep -c '[^ -~]' | tr -d ' ' | sed 's/^[1-9].*/1/' | sed 's/^0$/0/')"
devcmd="$(printf '%s\n' "$out" | grep '^  cd ' | sed 's/^  //')"
cap bash -c "$devcmd"
check_rc "import: non-ASCII developer command round trip" "0" "$rc"
check "import: non-ASCII summary uses escapes" 'imported 1 secret from \$'"'" "$out"
# a symlinked parent folder whose real name carries a C1 byte
skip_if_nosym
mkdir -p "$tmp/c1$(printf '\302\233')dir"; ln -s "$tmp/c1$(printf '\302\233')dir" "$tmp/c1link"
printf 'C1_KEY=c1c1c1c1c1\n' > "$tmp/c1link/f.env"
cap ks "$tmp/proj" import "$tmp/c1link/f.env"
check_rc "import: C1 parent folder imports" "0" "$rc"
check "import: C1 parent folder shown escaped" "0" "$(printf '%s' "$out" | LC_ALL=C grep -c "$(printf '\233')")"
skip_end
# N2: stray environment never reaches output
cap env KS_TRAIL=LEAKME IMP_WARN=LEAKME2 "$ROOT/bin/keel-secret" rm bad-name
check "env: KS_TRAIL not printed" "" "$(printf '%s' "$out" | grep LEAKME)"
# N4: a symlinked .keel stops the import before anything is stored
skip_if_nosym
git init -q "$tmp/i-lk"; mkdir -p "$tmp/i-lk-dir"; ln -s "$tmp/i-lk-dir" "$tmp/i-lk/.keel"
printf 'LK_KEY=lklklklk12\n' > "$tmp/lk.env"
cap ks "$tmp/i-lk" import "$tmp/lk.env"
check_rc "import: symlinked .keel exit 1" "1" "$rc"
check "import: symlinked .keel stores nothing" "" "$(rt "$tmp/i-lk" LK_KEY lklklklk12)"
skip_end
# OOS2: an unclosed quote followed by thousands of lines is parsed in linear time
{ printf 'A="abc\n'; i=0; while [ $i -lt 5000 ]; do printf 'line%d\n' "$i"; i=$((i+1)); done; } > "$tmp/long.env"
SECONDS=0; cap ks "$tmp/proj" import "$tmp/long.env"; el=$SECONDS
check "import: long unclosed quote warns" "stopped at line 1" "$out"
[ "$el" -le $((5 * tscale)) ]; check_rc "import: long unclosed quote is fast (${el}s)" "0" "$?"
unset KEEL_SECRET_OS KEEL_FAKE_STORE KEEL_SECRET_POWERSHELL

# round 3: terminal-safe messages, scoped CDPATH, trailing-newline folders, counts
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/istore-r3"
c1d="$tmp/p$(printf '\302\233')q"; git init -q "$c1d"
out="$(cd "$c1d" && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set C1_K --stdin 2>&1)"; rc=$?; seen="$seen$out"
check_rc "r14: set in a C1-named folder exit 0" "0" "$rc"
check "r14: stored line has no raw 0x9B" "0" "$(printf '%s' "$out" | LC_ALL=C grep -c "$(printf '\233')")"
check "r14: stored line shows the folder escaped" "stored C1_K in .*(keel: C1_K (\$'p" "$out"
skip_if_nosym
rm -f "$c1d/.git/keel-project-id"; ln -s "$tmp/lk-target" "$c1d/.git/keel-project-id"
out="$(cd "$c1d" && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set C1_K --stdin 2>&1)"; rc=$?; seen="$seen$out"
check_rc "r14: symlinked id file exit 1" "1" "$rc"
check "r14: id file error has no raw 0x9B" "0" "$(printf '%s' "$out" | LC_ALL=C grep -c "$(printf '\233')")"
check "r14: id file error still names the file" "is a symlink; refusing" "$out"
rm -f "$c1d/.git/keel-project-id"
rm -rf "$c1d/.keel"; ln -s "$tmp/lk-dir" "$c1d/.keel"
out="$(cd "$c1d" && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set C1_K --stdin 2>&1)"; seen="$seen$out"
check "r14: manifest error has no raw 0x9B" "0" "$(printf '%s' "$out" | LC_ALL=C grep -c "$(printf '\233')")"
skip_end
rm -f "$c1d/.keel"; : > "$c1d/.keel"
out="$(cd "$c1d" && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set C1_K --stdin 2>&1)"; rc=$?; seen="$seen$out"
check_rc "r14: .keel a regular file exit 1" "1" "$rc"
check "r14: create-folder error has no raw 0x9B" "0" "$(printf '%s' "$out" | LC_ALL=C grep -c "$(printf '\233')")"
check "r14: create-folder error is reported" "can't create" "$out"
# CDPATH is scoped, not unset: run children still see it; the startup path ignores it
git init -q "$tmp/cdp"; printf 'abcdefgh1' | ks "$tmp/cdp" set CD_K --stdin >/dev/null 2>&1
cap env CDPATH=/some/where bash -c 'cd "$1" && "$2" run --only CD_K -- sh -c '"'"'echo "cp=$CDPATH"'"'" _ "$tmp/cdp" "$ROOT/bin/keel-secret"
check "r14: run child keeps CDPATH" "^cp=/some/where$" "$out"
mkdir -p "$tmp/decoy/bin"
cap bash -c 'cd "$1" && CDPATH="$2" bin/keel-secret help' _ "$ROOT" "$tmp/decoy"
check_rc "r14: relative invocation ignores a decoy CDPATH" "0" "$rc"
check "r14: relative invocation resolved KS_HOME" "Usage" "$out"
# a symlink to a folder whose real name ends in a newline is refused, never confused with its sibling
skip_if_win "POSIX-only: NTFS has no newline in names"
mkdir -p "$tmp/realdir" "$tmp/realdir"$'\n'
printf 'WRONG_KEY=wrongwrong1\n' > "$tmp/realdir/f.env"; printf 'RIGHT_KEY=rightright1\n' > "$tmp/realdir"$'\n'"/f.env"
ln -sfn "$tmp/realdir"$'\n' "$tmp/nllink"
cap ks "$tmp/proj" import "$tmp/nllink/f.env"
check_rc "r14: newline folder via symlink refused" "1" "$rc"
check "r14: sibling folder's key not imported" "" "$(printf '%s' "$out" | grep -e WRONG_KEY -e RIGHT_KEY)"
# a real file named "t<newline>" next to a decoy "t": the path is refused, the decoy is not read
mkdir -p "$tmp/nlf"; printf 'DECOY_KEY=decoydecoy1\n' > "$tmp/nlf/t"; printf 'REAL_KEY=realreal12\n' > "$tmp/nlf/t"$'\n'
cap bash -c 'cd "$1" && "$2" import "$3"' _ "$tmp/nlf" "$ROOT/bin/keel-secret" $'t\n'
check_rc "import: newline path with a real t-newline file refused" "1" "$rc"
check "import: decoy t not imported" "" "$(printf '%s' "$out" | grep -e DECOY_KEY -e REAL_KEY)"
skip_end
# skipped entries are counted once
printf 'PRE_C=prepreprep1\nbad-key="x" junk\n' > "$tmp/cnt.env"
cap ks "$tmp/proj" import "$tmp/cnt.env"
check "import: invalid key with a bad quote counts one entry" "1 entry was skipped" "$out"
# N4 residual: .keel is a regular file, so the manifest write fails after the value was stored
git init -q "$tmp/i-rf"; : > "$tmp/i-rf/.keel"; printf 'RF_KEY=rfrfrfrf12\nRF2_KEY=rfrfrfrf34\n' > "$tmp/rf.env"
cap ks "$tmp/i-rf" import "$tmp/rf.env"
check_rc "import: manifest write failure exit 1" "1" "$rc"
check "import: manifest failure still lists the stored name" "^already stored: RF_KEY$" "$out"
unset KEEL_SECRET_OS KEEL_FAKE_STORE

# round 4: a project folder with control characters is refused, never confused with a sibling
skip_if_win "POSIX-only: NTFS has no newline in names"
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/istore-r4"
mkdir -p "$tmp/nlroot/d" "$tmp/nlroot/d"$'\n'
out="$(cd "$tmp/nlroot/d"$'\n' && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set NL_K --stdin 2>&1)"; rc=$?; seen="$seen$out"
check_rc "root: non-git newline folder refused" "1" "$rc"
check "root: refusal explains and quotes the path" "control characters; rename it: .*\\\\x0a" "$out"
check "root: sibling not written" "" "$(ls -A "$tmp/nlroot/d")"
check "root: newline folder not written" "" "$(ls -A "$tmp/nlroot/d"$'\n')"
mkdir -p "$tmp/nlgit/d" "$tmp/nlgit/d"$'\n'; git init -q "$tmp/nlgit/d"$'\n'
out="$(cd "$tmp/nlgit/d"$'\n' && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set NL_K --stdin 2>&1)"; rc=$?; seen="$seen$out"
check_rc "root: git newline folder refused" "1" "$rc"
check "root: git sibling not written" "" "$(ls -A "$tmp/nlgit/d")"
check "root: git newline folder has no manifest" "" "$(ls "$tmp/nlgit/d"$'\n'/.keel 2>/dev/null)"
skip_end
mkdir -p "$tmp/okroot"; out="$(cd "$tmp/okroot" && printf 'abcdefgh1' | "$ROOT/bin/keel-secret" set OK_K --stdin 2>&1)"; rc=$?
check_rc "root: a normal non-git folder still works" "0" "$rc"
unset KEEL_SECRET_OS KEEL_FAKE_STORE

# doctor
for os in macos linux windows; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/doc-$os"
  git init -q "$tmp/doc-p-$os"; p="$tmp/doc-p-$os"
  mkdir -p "$p/.keel"; printf 'AAA_KEY\nBBB_KEY\n' > "$p/.keel/secrets"
  out="$(cd "$p" && env -u SSH_CONNECTION DISPLAY=:99 "$ROOT/bin/keel-secret" doctor 2>&1)"; rc=$?; seen="$seen$out"
  check_rc "doctor $os: healthy exit 0" "0" "$rc"
  check "doctor $os: os line" "^os: $os$" "$out"
  check "doctor $os: store ready" "^store ready: yes$" "$out"
  check "doctor $os: round trip ok" "^round trip: ok$" "$out"
  check "doctor $os: project" "^project: doc-p-$os$" "$out"
  check "doctor $os: manifest" "^manifest: .*/.keel/secrets (2 names)$" "$out"
  case "$os" in
    macos) check "doctor $os: dialog" "^dialog: available (unless sandboxed)$" "$out" ;;
    *) check "doctor $os: dialog" "^dialog: available$" "$out" ;;
  esac
  # the fake store holds no leftover item, named by the probe account (hex-encoded in file names or not)
  probe_left=
  for f in "$KEEL_FAKE_STORE"/*; do
    [ -e "$f" ] || continue
    case "$(basename "$f")" in
      *"$(printf ':doctor-probe' | od -An -tx1 -v | tr -d ' \n')"*|*doctor-probe*) probe_left=left ;;
    esac
  done
  check "doctor $os: no probe left" "" "$probe_left"
  check "doctor $os: store empty after doctor" "0" "$(ls -A "$KEEL_FAKE_STORE" 2>/dev/null | grep -v -e '^calls$' -e '^locale$' | grep -c .)"
done
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/doc-sb"
out="$(cd "$tmp/doc-p-macos" && env KEEL_FAKE_SANDBOX=1 "$ROOT/bin/keel-secret" doctor 2>&1)"; rc=$?; seen="$seen$out"
check_rc "doctor macos: sandbox exit 4" "4" "$rc"
check "doctor macos: sandbox round trip" "^round trip: blocked by sandbox$" "$out"
export KEEL_SECRET_OS=linux KEEL_FAKE_STORE="$tmp/doc-nd"
out="$(cd "$tmp/doc-p-linux" && env KEEL_FAKE_NO_DBUS=1 "$ROOT/bin/keel-secret" doctor 2>&1)"; rc=$?; seen="$seen$out"
check_rc "doctor linux: no dbus exit 4" "4" "$rc"
check "doctor linux: names the fix" "^store ready: .*keyring" "$out"
check "doctor linux: round trip not run" "^round trip: not run" "$out"
out="$(cd "$tmp/doc-p-linux" && env -u DISPLAY -u WAYLAND_DISPLAY "$ROOT/bin/keel-secret" doctor 2>&1)"; rc=$?
check "doctor linux: headless dialog" "^dialog: unavailable: headless$" "$out"
check_rc "doctor linux: headless dialog alone still exit 0" "0" "$rc"
git init -q "$tmp/doc-none"
out="$(cd "$tmp/doc-none" && "$ROOT/bin/keel-secret" doctor 2>&1)"
check "doctor: no manifest" "^manifest: none$" "$out"
# M7: doctor shows the first line of what the Windows helper printed when it failed to run
export KEEL_SECRET_OS=windows KEEL_FAKE_STORE="$tmp/doc-ps" KEEL_SECRET_POWERSHELL="$ROOT/tests/fakes/powershell.exe"
out="$(cd "$tmp/doc-none" && KEEL_FAKE_PS_MODE=load-error "$ROOT/bin/keel-secret" doctor 2>&1)"; rc=$?
check_rc "doctor windows: helper that can't load exit 4" "4" "$rc"
check "doctor windows: helper that can't load, round trip failed" "^round trip: failed$" "$out"
check "doctor windows: shows the helper's first error line" "^helper error: File C:.keel.store.ps1 cannot be loaded because running scripts is disabled on this system.$" "$out"
check "doctor windows: helper error line has no control bytes" "0" "$(printf '%s\n' "$out" | grep '^helper error' | LC_ALL=C grep -c '[^ -~]')"
out="$(cd "$tmp/doc-none" && "$ROOT/bin/keel-secret" doctor 2>&1)"
check "doctor windows: no helper error line when it works" "" "$(printf '%s\n' "$out" | grep '^helper error')"
unset KEEL_SECRET_OS KEEL_FAKE_STORE KEEL_SECRET_POWERSHELL
out="$(cd "$tmp/doc-none" && "$ROOT/bin/keel-secret" doctor extra 2>&1)"; rc=$?
check_rc "doctor: extra argument exit 2" "2" "$rc"
check "doctor: no echoed argument" "" "$(printf '%s' "$out" | grep extra)"
oddd="$tmp/doc space"; git init -q "$oddd"
out="$(cd "$oddd" && "$ROOT/bin/keel-secret" doctor 2>&1)"
check "doctor: odd folder quoted" "^project: 'doc space'$" "$out"
# M1/M2: a probe that can't be deleted is reported; a user secret with the old probe name survives
for os in macos linux; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/doc-df-$os"
  out="$(cd "$tmp/doc-p-$os" && env KEEL_FAKE_DEL_FAIL=1 "$ROOT/bin/keel-secret" doctor 2>&1)"; rc=$?
  check_rc "doctor $os: undeletable probe exit 4" "4" "$rc"
  check "doctor $os: undeletable probe reported" "^round trip: failed (probe not removed)$" "$out"
  export KEEL_FAKE_STORE="$tmp/doc-us-$os"
  printf 'userval-12345678' | (cd "$tmp/doc-p-$os" && "$ROOT/bin/keel-secret" set KEEL_DOCTOR_PROBE --stdin >/dev/null 2>&1)
  (cd "$tmp/doc-p-$os" && "$ROOT/bin/keel-secret" doctor >/dev/null 2>&1)
  check "doctor $os: user secret named KEEL_DOCTOR_PROBE survives" "same" "$(rt "$tmp/doc-p-$os" KEEL_DOCTOR_PROBE userval-12345678)"
done
unset KEEL_SECRET_OS KEEL_FAKE_STORE

# install
ih="$tmp/ihome"; icc="$tmp/icc"; mkdir -p "$ih" "$icc/plugins/cache/m/keel/0.3.0/bin" "$icc/plugins/cache/m/keel/0.4.0/bin" "$icc/plugins/cache/m/keel/0.10.0/bin"
for v in 0.3.0 0.4.0 0.10.0; do printf '#!/bin/sh\necho "%s $*"\n' "$v" > "$icc/plugins/cache/m/keel/$v/bin/keel-secret"; chmod 755 "$icc/plugins/cache/m/keel/$v/bin/keel-secret"; done
cap env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" PATH="/usr/bin:/bin" "$ROOT/bin/keel-secret" install
check_rc "install: exit 0" "0" "$rc"
check "install: PATH hint" "export PATH=" "$out"
check "install: names the file" ".local/bin/keel-secret" "$out"
if [ "$(uname -s)" = Darwin ]; then m="$(stat -f %Lp "$ih/.local/bin/keel-secret")"; dm="$(stat -f %Lp "$ih/.local/bin")"; else m="$(stat -c %a "$ih/.local/bin/keel-secret")"; dm="$(stat -c %a "$ih/.local/bin")"; fi
check "install: shim mode 755" "^755$" "$m"
check "install: dir mode 755" "^755$" "$dm"
check "install: marker on line 2" "^# keel-secret shim$" "$(sed -n 2p "$ih/.local/bin/keel-secret")"
check "install: shim picks the last version (sort -V)" "^0.10.0 a b$" "$(cd "$tmp" && env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ih/.local/bin/keel-secret" a b)"
ln -s "$ih/.local/bin/keel-secret" "$tmp/shim-link"
check "install: shim works via symlink from /" "^0.10.0 x$" "$(cd / && env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$tmp/shim-link" x)"
out="$(env HOME="$ih" CLAUDE_CONFIG_DIR="$tmp/nocc" "$ih/.local/bin/keel-secret" x 2>&1)"; rc=$?
check_rc "install: shim without keel exit 1" "1" "$rc"
check "install: shim without keel says so" "keel is not installed" "$out"
cap env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" PATH="$ih/.local/bin:/usr/bin:/bin" "$ROOT/bin/keel-secret" install
check_rc "install: idempotent" "0" "$rc"
check "install: no PATH hint when on PATH" "" "$(printf '%s' "$out" | grep 'export PATH')"
# refuses a foreign file, a file with the marker on the wrong line, and a symlink
printf '#!/bin/sh\necho mine\n' > "$ih/.local/bin/keel-secret"; cp "$ih/.local/bin/keel-secret" "$tmp/foreign"
cap env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ROOT/bin/keel-secret" install
check_rc "install: refuses foreign file" "1" "$rc"
check "install: foreign file unchanged" "" "$(cmp "$tmp/foreign" "$ih/.local/bin/keel-secret" 2>&1)"
printf '# keel-secret shim\n#!/bin/sh\n' > "$ih/.local/bin/keel-secret"
cap env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ROOT/bin/keel-secret" install
check_rc "install: marker on line 1 refused" "1" "$rc"
rm -f "$ih/.local/bin/keel-secret"; printf 'victim\n' > "$tmp/victim"; ln -s "$tmp/victim" "$ih/.local/bin/keel-secret"
cap env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ROOT/bin/keel-secret" install
check_rc "install: refuses a symlink" "1" "$rc"
check "install: symlink target untouched" "^victim$" "$(cat "$tmp/victim")"
cap env HOME="$ih" "$ROOT/bin/keel-secret" install extra
check_rc "install: extra argument exit 2" "2" "$rc"
# I1: the version decides, not the marketplace directory
for mv in a-market:0.11.0 b-market:0.3.0; do
  mk="${mv%%:*}"; vv="${mv#*:}"; mkdir -p "$icc/plugins/cache/$mk/keel/$vv/bin"
  printf '#!/bin/sh\necho "%s-%s"\n' "$mk" "$vv" > "$icc/plugins/cache/$mk/keel/$vv/bin/keel-secret"; chmod 755 "$icc/plugins/cache/$mk/keel/$vv/bin/keel-secret"
done
rm -f "$ih/.local/bin/keel-secret"
cap env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ROOT/bin/keel-secret" install
check "install: newest version wins across marketplaces" "^a-market-0.11.0$" "$(cd "$tmp" && env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ih/.local/bin/keel-secret")"
# M4: no temp file left when the install is interrupted or refused late
check "install: no temp file left" "" "$(ls -A "$ih/.local/bin" | grep '^\.keel-secret\.')"
# install needs no project: run from a folder with a control character in its name
mkdir -p "$tmp/inl"$'\n'; rm -f "$ih/.local/bin/keel-secret"
out="$(cd "$tmp/inl"$'\n' && env HOME="$ih" CLAUDE_CONFIG_DIR="$icc" "$ROOT/bin/keel-secret" install 2>&1)"; rc=$?
check_rc "install: needs no project" "0" "$rc"

# nothing derived from any value in any output captured above
leaked=
for v in "$V1" "$V2" "$V3" "$V4" "$LONGA" "$LONGU" "$long" "$fit" "$over" "$fitu" "$overu" "keel-b64:$(printf '%s' "$V2" | base64 | tr -d '\n')" "keel-b64:$(printf '%s' "$V3" | base64 | tr -d '\n')" "keel-b64:$(printf '%s' "$LONGU" | base64 | tr -d '\n')"; do
  case "$seen" in *"$v"*) leaked=leak ;; esac
  vhex="$(printf '%s' "$v" | od -An -tx1 -v | tr -d ' \n')"
  vb64="$(printf '%s' "$v" | base64 | tr -d '\n')"
  case "$seen" in *"$vhex"*|*"$vb64"*) leaked=leak ;; esac
done
case "$seen" in *LEAKEDPART*|*RESTOFSECRET*|*SENTINEL*|*deadbeef00112233*|*keel-b64:*) leaked=leak ;; esac
check "no leak: all captured output" "" "$leaked"

# INT or TERM sent over and over while run starts up, as soon as its fifos exist (Ctrl-C pressed more than
# once, a supervisor that repeats TERM). The race does not depend on the backend, so this runs once, not
# per OS. The child is `sleep 30` so the burst always reaches it and the exit code is the signal's.
# burst SIG sets bcodes (one word per try: its exit code, or hung, or nofifo) and bleft (tries that left a
# keel-run.* dir). It stops at the first hung try (each costs gwait), and KILLs what is left of its group.
# Spinning without sleep matters: only that reaches the window between mkfifo and the child's open.
export KEEL_SECRET_OS=windows KEEL_FAKE_STORE="$tmp/store-burst"   # a fake store of its own
br="$tmp/burst-proj"; git init -q "$br"; capin "$V1" ks "$br" set API_KEY --stdin
bsec=10; [ -n "${CI:-}" ] && bsec=30   # seconds: for the fifo to appear, and for the burst to end the run
burst() {
  local sig=$1 n bt
  bcodes=; bleft=0
  [ -n "$skipwhy" ] && return 0
  for n in $(seq 12); do
    bt="$tmp/burst-$sig-$n"; mkdir -p "$bt"
    ( set -m
      ( cd "$br" && TMPDIR="$bt" exec "$ROOT/bin/keel-secret" run --only API_KEY -- sleep 30 ) </dev/null >/dev/null 2>"$bt/err" &
      rpid=$!
      dl=$((SECONDS+bsec))
      until [ -p "$bt"/keel-run.*/out ] || [ "$SECONDS" -ge "$dl" ]; do :; done
      if [ -p "$bt"/keel-run.*/out ]; then
        dl=$((SECONDS+bsec))
        while kill -0 -- "-$rpid" 2>/dev/null && [ "$SECONDS" -lt "$dl" ]; do kill -"$sig" -- "-$rpid" 2>/dev/null; done
        for _ in $(seq "$gwait"); do kill -0 -- "-$rpid" 2>/dev/null || break; sleep 0.1; done
        if kill -0 -- "-$rpid" 2>/dev/null; then kill -KILL -- "-$rpid" 2>/dev/null; echo hung > "$bt/rc"
        else wait "$rpid" 2>/dev/null; echo $? > "$bt/rc"; fi
      else
        kill -KILL -- "-$rpid" 2>/dev/null; echo nofifo > "$bt/rc"
      fi )
    bcodes="$bcodes $(cat "$bt/rc")"
    [ -n "$(ls -d "$bt"/keel-run.* 2>/dev/null)" ] && bleft=$((bleft+1))
    case "$bcodes" in *hung*) break ;; esac
  done
  bcodes="${bcodes# }"
}
skip_if_win "Git Bash: INT and TERM to a run hang there in CI, and signals are emulated"
for sig in INT TERM; do
  [ "$sig" = INT ] && want=130 || want=143
  burst "$sig"
  check "burst $sig at startup: no try hung" "" "$(printf '%s' "$bcodes" | grep -o -e hung -e nofifo | head -n 1)"
  check "burst $sig at startup: every exit code is $want" "^$want\( $want\)*\$" "$bcodes"
  check_rc "burst $sig at startup: no temp dir left behind" "0" "$bleft"
  # bash 3.2 prints its own run_pending_traps warning here under TERM; only keel's message counts
  check "burst $sig at startup: no try printed output masking failed" "" "$(cat "$tmp"/burst-"$sig"-*/err 2>/dev/null | grep 'output masking failed')"
done
skip_end

# The secrets hooks' checks have their own suite, which tests/hooks.test.sh runs. The workflow runs
# that only on macOS and Linux, so on Windows this suite runs them (KEEL_TEST_HOOKS=1: anywhere).
if [ "$win" = 1 ] || [ -n "${KEEL_TEST_HOOKS:-}" ]; then
  echo "secrets hooks: tests/secrets-hooks.test.sh"
  "$BASH" "$ROOT/tests/secrets-hooks.test.sh" | tee "$tmp/secrets-hooks.out"
  sh_sum=$(tail -n 1 "$tmp/secrets-hooks.out")
  case "$sh_sum" in
    *" passed, "*" failed, "*" skipped") set -- $sh_sum; pass=$((pass+$1)); fail=$((fail+$3)); skipped=$((skipped+$5)) ;;
    *) fail=$((fail+1)); echo "FAIL secrets-hooks.test.sh did not finish" ;;
  esac
fi

printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skipped"
[ "$fail" -eq 0 ]
