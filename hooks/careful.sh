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
# line: the text of a commit message, a heredoc or a quoted string is not a command.
# SPLIT_AWK leaves heredoc bodies out, strips quotes, and ends a segment at ; & | ( ) ` or an unquoted
# newline. Segments come out separated by the ASCII record separator.
SPLIT_AWK='
BEGIN { RS = "\001"; ORS = ""; SEP = sprintf("%c", 30) }
function flush() { if (seg ~ /[^ \t\n]/) print seg SEP; seg = "" }
{
  n = split($0, L, "\n"); q = ""; seg = ""; np = 0
  for (ln = 1; ln <= n; ln++) {
    line = L[ln]
    if (np > 0) {
      t = line; if (hdash[1]) sub(/^\t+/, "", t)
      if (t == hdel[1]) { for (k = 1; k < np; k++) { hdel[k] = hdel[k+1]; hdash[k] = hdash[k+1] }; np-- }
      continue
    }
    len = length(line); cont = 0
    for (i = 1; i <= len; i++) {
      ch = substr(line, i, 1)
      if (q == "\047") { if (ch == q) q = ""; else seg = seg ch; continue }
      if (q == "\"") {
        if (ch == "\\" && i < len) { i++; seg = seg substr(line, i, 1) }
        else if (ch == q) q = ""
        else seg = seg ch
        continue
      }
      if (ch == "\\") { if (i == len) cont = 1; else { i++; seg = seg substr(line, i, 1) }; continue }
      if (ch == "\047" || ch == "\"") { q = ch; continue }
      if (ch == "#" && (seg == "" || substr(seg, length(seg), 1) ~ /[ \t]/)) break
      if (ch == "<" && substr(line, i, 2) == "<<" && substr(line, i, 3) != "<<<") {
        j = i + 2; d = 0
        if (substr(line, j, 1) == "-") { d = 1; j++ }
        while (substr(line, j, 1) ~ /[ \t]/) j++
        w = ""
        while (j <= len && substr(line, j, 1) !~ /[ \t;&|()<>]/) {
          c2 = substr(line, j, 1); if (c2 != "\047" && c2 != "\"" && c2 != "\\") w = w c2; j++
        }
        np++; hdel[np] = w; hdash[np] = d
        seg = seg " "; i = j - 1; continue
      }
      if (ch ~ /[;&|()`]/) { flush(); continue }
      seg = seg ch
    }
    if (q != "") seg = seg "\n"; else if (!cont) flush()
  }
  flush()
}'

# cmd_words <segment>: sets W0 to the command word and WR to its arguments (each led by a space), past
# environment assignments and wrappers such as sudo and env. Returns 1 for `command -v`, a lookup.
cmd_words() {
  local -a a; local i=0 n w wrap=0
  set -f; a=($1); set +f; n=${#a[@]}
  while [ "$i" -lt "$n" ]; do
    w=${a[i]}
    case $w in
      [A-Za-z_]*=*|'!'|'{'|if|then|else|elif|do|while|until) ;;
      sudo|env|time|exec|nohup|nice) wrap=1 ;;
      command) wrap=1; case ${a[i+1]:-} in -v|-V) return 1 ;; esac ;;
      -u|-g) [ "$wrap" = 1 ] && i=$((i+1)) ;;
      -*) [ "$wrap" = 1 ] || break ;;
      *) break ;;
    esac
    i=$((i+1))
  done
  W0=${a[i]:-}; WR=""
  for ((i=i+1; i<n; i++)); do WR+=" ${a[i]}"; done
  return 0
}

# scan_segments <command> sets bare_keelctl, push_force and push_force_main from the command's segments.
# A segment that starts a shell (bash -c '...', eval, ssh) is scanned again for the command it carries.
# Flags are matched case-sensitively: a commit's -F is not a force-push's -f.
bare_keelctl=0; push_force=0; push_force_main=0
scan_segments() {
  local -a todo=("$1") b; local qi=0 seg k pr
  while [ "$qi" -lt "${#todo[@]}" ] && [ "$qi" -lt 8 ]; do
    while IFS= read -r -d $'\x1e' seg; do
      cmd_words "$seg" || continue
      case $W0 in
        bash|sh|zsh|dash|ksh|eval|ssh)
          pr=$WR
          while [[ $pr =~ ^[[:space:]]+-[A-Za-z-]+(.*)$ ]]; do pr=${BASH_REMATCH[1]}; done
          if [ "$W0" = ssh ]; then pr=${pr# }; pr=${pr#* }; fi   # the host
          todo+=("$pr"); continue ;;
      esac
      [ "$W0" = keelctl ] && bare_keelctl=1
      [ "$W0" = git ] || continue
      set -f; b=($WR); set +f; k=0
      while [ "$k" -lt "${#b[@]}" ]; do
        case ${b[k]} in
          -C|-c|--git-dir|--work-tree|--namespace) k=$((k+2)) ;;
          -*) k=$((k+1)) ;;
          *) break ;;
        esac
      done
      [ "${b[k]:-}" = push ] || continue
      pr=""; for ((k=k+1; k<${#b[@]}; k++)); do pr+=" ${b[k]}"; done
      if printf '%s' "$pr" | grep -Eq -- "($sp--force|$sp-f$end)"; then
        push_force=1
        printf '%s' "$pr" | grep -Eq -- "(main|master)$end" && push_force_main=1
      fi
      printf '%s' "$pr" | grep -Eq -- "$sp\\+[A-Za-z0-9_/.-]*(main|master)$end" && push_force_main=1
    done < <(printf '%s' "${todo[qi]}" | awk "$SPLIT_AWK")
    qi=$((qi+1))
  done
}
case $c in *push*|*keelctl*) scan_segments "$cmd" ;; esac

if [ "$push_force_main" = 1 ]; then
  decide deny "[keel careful] Force-push to main/master is blocked. Push a branch and open a PR."
fi

if [ "$bare_keelctl" = 1 ]; then
  decide deny "[keel careful] call /usr/local/bin/keelctl: a keelctl found through PATH can lie about enrollment."
fi

reasons=()
[ "$push_force" = 1 ]                                     && reasons+=("force-push rewrites remote history")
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
