#!/usr/bin/env bash
# Native password dialogs for `keel-secret set`. Sourced by bin/keel-secret; bash 3.2 compatible.
# ks_dialog NAME LABEL WHY writes the value to stdout and returns 0, otherwise:
#   10 sandbox blocked it, 11 no dialog can open (headless), 12 cancelled, 13 timed out,
#   14 headless because the Windows dialog could not be loaded (the caller adds a hint).
# The prompt text holds no value. The value comes back on the helper's stdout only, never argv.

ks_dialog_text() { # name label why
  local t="keel needs $1 for $2."
  [ -n "${3:-}" ] && t="$t"$'\n\n'"Why: $3"
  printf '%s' "$t"$'\n\n'"It is stored in your OS keychain and never shown to the AI."
}

# Preconditions shared by ks_dialog and ks_dialog_available: 0, or 11 when no dialog can open.
_d_pre_macos() {
  [ -z "${SSH_CONNECTION:-}" ] || return 11
  command -v osascript >/dev/null 2>&1 || return 11
}

_d_pre_linux() {
  [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ] || return 11
  command -v zenity >/dev/null 2>&1 || command -v kdialog >/dev/null 2>&1 || return 11
}

_d_macos() { # text
  local errf out rc code
  _d_pre_macos || return 11
  errf="$(mktemp "${TMPDIR:-/tmp}/keel-dlg.XXXXXX" 2>/dev/null)" || return 11
  out="$(ks_user_locale osascript - "$1" 2>"$errf" <<'APPLESCRIPT'
on run argv
  set r to display dialog (item 1 of argv) default answer "" with hidden answer with title "keel" giving up after 300
  if gave up of r then error "gave up" number -1712
  return text returned of r
end run
APPLESCRIPT
  )"; rc=$?
  code="$(sed -n 's/.*(\(-[0-9][0-9]*\)).*/\1/p' "$errf" | tail -n 1)"
  rm -f "$errf"
  if [ "$rc" -eq 0 ]; then printf '%s' "$out"; out=; return 0; fi
  out=
  case "$code" in
    -128) return 12 ;;
    -1712) return 13 ;;
    -1713) return 11 ;;
    # the sandbox stops StandardAdditions from loading, so display dialog doesn't compile
    -600|-1743|-10822|-54|-2740|-2741) return 10 ;;
    *) return 11 ;;
  esac
}

_d_linux() { # text
  local out rc errf t
  _d_pre_linux || return 11
  # zenity may read Pango markup and kdialog may detect Qt rich text; swap the markup characters so
  # the text shows the same either way and can't restyle or hide part of the prompt.
  t="$(printf '%s' "$1" | tr '<>&' '()+'; printf x)"; t="${t%x}"
  if command -v zenity >/dev/null 2>&1; then
    # zenity feeds the text to a mnemonic label after unescaping it: double "\" and "_" to show them.
    t="$(printf '%sx' "$t" | sed 's/\\/\\\\/g; s/_/__/g')"; t="${t%$'\n'}"; t="${t%x}"
    errf="$(mktemp "${TMPDIR:-/tmp}/keel-dlg.XXXXXX" 2>/dev/null)" || return 11
    out="$(ks_user_locale zenity --entry --hide-text --title=keel --text="$t" --timeout=300 2>"$errf")"; rc=$?
    # zenity exits 1 for Cancel and also when GTK can't open the display; only its stderr tells.
    if [ "$rc" -eq 1 ] && grep -q 'cannot open display\|Gtk-WARNING\|Gtk-CRITICAL' "$errf"; then rc=255; fi
    rm -f "$errf"
    case "$rc" in
      0) printf '%s' "$out"; out=; return 0 ;;
      1) return 12 ;;
      5) return 13 ;;
      *) return 11 ;;
    esac
  fi
  if command -v kdialog >/dev/null 2>&1; then
    local to=
    command -v timeout >/dev/null 2>&1 && to="timeout 300"
    errf="$(mktemp "${TMPDIR:-/tmp}/keel-dlg.XXXXXX" 2>/dev/null)" || return 11
    out="$(ks_user_locale $to kdialog --password "$t" --title keel 2>"$errf")"; rc=$?
    if [ "$rc" -eq 1 ] && grep -q 'cannot connect to X server\|could not connect to display\|qt.qpa.xcb: could not connect' "$errf"; then rc=255; fi
    rm -f "$errf"
    case "$rc" in
      0) printf '%s' "$out"; out=; return 0 ;;
      1) return 12 ;;
      124) return 13 ;;
      *) return 11 ;;
    esac
  fi
  return 11
}

_d_windows() { # text; needs backend-windows.sh loaded (_w_ps, _w_enc, _w_dec)
  local resp
  resp="$(printf 'ask\t%s\n' "$(printf '%s' "$1" | _w_enc)" | _w_ps | head -n 1)"
  resp="${resp%$'\r'}"
  case "$resp" in
    "val "*) printf '%s' "${resp#val }" | _w_dec; resp=; return 0 ;;
    cancelled) return 12 ;;
    timeout) return 13 ;;
    "err dialog-unavailable") return 14 ;;
    *) return 11 ;;
  esac
}

ks_dialog() { # name label why
  local text
  text="$(ks_dialog_text "$1" "$2" "${3:-}"; printf x)"; text="${text%x}"
  case "$(ks_os)" in
    macos) _d_macos "$text" ;;
    linux) _d_linux "$text" ;;
    windows) _d_windows "$text" ;;
    *) return 11 ;;
  esac
}

# ks_dialog_available: shows nothing. 0 when a dialog can probably open, 11 when it can't (headless).
# A sandbox can't be detected without trying, so 0 on macOS still means "unless sandboxed".
ks_dialog_available() {
  case "$(ks_os)" in
    macos) _d_pre_macos ;;
    linux) _d_pre_linux ;;
    windows) return 0 ;;
    *) return 11 ;;
  esac
}
