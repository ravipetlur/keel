#!/usr/bin/env bash
# PreToolUse hook for Bash. Best-effort string matching, not a security boundary.
#   deny: recursive rm of / or home, force-push to main/master, a bare keelctl (not /usr/local/bin/keelctl)
#   ask:  other destructive git, database, and infrastructure commands
# Anything else passes through to Claude Code's normal permission flow.
set -uo pipefail

decide() {
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  exit 0
}

input=$(cat)

if ! command -v jq >/dev/null 2>&1; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"[keel careful] jq is not installed, so this command could not be safety-checked."}}'
  exit 0
fi

if ! cmd=$(printf '%s' "$input" | jq -er '.tool_input.command // ""' 2>/dev/null); then
  decide ask "[keel careful] Could not parse the tool payload to safety-check this command."
fi
[ -z "$cmd" ] && exit 0

c=$(printf '%s' "$cmd" | tr '[:upper:]' '[:lower:]')
sp='[[:space:]]'
end='([[:space:]]|;|&|\||$)'

has() { printf '%s' "$c" | grep -Eq -- "$1"; }

# rm with a recursive flag aimed at /, /*, ~, ~/, $HOME
if has "(^|[;&|[:space:]])rm$sp" && has "$sp-[a-z]*r" && \
   has "$sp(/|/\\*|~|~/|\\\$home|\\\$\\{home\\})$end"; then
  decide deny "[keel careful] Recursive delete of the root or home directory is blocked."
fi

# Rules about one command (a force-push, a bare keelctl) read that command's own segment, never the whole
# line: the text of a commit message, a quoted string or a heredoc fed to cat is not a command. The shared
# splitter (lib/segments.sh) also reads what a shell is given: bash -c '...', ssh, and a heredoc fed to one.
# Wrappers do not hide the command: git and keelctl are found wherever they sit in a segment.
cs=$(printf '%s' "$c" | tr -d "'\"\\\\\$")   # the line without quotes, backslashes or $: git pu''sh is a push
need_scan=0
case $cs in *push*|*keelctl*) need_scan=1 ;; esac
case $c in *git*) case $c in *'$('*|*'`'*|*'${'*) need_scan=1 ;; esac ;; esac   # a computed git subcommand
lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/segments.sh"
# shellcheck source=lib/segments.sh
if ! . "$lib" 2>/dev/null; then
  decide deny "[keel careful] hooks/lib/segments.sh is missing, so commands cannot be safety-checked. Reinstall the keel plugin."
fi

bare_keelctl=0; push_force=0; push_force_main=0; delete_main=0; git_computed=0
KC=/usr/local/bin/keelctl

# careful_segment reads the words of one segment (set by walk_segments). Flags are matched case-sensitively:
# a commit's -F is not a force-push's -f.
careful_segment() {
  local -a b; local i n=${#WA[@]} t gi=-1 ki=-1 k
  for ((i=0; i<n; i++)); do
    t=${WA[i]##*/}
    if [ "$gi" -lt 0 ]; then case $t in [Gg][Ii][Tt]) gi=$i ;; esac; fi
    if [ "$ki" -lt 0 ]; then case $t in [Kk][Ee][Ee][Ll][Cc][Tt][Ll]) ki=$i ;; esac; fi
  done
  # A keelctl that is not exactly $KC is denied as the command, or when a keelctl verb follows it.
  if [ "$ki" -ge 0 ] && [ "${WA[ki]}" != "$KC" ]; then
    if [ "$ki" -eq "$WI" ]; then bare_keelctl=1
    else case ${WA[ki+1]:-} in submit|status|run|accept|fetch|verify|enroll|deenroll|policy|kill) bare_keelctl=1 ;; esac
    fi
  fi
  [ "$gi" -ge 0 ] || return 0
  b=("${WA[@]:gi+1}"); k=0
  while [ "$k" -lt "${#b[@]}" ]; do
    case ${b[k]} in
      -C|-c|--git-dir|--work-tree|--namespace) k=$((k+2)) ;;
      -*) k=$((k+1)) ;;
      *) break ;;
    esac
  done
  if [ "${b[k]:-}" != push ]; then
    # A subcommand computed when the command runs cannot be checked: ask, and when the line says push read the
    # rest as a push. Empty counts only for git as the command word (a backtick ends the segment after it).
    case ${b[k]:-} in
      *'$'*|*'`'*|*'{'*) git_computed=1 ;;
      '') [ "$gi" -eq "$WI" ] && git_computed=1 ;;
    esac
    [ "$git_computed" = 1 ] && case $cs in *push*) ;; *) return 0 ;; esac
    [ "$git_computed" = 1 ] || return 0
  fi
  # Read the push's arguments one by one. Options: a short bundle (-fu, -qd) forces with f and deletes with d,
  # and takes the next word as a value when it ends in o; a long option may be abbreviated to a unique prefix
  # (--force-w..., --de...). Other words are the remote and refspecs. A refspec's destination is the part after
  # the last colon, without a leading + or refs/heads/ or heads/, and it is main only when it is exactly that.
  local force=0 del=0 dst re='^-[A-Za-z]+$' name dests=() args j
  t="${b[*]:k+1}"; t=${t//$'\003'/ }; set -f; args=($t); set +f
  for ((j=0; j<${#args[@]}; j++)); do
    t=${args[j]}
    case $t in
      -o|--push-option|--repo|--receive-pack|--exec) j=$((j+1)); continue ;;
      --*)
        name=${t%%=*}
        if [ "$name" = --force ] || { [ "${#name}" -ge 9 ] && [[ --force-with-lease == "$name"* ]]; }; then force=1; fi
        if [ "${#name}" -ge 4 ] && [[ --delete == "$name"* ]]; then del=1; fi
        continue ;;
    esac
    if [[ $t =~ $re ]]; then
      case $t in *f*) force=1 ;; esac
      case $t in *d*) del=1 ;; esac
      case $t in *o) j=$((j+1)) ;; esac
      continue
    fi
    case $t in -*) continue ;; esac
    dst=${t#+}; dst=${dst##*:}
    case $dst in refs/heads/*) dst=${dst#refs/heads/} ;; heads/*) dst=${dst#heads/} ;; esac
    case $dst in main|master) dests+=("$dst") ;; esac
    case $t in +*) push_force=1; case $dst in main|master) push_force_main=1 ;; esac ;; esac
    case $t in :*) case $dst in main|master) delete_main=1 ;; esac ;; esac
  done
  if [ "$force" = 1 ]; then
    push_force=1
    [ "${#dests[@]}" -gt 0 ] && push_force_main=1
  fi
  if [ "$del" = 1 ] && [ "${#dests[@]}" -gt 0 ]; then delete_main=1; fi
  return 0
}
[ "$need_scan" = 1 ] && walk_segments "$cmd" careful_segment

# The rule from before the segment reader, over the whole line, quoted text included. It is the only check on
# a shell fed from somewhere the reader cannot see (a pipe, a here-string, a process substitution). Its word
# end also takes a quote or a closing bracket, so that a force-push inside quotes still reads.
whole_line_force_main() {
  local e='([[:space:]]|;|&|\||'"'"'|"|\)|`|$)'
  has "git$sp+push" && has "($sp--force|$sp-f$e|$sp\\+[a-z0-9_/.:-]*(main|master)$e)" && has "(main|master)$e"
}
# And the same for deleting main or master, and for a keelctl that is not exactly /usr/local/bin/keelctl.
whole_line_delete_main() {
  local e='([[:space:]]|;|&|\||'"'"'|"|\)|`|$)'
  has "git$sp+push" || return 1
  has "$sp:(refs/heads/|heads/)?(main|master)$e" && return 0
  has "$sp(--de[a-z]*|-[a-z]*d[a-z]*)$sp" && has "$sp(refs/heads/|heads/)?(main|master)$e"
}
if [ "$SHELL_OPAQUE" = 1 ]; then
  whole_line_force_main && push_force_main=1
  whole_line_delete_main && delete_main=1
  rest=$(printf '%s' "$cs" | sed 's#/usr/local/bin/keelctl##g')
  case $rest in *keelctl*) bare_keelctl=1 ;; esac
fi

if [ "$push_force_main" = 1 ]; then
  decide deny "[keel careful] Force-push to main/master is blocked. Push a branch and open a PR."
fi

if [ "$delete_main" = 1 ]; then
  decide deny "[keel careful] Deleting main/master on a remote is blocked."
fi

if [ "$WALK_DEEP" = 1 ]; then
  decide deny "[keel careful] command nests shells too deeply to check"
fi

if [ "$bare_keelctl" = 1 ]; then
  decide deny "[keel careful] call /usr/local/bin/keelctl: a keelctl found through PATH can lie about enrollment."
fi

reasons=()
[ "$push_force" = 1 ]                                     && reasons+=("force-push rewrites remote history")
[ "$git_computed" = 1 ]                                  && reasons+=("the git subcommand is computed when the command runs, so it cannot be checked")
has "git$sp+reset$sp+--hard"                              && reasons+=("git reset --hard discards uncommitted work")
has "git$sp+clean$sp+-[a-z]*f"                            && reasons+=("git clean deletes untracked files")
printf '%s' "$cmd" | grep -Eq -- "git[[:space:]]+branch[[:space:]]+(.*[[:space:]])?(-D|--delete[[:space:]]+--force|-d[[:space:]]+-f)" \
                                                          && reasons+=("git branch -D deletes an unmerged branch")
has "git$sp+(checkout|restore)$sp+(--$sp+)?\\.$end"        && reasons+=("discards all local changes")
has "$sp--no-verify"                                      && reasons+=("--no-verify skips the repo's checks (keel principle 7)")
has "drop$sp+(table|database|schema)"                     && reasons+=("drops database objects")
has "truncate$sp+table"                                   && reasons+=("truncates a table")
has "kubectl$sp+delete"                                   && reasons+=("kubectl delete removes cluster resources")
has "terraform$sp+(destroy|apply$sp.*-destroy)"           && reasons+=("terraform destroy removes infrastructure")
has "helm$sp+(uninstall|delete)"                          && reasons+=("helm uninstall removes a release")

if [ ${#reasons[@]} -gt 0 ]; then
  msg=$(printf '%s; ' "${reasons[@]}")
  decide ask "[keel careful] ${msg%; }. Confirm this is intended."
fi

exit 0
