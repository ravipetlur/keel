#!/usr/bin/env bash
# Tests for bin/keel-secret and lib/secret/*. Usage: tests/secrets.test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0

check() { # name, expected substring ("" = no output), actual
  if { [ -z "$2" ] && [ -z "$3" ]; } || { [ -n "$2" ] && printf '%s' "$3" | grep -q -- "$2"; }; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "${2:-<no output>}" "${3:-<no output>}"
  fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/keel-secrets.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

ks() { (cd "$1" && shift && "$ROOT/bin/keel-secret" "$@"); }
lib() { (cd "$1" && shift && KS_HOME="$ROOT" bash -c '. "$KS_HOME/lib/secret/common.sh"; "$@"' _ "$@"); }
# Evaluate a snippet in the same shell as common.sh (ruling R4).
libeval() { (cd "$1" && KS_HOME="$ROOT" bash -c '. "$KS_HOME/lib/secret/common.sh"; eval "$1"' _ "$2"); }

git init -q "$tmp/proj" && git -C "$tmp/proj" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$tmp/proj/sub/dir"

# CLI
ks "$tmp/proj" help >/dev/null 2>&1;      check "core: help exits 0" "0" "$?"
ks "$tmp/proj" --help >/dev/null 2>&1;    check "core: --help exits 0" "0" "$?"
check "core: help prints usage" "Usage" "$(ks "$tmp/proj" help)"
ks "$tmp/proj" nonsense >/dev/null 2>&1;  check "core: unknown command exits 2" "2" "$?"

# names
for n in A _X STRIPE_SECRET_KEY; do lib "$tmp/proj" ks_valid_name "$n"; check "core: valid name $n" "0" "$?"; done
for n in a 1A A-B "A B" ""; do lib "$tmp/proj" ks_valid_name "$n"; check "core: invalid name '$n'" "1" "$?"; done

# project id
id="$(lib "$tmp/proj" ks_project_id)"
check "core: id created" '^[0-9a-f]\{16\}$' "$id"
common="$(git -C "$tmp/proj" rev-parse --git-common-dir)"; case "$common" in /*) ;; *) common="$tmp/proj/$common";; esac
if [ "$(uname -s)" = Darwin ]; then mode="$(stat -f %Lp "$common/keel-project-id")"; else mode="$(stat -c %a "$common/keel-project-id")"; fi
check "core: id file mode 600" "^600$" "$mode"
check "core: id same from subdir" "$id" "$(lib "$tmp/proj/sub/dir" ks_project_id)"
git -C "$tmp/proj" worktree add -q "$tmp/wt" -b wt-branch >/dev/null 2>&1
check "core: id same from worktree" "$id" "$(lib "$tmp/wt" ks_project_id)"
git clone -q "$tmp/proj" "$tmp/clone"
cid="$(lib "$tmp/clone" ks_project_id)"
check "core: clone gets a new id" '^[0-9a-f]\{16\}$' "$cid"
[ "$cid" != "$id" ]; check "core: clone id differs" "0" "$?"
mkdir -p "$tmp/plain"
p1="$(lib "$tmp/plain" ks_project_id)"
check "core: outside git" '^path-[0-9a-f]\{16\}$' "$p1"
check "core: outside git stable" "$p1" "$(lib "$tmp/plain" ks_project_id)"
check "core: label" "proj" "$(lib "$tmp/proj/sub" ks_project_label)"
check "core: account" "$id/API_KEY" "$(lib "$tmp/proj" ks_account API_KEY)"
proot="$(cd "$tmp/proj" && pwd -P)"; wroot="$(cd "$tmp/wt" && pwd -P)"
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
odd="$tmp/o'dd proj"; git init -q "$odd"
mkdir -p "$tmp/stub/bin"; printf '#!/bin/sh\nprintf "%%s" "$(pwd -P)"; for a in "$@"; do printf "|%%s" "$a"; done; echo\n' > "$tmp/stub/bin/keel-secret"; chmod 755 "$tmp/stub/bin/keel-secret"
oddroot="$(cd "$odd" && pwd -P)"
cmd="$(cd "$odd" && KS_HOME="$tmp/stub" bash -c '. "$1/lib/secret/common.sh"; ks_dev_cmd set "A'"'"'B" "x y"' _ "$ROOT")"
check "core: dev cmd quoting round trip" "^$oddroot|set|A'B|x y$" "$(cd "$tmp" && bash -c "$cmd")"

# symlinked id file
git init -q "$tmp/sym"; : > "$tmp/target"
ln -s "$tmp/target" "$tmp/sym/.git/keel-project-id"
lib "$tmp/sym" ks_project_id >/dev/null 2>&1; check "core: symlinked id file refused" "1" "$?"
check "core: symlink target untouched" "" "$(cat "$tmp/target")"

# OS detection and exit helpers
check "core: os override" "linux" "$(KEEL_SECRET_OS=linux lib "$tmp/proj" ks_os)"
check "core: os detect" '^\(macos\|linux\|windows\|unknown\)$' "$(lib "$tmp/proj" ks_os)"
lib "$tmp/proj" ks_die 7 boom >/dev/null 2>&1; check "core: die exit code" "7" "$?"
check "core: die message" "^keel-secret: boom$" "$(lib "$tmp/proj" ks_die 7 boom 2>&1)"
out="$(lib "$tmp/proj" ks_needs_dev sandbox "line one" "line two" 2>&1)"; rc=$?
check "core: needs_dev exit 3" "3" "$rc"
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
git init -q "$tmp/lk1"; : > "$tmp/lk-target"; mkdir -p "$tmp/lk-dir"; ln -s "$tmp/lk-dir" "$tmp/lk1/.keel"
lib "$tmp/lk1" ks_manifest_add X >/dev/null 2>&1; check "core: symlinked .keel add refused" "1" "$?"
lib "$tmp/lk1" ks_manifest_names >/dev/null 2>&1; check "core: symlinked .keel read refused" "1" "$?"
check "core: symlinked .keel target untouched" "" "$(ls "$tmp/lk-dir")"
git init -q "$tmp/lk2"; mkdir -p "$tmp/lk2/.keel"; ln -s "$tmp/lk-target" "$tmp/lk2/.keel/secrets"
lib "$tmp/lk2" ks_manifest_add X >/dev/null 2>&1; check "core: symlinked secrets add refused" "1" "$?"
lib "$tmp/lk2" ks_manifest_names >/dev/null 2>&1; check "core: symlinked secrets read refused" "1" "$?"
check "core: symlinked secrets message" "is a symbolic link; refusing" "$(lib "$tmp/lk2" ks_manifest_names 2>&1)"
check "core: symlinked secrets target untouched" "" "$(cat "$tmp/lk-target")"

# symlinked invocation resolves the plugin root
ln -s "$ROOT/bin/keel-secret" "$tmp/shim"
(cd "$tmp/proj" && "$tmp/shim" help >/dev/null 2>&1); check "core: runs via symlink" "0" "$?"

# same-shell helper (R4) sanity
check "core: libeval" "yes" "$(libeval "$tmp/proj" 'ks_valid_name OK_1 && echo yes')"

# backends, set --stdin, list, rm (fakes only; never the real keychain)
V1='sk_test_SENTINEL "q" $x \ end'
V2=$'caf\xc3\xa9-SENTINEL-\x09tab'
V3=$'-----BEGIN KEY-----\nSENTINELline2abc\n-----END KEY-----'
V4='deadbeef00112233'
export PATH="$ROOT/tests/fakes:$PATH"
for os in macos linux; do
  export KEEL_SECRET_OS="$os" KEEL_FAKE_STORE="$tmp/store-$os"
  rm -rf "$KEEL_FAKE_STORE"
  seen=""
  git init -q "$tmp/b-$os"; p="$tmp/b-$os"
  out="$(printf '%s' "$V1" | ks "$p" set API_KEY --stdin 2>&1)"; rc=$?; seen="$seen$out"
  check "$os: set stores" "stored API_KEY in" "$out"
  check "$os: set exit 0" "0" "$rc"
  for pair in "V1:$V1" "V2:$V2" "V3:$V3" "V4:$V4"; do
    vn="${pair%%:*}"; vv="${pair#*:}"
    printf '%s' "$vv" | ks "$p" set API_KEY --stdin >/dev/null 2>&1
    check "$os: round trip exact $vn" "same" "$(EXPECT="$vv" libeval "$p" 'ks_load_backend; v=$(be_get "$(ks_account API_KEY)"); [ "$v" = "$EXPECT" ] && echo same')"
  done
  printf 'abcdefgh\n\n' | ks "$p" set TRIM --stdin >/dev/null 2>&1
  check "$os: trailing newline stripped" "same" "$(EXPECT=abcdefgh libeval "$p" 'ks_load_backend; v=$(be_get "$(ks_account TRIM)"); [ "$v" = "$EXPECT" ] && echo same')"
  out="$(printf '\n' | ks "$p" set EMPTY --stdin 2>&1)"; rc=$?; seen="$seen$out"
  check "$os: empty refused" "1" "$rc"
  out="$(printf 'abc' | ks "$p" set SHORT --stdin 2>&1 >/dev/null)"; seen="$seen$out"
  check "$os: short warns" "shorter than 8" "$out"
  check "$os: manifest gets name" "^API_KEY$" "$(cat "$p/.keel/secrets")"
  printf 'OTHER  # a note\n' >> "$p/.keel/secrets"
  out="$(ks "$p" list 2>&1)"; seen="$seen$out"
  check "$os: list shows set" "^API_KEY  set$" "$out"
  check "$os: list shows missing with note" "^OTHER  missing  # a note$" "$out"
  out="$(ks "$p" rm API_KEY 2>&1)"; seen="$seen$out"
  check "$os: rm" "^removed API_KEY$" "$out"
  check "$os: list after rm" "^API_KEY  missing$" "$(ks "$p" list 2>&1)"
  ks "$p" rm API_KEY >/dev/null 2>&1; check "$os: rm again fails" "1" "$?"
  odd="$tmp/my \"odd\" prøj-$os"; git init -q "$odd"
  printf '%s' "$V1" | ks "$odd" set API_KEY --stdin >/dev/null 2>&1; check "$os: odd folder name" "0" "$?"
  hex1="$(printf '%s' "$V1" | od -An -tx1 | tr -d ' \n')"
  b64="$(printf '%s' "$V1" | base64 | tr -d '\n')"
  case "$seen" in *SENTINEL*|*deadbeef00112233*|*"$hex1"*|*"$b64"*) leaked=leak ;; *) leaked= ;; esac
  check "$os: no leak" "" "$leaked"
done
export KEEL_SECRET_OS=macos KEEL_FAKE_STORE="$tmp/store-sb"
out="$(printf '%s' "$V1" | KEEL_FAKE_SANDBOX=1 ks "$odd" set API_KEY --stdin 2>&1)"; rc=$?
check "macos: sandbox write exit 3" "3" "$rc"
check "macos: sandbox machine line" "keel-secret: needs-developer: sandbox" "$(printf '%s\n' "$out" | sed -n 1p)"
check "macos: sandbox dev command" "cd '" "$out"
case "$out" in *SENTINEL*) leaked=leak ;; *) leaked= ;; esac; check "macos: sandbox no leak" "" "$leaked"
export KEEL_SECRET_OS=linux
printf '%s' "$V1" | KEEL_FAKE_NO_DBUS=1 ks "$tmp/b-linux" set API_KEY --stdin >/dev/null 2>&1
check "linux: no dbus exits 4" "4" "$?"
unset KEEL_SECRET_OS KEEL_FAKE_STORE

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
