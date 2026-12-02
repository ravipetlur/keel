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
  .tool_input.glob // "", .cwd // ""] | map(gsub("[\u0001-\u001f]"; " ")) | .[]), (.tool_input.command // ""), "#"' 2>/dev/null) || exit 0
nl=$'\n'
tool=${fields%%"$nl"*};   fields=${fields#*"$nl"}
f_path=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_path=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_glob=${fields%%"$nl"*}; fields=${fields#*"$nl"}
cwd=${fields%%"$nl"*};    cmd=${fields#*"$nl"}
cmd=${cmd%"$nl#"}            # drop the sentinel line (command-less payloads would shift fields)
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

# The Grep tool's glob: does it aim at dotenv files? Narrow: it must match a well-known dotenv name.
glob_one() {
  local b=${1##*/} c
  is_dotenv "$b" && return 0
  case "$b" in *[\*\?\[]*) ;; *) return 1 ;; esac
  case "$b" in .*) ;; *) case "${b//[!A-Za-z0-9]/}" in '') return 1 ;; esac ;; esac
  for c in .env .env.local .env.development .env.development.local .env.test .env.test.local \
           .env.production .env.production.local .env.staging .env.prod .env.dev .envrc prod.env; do
    case "$c" in $b) return 0 ;; esac
  done
  return 1
}
grep_glob_hit() {
  local g=$1 pre rest items post cand
  case "$g" in
    *\{*,*\}*)
      pre=${g%%\{*}; rest=${g#*\{}; items=${rest%%\}*}; post=${rest#*\}}
      local IFS=,; local cands=($items)
      for cand in "${cands[@]}"; do grep_glob_hit "$pre$cand$post" && return 0; done
      return 1 ;;
  esac
  glob_one "$g"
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

# One linear awk pass: drop heredoc bodies (data, not commands) unless a shell or interpreter
# receives them or an unquoted body runs $( ) or backticks; strip quotes; split into one
# command segment per line on ; & | ( ) and backticks. A heredoc with no terminator line is
# not skipped, and << inside quotes or $(( )) is not a heredoc.
segs=$(printf '%s\n' "$cmd" | awk -v q="'" '
function is_interp(pre, rest,    k, i, c, n, w, ws, j, d) {
  k = 0
  for (i = length(pre); i >= 1; i--) {
    c = substr(pre, i, 1)
    if (c == ";" || c == "&" || c == "|" || c == "(" || c == "`") { k = i; break }
  }
  n = split(substr(pre, k + 1), ws, /[ \t]+/)
  d = 0
  for (j = 1; j <= n; j++) {
    w = ws[j]
    if (w == "" || w ~ /^[A-Za-z_][A-Za-z0-9_]*=/) continue
    sub(/^.*\//, "", w)
    if (w ~ /^(command|builtin|exec|time|nohup|nice)$/) continue
    d = (w ~ /^(sh|bash|zsh|dash|ksh|fish|python[0-9.]*|node|ruby|perl|php|osascript|ssh|sudo|eval|xargs|env|source|pwsh|powershell)$/)
    break
  }
  if (!d && rest ~ /\|[ \t]*(sudo[ \t]+)?(sh|bash|zsh|dash|ksh|fish|python[0-9.]*|node|ruby|perl|php|ssh|xargs|eval)([ \t]|$)/) d = 1
  return d
}
function find_hd(s,    n, i, ch, ins, ind, ar, j, d, qd, c2, e) {
  n = length(s); ins = 0; ind = 0; ar = 0
  for (i = 1; i <= n; i++) {
    ch = substr(s, i, 1)
    if (ins) { if (ch == q) ins = 0; continue }
    if (ind) { if (ch == "\\") i++; else if (ch == "\"") ind = 0; continue }
    if (ch == "\\") { i++; continue }
    if (ch == q) { ins = 1; continue }
    if (ch == "\"") { ind = 1; continue }
    if (ch == "$" && substr(s, i, 3) == "$((") { ar++; i += 2; continue }
    if (ar > 0 && ch == ")" && substr(s, i, 2) == "))") { ar--; i++; continue }
    if (ch == "<" && ar == 0 && substr(s, i, 2) == "<<") {
      if (substr(s, i, 3) == "<<<") { i += 2; continue }
      j = i + 2
      if (substr(s, j, 1) == "-") j++
      while (substr(s, j, 1) == " " || substr(s, j, 1) == "\t") j++
      d = ""; qd = 0
      while (j <= n) {
        c2 = substr(s, j, 1)
        if (c2 == " " || c2 == "\t" || c2 == ";" || c2 == "&" || c2 == "|" || c2 == "(" || c2 == ")" || c2 == "<" || c2 == ">") break
        if (c2 == "\\") { qd = 1; j++; d = d substr(s, j, 1); j++; continue }
        if (c2 == q || c2 == "\"") {
          qd = 1; e = c2; j++
          while (j <= n && substr(s, j, 1) != e) { d = d substr(s, j, 1); j++ }
          j++; continue
        }
        d = d c2; j++
      }
      if (d == "") { i++; continue }
      hd_delim = d; hd_quoted = qd; hd_pre = substr(s, 1, i - 1); hd_rest = substr(s, j)
      return 1
    }
  }
  return 0
}
function emit(s) {
  gsub("[\"" q "]", "", s)
  gsub(/[;&|()`]/, "\n", s)
  print s
}
{ L[NR] = $0 }
END {
  for (ln = 1; ln <= NR; ln++) {
    emit(L[ln])
    if (!find_hd(L[ln])) continue
    for (t = ln + 1; t <= NR; t++) {
      x = L[t]; sub(/^[ \t]+/, "", x); sub(/[ \t\r]+$/, "", x)
      if (x == hd_delim) break
    }
    if (t > NR || is_interp(hd_pre, hd_rest)) continue
    for (b = ln + 1; b < t; b++)
      if (!hd_quoted && (index(L[b], "$(") || index(L[b], "`"))) emit(L[b])
    ln = t
  }
}')

# keel's keychain items, checked over the whole command so a split by $( ) cannot hide a flag.
hx='[0-9a-f]'
case "$segs" in
  *find-generic-password*|*dump-keychain*|*secret-tool*|*store.ps1*)
    allw=($segs)
    fgp=0 dump=0 keel=0 wg=0 dflag=0 st=0 look=0 ps1=0 psh=0
    for a in ${allw[@]+"${allw[@]}"}; do
      case "$a" in
        -*) case "$a" in *[wg]*) wg=1 ;; esac; case "$a" in *d*) dflag=1 ;; esac ;;
        keel|keel:*|*keel-project-id*|$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx$hx/*) keel=1 ;;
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
skipwords=" { } ! then do else if elif while until "

oldifs=$IFS; IFS=$nl; segarr=($segs); IFS=$oldifs

globs=()
# A path argument that aims at a dotenv file. Literal checks happen now; globs are queued.
check_one() {
  local a=$1
  is_dotenv "$a" && deny_dotenv "$a"
  case "$a" in
    *[\*\?\[]*) is_dotenv_glob "$a" && deny_glob "$a"; globs+=("$a") ;;
  esac
}
check_path() {  # {a,b} lists recurse on every candidate
  local a=$1 pre rest items post cand
  case "$a" in
    *\{*,*\}*)
      pre=${a%%\{*}; rest=${a#*\{}; items=${rest%%\}*}; post=${rest#*\}}
      local IFS=,; local cands=($items)
      for cand in "${cands[@]}"; do check_path "$pre$cand$post"; done ;;
    *) check_one "$a" ;;
  esac
}
# Expand only the last path component, in the literal parent directory, the way the shell would.
expand_glob() {
  local a=$1 dir pat f
  case "$a" in
    */*) dir=${a%/*}; pat=${a##*/}; [ -z "$dir" ] && dir=/ ;;
    *) dir=.; pat=$a ;;
  esac
  case "$dir" in *[\*\?\[]*) return 0 ;; esac
  case "$dir" in /*) ;; *) dir=$cwd/$dir ;; esac
  ( set +f; shopt -s nullglob; CDPATH= cd -- "$dir" 2>/dev/null || exit 0
    for f in $pat; do is_dotenv "$f" && exit 7; done; exit 0 )
  [ $? -eq 7 ] && deny_glob "$a"
}
# Any argument that names an existing dotenv file, whatever role it plays for the command.
exists_dotenv() {
  local a=$1 f
  case "$a" in -*=*) a=${a#*=} ;; -*|'') return 0 ;; esac
  case "$a" in /*) f=$a ;; *) f=$cwd/$a ;; esac
  [ -f "$f" ] && is_dotenv "$f" && deny_dotenv "$a"
  return 0
}

# Option arity of the search tools (case-sensitive: -E is not -e).
# kind: pat_next (value is the pattern), pat, file_next / file_att (value is a pattern file), val (skip next), opt, arg
opt_kind() {  # tool, argument
  shopt -u nocasematch
  kind=opt
  case "$2" in
    -e|--regexp) kind=pat_next ;;
    -e?*|--regexp=*) kind=pat ;;
    -*) case "$1" in
          grep) case "$2" in
                  -f|--file) kind=file_next ;;
                  --file=*|-f?*) kind=file_att ;;
                  -A|-B|-C|-m|-d|-D|--include|--exclude|--exclude-dir|--exclude-from|--label|--max-count|--after-context|--before-context|--binary-files|--directories|--devices|--context) kind=val ;;
                esac ;;
          rg)   case "$2" in
                  -f|--file) kind=file_next ;;
                  --file=*|-f?*) kind=file_att ;;
                  -A|-B|-C|-m|-g|-t|-T|-M|-j|-E|-r|-d|--iglob|--glob|--type|--type-not|--type-add|--type-clear|--max-count|--max-columns|--max-filesize|--max-depth|--maxdepth|--threads|--encoding|--replace|--context|--after-context|--before-context|--pre|--pre-glob|--sort|--sortr|--ignore-file|--path-separator|--engine|--colors|--color|--context-separator|--field-context-separator|--field-match-separator|--regex-size-limit|--dfa-size-limit|--hostname-bin|--hyperlink-format) kind=val ;;
                esac ;;
          ag)   case "$2" in
                  -A|-B|-C|-G|-g|-m|-p|-W|--ignore|--ignore-dir|--depth|--file-search-regex|--pager|--workers|--after|--before|--context|--max-count|--path-to-ignore|--width|--parallel) kind=val ;;
                esac ;;
          ack)  case "$2" in
                  -A|-B|-C|-m|-g|--max-count|--after-context|--before-context|--context|--pager|--output) kind=val ;;
                esac ;;
        esac ;;
    *) kind=arg ;;
  esac
  shopt -s nocasematch
}

has_sub() { local x; for x in ${args[@]+"${args[@]}"}; do [ "$x" = "$1" ] && return 0; done; return 1; }

ask_env=0
for seg in ${segarr[@]+"${segarr[@]}"}; do
  words=($seg)
  [ ${#words[@]} -eq 0 ] && continue

  # Drop redirections: an input from a dotenv file is a read; output targets are writes.
  ws=(); redir=""; j=0; n=${#words[@]}
  while [ $j -lt $n ]; do
    w=${words[$j]}
    case "$w" in
      '<') t=${words[$((j+1))]-}; j=$((j+2)); is_dotenv "$t" && redir=$t; continue ;;
      '<<'*|'<'\(*) ws+=("$w") ;;
      '<'*) t=${w#<}; is_dotenv "$t" && redir=$t ;;
      '>'*|[0-9]'>'*|[0-9][0-9]'>'*)
        r=${w#*>}; r=${r#>}; r=${r#|}
        [ -z "$r" ] && j=$((j+1)) ;;
      *) ws+=("$w") ;;
    esac
    j=$((j+1))
  done
  [ -n "$redir" ] && deny_dotenv "$redir"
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
      gf=none; case "$c" in grep|egrep|fgrep) gf=grep ;; rg) gf=rg ;; ag) gf=ag ;; ack) gf=ack ;; esac
      pat_given=0; skipnext=0; filenext=0; globs=()
      for a in ${args[@]+"${args[@]}"}; do
        exists_dotenv "$a"
        if [ $skipnext -eq 1 ]; then skipnext=0; continue; fi
        if [ $filenext -eq 1 ]; then filenext=0; check_path "$a"; continue; fi
        if [ "$gf" != none ]; then
          opt_kind "$gf" "$a"
          case "$kind" in
            pat_next) pat_given=1; skipnext=1; continue ;;
            pat) pat_given=1; continue ;;
            file_next) pat_given=1; filenext=1; continue ;;
            file_att) pat_given=1; a=${a#--file=}; [ "${a#-f}" != "$a" ] && a=${a#-f}; check_path "$a"; continue ;;
            val) skipnext=1; continue ;;
            opt) continue ;;
            arg) if [ $pat_given -eq 0 ]; then pat_given=1; continue; fi ;;
          esac
        else
          case "$a" in -*=*) a=${a#*=} ;; -*) continue ;; esac
        fi
        [ -n "$a" ] && check_path "$a"
      done
      for a in ${globs[@]+"${globs[@]}"}; do expand_glob "$a"; done ;;
  esac

  # git commands that print file contents
  if [ "$c" = git ]; then
    sub=""; k=0
    while [ $k -lt $nargs ]; do
      case "${args[$k]}" in
        -C|-c|--git-dir|--work-tree|--namespace) k=$((k+2)) ;;
        -*) k=$((k+1)) ;;
        *) sub=${args[$k]}; k=$((k+1)); break ;;
      esac
    done
    case "$sub" in
      diff|show|blame|cat-file|grep|log)
        patch=1
        if [ "$sub" = log ]; then
          patch=0
          for a in "${args[@]:$k}"; do
            case "$a" in -p|-u|-U*|--patch*|--unified*|--word-diff*|--color-words*|--cc|-c|-L*) patch=1 ;; esac
          done
        fi
        if [ $patch -eq 1 ]; then
          for a in "${args[@]:$k}"; do
            case "$a" in -*:*) ;; -*) continue ;; esac
            is_dotenv "${a##*:}" && deny_dotenv "${a##*:}"
          done
        fi ;;
    esac
  fi

  # commands that print the environment
  case "$c" in
    printenv) ask_env=1 ;;
    set) [ "$nargs" -eq 0 ] && ask_env=1 ;;
    export) if [ "$nargs" -eq 0 ] || has_sub -p; then ask_env=1; fi ;;
    declare|typeset)
      onlyflags=1; assign=0; isfn=0
      for a in ${args[@]+"${args[@]}"}; do
        case "$a" in *=*) assign=1 ;; esac
        case "$a" in -*[fF]*) isfn=1 ;; esac
        case "$a" in -*) ;; *) onlyflags=0 ;; esac
      done
      [ $assign -eq 0 ] && [ $onlyflags -eq 1 ] && [ $isfn -eq 0 ] && ask_env=1 ;;
    ps)
      shopt -u nocasematch
      for a in ${args[@]+"${args[@]}"}; do case "$a" in -*E*) ask_env=1 ;; esac; done
      shopt -s nocasematch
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
