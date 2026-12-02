#!/usr/bin/env bash
# macOS Keychain backend (via `security`). Sourced by common.sh; bash 3.2 compatible.
# Values printable-ASCII are stored raw; anything else as "keel-b64:" + base64, because
# `security -w` prints non-printable values as hex.

if printf 'QQ==' | base64 -d >/dev/null 2>&1; then _M_D=-d; else _M_D=-D; fi

be_label() { echo "macOS Keychain"; }

# The store tool runs in the developer's own locale, as it would from their terminal.
_sec() { ks_user_locale security "$@"; }

be_ready() {
  command -v security >/dev/null 2>&1 && return 0
  echo "keel-secret: the macOS 'security' tool was not found" >&2
  return 4
}

be_has() { _sec find-generic-password -s keel -a "$1" >/dev/null 2>&1; }

# be_put ACCOUNT LABEL; value on stdin.
be_put() {
  local acct="$1" label val enc hex err back line size n m
  label="$(printf '%s' "$2" | tr -d '"\\\r\n')"
  val="$(cat; printf x)"; val="${val%x}"
  enc="$val"
  case "$val" in
    keel-b64:*) enc= ;;
    *[!\ -~]*) enc= ;;
  esac
  if [ -z "$enc" ] && [ -n "$val" ]; then
    enc="keel-b64:$(printf '%s' "$val" | base64 | tr -d '\n')"
  fi
  hex="$(printf '%s' "$enc" | od -An -tx1 -v | tr -d ' \n')"
  val=
  # `security -i` reads at most 4095 bytes per line and runs the cut-off line as a command, which
  # would store a truncated value. Measure the exact line and refuse before writing anything.
  line="$(printf 'add-generic-password -U -s keel -a %s -l "%s" -X %s' "$acct" "$label" "$hex")"
  size="$(printf '%s' "$line" | LC_ALL=C wc -c | tr -d ' ')"
  if [ "$size" -gt 4094 ]; then
    # The message never depends on the value: it always gives both figures for this name.
    n=$(( (4094 - (size - ${#hex})) / 2 ))
    m=$(( (n - 9) / 4 * 3 ))
    [ "$n" -ge 0 ] || n=0
    [ "$m" -ge 0 ] || m=0
    echo "keel-secret: ${acct#*/} is too long for the macOS Keychain (about $n bytes max for this name, or about $m for non-ASCII; the value was not stored)" >&2
    return 15
  fi
  err="$(printf '%s\n' "$line" | _sec -i 2>&1 >/dev/null)"
  case "$err" in *"Operation not permitted"*) return 10 ;; esac
  # Read back and compare: with -U an old value would survive a failed write.
  back="$(_sec find-generic-password -s keel -a "$acct" -w 2>/dev/null)" || return 1
  [ "$back" = "$enc" ] || return 1
  return 0
}

be_get() {
  local out b
  out="$(_sec find-generic-password -s keel -a "$1" -w 2>/dev/null)" || return 1
  case "$out" in
    keel-b64:*)
      b="${out#keel-b64:}"
      printf '%s' "$b" | base64 "$_M_D" ;;
    *) printf '%s' "$out" ;;
  esac
}

# be_del ACCOUNT: 0 deleted, 1 missing, 2 failed, 10 blocked by the sandbox.
be_del() {
  local err rc
  err="$(_sec delete-generic-password -s keel -a "$1" 2>&1 >/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] && return 0
  case "$err" in *"Operation not permitted"*) return 10 ;; esac
  [ "$rc" -eq 44 ] && return 1
  return 2
}
