#!/usr/bin/env bash
# PreToolUse hook for Bash, Read and Grep. Best-effort string matching, not a security boundary.
# Guards the common accidental ways a secret reaches the model's context:
#   deny: reading a dotenv file, reading keel's keychain items (any repo)
#   ask:  commands that print the environment (only in a repo with .keel/secrets)
# This is not a gate for destructive commands, so it fails open: no jq or an
# unreadable payload means no opinion. KEEL_SECRETS=off disables it.
# Written to avoid forking per word: a long command (a heredoc commit message) stays fast.
set -uo pipefail
set -f                       # never glob-expand words from the command
shopt -s nocasematch         # every case/[[ ]] match below ignores case

[ "${KEEL_SECRETS:-}" = "off" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

decide() {
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  exit 0
}

input=$(cat)
# tool, file_path, path, glob, cwd (control characters dropped, one per line), then the raw command.
fields=$(printf '%s' "$input" | jq -r '([.tool_name // "", .tool_input.file_path // "", .tool_input.path // "",
  .tool_input.glob // "", .cwd // ""] | map(gsub("[\u0001-\u001f]"; " ")) | .[]), (.tool_input.command // "")' 2>/dev/null) || exit 0
nl=$'\n'
tool=${fields%%"$nl"*};   fields=${fields#*"$nl"}
f_path=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_path=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_glob=${fields%%"$nl"*}; fields=${fields#*"$nl"}
cwd=${fields%%"$nl"*};    cmd=${fields#*"$nl"}
[ -n "$cwd" ] || cwd=$PWD

# dotenv basename: .env, .env.*, *.env, .envrc, .envrc.*; templates (.example .sample .template .dist .defaults) are fine
is_dotenv() {
  local b=${1##*/}; b=${b##*\\}
  case "$b" in
    *.example|*.sample|*.template|*.dist|*.defaults) return 1 ;;
    .env|.env.*|*.env|.envrc|.envrc.*) return 0 ;;
  esac
  return 1
}

# A glob word such as ".env*" or "*.env" that aims at dotenv files.
is_dotenv_glob() {
  local b=${1##*/}
  case "$b" in
    *.example|*.sample|*.template|*.dist|*.defaults) return 1 ;;
    .env*|*.env) return 0 ;;
  esac
  return 1
}

# The Grep tool's glob: any glob metacharacters plus "env" in the file-name part.
grep_glob_hit() {
  local b=${1##*/}
  is_dotenv "$b" && return 0
  case "$b" in
    *.example|*.sample|*.template|*.dist|*.defaults) return 1 ;;
    *[\*\?\[\{]*)
      local plain=${b//[\[\]\{\}\*\?]/}
      case "$plain" in *env*) return 0 ;; esac
      case "$b" in .e*|.\[*|.\?*) return 0 ;; esac ;;
  esac
  return 1
}

deny_dotenv() {
  decide deny "[keel secrets] $1 holds secret values, and keel keeps those out of the model. Move them into the OS keychain with: keel-secret import $1, then run commands with: keel-secret run -- <cmd>"
}
deny_glob() {
  decide deny "[keel secrets] $1 matches files that hold secret values, and keel keeps those out of the model. Move them into the OS keychain with keel-secret import, then run commands with: keel-secret run -- <cmd>"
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
    [ -n "$g_glob" ] && grep_glob_hit "$g_glob" && deny_glob "$g_glob"
    exit 0 ;;
  Bash) ;;
  *) exit 0 ;;
esac
[ -z "$cmd" ] && exit 0

# The env-dump ask applies only where the project keeps a .keel/secrets manifest.
has_manifest() {
  local top
  top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || top=$cwd
  [ -f "$top/.keel/secrets" ]
}

# Drop heredoc bodies: their text is data (a commit message, a script), not commands.
filtered=$(printf '%s\n' "$cmd" | awk -v q="'" '
skip { t=$0; sub(/^[ \t]+/,"",t); sub(/[ \t\r]+$/,"",t); if (t==hw) skip=0; next }
{ print
  re="<<-?[ \t]*[\"" q "]?[A-Za-z_][A-Za-z0-9_]*"
  if (match($0, re) && substr($0, RSTART-1, 1) != "<") {
    hw=substr($0, RSTART, RLENGTH); gsub("[< \t\"" q "-]", "", hw); skip=1
  }
}')
filtered=${filtered//\"/}; filtered=${filtered//\'/}

# keel's keychain items, checked over the whole command so a split by $( ) cannot hide a flag.
case "$filtered" in
  *find-generic-password*|*dump-keychain*|*secret-tool*|*store.ps1*)
    allw=($filtered)
    fgp=0 dump=0 keel=0 wg=0 dflag=0 st=0 look=0 ps1=0 psh=0
    for a in ${allw[@]+"${allw[@]}"}; do
      case "$a" in
        -*) case "$a" in *[wg]*) wg=1 ;; esac; case "$a" in *d*) dflag=1 ;; esac ;;
        keel|keel:*) keel=1 ;;
        find-generic-password) fgp=1 ;;
        dump-keychain) dump=1 ;;
        lookup|search) look=1 ;;
        *store.ps1) ps1=1 ;;
      esac
      case "${a##*/}" in
        secret-tool) st=1 ;;
        powershell|powershell.exe|pwsh|pwsh.exe) psh=1 ;;
      esac
    done
    [ $fgp -eq 1 ] && [ $keel -eq 1 ] && [ $wg -eq 1 ] && deny_store
    [ $dump -eq 1 ] && [ $dflag -eq 1 ] && deny_store
    [ $st -eq 1 ] && [ $look -eq 1 ] && [ $keel -eq 1 ] && deny_store
    [ $ps1 -eq 1 ] && [ $psh -eq 1 ] && deny_store ;;
esac

readers=" cat tac head tail less more sed awk gawk mawk grep egrep fgrep rg ag ack bat batcat nl cut sort uniq tr od xxd hexdump strings base64 paste column fold diff comm join pr rev fmt expand "
wrappers=" sudo command builtin exec time nohup nice xargs "
skipwords=" { } ! then do else "

# Split into command segments on && || ; | & ( ) backticks and $( .
segs=${filtered//;/$nl}; segs=${segs//&/$nl}; segs=${segs//|/$nl}; segs=${segs//(/$nl}
segs=${segs//)/$nl}; segs=${segs//\`/$nl}
oldifs=$IFS; IFS=$nl; segarr=($segs); IFS=$oldifs

# Does a path argument aim at a dotenv file? Handles globs (expanded in cwd) and {a,b} lists.
check_one() {
  local a=$1 f rc
  is_dotenv "$a" && deny_dotenv "$a"
  case "$a" in
    *[\*\?\[]*)
      is_dotenv_glob "$a" && deny_glob "$a"
      ( set +f; shopt -s nullglob; CDPATH= cd -- "$cwd" 2>/dev/null || exit 0
        for f in $a; do is_dotenv "$f" && exit 7; done; exit 0 )
      [ $? -eq 7 ] && deny_glob "$a" ;;
  esac
}
check_path() {
  local a=$1 pre rest items post cand
  case "$a" in
    *\{*,*\}*)
      pre=${a%%\{*}; rest=${a#*\{}; items=${rest%%\}*}; post=${rest#*\}}
      oldifs=$IFS; IFS=,; local cands=($items); IFS=$oldifs
      for cand in ${cands[@]+"${cands[@]}"}; do check_one "$pre$cand$post"; done ;;
    *) check_one "$a" ;;
  esac
}

# Option classification is case-sensitive (-E is not -e).
opt_kind() {
  shopt -u nocasematch
  case "$1" in
    -e|-f|--regexp|--file) kind=pat_next ;;
    -e?*|--regexp=*|--file=*) kind=pat ;;
    -A|-B|-C|-m|-g|-t|-T|-d|-D|--include|--exclude|--exclude-dir|--glob|--type|--max-count|--context) kind=val ;;
    -*) kind=opt ;;
    *) kind=arg ;;
  esac
  shopt -s nocasematch
}

has_sub() { local x; for x in ${args[@]+"${args[@]}"}; do [ "$x" = "$1" ] && return 0; done; return 1; }

ask_env=0
for seg in ${segarr[@]+"${segarr[@]}"}; do
  words=($seg)
  [ ${#words[@]} -eq 0 ] && continue

  # Drop input redirections; remember a dotenv one.
  ws=(); redir=""; j=0; n=${#words[@]}
  while [ $j -lt $n ]; do
    w=${words[$j]}
    case "$w" in
      '<') t=${words[$((j+1))]-}; j=$((j+2)); is_dotenv "$t" && redir=$t; continue ;;
      '<<'*|'<'\(*) ws+=("$w") ;;
      '<'*) t=${w#<}; is_dotenv "$t" && redir=$t ;;
      *) ws+=("$w") ;;
    esac
    j=$((j+1))
  done
  [ ${#ws[@]} -eq 0 ] && continue

  # Find the command word, skipping VAR=x assignments, wrappers and env's own arguments.
  i=0; n=${#ws[@]}; is_env=0
  while [ $i -lt $n ]; do
    w=${ws[$i]}
    case "$w" in
      [A-Za-z_]*=*) i=$((i+1)); continue ;;
    esac
    case "$skipwords" in *" $w "*) i=$((i+1)); continue ;; esac
    b=${w##*/}
    if [ "$b" = env ] && [ $is_env -eq 0 ]; then
      is_env=1; i=$((i+1)); continue
    fi
    if [ $is_env -eq 1 ]; then
      case "$w" in -*) i=$((i+1)); continue ;; esac
    fi
    case "$wrappers" in
      *" $b "*) i=$((i+1))
                while [ $i -lt $n ]; do case "${ws[$i]}" in -*) i=$((i+1)) ;; *) break ;; esac; done
                continue ;;
    esac
    break
  done

  if [ $i -ge $n ]; then
    # Nothing after env (and its assignments) means it prints the environment.
    [ $is_env -eq 1 ] && ask_env=1
    continue
  fi
  c=${ws[$i]##*/}
  args=("${ws[@]:$((i+1))}")
  nargs=${#args[@]}

  # dotenv files read by a reader command
  case "$readers" in
    *" $c "*)
      [ -n "$redir" ] && deny_dotenv "$redir"
      gf=0; case "$c" in grep|egrep|fgrep|rg|ag|ack) gf=1 ;; esac
      pat_given=0; skipnext=0
      for a in ${args[@]+"${args[@]}"}; do
        if [ $skipnext -eq 1 ]; then skipnext=0; continue; fi
        if [ $gf -eq 1 ]; then
          opt_kind "$a"
          case "$kind" in
            pat_next) pat_given=1; skipnext=1; continue ;;
            pat) pat_given=1; continue ;;
            val) skipnext=1; continue ;;
            opt) continue ;;
            arg) if [ $pat_given -eq 0 ]; then pat_given=1; continue; fi ;;
          esac
        else
          case "$a" in -*=*) a=${a#*=} ;; -*) continue ;; esac
        fi
        [ -n "$a" ] && check_path "$a"
      done ;;
  esac
  # git commands that print file contents
  if [ "$c" = git ]; then
    sub=""
    for a in ${args[@]+"${args[@]}"}; do case "$a" in -*) ;; *) sub=$a; break ;; esac; done
    case "$sub" in
      diff|show|log|blame)
        for a in ${args[@]+"${args[@]}"}; do
          case "$a" in -*) continue ;; esac
          is_dotenv "${a##*:}" && deny_dotenv "${a##*:}"
        done ;;
    esac
  fi

  # commands that print the environment
  case "$c" in
    printenv) ask_env=1 ;;
    set) [ "$nargs" -eq 0 ] && ask_env=1 ;;
    export) if [ "$nargs" -eq 0 ] || has_sub -p; then ask_env=1; fi ;;
    declare|typeset)
      onlyflags=1; assign=0
      for a in ${args[@]+"${args[@]}"}; do
        case "$a" in *=*) assign=1 ;; esac
        case "$a" in -*) ;; *) onlyflags=0 ;; esac
      done
      [ $assign -eq 0 ] && [ $onlyflags -eq 1 ] && ask_env=1 ;;
    ps)
      for a in ${args[@]+"${args[@]}"}; do [ "$a" = -E ] && ask_env=1; done
      # BSD style: the first argument is a bundle of letters, e means "show environment"
      case "${args[0]-}" in -*|*[!a-zA-Z]*) ;; *e*) ask_env=1 ;; esac ;;
  esac
  for a in ${ws[@]+"${ws[@]}"}; do
    case "$a" in */proc/*/environ) ask_env=1 ;; esac
  done
done

if [ $ask_env -eq 1 ] && has_manifest; then
  decide ask "[keel secrets] This prints environment variables, which can include keys exported in your shell. Confirm it is needed."
fi
exit 0
