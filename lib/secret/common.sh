#!/usr/bin/env bash
# Shared helpers for keel-secret: project identity, manifest, errors.
# Sourced by bin/keel-secret after it sets KS_HOME. Must stay bash 3.2 compatible.

ks_die() { # code, message
  printf 'keel-secret: %s\n' "$2" >&2
  exit "$1"
}

ks_needs_dev() { # reason, message lines...
  local reason="$1"; shift
  printf 'keel-secret: needs-developer: %s\n' "$reason" >&2
  local line
  for line in "$@"; do printf '%s\n' "$line" >&2; done
  exit 3
}

ks_os() {
  if [ -n "${KEEL_SECRET_OS:-}" ]; then printf '%s\n' "$KEEL_SECRET_OS"; return; fi
  case "$(uname -s 2>/dev/null)" in
    Darwin) echo macos ;;
    Linux) echo linux ;;
    MINGW*|MSYS*|CYGWIN*) echo windows ;;
    *) echo unknown ;;
  esac
}

ks_valid_name() {
  case "$1" in
    ''|[!A-Z_]*|*[!A-Z0-9_]*) return 1 ;;
  esac
  return 0
}

ks_root() {
  git rev-parse --show-toplevel 2>/dev/null || pwd -P
}

ks_sha256() { # stdin -> hex digest
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else sha256sum | cut -d' ' -f1; fi
}

ks_project_id() {
  local common idfile id
  if common="$(git rev-parse --git-common-dir 2>/dev/null)" && [ -n "$common" ]; then
    common="$(cd "$common" 2>/dev/null && pwd -P)" || ks_die 1 "can't read the git directory"
    idfile="$common/keel-project-id"
    [ -L "$idfile" ] && ks_die 1 "$idfile is a symlink; refusing to use it"
    if [ -e "$idfile" ]; then
      [ -f "$idfile" ] && [ -r "$idfile" ] || ks_die 1 "can't read $idfile"
      id="$(head -c 64 "$idfile" 2>/dev/null)"
      id="${id%%[[:space:]]*}"
      case "$id" in
        *[!0-9a-f]*|'') ks_die 1 "$idfile is not a valid project id" ;;
      esac
      [ "${#id}" -eq 16 ] || ks_die 1 "$idfile is not a valid project id"
    else
      id="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
      ( umask 077; printf '%s\n' "$id" > "$idfile" ) 2>/dev/null || ks_die 1 "can't write $idfile"
    fi
    printf '%s\n' "$id"
  else
    printf 'path-%s\n' "$(pwd -P | tr -d '\n' | ks_sha256 | cut -c1-16)"
  fi
}

ks_project_label() { basename "$(ks_root)"; }

ks_account() { # name
  local id
  id="$(ks_project_id)" || exit 1
  printf '%s/%s\n' "$id" "$1"
}

ks_manifest_path() { printf '%s/.keel/secrets\n' "$(ks_root)"; }

ks_manifest_names() {
  local file line n=0 name
  file="$(ks_manifest_path)"
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    set -- $line
    [ $# -eq 0 ] && continue
    case "$1" in '#'*) continue ;; esac
    name="$1"
    if ks_valid_name "$name"; then printf '%s\n' "$name"
    else printf 'keel-secret: .keel/secrets line %d is not a valid name; ignored\n' "$n" >&2; fi
  done < "$file"
}

ks_manifest_add() { # name, [note]
  local file name="$1" note="${2:-}"
  file="$(ks_manifest_path)"
  if [ ! -f "$file" ]; then
    mkdir -p "$(dirname "$file")" || ks_die 1 "can't create $(dirname "$file")"
    {
      printf '%s\n' "# Secrets this project needs. Names only; each developer's values live in their own OS keychain."
      printf '%s\n' "# To set one, ask the agent (it opens a password prompt) or run: keel-secret set NAME"
    } > "$file" || ks_die 1 "can't write $file"
  fi
  awk -v n="$name" '$1==n{f=1} END{exit !f}' "$file" && return 0
  if [ -n "$note" ]; then
    printf '%-28s' "$name" >> "$file"
    [ "${#name}" -ge 28 ] && printf ' ' >> "$file"
    printf '# %s\n' "$note" >> "$file"
  else
    printf '%s\n' "$name" >> "$file"
  fi
}

ks_self() { printf '%s/bin/keel-secret\n' "$KS_HOME"; }

ks_dev_cmd() { # args...
  local root; root="$(ks_root)"
  printf "cd '%s' && '%s'" "$root" "$(ks_self)"
  [ $# -gt 0 ] && printf ' %s' "$*"
  printf '\n'
}
