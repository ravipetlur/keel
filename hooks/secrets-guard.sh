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
      for cand in ${cands[@]+"${cands[@]}"}; do grep_glob_hit "$pre$cand$post" && return 0; done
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

# One linear awk pass over the whole command, quote-aware. A context stack tracks '..', "..",
# $( ) (a new command context even inside "..."), backticks and $(( )). Inside quotes, operators
# and newlines become inert placeholder bytes, so a quoted string stays one argument and never
# starts a new segment. Outside quotes, ; & | ( ) backticks and newlines split the command into
# one segment per line (redirections like 2>&1 and &> stay whole). Quotes are removed.
# Heredoc bodies are dropped when every command that could receive them only stores or
# transforms text; otherwise they are scanned (python/node bodies are marked so env asks skip them).
segs=$(printf '%s\n' "$cmd" | awk -v q="'" '
BEGIN {
  PH[";"] = "\001"; PH["&"] = "\002"; PH["|"] = "\003"; PH["("] = "\004"
  PH[")"] = "\005"; PH["<"] = "\006"; PH[">"] = "\007"; PH["`"] = "\010"
  SAFE = " cat tee git gh wc sort head tail grep egrep fgrep rg base64 jq yq tr cut uniq column fold nl "
  SHELLS = " sh bash zsh dash ksh fish "
  sp = 1; stk[1] = "N"; nd_end = 0
}
function ph(x) { return (x in PH) ? PH[x] : x }
function out(s) { cur = cur s }
function flush() { if (cur != "") print (nd_active ? "\017" : "") cur; cur = "" }
function push(c) { sp++; stk[sp] = c; pc[sp] = 0 }
function cmd_word(seg,    n, w, j, x) {
  gsub("[\"" q "]", "", seg)
  n = split(seg, w, /[ \t]+/)
  j = 1
  while (j <= n) {
    x = w[j]
    if (x == "") { j++; continue }
    if (x ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { j++; continue }
    if (x ~ /^([0-9]*>|<)/) { if (x ~ /^[0-9]*>>?$/ || x == "<") j++; j++; continue }
    sub(/^.*\//, "", x)
    if (x == "env" || x == "command" || x == "sudo") { j++; while (j <= n && (w[j] ~ /^-/ || w[j] ~ /=/)) j++; continue }
    return x
  }
  return ""
}
function all_in(set, pre, rest,    w, st, n, k) {
  w = cmd_word(pre)
  if (w != "" && index(set, " " w " ") == 0) return 0
  gsub("[\"" q "]", "", rest)
  n = split(rest, st, /[|;&]/)
  for (k = 1; k <= n; k++) { w = cmd_word(st[k]); if (w != "" && index(set, " " w " ") == 0) return 0 }
  return 1
}
function any_shell(pre, rest,    w, st, n, k) {
  if (index(SHELLS, " " cmd_word(pre) " ")) return 1
  gsub("[\"" q "]", "", rest)
  n = split(rest, st, /[|;&]/)
  for (k = 1; k <= n; k++) if (index(SHELLS, " " cmd_word(st[k]) " ")) return 1
  return 0
}
function simple_emit(s) { gsub("[\"" q "]", "", s); gsub(/[;&|()`]/, "\n", s); print s }
{ L[NR] = $0 }
END {
  for (ln = 1; ln <= NR; ln++) {
    nd_active = (ln <= nd_end)
    n = split(L[ln], ch, ""); pend = 0; contbs = 0; i = 1
    while (i <= n) {
      x = ch[i]; nx = ch[i + 1]; c = stk[sp]
      if (c == "S") { if (x == q) sp--; else out(ph(x)); i++; continue }
      if (c == "D") {
        if (x == "\\") {
          if (nx == "\"" || nx == "$" || nx == "`" || nx == "\\") { out(ph(nx)); i += 2 } else { out("\\"); i++ }
          continue
        }
        if (x == "\"") { sp--; i++; continue }
        if (x == "$" && nx == "(") {
          if (ch[i + 2] == "(") { push("A"); i += 3 } else { push("N"); flush(); i += 2 }
          continue
        }
        if (x == "`") { push("B"); flush(); i++; continue }
        out(ph(x)); i++; continue
      }
      if (c == "A") {
        if (x == "(") pc[sp]++
        else if (x == ")") {
          if (pc[sp] > 0) pc[sp]--
          else if (nx == ")") { sp--; i += 2; continue }
        }
        out(ph(x)); i++; continue
      }
      # N or B: command text
      if (x == "\\") { if (i < n) { out(ph(nx)); i += 2 } else { contbs = 1; i++ }; continue }
      if (x == "#" && (cur == "" || substr(cur, length(cur), 1) ~ /[ \t]/)) break
      if (x == q) { push("S"); i++; continue }
      if (x == "\"") { push("D"); i++; continue }
      if (x == "`") { if (c == "B") sp--; else push("B"); flush(); i++; continue }
      if (x == "$" && nx == "(") {
        if (ch[i + 2] == "(") { push("A"); i += 3 } else { push("N"); flush(); i += 2 }
        continue
      }
      if (x == "(") { push("N"); flush(); i++; continue }
      if (x == ")") { if (sp > 1 && c == "N") sp--; flush(); i++; continue }
      if (x == ";" || x == "|") { flush(); i++; continue }
      if (x == "&") {
        if (nx == ">") { out("&"); i++ } else { flush(); i++ }
        continue
      }
      if (x == ">") {
        if (nx == "&" && ch[i + 2] ~ /[0-9-]/) { out(">&"); i += 2; continue }
        if (nx == "|") { out(">|"); i += 2; continue }
        out(">"); i++; continue
      }
      if (x == "<") {
        if (nx == "(") { push("N"); flush(); i += 2; continue }
        if (nx == "<") {
          if (ch[i + 2] == "<") { out("<<<"); i += 3; continue }
          j = i + 2
          if (ch[j] == "-") j++
          while (ch[j] == " " || ch[j] == "\t") j++
          d = ""; qd = 0
          while (j <= n) {
            c2 = ch[j]
            if (index(" \t;&|()<>", c2) > 0) break
            if (c2 == "\\") { qd = 1; j++; d = d ch[j]; j++; continue }
            if (c2 == q || c2 == "\"") {
              qd = 1; e = c2; j++
              while (j <= n && ch[j] != e) { d = d ch[j]; j++ }
              j++; continue
            }
            d = d c2; j++
          }
          if (d != "" && !pend) {
            pend = 1; hd_delim = d; hd_q = qd; hd_pre = cur; hd_rest = ""
            for (k = j; k <= n; k++) hd_rest = hd_rest ch[k]
          }
          out("<<"); i += 2; continue
        }
        out("<"); i++; continue
      }
      out(x); i++
    }
    if (contbs) out(" ")
    else if (stk[sp] == "N" || stk[sp] == "B") flush()
    else out("\016")
    if (pend && !contbs && (stk[sp] == "N" || stk[sp] == "B")) {
      for (t = ln + 1; t <= NR; t++) {
        y = L[t]; sub(/^[ \t]+/, "", y); sub(/[ \t\r]+$/, "", y)
        if (y == hd_delim) break
      }
      if (t <= NR) {
        if (all_in(SAFE, hd_pre, hd_rest)) {
          for (b = ln + 1; b < t; b++)
            if (!hd_q && (index(L[b], "$(") || index(L[b], "`"))) simple_emit(L[b])
          ln = t
        } else if (!any_shell(hd_pre, hd_rest)) nd_end = t
      }
    }
  }
  flush()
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
mk=$'\017'

oldifs=$IFS; IFS=$nl; segarr=($segs); IFS=$oldifs

globs=(); excl=()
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
      for cand in ${cands[@]+"${cands[@]}"}; do check_path "$pre$cand$post"; done ;;
    *) check_one "$a" ;;
  esac
}
# Expand a glob the way the shell would. A glob in the directory part must be expanded in full,
# with a cap on matches; otherwise only the last component is expanded, in the literal parent.
expand_glob() {
  local a=$1 dir pat f cnt b=${1##*/}
  case "$a" in
    */*) dir=${a%/*}; pat=$b; [ -z "$dir" ] && dir=/ ;;
    *) dir=.; pat=$a ;;
  esac
  case "$dir" in
    *[\*\?\[]*)
      glob_one "$b" && deny_glob "$a"
      ( set +f; shopt -s nullglob; CDPATH= cd -- "$cwd" 2>/dev/null || exit 0
        cnt=0
        for f in $a; do
          is_dotenv "$f" && exit 7
          cnt=$((cnt+1)); [ $cnt -ge 500 ] && exit 0
        done; exit 0 )
      [ $? -eq 7 ] && deny_glob "$a"
      return 0 ;;
  esac
  case "$dir" in /*) ;; *) dir=$cwd/$dir ;; esac
  ( set +f; shopt -s nullglob; CDPATH= cd -- "$dir" 2>/dev/null || exit 0
    for f in $pat; do is_dotenv "$f" && exit 7; done; exit 0 )
  [ $? -eq 7 ] && deny_glob "$a"
}
# An argument that names an existing dotenv file, whatever role it plays for the command.
exists_dotenv() {
  local a=$1 f
  case "$a" in -*=*) a=${a#*=} ;; -*|'') return 0 ;; esac
  case "$a" in /*) f=$a ;; *) f=$cwd/$a ;; esac
  [ -f "$f" ] && is_dotenv "$f" && deny_dotenv "$a"
  return 0
}
deny_search() {
  decide deny "[keel secrets] This search would read $1, which holds secret values. For grep add --exclude='.env*', or use rg without --hidden/--no-ignore. Or run commands with: keel-secret run -- <cmd>"
}
# A recursive search walks into dotenv files unless an exclusion covers each one.
search_dotenv() {
  local p found f b x covered oi=$IFS
  [ $# -eq 0 ] && set -- .
  for p in "$@"; do
    case "$p" in *[\*\?\[]*) continue ;; esac
    found=$( cd -- "$cwd" 2>/dev/null && find "$p" -maxdepth 4 -type f \
      \( -iname .env -o -iname '.env.*' -o -iname '*.env' -o -iname .envrc -o -iname '.envrc.*' \) \
      ! -iname '*.example' ! -iname '*.sample' ! -iname '*.template' ! -iname '*.dist' ! -iname '*.defaults' \
      -print 2>/dev/null | head -20 )
    [ -z "$found" ] && continue
    IFS=$nl
    for f in $found; do
      b=${f##*/}; covered=0
      for x in ${excl[@]+"${excl[@]}"}; do case "$b" in $x) covered=1 ;; esac; done
      [ $covered -eq 0 ] && { IFS=$oi; deny_search "$f"; }
    done
    IFS=$oi
  done
}
# Values of search options: globs that include files, and exclusions.
vcheck() {  # option, value
  case "$1" in
    -g|--glob|--iglob|--include)
      case "$2" in '!'*) excl+=("${2#!}") ;; *) grep_glob_hit "$2" && deny_glob "$2" ;; esac ;;
    --exclude) excl+=("$2") ;;
  esac
}

# Option arity of the search tools (case-sensitive: -E is not -e). Sets kind:
#   pat_next (value is the pattern), pat, file_next / file_att (value is a pattern file),
#   val (value follows), opt, arg; and uncertain=1 for an option this table does not know.
known_long=" recursive dereference-recursive hidden no-ignore no-ignore-vcs no-ignore-dot no-ignore-parent no-ignore-global line-number ignore-case no-messages with-filename no-filename word-regexp line-regexp invert-match fixed-strings extended-regexp perl-regexp basic-regexp only-matching null null-data text binary binary-files color colour no-color smart-case case-sensitive count files-with-matches files-without-match quiet silent include exclude exclude-dir exclude-from glob iglob type type-not files heading no-heading column json stats follow max-count context after-context before-context unrestricted pcre2 multiline vimgrep sort sortr no-line-number trim label initial-tab byte-offset no-config debug trace line-buffered mmap no-mmap invert files-with-matches "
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
        esac
        if [ "$kind" = opt ]; then
          case "$2" in
            --) ;;
            --*) n=${2#--}; n=${n%%=*}; case "$known_long" in *" $n "*) ;; *) uncertain=1 ;; esac ;;
            *) case "$1" in
                 grep) set_letters='AaBbCcdDEeFfGHhIiJLlmnoPqRrsTUuVvwxyZz' ;;
                 rg)   set_letters='AaBbCcdEeFfgHhIijLlMmNnoPpqrSsTtUuVvwxz.' ;;
                 ag)   set_letters='ABCaDfFGgHhiLlmnoQqrSstUuvVWwz' ;;
                 *)    set_letters='ABCcfFgHhiIjklLmnNoOqrRsStTvVwxz' ;;
               esac
               case "${2#-}" in *[!${set_letters}0-9]*) uncertain=1 ;; esac ;;
          esac
        fi ;;
    *) kind=arg ;;
  esac
  shopt -s nocasematch
}
# Recursion and quiet flags, evaluated case-sensitively.
optcheck() {  # option
  shopt -u nocasematch
  case "$gf" in
    grep) case "$1" in --recursive|--dereference-recursive) rec=1 ;; --*) ;; -*[rR]*) rec=1 ;; esac ;;
    rg)   case "$1" in --hidden|--no-ignore*) rec=1 ;; --*) ;; -*[u.]*) rec=1 ;; esac ;;
  esac
  shopt -s nocasematch
  case "$1" in
    --include=*|--glob=*|--iglob=*|--exclude=*) vcheck "${1%%=*}" "${1#*=}" ;;
  esac
}
grep_is_quiet() {
  local x
  shopt -u nocasematch
  for x in ${args[@]+"${args[@]}"}; do
    case "$x" in
      --quiet|--silent|--files-with-matches|--files-without-match|--count) quiet=1 ;;
      --*) ;;
      -*[qlLc]*) quiet=1 ;;
    esac
  done
  shopt -s nocasematch
}

has_sub() { local x; for x in ${args[@]+"${args[@]}"}; do [ "$x" = "$1" ] && return 0; done; return 1; }
envask() { [ "$nodump" -eq 1 ] || ask_env=1; }

# git log prints no file contents with these options; anything else may print a patch.
git_log_safe() {
  case "$1" in
    --oneline|--stat|--shortstat|--numstat|--name-only|--name-status|--format*|--pretty*|--all|--full-history|--follow|-n*|--max-count*|--since*|--until*|--after*|--before*|--author*|--committer*|--grep*|--graph|--decorate*|--date*|--abbrev*|--no-merges|--merges|--reverse|--first-parent|--simplify-by-decoration|--no-pager|--) return 0 ;;
    -[0-9]*) return 0 ;;
  esac
  return 1
}

ask_env=0
for seg in ${segarr[@]+"${segarr[@]}"}; do
  nodump=0
  case "$seg" in "$mk"*) nodump=1; seg=${seg#"$mk"} ;; esac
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
      '>'*|'&>'*|[0-9]'>'*|[0-9][0-9]'>'*)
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
    [ $is_env -eq 1 ] && envask
    continue
  fi
  c=${ws[$i]##*/}
  args=("${ws[@]:$((i+1))}")
  nargs=${#args[@]}

  # dotenv files read by a reader command
  case "$readers" in
    *" $c "*)
      gf=none; case "$c" in grep|egrep|fgrep) gf=grep ;; rg) gf=rg ;; ag) gf=ag ;; ack) gf=ack ;; esac
      quiet=0; [ "$gf" = grep ] && grep_is_quiet
      if [ $quiet -eq 0 ]; then
        pat_given=0; nextis=""; valopt=""; globs=(); excl=(); pat_arg=""; uncertain=0; rec=0; paths=()
        for a in ${args[@]+"${args[@]}"}; do
          case "$nextis" in
            pat) nextis=""; pat_arg=$a; continue ;;
            file) nextis=""; exists_dotenv "$a"; check_path "$a"; continue ;;
            val) nextis=""
                 case "$valopt" in -g|--glob|--iglob|--include|--exclude|--exclude-dir) ;; *) exists_dotenv "$a" ;; esac
                 vcheck "$valopt" "$a"; continue ;;
          esac
          if [ "$gf" != none ]; then
            opt_kind "$gf" "$a"
            case "$kind" in
              pat_next) pat_given=1; nextis=pat; continue ;;
              pat) pat_given=1; continue ;;
              file_next) pat_given=1; nextis=file; continue ;;
              file_att) pat_given=1; a=${a#--file=}; [ "${a#-f}" != "$a" ] && a=${a#-f}; check_path "$a"; continue ;;
              val) nextis=val; valopt=$a; continue ;;
              opt) optcheck "$a"; continue ;;
              arg) if [ $pat_given -eq 0 ]; then pat_given=1; pat_arg=$a; continue; fi
                   paths+=("$a") ;;
            esac
          else
            case "$a" in -*=*) a=${a#*=} ;; -*) continue ;; esac
          fi
          [ -n "$a" ] && check_path "$a"
        done
        [ -n "$pat_arg" ] && [ $uncertain -eq 1 ] && exists_dotenv "$pat_arg"
        for a in ${globs[@]+"${globs[@]}"}; do expand_glob "$a"; done
        [ $rec -eq 1 ] && search_dotenv ${paths[@]+"${paths[@]}"}
      fi ;;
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
    if [ -n "$sub" ]; then
      rest=("${args[@]:$k}")
    else
      rest=()
    fi
    case "$sub" in
      diff|show|blame|cat-file)
        for a in ${rest[@]+"${rest[@]}"}; do
          case "$a" in -*:*) ;; -*) continue ;; esac
          is_dotenv "${a##*:}" && deny_dotenv "${a##*:}"
        done ;;
      log)
        has=0; unsafe=0
        for a in ${rest[@]+"${rest[@]}"}; do
          case "$a" in
            -*) git_log_safe "$a" || unsafe=1
                case "$a" in *:*) is_dotenv "${a##*:}" && has=1 ;; esac ;;
            *) is_dotenv "${a##*:}" && has=1 ;;
          esac
        done
        [ $has -eq 1 ] && [ $unsafe -eq 1 ] && deny_dotenv ".env" ;;
      grep)
        gp=0; gskip=0
        for a in ${rest[@]+"${rest[@]}"}; do
          if [ $gskip -eq 1 ]; then gskip=0; continue; fi
          case "$a" in
            -e) gskip=1; gp=1; continue ;;
            -*) continue ;;
          esac
          if [ $gp -eq 0 ]; then gp=1; continue; fi
          is_dotenv "${a##*:}" && deny_dotenv "${a##*:}"
        done ;;
    esac
  fi

  # commands that print the environment
  case "$c" in
    printenv) envask ;;
    set) [ "$nargs" -eq 0 ] && envask ;;
    export) if [ "$nargs" -eq 0 ] || has_sub -p; then envask; fi ;;
    declare|typeset)
      onlyflags=1; assign=0; isfn=0
      for a in ${args[@]+"${args[@]}"}; do
        case "$a" in *=*) assign=1 ;; esac
        case "$a" in -*[fF]*) isfn=1 ;; esac
        case "$a" in -*) ;; *) onlyflags=0 ;; esac
      done
      [ $assign -eq 0 ] && [ $onlyflags -eq 1 ] && [ $isfn -eq 0 ] && envask ;;
    ps)
      shopt -u nocasematch
      for a in ${args[@]+"${args[@]}"}; do case "$a" in -*E*) envask ;; esac; done
      shopt -s nocasematch
      # BSD style: the first argument is a bundle of letters, e means "show environment"
      case "${args[0]-}" in -*|*[!a-zA-Z]*) ;; *e*) envask ;; esac ;;
  esac
  for a in ${ws[@]+"${ws[@]}"}; do
    case "$a" in */proc/*/environ) envask ;; esac
  done
done

if [ $ask_env -eq 1 ] && has_manifest; then
  decide ask "[keel secrets] This prints environment variables, which can include keys exported in your shell. Confirm it is needed."
fi
exit 0
