#!/usr/bin/env bash
# Windows Credential Manager backend. Sourced by common.sh; bash 3.2 compatible.
# Talks to lib/secret/store.ps1 (run by powershell.exe) over stdin/stdout: one TAB-separated
# request per line, one response line per request, values and labels as base64 of UTF-8.
# Nothing sensitive ever goes in argv.

be_label() { echo "Windows Credential Manager"; }

_w_exe() { printf '%s' "${KEEL_SECRET_POWERSHELL:-powershell.exe}"; }

be_ready() {
  command -v "$(_w_exe)" >/dev/null 2>&1 && return 0
  echo "keel-secret: powershell.exe was not found" >&2
  return 4
}

# _w_ps: requests on stdin, responses on stdout.
_w_ps() {
  local f="$KS_HOME/lib/secret/store.ps1"
  if command -v cygpath >/dev/null 2>&1; then f="$(cygpath -w "$f")"; fi
  "$(_w_exe)" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$f" 2>/dev/null
}

_w_enc() { base64 | tr -d '\n'; }
_w_dec() {
  local d
  if printf 'QQ==' | base64 -d >/dev/null 2>&1; then d=-d; else d=-D; fi
  base64 "$d"
}

# _w_one REQUEST...: send the lines, print the first response line without any CR.
_w_one() {
  local line
  line="$(printf '%s\n' "$@" | _w_ps | head -n 1)" || return 1
  printf '%s' "${line%$'\r'}"
}

be_has() { [ "$(_w_one "$(printf 'has\t%s' "$1")")" = yes ]; }

# be_put ACCOUNT LABEL; value on stdin. 0 ok, 1 error, 14 too big.
be_put() {
  local acct="$1" lb vb req resp
  lb="$(printf '%s' "$2" | _w_enc)"
  vb="$(cat; printf x)"; vb="${vb%x}"
  vb="$(printf '%s' "$vb" | _w_enc)"
  # the request travels on a pipe, never in argv (printf is a builtin)
  resp="$(printf 'put\t%s\t%s\t%s\n' "$acct" "$lb" "$vb" | _w_ps | head -n 1)"
  vb=
  resp="${resp%$'\r'}"
  case "$resp" in
    ok) return 0 ;;
    "err too-big") return 14 ;;
    *) return 1 ;;
  esac
}

be_get() {
  local resp
  resp="$(_w_one "$(printf 'get\t%s' "$1")")"
  case "$resp" in
    "val "*) printf '%s' "${resp#val }" | _w_dec ;;
    *) return 1 ;;
  esac
}

# be_get_all ACCOUNT...: one PowerShell call for all of them.
be_get_all() {
  local a i=0 out line
  KS_VAL=(); KS_HAS=()
  out="$(for a in "$@"; do printf 'get\t%s\n' "$a"; done | _w_ps)"
  for a in "$@"; do KS_HAS[$i]=0; KS_VAL[$i]=; i=$((i+1)); done
  i=0
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [ "$i" -lt "$#" ] || break
    case "$line" in
      "val "*) KS_HAS[$i]=1; KS_VAL[$i]="$(printf '%s' "${line#val }" | _w_dec)" ;;
    esac
    i=$((i+1))
  done <<EOF2
$out
EOF2
}

# be_del ACCOUNT: 0 deleted, 1 missing or failed.
be_del() { [ "$(_w_one "$(printf 'del\t%s' "$1")")" = ok ]; }
