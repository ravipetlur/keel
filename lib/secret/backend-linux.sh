#!/usr/bin/env bash
# Linux Secret Service backend (via libsecret's `secret-tool`). Sourced by common.sh.

be_label() { echo "Secret Service"; }

# secret-tool runs in the developer's locale: GLib converts its arguments (the label) from it.
_st() { ks_user_locale secret-tool "$@"; }

be_ready() {
  local err
  if ! command -v secret-tool >/dev/null 2>&1; then
    echo "keel-secret: secret-tool not found. Install libsecret-tools (e.g. apt install libsecret-tools)" >&2
    return 4
  fi
  err="$(_st lookup service keel account keel-probe-nonexistent 2>&1 >/dev/null)"
  if [ -n "$err" ]; then
    echo "keel-secret: no Secret Service is reachable (is a keyring such as gnome-keyring running and unlocked?)" >&2
    return 4
  fi
  return 0
}

be_has() { _st lookup service keel account "$1" >/dev/null 2>&1; }

# _l_utf8: are the bytes on stdin valid UTF-8 (RFC 3629: no overlong forms, no surrogates, nothing
# past U+10FFFF)? secret-tool stores text, so keel checks before writing.
_l_utf8() {
  od -An -tu1 -v | awk '
    { for (i = 1; i <= NF; i++) {
        b = $i + 0
        if (need) { if (b < lo || b > hi) { bad = 1; exit } lo = 128; hi = 191; need--; continue }
        if (b < 128) continue
        lo = 128; hi = 191
        if (b >= 194 && b <= 223) need = 1
        else if (b == 224) { need = 2; lo = 160 }
        else if (b >= 225 && b <= 239 && b != 237) need = 2
        else if (b == 237) { need = 2; hi = 159 }
        else if (b == 240) { need = 3; lo = 144 }
        else if (b >= 241 && b <= 243) need = 3
        else if (b == 244) { need = 3; hi = 143 }
        else { bad = 1; exit }
      } }
    END { exit (bad || need) ? 1 : 0 }'
}

# be_put ACCOUNT LABEL; value on stdin. 0 ok, 1 error, 15 refused (the reason is already printed).
# secret-tool reads at most 8,192 bytes of stdin: it stores the cut-off value and still exits 0. So a
# value that long is refused before anything is written, and every write is read back and compared.
be_put() {
  local acct="$1" val back size
  val="$(cat; printf x)"; val="${val%x}"
  size="$(printf '%s' "$val" | wc -c | tr -d ' ')"
  if [ "$size" -ge 8192 ]; then
    val=
    echo "keel-secret: ${acct#*/} is too long for the Secret Service (8191 bytes max; the value was not stored)" >&2
    return 15
  fi
  if ! printf '%s' "$val" | _l_utf8; then
    val=
    echo "keel-secret: ${acct#*/} is not valid UTF-8 text, which the Secret Service requires (the value was not stored)" >&2
    return 15
  fi
  printf '%s' "$val" | _st store --label="$2" service keel account "$acct" >/dev/null 2>&1 || { val=; return 1; }
  back="$(be_get "$acct")" || { val=; return 1; }
  if [ "$back" != "$val" ]; then val=; back=; return 1; fi
  val=; back=
  return 0
}

be_get() { _st lookup service keel account "$1" 2>/dev/null; }

# be_del ACCOUNT: 0 deleted, 1 missing, 2 failed.
be_del() {
  be_has "$1" || return 1
  _st clear service keel account "$1" >/dev/null 2>&1 || return 2
}
