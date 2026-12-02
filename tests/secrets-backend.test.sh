#!/usr/bin/env bash
# Real-store round trip: runs the shipped keel-secret against this machine's OS store
# (no fakes, no KEEL_SECRET_OS). Uses a throwaway project id and removes every item it sets.
# Values are compared inside `sh -c` and never printed. Usage: tests/secrets-backend.test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KS="$ROOT/bin/keel-secret"
pass=0; fail=0

ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; }
check() { # name, condition result (0 = pass)
  if [ "$2" -eq 0 ]; then ok; else bad "$1"; fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/keel-backend.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
proj="$tmp/proj"
names1="T11_V1 T11_V2 T11_V3 T11_V4 T11_BIG_ASCII T11_BIG_UTF8"
names="$names1 T11_HUGE"

cleanup() {
  local n
  for n in $names; do (cd "$proj" 2>/dev/null && "$KS" rm "$n" >/dev/null 2>&1); done
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

git init -q "$proj" && git -C "$proj" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init || { echo "git init failed" >&2; exit 1; }
ks() { (cd "$proj" && "$KS" "$@"); }

# Test values (V1-V4 from the unit tests, plus two large ones).
V1='sk_test_SENTINEL "q" $x \ end'
V2=$'caf\xc3\xa9-SENTINEL-\x09tab'
V3=$'-----BEGIN KEY-----\nSENTINELline2abc\n-----END KEY-----'
V4='deadbeef00112233'
BIGA="SENTINEL"; while [ "${#BIGA}" -lt 1500 ]; do BIGA="${BIGA}abcdefghij0123456789"; done; BIGA="${BIGA:0:1500}"
BIGU="SENTINEL-"; i=0; while [ "$i" -lt 110 ]; do BIGU="${BIGU}é…ü-x"; i=$((i+1)); done  # about 1 KB, non-ASCII

# Prime the project id and verify the store is usable before going further.
ks list >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 4 ]; then echo "store unavailable on this machine; cannot run" >&2; exit 4; fi


set_value() { # NAME VALUE
  local err rc
  err="$(printf '%s' "$2" | ks set "$1" --stdin 2>&1 >/dev/null)"; rc=$?
  # keel-secret's messages never contain a value, so its first lines are safe to show.
  [ "$rc" -eq 0 ] || printf '  (set %s exited %s: %s)\n' "$1" "$rc" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')"
  return "$rc"
}

i=0
for n in $names1; do
  case "$n" in
    T11_V1) v="$V1" ;; T11_V2) v="$V2" ;; T11_V3) v="$V3" ;; T11_V4) v="$V4" ;;
    T11_BIG_ASCII) v="$BIGA" ;; T11_BIG_UTF8) v="$BIGU" ;;
  esac
  set_value "$n" "$v"; check "$n: set --stdin" "$?"

  # Exact injection, compared inside sh -c.
  out="$(cd "$proj" && EXPECT="$v" "$KS" run --only "$n" -- sh -c '[ "$'"$n"'" = "$EXPECT" ] && echo ok' 2>/dev/null)"
  [ "$out" = ok ]; check "$n: injected exactly" "$?"

  # Printed masked, never in clear.
  out="$(cd "$proj" && "$KS" run --only "$n" -- sh -c 'printf %s "$'"$n"'"' 2>/dev/null)"
  case "$out" in *"[masked:$n]"*) m=0 ;; *) m=1 ;; esac
  check "$n: output masked" "$m"
  case "$out" in *SENTINEL*) m=1 ;; *) m=0 ;; esac
  check "$n: no SENTINEL in output" "$m"
done
# A 4 KB value must be stored exactly or refused (exit 1), never stored truncated, and a refused
# overwrite must leave the earlier value intact. The comparison happens inside sh -c.
KEEP='keep-SENTINEL-previous-value'
HUGE="SENTINEL"; while [ "${#HUGE}" -lt 4096 ]; do HUGE="${HUGE}abcdefghij0123456789"; done; HUGE="${HUGE:0:4096}"
set_value T11_HUGE "$KEEP"; check "T11_HUGE: set small value first" "$?"
printf '%s' "$HUGE" | ks set T11_HUGE --stdin >/dev/null 2>&1; rc=$?
case "$rc" in 0|1) check "T11_HUGE: 4 KB set exits 0 or 1" 0 ;; *) bad "T11_HUGE: 4 KB set exited $rc" ;; esac
if [ "$rc" -eq 0 ]; then want="$HUGE"; else want="$KEEP"; fi
out="$(cd "$proj" && EXPECT="$want" "$KS" run --only T11_HUGE -- sh -c '[ "$T11_HUGE" = "$EXPECT" ] && echo ok' 2>/dev/null)"
[ "$out" = ok ]; check "T11_HUGE: stored exactly or old value intact (never truncated)" "$?"
HUGE=; want=; KEEP=
v=; BIGA=; BIGU=; V1=; V2=; V3=; V4=
pid="$(cat "$proj/.git/keel-project-id" 2>/dev/null)"

# list shows them set.
lst="$(ks list 2>/dev/null)"
for n in $names; do
  printf '%s\n' "$lst" | grep -q "^$n  set"; check "$n: list shows set" "$?"
done

# rm removes them; list shows them missing.
for n in $names; do ks rm "$n" >/dev/null 2>&1; check "$n: rm" "$?"; done
lst="$(ks list 2>/dev/null)"
for n in $names; do
  printf '%s\n' "$lst" | grep -q "^$n  missing"; check "$n: list shows missing" "$?"
done

# Cleanup now (the trap repeats it harmlessly), then doctor. Doctor's overall exit code is not
# asserted: headless CI has no dialogs. Only its store round-trip line matters.
cleanup_items() { local n; for n in $names; do ks rm "$n" >/dev/null 2>&1; done; }
cleanup_items
doc="$(ks doctor 2>&1)"
printf '%s\n' "$doc" | grep -q '^round trip: ok$'; check "doctor: round trip ok" "$?"

printf 'project id: %s\n' "${pid:-unknown}"
printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
