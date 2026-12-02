#!/usr/bin/env bash
# Real-store round trip: runs the shipped keel-secret against this machine's OS store
# (no fakes, no KEEL_SECRET_OS). Uses a throwaway project id and removes every item it sets.
# Values are compared inside `sh -c` and never printed. Usage: tests/secrets-backend.test.sh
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
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# This test talks to the real OS store: drop every test override and the fakes directory.
unset KEEL_SECRET_OS KEEL_SECRET_POWERSHELL
for _v in $(env | sed -n 's/^\(KEEL_FAKE_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$_v"; done
_clean=; _ifs=$IFS; IFS=:
for _d in $PATH; do case "$_d" in "$ROOT/tests/fakes"|"$ROOT/tests/fakes/") ;; *) _clean="${_clean:+$_clean:}$_d" ;; esac; done
IFS=$_ifs; PATH="$_clean"; export PATH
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
  [ -n "${oddp:-}" ] && (cd "$oddp" 2>/dev/null && "$KS" rm T11_ODD >/dev/null 2>&1)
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
# Values past one store's limit: a 4 KB value (ASCII, and non-ASCII) and a 9 KB value must be stored
# exactly or refused with exit 1, never stored truncated, and a refused overwrite must leave the earlier
# value intact. Expected exit per OS for 4 KB: macOS 1 (one `security -i` line), Windows 1 (2560
# bytes), Linux 0. 9 KB is refused everywhere (Linux: secret-tool reads at most 8,192 bytes).
case "$(uname -s)" in
  Darwin) want_rc=1; os=macos ;;
  MINGW*|MSYS*) want_rc=1; os=windows ;;
  *) want_rc=0; os=linux ;;
esac
KEEP='keep-SENTINEL-previous-value'
HUGE="SENTINEL"; while [ "${#HUGE}" -lt 4096 ]; do HUGE="${HUGE}abcdefghij0123456789"; done; HUGE="${HUGE:0:4096}"
HUGEU="SENTINEL-"; k=0; while [ "$k" -lt 460 ]; do HUGEU="${HUGEU}é…ü-x"; k=$((k+1)); done   # about 4 KB, non-ASCII
HUGE9="SENTINEL$(head -c 9000 /dev/zero | tr '\0' 'n')"                                      # 9 KB
for kind in ascii nonascii nine; do
  case "$kind" in ascii) big="$HUGE"; w="$want_rc"; sz=4 ;; nonascii) big="$HUGEU"; w="$want_rc"; sz=4 ;; nine) big="$HUGE9"; w=1; sz=9 ;; esac
  set_value T11_HUGE "$KEEP"; check "T11_HUGE $kind: set small value first" "$?"
  err="$(printf '%s' "$big" | ks set T11_HUGE --stdin 2>&1 >/dev/null)"; rc=$?
  [ "$rc" -eq "$w" ]; check "T11_HUGE $kind: $sz KB set exits $w on $os (got $rc)" "$?"
  if [ "$rc" -eq 0 ]; then want="$big"; else want="$KEEP"; fi
  out="$(cd "$proj" && EXPECT="$want" "$KS" run --only T11_HUGE -- sh -c '[ "$T11_HUGE" = "$EXPECT" ] && echo ok' 2>/dev/null)"
  [ "$out" = ok ]; check "T11_HUGE $kind: stored exactly or old value intact (never truncated)" "$?"
  if [ "$w" -eq 1 ]; then
    case "$os" in
      macos) pat='T11_HUGE is too long for the macOS Keychain (about [0-9]* bytes max for this name, or about [0-9]* for non-ASCII; the value was not stored)' ;;
      linux) pat='T11_HUGE is too long for the Secret Service (8191 bytes max; the value was not stored)' ;;
      *) pat='T11_HUGE is too large for' ;;
    esac
    printf '%s' "$err" | grep -q -- "$pat"; check "T11_HUGE $kind: refusal message" "$?"
  fi
  # macOS: the stated limits are real. Store exactly N ASCII bytes, and exactly M non-ASCII bytes.
  if [ "$os" = macos ] && [ "$kind" = ascii ]; then
    maxn="$(printf '%s' "$err" | sed -n 's/.*about \([0-9]*\) bytes max.*/\1/p')"
    maxu="$(printf '%s' "$err" | sed -n 's/.*or about \([0-9]*\) for non-ASCII.*/\1/p')"
    if [ -n "$maxn" ] && [ -n "$maxu" ]; then
      fit="SENTINEL$(head -c "$((maxn - 8))" /dev/zero | tr '\0' 'b')"
      set_value T11_HUGE "$fit"; check "T11_HUGE: exactly $maxn ASCII bytes store" "$?"
      out="$(cd "$proj" && EXPECT="$fit" "$KS" run --only T11_HUGE -- sh -c '[ "$T11_HUGE" = "$EXPECT" ] && echo ok' 2>/dev/null)"
      [ "$out" = ok ]; check "T11_HUGE: exactly $maxn ASCII bytes round trip" "$?"
      fitu="SENTINEL$(printf 'é%.0s' $(seq 1 $(( (maxu - 8) / 2 ))))"
      set_value T11_HUGE "$fitu"; check "T11_HUGE: about $maxu non-ASCII bytes store" "$?"
      out="$(cd "$proj" && EXPECT="$fitu" "$KS" run --only T11_HUGE -- sh -c '[ "$T11_HUGE" = "$EXPECT" ] && echo ok' 2>/dev/null)"
      [ "$out" = ok ]; check "T11_HUGE: about $maxu non-ASCII bytes round trip" "$?"
    else
      bad "T11_HUGE: could not read the stated limits from the refusal"
    fi
  fi
done
# A project folder with a space, an apostrophe and non-ASCII characters (Windows forbids a double quote):
# the store label is still valid, and set, run, list and rm work.
oddp="$tmp/my o'dd prøj"
mkdir -p "$oddp" && (cd "$oddp" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init) || { echo "git init failed" >&2; exit 1; }
oks() { (cd "$oddp" && "$KS" "$@"); }
err="$(printf '%s' "$V2" | oks set T11_ODD --stdin 2>&1 >/dev/null)"; rc=$?
[ "$rc" -eq 0 ] || printf '  (set T11_ODD exited %s: %s)\n' "$rc" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')"
check "T11_ODD: set in an odd folder" "$rc"
out="$(cd "$oddp" && EXPECT="$V2" "$KS" run --only T11_ODD -- sh -c '[ "$T11_ODD" = "$EXPECT" ] && echo ok' 2>/dev/null)"
[ "$out" = ok ]; check "T11_ODD: injected exactly" "$?"
oks list 2>/dev/null | grep -q '^T11_ODD  set'; check "T11_ODD: list shows set" "$?"
oid="$(cat "$oddp/.git/keel-project-id" 2>/dev/null)"
if [ "$os" = macos ]; then
  # attributes only (no -w): the label keeps the folder name, apostrophe and UTF-8 bytes included
  security find-generic-password -s keel -a "$oid/T11_ODD" 2>/dev/null | grep -qF "keel: T11_ODD (my o'dd pr\\303\\270j)"
  check "T11_ODD: label names the odd folder" "$?"
fi
oks rm T11_ODD >/dev/null 2>&1; check "T11_ODD: rm" "$?"
oks list 2>/dev/null | grep -q '^T11_ODD  missing'; check "T11_ODD: list shows missing" "$?"

HUGE=; HUGEU=; HUGE9=; big=; want=; KEEP=; fit=; fitu=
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
printf 'odd folder project id: %s\n' "${oid:-unknown}"
printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
