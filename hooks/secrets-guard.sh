#!/usr/bin/env bash
# PreToolUse hook for Bash, Read and Grep. Best-effort string matching, not a security boundary.
# Guards the common accidental ways a secret reaches the model's context:
#   deny: reading a dotenv file, reading keel's keychain items (any repo)
#   ask:  commands that print the environment (only in a repo with .keel/secrets)
# This is not a gate for destructive commands, so it fails open: no jq or an
# unreadable payload means no opinion. KEEL_SECRETS=off disables it.
set -uo pipefail

[ "${KEEL_SECRETS:-}" = "off" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

decide() {
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  exit 0
}

input=$(cat)
# One field per line; control characters are dropped from values so a field never spans lines.
fields=$(printf '%s' "$input" | jq -r '[.tool_name // "", .tool_input.file_path // "", .tool_input.path // "",
  .tool_input.glob // "", .tool_input.command // "", .cwd // ""] | map(gsub("[\u0001-\u001f]"; " ")) | .[]' 2>/dev/null) || exit 0
{ IFS= read -r tool; IFS= read -r f_path; IFS= read -r g_path; IFS= read -r g_glob; IFS= read -r _; IFS= read -r cwd; } <<<"$fields"

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# dotenv basename: .env, .env.* or *.env, but not a template (.example .sample .template .dist .defaults)
is_dotenv() {
  local b
  b=$(lower "${1##*/}"); b=${b##*\\}
  case "$b" in
    *.example|*.sample|*.template|*.dist|*.defaults) return 1 ;;
    .env|.env.*|*.env) return 0 ;;
  esac
  return 1
}

# A Grep glob such as ".env*" or "**/*.env" aims at dotenv files.
is_dotenv_glob() {
  local b
  b=$(lower "${1##*/}")
  case "$b" in
    *.example|*.sample|*.template|*.dist|*.defaults) return 1 ;;
    .env*|*.env) return 0 ;;
  esac
  return 1
}

deny_dotenv() {
  decide deny "[keel secrets] $1 holds secret values, and keel keeps those out of the model. Move them into the OS keychain with: keel-secret import $1, then run commands with: keel-secret run -- <cmd>"
}
deny_store() {
  decide deny "[keel secrets] This would print a stored secret. Use keel-secret run -- <cmd> to use it without seeing it."
}

case "$tool" in
  Read)
    [ -n "$f_path" ] && is_dotenv "$f_path" && deny_dotenv "$f_path"
    exit 0 ;;
  Grep)
    [ -n "$g_path" ] && is_dotenv "$g_path" && deny_dotenv "$g_path"
    [ -n "$g_glob" ] && is_dotenv_glob "$g_glob" && deny_dotenv "$g_glob"
    exit 0 ;;
  Bash) ;;
  *) exit 0 ;;
esac

cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // ""' 2>/dev/null) || exit 0
[ -z "$cmd" ] && exit 0

# The env-dump ask applies only where the project keeps a .keel/secrets manifest.
has_manifest() {
  local top
  [ -n "$cwd" ] || cwd=$PWD
  top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || top=$cwd
  [ -f "$top/.keel/secrets" ]
}

readers=" cat tac head tail less more sed awk gawk mawk grep egrep fgrep rg ag ack bat batcat nl cut sort uniq tr od xxd hexdump strings base64 paste column fold "
wrappers=" sudo command builtin exec time nohup nice xargs "

# Split into command segments on && || ; | & ( ) { } backticks and $( , one per line.
segs=$(printf '%s\n' "$cmd" | sed -E 's/(&&|\|\||\$\(|[;&|(){}`])/\
/g')

ask_env=0
while IFS= read -r seg; do
  seg=${seg//\"/}; seg=${seg//\'/}
  set -f; words=($seg); set +f
  [ ${#words[@]} -eq 0 ] && continue

  # Find the command word, skipping VAR=x assignments, wrappers and env's own arguments.
  i=0; n=${#words[@]}; is_env=0
  while [ $i -lt $n ]; do
    w=${words[$i]}
    case "$w" in
      [A-Za-z_]*=*) i=$((i+1)); continue ;;
    esac
    b=$(lower "${w##*/}")
    if [ "$b" = env ] && [ $is_env -eq 0 ]; then
      is_env=1; i=$((i+1)); continue
    fi
    if [ $is_env -eq 1 ]; then
      case "$w" in -*) i=$((i+1)); continue ;; esac
    fi
    case "$wrappers" in
      *" $b "*) i=$((i+1))
                while [ $i -lt $n ]; do case "${words[$i]}" in -*) i=$((i+1)) ;; *) break ;; esac; done
                continue ;;
    esac
    break
  done

  if [ $i -ge $n ]; then
    # Nothing after env (and its assignments) means it prints the environment.
    [ $is_env -eq 1 ] && ask_env=1
    continue
  fi
  c=$(lower "${words[$i]##*/}")
  args=("${words[@]:$((i+1))}")
  nargs=${#args[@]}

  # dotenv files read by a reader command
  case "$readers" in
    *" $c "*)
      for a in ${args[@]+"${args[@]}"}; do
        a=${a#<}
        case "$a" in -*=*) a=${a#*=} ;; -*) continue ;; esac
        [ -n "$a" ] && is_dotenv "$a" && deny_dotenv "$a"
      done ;;
  esac

  # keel's keychain items
  has_keel=0; has_flag_wg=0; has_flag_d=0; has_store_ps1=0
  for a in ${args[@]+"${args[@]}"}; do
    [ "$(lower "$a")" = keel ] && has_keel=1
    case "$a" in
      -*[wg]*) has_flag_wg=1 ;;
    esac
    case "$a" in -*d*) has_flag_d=1 ;; esac
    case "$(lower "${a##*[/\\]}")" in store.ps1) has_store_ps1=1 ;; esac
  done
  has_sub() { local a; for a in ${args[@]+"${args[@]}"}; do [ "$a" = "$1" ] && return 0; done; return 1; }
  case "$c" in
    security)
      has_sub find-generic-password && [ $has_keel -eq 1 ] && [ $has_flag_wg -eq 1 ] && deny_store
      has_sub dump-keychain && [ $has_flag_d -eq 1 ] && deny_store ;;
    secret-tool)
      { has_sub lookup || has_sub search; } && [ $has_keel -eq 1 ] && deny_store ;;
    powershell|powershell.exe|pwsh|pwsh.exe)
      [ $has_store_ps1 -eq 1 ] && deny_store ;;
  esac

  # commands that print the environment
  case "$c" in
    printenv) ask_env=1 ;;
    set) [ "$nargs" -eq 0 ] && ask_env=1 ;;
    export) if [ "$nargs" -eq 0 ] || has_sub -p; then ask_env=1; fi ;;
    declare|typeset) { has_sub -x || has_sub -p || has_sub -xp || has_sub -px; } && ask_env=1 ;;
    ps)
      for a in ${args[@]+"${args[@]}"}; do
        case "$a" in
          -E) ask_env=1 ;;
          ew*|-ew*|[a-zA-Z]*ew*) case "$a" in *ew*) ask_env=1 ;; esac ;;
        esac
      done ;;
  esac
  for a in ${words[@]+"${words[@]}"}; do
    case "$a" in */proc/*/environ|/proc/*/environ) ask_env=1 ;; esac
  done
done <<<"$segs"

if [ $ask_env -eq 1 ] && has_manifest; then
  decide ask "[keel secrets] This prints environment variables, which can include keys exported in your shell. Confirm it is needed."
fi
exit 0
