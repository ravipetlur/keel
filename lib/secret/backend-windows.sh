#!/usr/bin/env bash
# Windows Credential Manager backend. Sourced by common.sh; bash 3.2 compatible.
# Talks to lib/secret/store.ps1 (run by powershell.exe) over stdin/stdout: one TAB-separated
# request per line, one response line per request, values and labels as base64 of UTF-8.
# Nothing sensitive goes in argv, and no value or encoding of it goes through a heredoc or
# here-string (bash can back those with a temp file): pipes and process substitution only.

if printf 'QQ==' | base64 -d >/dev/null 2>&1; then _W_D=-d; else _W_D=-D; fi

be_label() { echo "Windows Credential Manager"; }

_w_exe() { printf '%s' "${KEEL_SECRET_POWERSHELL:-powershell.exe}"; }

be_ready() {
  command -v "$(_w_exe)" >/dev/null 2>&1 && return 0
  echo "keel-secret: powershell.exe was not found" >&2
  return 4
}

# _w_ps: requests on stdin, responses on stdout. The helper's stderr is dropped, except that doctor sets
# KS_W_ERR to a file to show why the helper failed to run (load errors; doctor sends only its probe).
_w_ps() {
  local f="$KS_HOME/lib/secret/store.ps1"
  if command -v cygpath >/dev/null 2>&1; then f="$(cygpath -w "$f")"; fi
  ks_user_locale "$(_w_exe)" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$f" 2>"${KS_W_ERR:-/dev/null}"
}

_w_enc() { base64 | tr -d '\n'; }
_w_dec() { base64 "$_W_D"; }
_w_noanswer() { echo "keel-secret: the Windows store helper did not answer" >&2; }

# _w_batch OP ACCOUNT...: one PowerShell call; fills _W_R[i] with the response to each request.
# Returns 1 (and says so) if the helper gave fewer answers than requests.
_w_batch() {
  local op="$1" a line i=0 n
  shift; n=$#
  _W_R=()
  [ "$n" -gt 0 ] || return 0
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [ "$i" -lt "$n" ] || break
    _W_R[$i]="$line"; i=$((i+1))
  done < <(for a in "$@"; do printf '%s\t%s\n' "$op" "$a"; done | _w_ps)
  [ "$i" -eq "$n" ] && return 0
  _w_noanswer
  return 1
}

be_has() { _w_batch has "$1" || return 1; [ "${_W_R[0]}" = yes ]; }

# be_has_all ACCOUNT...: fills KS_HAS[i] (1/0) with one PowerShell call.
be_has_all() {
  local i=0 a
  KS_HAS=()
  for a in "$@"; do KS_HAS[$i]=0; i=$((i+1)); done
  _w_batch has "$@" || return 1
  i=0
  for a in "$@"; do
    [ "${_W_R[$i]}" = yes ] && KS_HAS[$i]=1
    i=$((i+1))
  done
}

# _w_label LABEL: its first 256 bytes, without a UTF-8 character cut in half at the end.
_w_label() {
  local s="${1:0:256}" b c=0 n drop=0 k
  if [ "${#1}" -gt 256 ]; then
    set -- $(printf '%s' "${s: -4}" | od -An -tu1 -v)   # the last bytes, as numbers
    k=$#
    while [ "$k" -ge 1 ]; do
      eval "b=\${$k}"
      if [ "$b" -ge 128 ] && [ "$b" -le 191 ] && [ "$c" -lt 3 ]; then c=$((c+1)); k=$((k-1)); continue; fi
      if [ "$b" -ge 192 ]; then
        n=2; [ "$b" -ge 224 ] && n=3; [ "$b" -ge 240 ] && n=4
        [ $((c+1)) -lt "$n" ] && drop=$((c+1))
      fi
      break
    done
    s="${s:0:$((256-drop))}"
  fi
  printf '%s' "$s"
}

# be_put ACCOUNT LABEL; value on stdin. 0 ok, 1 error, 14 too big.
be_put() {
  local acct="$1" lb vb resp
  lb="$(_w_label "$2" | _w_enc)"
  vb="$(cat; printf x)"; vb="${vb%x}"
  vb="$(printf '%s' "$vb" | _w_enc)"
  # the request travels on a pipe, never in argv (printf is a builtin)
  resp="$(printf 'put\t%s\t%s\t%s\n' "$acct" "$lb" "$vb" | _w_ps | head -n 1)"
  vb=
  resp="${resp%$'\r'}"
  case "$resp" in
    ok) return 0 ;;
    "err too-big") return 14 ;;
    "") _w_noanswer; return 1 ;;
    *) return 1 ;;
  esac
}

be_get() {
  local r
  _w_batch get "$1" || { _W_R=(); return 1; }
  r="${_W_R[0]}"; _W_R=()
  case "$r" in
    "val "*) printf '%s' "${r#val }" | _w_dec ;;
    *) return 1 ;;
  esac
}

# be_get_all ACCOUNT...: one PowerShell call for all of them.
be_get_all() {
  local a i=0
  KS_VAL=(); KS_HAS=()
  [ "$#" -gt 0 ] || return 0
  for a in "$@"; do KS_HAS[$i]=0; KS_VAL[$i]=; i=$((i+1)); done
  _w_batch get "$@" || { _W_R=(); return 1; }
  i=0
  for a in "$@"; do
    case "${_W_R[$i]}" in
      "val "*) KS_HAS[$i]=1; KS_VAL[$i]="$(printf '%s' "${_W_R[$i]#val }" | _w_dec && printf x)"   # x: keep a trailing CR
               KS_VAL[$i]="${KS_VAL[$i]%x}" ;;
    esac
    i=$((i+1))
  done
  _W_R=()
}

# be_del ACCOUNT: 0 deleted, 1 missing, 2 failed (including no answer).
be_del() {
  _w_batch del "$1" || { _W_R=(); return 2; }
  case "${_W_R[0]}" in ok) _W_R=(); return 0 ;; missing) _W_R=(); return 1 ;; esac
  _W_R=(); return 2
}
