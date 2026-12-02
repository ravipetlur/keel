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
mode="$(stat -f %Lp "$common/keel-project-id" 2>/dev/null || stat -c %a "$common/keel-project-id")"
check "core: id file mode 600" "600" "$mode"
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
check "core: root from subdir" "proj" "$(lib "$tmp/proj/sub" ks_root)"
check "core: manifest path" "/.keel/secrets" "$(lib "$tmp/proj" ks_manifest_path)"
check "core: self" "/bin/keel-secret" "$(lib "$tmp/proj" ks_self)"
check "core: dev cmd" "' && '.*/bin/keel-secret' set A" "$(lib "$tmp/proj" ks_dev_cmd set A)"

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

# symlinked invocation resolves the plugin root
ln -s "$ROOT/bin/keel-secret" "$tmp/shim"
(cd "$tmp/proj" && "$tmp/shim" help >/dev/null 2>&1); check "core: runs via symlink" "0" "$?"

# same-shell helper (R4) sanity
check "core: libeval" "yes" "$(libeval "$tmp/proj" 'ks_valid_name OK_1 && echo yes')"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
