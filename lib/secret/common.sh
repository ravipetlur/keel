#!/usr/bin/env bash
# Shared helpers for keel-secret: project identity, manifest, errors.
# Sourced by bin/keel-secret after it sets KS_HOME. Must stay bash 3.2 compatible.
KS_WARNS=; IMP_WARN=; KS_STORED=   # import's pending output; never inherited from the environment

# keel-secret works on bytes (values, notes, paths), so bash and every tool it runs for that (awk, sed,
# tr, cut, wc, grep) use the C locale: byte counts, byte ranges, byte-exact masking. Under a UTF-8
# locale, bash ranges like [ -~] follow collation order and awk rejects invalid multibyte data.
# The developer's own locale comes back for what keel runs on their behalf: run's command, the store
# tools and the password dialogs (ks_user_locale).
if [ -n "${LC_ALL+x}" ]; then KS_LC_ALL=$LC_ALL; KS_LC_ALL_SET=1; else KS_LC_ALL=; KS_LC_ALL_SET=0; fi
export LC_ALL=C

ks_user_locale() { # CMD [ARGS...]: run an external command in the developer's own locale
  if [ "$KS_LC_ALL_SET" = 1 ]; then LC_ALL=$KS_LC_ALL "$@"; else ( unset LC_ALL; exec "$@" ); fi
}

# Lines that belong after a failure message (import only): its warnings, then what was already stored.
ks_trail() {
  local nl=$'\n' t="$KS_WARNS"
  [ -z "$IMP_WARN" ] || t="${t:+$t$nl}$IMP_WARN"
  [ -z "$KS_STORED" ] || t="${t:+$t$nl}already stored: $KS_STORED"
  [ -z "$t" ] || printf '%s\n' "$t" >&2
}

# ks_realdir DIR: sets KS_REALDIR to the physical path of DIR, keeping a trailing newline in a folder name.
ks_realdir() {
  local d
  d="$(CDPATH= cd -- "$1" 2>/dev/null && pwd -P && printf x)" || return 1
  d="${d%x}"; KS_REALDIR="${d%$'\n'}"
}

ks_die() { # code, message
  printf 'keel-secret: %s\n' "$2" >&2
  ks_trail
  exit "$1"
}

ks_needs_dev() { # reason, message lines...
  local reason="$1"; shift
  printf 'keel-secret: needs-developer: %s\n' "$reason" >&2
  local line
  for line in "$@"; do printf '%s\n' "$line" >&2; done
  ks_trail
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

# The project root. Captured with a sentinel so a trailing newline can't be lost; a root with a
# control byte is refused, so every `$(ks_root)` caller can trust the result.
ks_root() {
  local r
  if r="$(git rev-parse --show-toplevel 2>/dev/null && printf x)"; then :
  else r="$(pwd -P; printf x)"; fi
  r="${r%x}"; r="${r%$'\n'}"
  [ "$(printf '%s' "$r" | LC_ALL=C tr -d '\000-\037\177' | LC_ALL=C wc -c | tr -d ' ')" = "$(printf '%s' "$r" | LC_ALL=C wc -c | tr -d ' ')" ] \
    || ks_die 1 "the project folder path has control characters; rename it: $(ks_quote "$r")"
  printf '%s\n' "$r"
}

ks_sha256() { # stdin -> hex digest
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else sha256sum | cut -d' ' -f1; fi
}

ks_project_id() {
  local common idfile id
  if common="$(git rev-parse --git-common-dir 2>/dev/null)" && [ -n "$common" ]; then
    ks_realdir "$common" || ks_die 1 "can't read the git directory"
    common="$KS_REALDIR"
    idfile="$common/keel-project-id"
    [ -L "$idfile" ] && ks_die 1 "$(ks_quote "$idfile") is a symlink; refusing to use it"
    if [ -e "$idfile" ]; then
      [ -f "$idfile" ] && [ -r "$idfile" ] || ks_die 1 "can't read $(ks_quote "$idfile")"
      id="$(head -c 64 "$idfile" 2>/dev/null)"
      id="${id%%[[:space:]]*}"
      case "$id" in
        *[!0-9a-f]*|'') ks_die 1 "$(ks_quote "$idfile") is not a valid project id" ;;
      esac
      [ "${#id}" -eq 16 ] || ks_die 1 "$(ks_quote "$idfile") is not a valid project id"
    else
      id="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
      ( umask 077; printf '%s\n' "$id" > "$idfile" ) 2>/dev/null || ks_die 1 "can't write $(ks_quote "$idfile")"
    fi
    printf '%s\n' "$id"
  else
    local here
    here="$(pwd -P; printf x)"; here="${here%x}"; here="${here%$'\n'}"   # keep a trailing newline in the name
    printf 'path-%s\n' "$(printf '%s' "$here" | ks_sha256 | cut -c1-16)"
  fi
}

ks_project_label() { basename "$(ks_root)"; }

ks_account() { # name
  local id
  id="$(ks_project_id)" || exit 1
  printf '%s/%s\n' "$id" "$1"
}

ks_manifest_path() { printf '%s/.keel/secrets\n' "$(ks_root)"; }

# Refuse a .keel dir or manifest that is a symlink (a cloned repo can plant one).
ks_manifest_guard() {
  local root; root="$(ks_root)"
  if [ -L "$root/.keel" ] || [ -L "$root/.keel/secrets" ]; then
    ks_die 1 ".keel/secrets is a symbolic link; refusing to use it"
  fi
}

ks_manifest_names() {
  local file line n=0 name
  local -a words
  file="$(ks_manifest_path)"
  ks_manifest_guard
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    line="${line%$'\r'}"
    read -r -a words <<< "$line"   # no globbing, unlike an unquoted expansion
    [ ${#words[@]} -eq 0 ] && continue
    case "${words[0]}" in '#'*) continue ;; esac
    name="${words[0]}"
    if ks_valid_name "$name"; then printf '%s\n' "$name"
    else printf 'keel-secret: .keel/secrets line %d is not a valid name; ignored\n' "$n" >&2; fi
  done < "$file"
}

ks_manifest_add() { # name, [note]
  local file name="$1" note
  note="$(printf '%s' "${2:-}" | ks_sanitize_note)"
  file="$(ks_manifest_path)"
  ks_manifest_guard
  if [ ! -f "$file" ]; then
    mkdir -p "$(dirname "$file")" 2>/dev/null || ks_die 1 "can't create $(ks_quote "$(dirname "$file")")"
    {
      printf '%s\n' "# Secrets this project needs. Names only; each developer's values live in their own OS keychain."
      printf '%s\n' "# To set one, ask the agent (it opens a password prompt) or run: keel-secret set NAME"
    } 2>/dev/null > "$file" || ks_die 1 "can't write $(ks_quote "$file")"
  fi
  awk -v n="$name" '{sub(/\r$/,"")} $1==n{f=1} END{exit !f}' "$file" && return 0
  if [ -s "$file" ] && [ "$(tail -c1 "$file" | od -An -tx1 | tr -d ' \n')" != 0a ]; then
    printf '\n' >> "$file"
  fi
  if [ -n "$note" ]; then
    printf '%-28s' "$name" >> "$file"
    [ "${#name}" -ge 28 ] && printf ' ' >> "$file"
    printf '# %s\n' "$note" >> "$file"
  else
    printf '%s\n' "$name" >> "$file"
  fi
}

ks_self() { printf '%s/bin/keel-secret\n' "$KS_HOME"; }

ks_quote() { # shell-quote one word; leave plain words readable
  local LC_ALL=C
  case "$1" in
    *[!\ -~]*)
      # A byte outside printable ASCII (a control or non-ASCII byte): never send it raw to a terminal.
      local h b ch out="\$'"
      for h in $(printf '%s' "$1" | od -An -tx1 -v); do
        b=$((16#$h))
        if [ "$b" -eq 92 ]; then out="$out\\\\"
        elif [ "$b" -eq 39 ]; then out="$out\\'"
        elif [ "$b" -ge 32 ] && [ "$b" -le 126 ]; then printf -v ch "\\x$h"; out="$out$ch"
        else out="$out\\x$h"; fi
      done
      printf "%s'" "$out" ;;
    ''|*[!A-Za-z0-9_./:=@%+-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

ks_dev_cmd() { # args...
  printf "cd %s && %s" "$(ks_quote "$(ks_root)")" "$(ks_quote "$(ks_self)")"
  local a
  for a in "$@"; do printf ' %s' "$(ks_quote "$a")"; done
  printf '\n'
}

ks_load_backend() {
  local os file
  os="$(ks_os)"
  file="$KS_HOME/lib/secret/backend-$os.sh"
  [ -f "$file" ] || ks_die 4 "no secret store backend for this system ($os)"
  # shellcheck disable=SC1090
  . "$file"
}

# ks_get_all ACCOUNT... fills KS_VAL[i] and KS_HAS[i] (1/0) in argument order.
# A backend may define be_get_all to replace this loop.
ks_get_all() {
  KS_VAL=(); KS_HAS=()
  if declare -F be_get_all >/dev/null 2>&1; then be_get_all "$@"; return; fi
  local a i=0 v
  for a in "$@"; do
    if v="$(be_get "$a")"; then KS_HAS[$i]=1; KS_VAL[$i]="$v"
    else KS_HAS[$i]=0; KS_VAL[$i]=; fi
    i=$((i+1))
  done
}

# ks_has_all ACCOUNT... fills KS_HAS[i] (1/0) in argument order.
# A backend may define be_has_all to replace this loop.
ks_has_all() {
  KS_HAS=()
  if declare -F be_has_all >/dev/null 2>&1; then be_has_all "$@"; return; fi
  local a i=0
  for a in "$@"; do
    if be_has "$a"; then KS_HAS[$i]=1; else KS_HAS[$i]=0; fi
    i=$((i+1))
  done
}

# One sanitizer for manifest notes, on write and on display. Allowlist: printable ASCII only,
# anything else becomes "?"; 120 bytes max.
ks_sanitize_note() { # stdin -> stdout
  LC_ALL=C tr '\t\r\n' '   ' | LC_ALL=C tr -c ' -~' '?' | LC_ALL=C cut -c1-120 | LC_ALL=C sed 's/^ *//; s/ *$//'
}

ks_manifest_note() { # name -> the note after '#', if any
  local file; file="$(ks_manifest_path)"
  ks_manifest_guard
  [ -f "$file" ] || return 0
  awk -v n="$1" '{sub(/\r$/,"")} $1==n{i=index($0,"#"); if(i){s=substr($0,i+1); sub(/^ +/,"",s); print s} exit}' "$file" | ks_sanitize_note
}
