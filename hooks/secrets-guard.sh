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
export LC_ALL=C              # bytes, not characters: ranges, case folding and awk never depend on the locale
shopt -s nocasematch         # every case/[[ ]] match below ignores case

# Off, or no jq: no opinion. stdin is still read, so whoever writes the payload never hits a closed pipe.
[ "${KEEL_SECRETS:-}" = "off" ] && { cat >/dev/null 2>&1; exit 0; }
command -v jq >/dev/null 2>&1 || { cat >/dev/null 2>&1; exit 0; }

# git for the guard: the hook may ask a repository it doesn't trust (a sibling repo, a submodule, a
# clone), so its config never gets to run code here: no fsmonitor, and no hooks.
g() { git -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@"; }
# git for ignore checks: rg finds each repository by its .git, whatever GIT_DIR and the like say, so
# git is asked without them (no cost when none is set).
gi() {
  if [ -n "${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_COMMON_DIR:-}${GIT_INDEX_FILE:-}" ]; then
    ( unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE; g "$@" )
  else
    g "$@"
  fi
}

decide() {
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  exit 0
}

input=$(cat)
# tool, file_path, path, glob, Grep's output_mode and type, cwd (control characters dropped, one per
# line), then the raw command.
fields=$(printf '%s' "$input" | jq -r '([.tool_name // "", .tool_input.file_path // "", .tool_input.path // "",
  .tool_input.glob // "", .tool_input.output_mode // "", .tool_input.type // "", .cwd // ""]
  | map(tostring | gsub("[\u0001-\u001f]"; " ")) | .[]), (.tool_input.command // ""), "#"' 2>/dev/null) || exit 0
# Native jq.exe (Windows) ends every line it writes in CRLF, so without this the tool would be "Bash\r"
# and nothing would match. Git Bash's $( ) drops the last CR with its newline, so the CRs sit inside
# the fields, before the "#" sentinel: look anywhere. The fields' own CRs already became spaces;
# dropping a CR the command held is harmless here.
case "$fields" in *$'\r'*) fields=$(printf '%s' "$fields" | tr -d '\r') ;; esac
nl=$'\n'
tool=${fields%%"$nl"*};   fields=${fields#*"$nl"}
f_path=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_path=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_glob=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_mode=${fields%%"$nl"*}; fields=${fields#*"$nl"}
g_type=${fields%%"$nl"*}; fields=${fields#*"$nl"}
cwd=${fields%%"$nl"*};    cmd=${fields#*"$nl"}
cmd=${cmd%"$nl#"}            # drop the sentinel line (command-less payloads would shift fields)
[ -n "$cwd" ] || cwd=$PWD
case "${OSTYPE:-}" in msys*|cygwin*) cwd=${cwd//\\//}; g_path=${g_path//\\//} ;; esac   # Git Bash: C:\x\y is C:/x/y
pwdf=-P; case "${OSTYPE:-}" in msys*) pwdf=-W ;; esac   # a physical path; Git Bash's in C:/ form, for git.exe
psep=:; case "${OSTYPE:-}" in msys*) psep=';' ;; esac   # git.exe splits path lists on ;
# GIT_CEILING_DIRECTORIES for asking the repository whose top is $1, in CEIL: that top's parent, after the
# developer's own entries, so git can't climb above the top. A stray or invalid .git there (an empty .git
# folder, which git skips) would otherwise let a parent repository's rules answer.
ceil_of() {  # top → CEIL
  local p
  case "$1" in /|?:|?:/) CEIL=${GIT_CEILING_DIRECTORIES:-}; return 0 ;; esac
  p=${1%/*}
  case "$p" in '') p=/ ;; ?:) p=$p/ ;; esac
  CEIL="${GIT_CEILING_DIRECTORIES:+$GIT_CEILING_DIRECTORIES$psep}$p"
}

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
# The Grep tool's glob, split the way Claude Code's Grep tool splits it before it hands rg the pieces:
# on whitespace, then each piece on commas unless the piece holds both { and }. GG gets the pieces (the
# glob itself when it doesn't split). GU=1 when a whitespace piece has unbalanced braces: keel can't
# tell which globs rg gets then.
grep_globs() {  # glob → GG, GU
  local g=$1 w p o c oi=$IFS ws=$' \t\n\r'
  GG=(); GU=0
  [ -n "$g" ] || return 0
  IFS=$ws
  for w in $g; do
    o=${w//[!\{]/}; c=${w//[!\}]/}; [ ${#o} -eq ${#c} ] || GU=1
    case "$w" in
      *\{*) case "$w" in *\}*) GG+=("$w"); continue ;; esac ;;
    esac
    IFS=,
    for p in $w; do [ -n "$p" ] && GG+=("$p"); done
    IFS=$ws
  done
  IFS=$oi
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
    grep_globs "$g_glob"
    # Only positive globs can aim rg at a dotenv. A "!" piece excludes (the guard's own advice), and the glob
    # as given is checked only when it doesn't split.
    for x in ${GG[@]+"${GG[@]}"}; do case "$x" in '!'*) ;; *) grep_glob_hit "$x" && deny_glob "$g_glob" ;; esac; done
    [ "$g_mode" = content ] || exit 0     # content output gets rg's recursive check, at the end
    # Claude Code splits on JavaScript whitespace, Unicode spaces too: keel models ASCII only, so it fails closed.
    case "$g_glob" in *[![:ascii:]]*) decide deny "[keel secrets] The Grep glob $g_glob has a non-ASCII character, so keel can't tell how Claude Code splits it or which files it covers, and content output could print secret values from a dotenv file. Use an ASCII glob, or use output_mode files_with_matches." ;; esac
    [ "$GU" = 1 ] && decide deny "[keel secrets] The Grep glob $g_glob has unbalanced braces, so keel can't tell which files it covers, and content output could print secret values from a dotenv file. Fix the glob, or use output_mode files_with_matches."
    ;;
  Bash) [ -z "$cmd" ] && exit 0 ;;
  *) exit 0 ;;
esac

# The env-dump ask applies only where the project keeps a .keel/secrets manifest.
has_manifest() {
  local top
  top=$(g -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || top=$cwd
  [ -f "$top/.keel/secrets" ]
}

readers=" cat tac head tail less more sed awk gawk mawk grep egrep fgrep rg ag ack bat batcat nl cut sort uniq tr od xxd hexdump strings base64 paste column fold diff comm join pr rev fmt expand "
wrappers=" sudo doas command builtin exec time nohup nice xargs timeout gtimeout ionice stdbuf chrt "
skipwords=" { } ! then do else if elif while until "
mk=$'\017'                   # segment from a heredoc body given to a non-shell interpreter
pm=$'\021'                   # segment whose stdin is a pipe
sb=$'\020'                   # stands for a command substitution inside a word
st=$'\023'                   # stands for $(git rev-parse --show-toplevel) inside a word
ic=$'\022'                   # marks an rg --iglob value (compared case-insensitively)
qs=$'\024'                   # a space inside quotes (or escaped): it stays in its word
qt=$'\025'                   # a tab inside quotes (or escaped)
ob=$'\026'; cb=$'\027'; cm=$'\030'   # a { } or , inside quotes (or escaped): never a brace list
phs=$'\024\025\026\027\030'  # all the quoted-text placeholders that a word can hold
lb='{'; rb='}'

# A word with its quoted-text placeholders turned back, in REPLY. A long word goes through one tr:
# bash 3.2's ${x//…} is far too slow on a long string.
unph() {
  case "$1" in *["$phs"]*) ;; *) REPLY=$1; return 0 ;; esac
  if [ ${#1} -gt 256 ]; then REPLY=$(printf '%s' "$1" | tr "$phs" ' \t{},'); return 0; fi
  REPLY=${1//"$qs"/ }; REPLY=${REPLY//"$qt"/$'\t'}; REPLY=${REPLY//"$ob"/$lb}; REPLY=${REPLY//"$cb"/$rb}; REPLY=${REPLY//"$cm"/,}
}

# Does a wrapper's long option (a word with no =) take the next word as its operand? As getopt_long
# reads it: an exact name wins, otherwise a prefix of exactly one known name stands for that name.
# An unknown or ambiguous one takes nothing.
long_takes() {  # word, names that take an operand, names that don't
  local x m= c=0
  case "$2" in *" $1 "*) return 0 ;; esac
  case "$3" in *" $1 "*) return 1 ;; esac
  for x in $2; do case "$x" in "$1"*) c=$((c+1)); m=o ;; esac; done
  for x in $3; do case "$x" in "$1"*) c=$((c+1)); m=n ;; esac; done
  [ $c -eq 1 ] && [ "$m" = o ]
}
# Move i (in ws, of n words) from a wrapper to the word after its own options. Options that take an
# operand (letters in sh, long names in lo; ln lists the long names that don't) skip it too: in the same
# word (-uroot, --user=root) or the next (-u root, --user root, --us root). In a cluster (-Eu root) the
# first such letter takes the rest of the word, or the next word. After the options, and after --, the
# positional (pos) is skipped: timeout's DURATION always (a word that isn't one makes timeout fail before
# it runs anything), chrt's priority only when it is a number. nice's legacy -10, --10 and -+10 are
# clusters with no operand letter. Letters are compared case-sensitively: sudo's -u and -U take an
# operand, -H doesn't.
wrap_opts() {  # wrapper
  local w sh lo ln pos= ch rest
  case "$1" in
    sudo)    sh=aCcDghpRrTtUu
             lo=' --auth-type --close-from --login-class --chdir --group --host --prompt --chroot --role --type --command-timeout --other-user --user '
             ln=' --askpass --background --bell --preserve-env --edit --set-home --help --login --remove-timestamp --reset-timestamp --list --non-interactive --no-update --preserve-groups --stdin --shell --version --validate ' ;;
    nice)    sh=n; lo=' --adjustment '; ln=' --help --version ' ;;
    doas)    sh=aCu; lo=' '; ln=' ' ;;
    timeout|gtimeout)   # gtimeout: GNU timeout under Homebrew's name
             sh=sk; lo=' --signal --kill-after '; ln=' --foreground --preserve-status --verbose --help --version '; pos=dur ;;
    ionice)  sh=cnpPu; lo=' --class --classdata --pid --pgid --uid '; ln=' --ignore --help --version ' ;;
    stdbuf)  sh=ioe; lo=' --input --output --error '; ln=' --help --version ' ;;
    chrt)    sh=TPD; lo=' --sched-runtime --sched-period --sched-deadline '
             ln=' --all-tasks --batch --deadline --fifo --idle --max --other --pid --reset-on-fork --rr --verbose --help --version '; pos=num ;;
    *)       sh=; lo=' '; ln=' ' ;;
  esac
  shopt -u nocasematch
  i=$((i+1))
  while [ $i -lt $n ]; do
    w=${ws[$i]}
    case "$w" in
      --) i=$((i+1)); break ;;
      --*=*|-) i=$((i+1)) ;;
      --*) i=$((i+1)); long_takes "$w" "$lo" "$ln" && i=$((i+1)) ;;
      -*) i=$((i+1)); rest=${w#-}
          while [ -n "$sh" ] && [ -n "$rest" ]; do
            ch=${rest:0:1}; rest=${rest:1}
            case "$sh" in *"$ch"*) [ -z "$rest" ] && i=$((i+1)); break ;; esac
          done ;;
      *) break ;;
    esac
  done
  if [ -n "$pos" ] && [ $i -lt $n ]; then
    if [ "$pos" = dur ]; then i=$((i+1))
    else case "${ws[$i]}" in ''|*[!0-9]*) ;; *) i=$((i+1)) ;; esac
    fi
  fi
  shopt -s nocasematch
}

globs=(); excl=(); excld=(); incl=(); rglobs=(); tnames=(); tnots=(); tadd=(); gci=0; CP_N=0; CP_P=0; CP_W=; aq=()
# A path argument that aims at a dotenv file. Literal checks happen now; globs are queued.
check_one() {
  local a=$1
  is_dotenv "$a" && deny_dotenv "$a"
  case "$a" in
    *[\*\?\[]*) is_dotenv_glob "$a" && deny_glob "$a"; globs+=("$a") ;;
  esac
}
# A path argument, as the tokenizer left it: a quoted { } or , is a placeholder, so only an unquoted
# {a,b} list recurses on every candidate, as the shell would expand it. At most 64 candidates for one
# word (CP_N, which check_word resets); past that, every brace item and every path segment of the whole
# word (CP_W) is checked on its own, once, and each remaining candidate as it is.
check_path() {
  local a=$1 pre rest items post cand
  case "$a" in
    *\{*,*\}*)
      if [ "$CP_N" -lt 64 ]; then
        pre=${a%%\{*}; rest=${a#*\{}; items=${rest%%\}*}; post=${rest#*\}}
        local IFS=,; local cands=($items)
        for cand in ${cands[@]+"${cands[@]}"}; do CP_N=$((CP_N+1)); check_path "$pre$cand$post"; done
        return 0
      fi
      [ "$CP_P" = 1 ] || { CP_P=1; check_pieces "$CP_W"; } ;;
  esac
  unph "$a"; check_one "$REPLY"
}
# Past the cap: each brace item and each path segment of a word, by the dotenv-name check.
check_pieces() {  # word, placeholders in it
  local w p IFS='{},/'
  local ps=($1)
  IFS=$' \t\n'
  unph "$1"; w=$REPLY
  for p in ${ps[@]+"${ps[@]}"}; do
    [ -n "$p" ] || continue
    unph "$p"; p=$REPLY
    is_dotenv "$p" && deny_dotenv "$w"
    case "$p" in *[\*\?\[]*) is_dotenv_glob "$p" && deny_glob "$w" ;; esac
  done
}
# One word of a command. The second argument is the word as the tokenizer left it, when it held quoted
# text (aq): the word itself, or the value of an option in it, is a suffix of it of the same length.
check_word() {  # word, raw word (or empty)
  local r=${2:-$1}
  [ ${#r} -gt ${#1} ] && r=${r:$(( ${#r} - ${#1} ))}
  CP_N=0; CP_P=0; CP_W=$r
  check_path "$r"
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
  decide deny "[keel secrets] This search would read $1, which holds secret values. Exclude dotenv files: grep --exclude='.env*' --exclude='*.env' --exclude='.envrc' (or rg -g '!.env*' -g '!*.env'), or run commands with: keel-secret run -- <cmd>"
}
# grep's --include, --exclude and --exclude-dir: does a glob match a file the search found?
# Case-sensitive, {a,b} lists expand. inc/exc: the base name. dir: any directory the path runs through.
glob_cover() {  # glob, base name, path, mode (inc, exc or dir); called with nocasematch off
  local g=$1 pre rest items post cand p c
  case "$g" in
    *\{*,*\}*)
      pre=${g%%\{*}; rest=${g#*\{}; items=${rest%%\}*}; post=${rest#*\}}
      local IFS=,; local cands=($items)
      for cand in ${cands[@]+"${cands[@]}"}; do glob_cover "$pre$cand$post" "$2" "$3" "$4" && return 0; done
      return 1 ;;
  esac
  if [ "$4" = dir ]; then
    p=${3%/*}; [ "$p" = "$3" ] && return 1
    local IFS=/
    for c in $p; do case "$c" in $g) return 0 ;; esac; done
    return 1
  fi
  case "$2" in $g) return 0 ;; esac
  return 1
}
# rg's -g, --glob and --iglob globs follow gitignore rules (ripgrep's ignore crate):
#   - the last glob that matches a path decides, and a leading "!" ignores what it matches;
#   - a glob with a slash is matched against the path from cwd, one without against the base name;
#   - "*" and "?" never match "/", "**/" spans zero or more folders, "/**" is everything inside;
#   - a trailing "/" matches folders only.
# A file a glob whitelists is read whatever its hidden or ignore status; once any glob whitelists,
# a file no glob matches is skipped. A folder no glob matches keeps the usual hidden and ignore rules.
rg_xlate() {  # glob → RX (an extglob pattern), RA (1: match the whole path), RD (1: folders only)
  local g=$1 i=0 n c out="" br=0 j
  RD=0; RA=0
  case "$g" in */) RD=1; while [ "${g%/}" != "$g" ]; do g=${g%/}; done ;; esac
  case "$g" in */*) RA=1 ;; esac
  g=${g#/}
  n=${#g}
  while [ $i -lt $n ]; do
    c=${g:$i:1}
    case "$c" in
      '*')
        if [ "${g:$i:2}" = '**' ]; then
          if { [ $i -eq 0 ] || [ "${g:$((i-1)):1}" = / ]; }; then
            if [ "${g:$((i+2)):1}" = / ]; then out="$out?(*/)"; i=$((i+3)); continue; fi
            if [ $((i+2)) -eq $n ]; then out="$out*"; i=$((i+2)); continue; fi
          fi
          out="$out*([!/])"; i=$((i+2)); continue
        fi
        out="$out*([!/])" ;;
      '?') out="$out[!/]" ;;
      '[')
        j=$((i+1))
        case "${g:$j:1}" in '!'|'^') j=$((j+1)) ;; esac
        [ "${g:$j:1}" = ']' ] && j=$((j+1))
        while [ $j -lt $n ] && [ "${g:$j:1}" != ']' ]; do j=$((j+1)); done
        if [ $j -lt $n ]; then out="$out${g:$i:$((j-i+1))}"; i=$((j+1)); continue; fi
        out="$out\\[" ;;
      '{') out="$out@("; br=$((br+1)) ;;
      ',') if [ $br -gt 0 ]; then out="$out|"; else out="$out,"; fi ;;
      '}') if [ $br -gt 0 ]; then out="$out)"; br=$((br-1)); else out="$out}"; fi ;;
      '\') out="$out\\${g:$((i+1)):1}"; i=$((i+2)); continue ;;
      '('|')'|'|'|'@'|'+'|'!') out="$out\\$c" ;;
      *) out="$out$c" ;;
    esac
    i=$((i+1))
  done
  RX=$out
}
rg_prep() {  # the command's rg globs, in order → rgx rga rgd rgn rgc; rgwl=1 when one whitelists
  local x g k=0
  rgx=(); rga=(); rgd=(); rgn=(); rgc=(); rgwl=0
  for x in ${rglobs[@]+"${rglobs[@]}"}; do
    g=$x; rgc[$k]=0; rgn[$k]=0
    case "$g" in "$ic"*) rgc[$k]=1; g=${g#"$ic"} ;; esac
    [ "$gci" = 1 ] && rgc[$k]=1   # --glob-case-insensitive: every -g/--glob is an --iglob
    case "$g" in '!'*) rgn[$k]=1; g=${g#!} ;; *) rgwl=1 ;; esac
    rg_xlate "$g"; rgx[$k]=$RX; rga[$k]=$RA; rgd[$k]=$RD
    k=$((k+1))
  done
}
rg_ovr() {  # path from cwd, is_dir (1/0) → RO: W (a glob whitelists it), I (a glob ignores it) or N
  local k=0 p r
  RO=N
  shopt -s extglob
  while [ $k -lt ${#rgx[@]} ]; do
    if [ "${rgd[$k]}" = 0 ] || [ "$2" = 1 ]; then
      p=$1; [ "${rga[$k]}" = 1 ] || p=${p##*/}
      r=1
      if [ "${rgc[$k]}" = 1 ]; then shopt -s nocasematch; case "$p" in ${rgx[$k]}) r=0 ;; esac; shopt -u nocasematch
      else case "$p" in ${rgx[$k]}) r=0 ;; esac; fi
      if [ $r -eq 0 ]; then if [ "${rgn[$k]}" = 1 ]; then RO=I; else RO=W; fi; fi
    fi
    k=$((k+1))
  done
  shopt -u extglob
}
rg_rel() { RP=${1#./}; case "$RP" in "$cwd"/*) RP=${RP#"$cwd"/} ;; esac; }   # as rg matches globs
# Would rg read this file? Sets RB=1 when a glob whitelists it: then ignore rules don't apply to the
# file, only to the folders above it that no glob whitelists (RANC lists them, each ending in /).
# Hidden folders were pruned by find unless a glob may whitelist one; they are checked here then.
rg_reads() {  # file as find printed it, its root ("" if unknown)
  local f=$1 r=$2 dirs c a fo rt=0 oi=$IFS
  RB=0; RANC=
  if [ ${#rgx[@]} -gt 0 ]; then
    rg_rel "$f"; rg_ovr "$RP" 0; fo=$RO
    [ "$fo" = I ] && return 1
    [ "$fo" = N ] && [ $rgwl -eq 1 ] && return 1
    dirs=; [ -n "$r" ] && case "${f#"$r"/}" in */*) dirs=${f#"$r"/}; dirs=${dirs%/*} ;; esac
    a=$r; IFS=/
    for c in $dirs; do
      a=$a/$c; rg_rel "$a"; rg_ovr "$RP" 1
      [ "$RO" = I ] && { IFS=$oi; return 1; }
      [ "$RO" = W ] && continue
      if [ $hidok -eq 0 ]; then case "$c" in .*) IFS=$oi; return 1 ;; esac; fi
      RANC="$RANC$a/$nl"
    done
    IFS=$oi
    [ "$fo" = W ] && { RB=1; return 0; }
  fi
  # No glob decided. A -t type must match (and then reads a hidden file); a -T type must not.
  if [ ${#tnames[@]} -gt 0 ]; then
    rt=1
    [ $t_open -eq 0 ] && ! type_hit "$tg_in" "${f##*/}" in && return 1
  fi
  [ -n "$tg_out" ] && type_hit "$tg_out" "${f##*/}" out && return 1
  if [ $hidok -eq 0 ] && [ $rt -eq 0 ]; then case "${f##*/}" in .*) return 1 ;; esac; fi
  return 0
}
# rg's -t and -T types, from one `rg --type-list` run with the command's own --type-add and --type-clear
# (in order). tg_in / tg_out: one line per -t / -T type, its globs joined by ", " as rg prints them.
# t_open=1 when -t can't narrow: the list failed (no rg) or does not name one of the types.
rg_types() {
  local list line t hit oi=$IFS
  tg_in=""; tg_out=""; t_open=0
  list=$(rg ${tadd[@]+"${tadd[@]}"} --type-list 2>/dev/null) || { t_open=1; return 0; }
  IFS=$nl
  for t in ${tnames[@]+"${tnames[@]}"}; do
    hit=0
    for line in $list; do case "$line" in "$t: "*) tg_in="$tg_in$nl${line#*: }"; hit=1; break ;; esac; done
    [ $hit -eq 1 ] || t_open=1
  done
  for t in ${tnots[@]+"${tnots[@]}"}; do
    for line in $list; do case "$line" in "$t: "*) tg_out="$tg_out$nl${line#*: }"; break ;; esac; done
  done
  IFS=$oi
}
type_hit() {  # type lines (globs joined by ", "), base name, in|out; case-sensitive like rg
  local line g rest oi=$IFS
  IFS=$nl
  for line in $1; do
    rest="$line, "
    while [ -n "$rest" ]; do
      g=${rest%%", "*}; rest=${rest#*", "}
      [ -n "$g" ] && type_glob_hit "$g" "$2" "$3" && { IFS=$oi; return 0; }
    done
  done
  IFS=$oi
  return 1
}
type_glob_hit() {  # one type glob ({a,b} lists expand), base name, in|out
  local g=$1 pre rest items post cand
  case "$g" in
    *\{*,*\}*)
      pre=${g%%\{*}; rest=${g#*\{}; items=${rest%%\}*}; post=${rest#*\}}
      local IFS=,; local cands=($items)
      for cand in ${cands[@]+"${cands[@]}"}; do type_glob_hit "$pre$cand$post" "$2" "$3" && return 0; done
      return 1 ;;
  esac
  # A class like [Mm] may follow rules of its own: it fails closed (it can match for -t, never for -T).
  case "$g" in *\[*) [ "$3" = in ]; return ;; esac
  case "$2" in $g) return 0 ;; esac
  return 1
}
# A search root that starts with a command substitution: "$(git rev-parse --show-toplevel)" (\023) is the
# git top level plus the rest of the word. Any other ("$(pwd)", \020) is cwd plus the rest of the word;
# else the git top level plus the rest; else the top level (cwd outside git).
sub_root() {  # root → rr
  local sfx probe top
  case "$1" in
    "$st"*) sfx=${1#"$st"}
            top=$(g -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || { rr=.$sfx; [ -e "$cwd/$rr" ] || rr=.; return 0; }
            rr=$top$sfx; [ -e "$rr" ] || rr=$top; return 0 ;;
  esac
  sfx=${1#"$sb"}
  probe=$sfx
  case "$probe" in *[\*\?\[]*) probe=${probe%%[\*\?\[]*}; probe=${probe%/*} ;; esac
  rr=.$sfx
  [ -e "$cwd/.$probe" ] && return 0
  top=$(g -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || { rr=.; return 0; }
  if [ -e "$top$probe" ]; then rr=$top$sfx; else rr=$top; fi
}
# The top level of the repository that holds folder $1, in TOP (empty in none); the folder's own
# physical path in PHYS; and the folder relative to TOP in RELD ("" at the top, else ending in /).
# Physical: symlinks and .. resolved by the system (cd -P), as it opens the files, so link/../sib is the
# sib beside the link's target. Git Bash prints it in C:/ form. A folder that can't be entered gets no
# top, so its paths count as not ignored (fail closed). The top is the nearest folder at or above with a
# .git entry, the way rg finds it, whatever GIT_DIR, GIT_WORK_TREE or GIT_CEILING_DIRECTORIES say (rg
# reads none of them); at the root the entry is /.git (on MSYS, //.git would be a UNC path).
repo_top() {  # folder → TOP, PHYS, RELD
  local x up
  RELD=
  PHYS=$(CDPATH= cd -P -- "$1" 2>/dev/null && { pwd $pwdf 2>/dev/null || pwd -P; }) || PHYS=
  [ -n "$PHYS" ] || { TOP=; return 0; }
  x=$PHYS
  while :; do
    if case "$x" in */) [ -e "${x}.git" ] ;; *) [ -e "$x/.git" ] ;; esac; then
      TOP=$x
      if [ "$PHYS" != "$x" ]; then
        case "$x" in */) RELD=${PHYS#"$x"}/ ;; *) RELD=${PHYS#"$x"/}/ ;; esac
      fi
      return 0
    fi
    up=${x%/*}; [ -n "$up" ] || up=/
    [ "$up" = "$x" ] && break
    x=$up
  done
  TOP=
}
# Which of these paths does git ignore? Paths come one per line as find printed them (from cwd, or
# absolute); a folder ends in "/". IGN gets the ignored ones, as given. Paths go to git NUL-separated
# (-z), so git never quotes a name (non-ASCII ones included). Each path's own repository answers for it:
# the nearest folder with a .git, as rg finds it, so a nested clone (not only a submodule) answers for
# its own files. When every path's repository is cwd's, one call asks it, with the paths relative to
# cwd, unless a path is absolute or holds a .. part (git folds those by name, and past a symlink that is
# another folder). Otherwise, or when that call can't answer for every path, each repository is asked
# for its own paths, one call per repository, and a path in none is not ignored. Each repository gets
# its paths relative to its top: an absolute path's form (C:/, /c/, a short 8.3 name) would have to
# match git's own, and on Windows it didn't. Its answers stay its own: another repository's .env is the
# same relative path.
ignored_of() {  # paths → IGN; called with nocasematch off, so names compare byte for byte
  local list=$1 out rc p a d b top rd e oi=$IFS tab=$'\t' dcache=$'\n' k j n x tdir ctop one=1
  local -a gtop=() grel=() gorig=() gset=()
  IGN=
  while [ "${list%"$nl"}" != "$list" ]; do list=${list%"$nl"}; done   # no empty path for git
  [ -n "$list" ] || return 0
  IFS=$nl
  case "$nl$list" in *"$nl../"*|*/../*|*"$nl/"*|*"$nl"?:/*) one=0 ;; esac
  repo_top "$cwd"; ctop=$TOP
  [ -n "$ctop" ] || one=0
  for p in $list; do
    [ -n "$p" ] || continue
    case "$p" in /*|?:/*) a=$p ;; *) a=$cwd/$p ;; esac
    b=${a%/}; d=${b%/*}; [ -n "$d" ] || d=/
    b=${b##*/}; case "$a" in */) b=$b/ ;; esac
    case "$dcache" in       # per folder: its top, a tab, the folder relative to that top
      *"$nl$d$tab"*) e=${dcache#*"$nl$d$tab"}; e=${e%%"$nl"*}; top=${e%%"$tab"*}; rd=${e#*"$tab"} ;;
      *) repo_top "$d"; top=$TOP; rd=$RELD; dcache="$dcache$d$tab$top$tab$rd$nl" ;;
    esac
    [ "$top" = "$ctop" ] || one=0
    [ -n "$top" ] || continue
    j=0; n=${#gtop[@]}
    while [ $j -lt $n ] && [ "${gtop[$j]}" != "$top" ]; do j=$((j+1)); done
    [ $j -lt $n ] || { gtop[$j]=$top; grel[$j]=; gorig[$j]=; }
    grel[$j]="${grel[$j]}$rd$b$nl"; gorig[$j]="${gorig[$j]}$p$nl"
  done
  # Each printf feeding git drops its own stderr: git stops reading when it fails (a path outside the
  # repository), and where SIGPIPE is ignored the writer would report the broken pipe. Every call has
  # GIT_CEILING_DIRECTORIES at the parent of the top it asks (ceil_of).
  if [ $one -eq 1 ]; then
    ceil_of "$ctop"
    out=$(printf '%s\0' $list 2>/dev/null | GIT_CEILING_DIRECTORIES=$CEIL gi -C "$cwd" check-ignore -z --stdin 2>/dev/null | tr '\0' '\n'); rc=$?
    if [ $rc -eq 0 ] || [ $rc -eq 1 ]; then IGN=$out; IFS=$oi; return 0; fi
  fi
  [ ${#gtop[@]} -gt 0 ] || { IFS=$oi; return 0; }
  # The repositories are asked at the same time, 16 at most, each into a file of its own; without a
  # temp folder, one at a time. gset holds each repository's answers.
  tdir=$(mktemp -d "${TMPDIR:-/tmp}/keel-ign.XXXXXX" 2>/dev/null) || tdir=
  j=0
  while [ $j -lt ${#gtop[@]} ]; do
    ceil_of "${gtop[$j]}"
    if [ -n "$tdir" ]; then
      { printf '%s\0' ${grel[$j]} 2>/dev/null | GIT_CEILING_DIRECTORIES=$CEIL gi -C "${gtop[$j]}" check-ignore -z --stdin >"$tdir/$j" 2>/dev/null; } &
      [ $(( (j + 1) % 16 )) -eq 0 ] && wait
    else
      gset[$j]="$nl$(printf '%s\0' ${grel[$j]} 2>/dev/null | GIT_CEILING_DIRECTORIES=$CEIL gi -C "${gtop[$j]}" check-ignore -z --stdin 2>/dev/null | tr '\0' '\n')$nl"
    fi
    j=$((j+1))
  done
  if [ -n "$tdir" ]; then
    wait
    j=0
    while [ $j -lt ${#gtop[@]} ]; do
      gset[$j]=$nl
      while IFS= read -r -d '' x; do gset[$j]="${gset[$j]}$x$nl"; done < "$tdir/$j"
      j=$((j+1))
    done
    rm -rf -- "$tdir"
  fi
  j=0
  while [ $j -lt ${#gtop[@]} ]; do
    set -- ${gorig[$j]}; k=0
    for a in ${grel[$j]}; do
      k=$((k+1))
      case "${gset[$j]}" in *"$nl$a$nl"*) eval "IGN=\"\$IGN\$nl\${$k}\"" ;; esac
    done
    j=$((j+1))
  done
  IFS=$oi
}
# A root rg is given is never ignored itself; is this one ignored where it lives? Asked of the
# repository that holds it (found as repo_top finds it, with git kept below that top), so a root in a
# sibling repo or a submodule gets the right answer, and a root in no repository is not ignored.
ignored_root() {  # root → 0 when git ignores it
  local a
  case "$1" in /*|?:/*) a=$1 ;; *) a=$cwd/$1 ;; esac
  repo_top "${a%/*}"
  [ -n "$TOP" ] || return 1
  ceil_of "$TOP"
  GIT_CEILING_DIRECTORIES=$CEIL gi -C "${a%/*}" check-ignore -q -- "${a##*/}" 2>/dev/null
}
# A recursive search reads each dotenv file below its roots unless the includes or excludes leave it out.
# rg also skips hidden files (unless --hidden, -. or -uu) and ignored ones (unless -u, --unrestricted or
# --no-ignore*), but a glob or a -t type can still read them (see rg_reads), and a root rg is given is
# never ignored itself, so a root that git ignores turns ignores off below it.
# One bounded find: depth 4, node_modules .git vendor .venv pruned below the roots, never a root itself.
search_dotenv() {  # tool, deref, search paths...
  local t=$1 deref=$2 p f r b x covered oi=$IFS found ignoff=1 ign iroots k n fo=-H tg_in tg_out t_open hidok=1 fr
  local roots=() cands=() croot=() cforce=() canc=() hidp=() rgx=() rga=() rgd=() rgn=() rgc=() rgwl=0 anc aign
  shift 2
  [ $# -eq 0 ] && set -- .
  for p in "$@"; do
    case "$p" in "$sb"*|"$st"*) sub_root "$p"; p=$rr ;; esac
    case "$p" in
      *[\*\?\[]*)
        while IFS= read -r f; do
          [ -n "$f" ] || continue
          case "$f" in -*) f=./$f ;; esac
          roots+=("$f")
        done < <( cd -- "$cwd" 2>/dev/null && ( set +f; shopt -s nullglob; n=0
                    for f in $p; do printf '%s\n' "$f"; n=$((n+1)); [ $n -ge 500 ] && break; done ) ) ;;
      -*) roots+=("./$p") ;;
      *) roots+=("$p") ;;
    esac
  done
  [ ${#roots[@]} -eq 0 ] && return 0
  k=0
  while [ $k -lt ${#roots[@]} ]; do
    r=${roots[$k]}
    while [ "$r" != / ] && [ "${r%/}" != "$r" ]; do r=${r%/}; done
    roots[$k]=$r; k=$((k+1))
  done
  if [ "$t" = rg ]; then
    { [ $hid -eq 1 ] || [ $ucount -ge 2 ]; } || hidok=0
    rg_prep
    if [ $hidok -eq 0 ] && [ $rgwl -eq 0 ]; then   # a whitelisting glob may read hidden files: no prune then
      if [ ${#tnames[@]} -gt 0 ]; then hidp=(-o \( -type d -name '.*' \))   # a -t type may read a hidden file, not a hidden folder
      else hidp=(-o -name '.*'); fi
    fi
    [ $ucount -ge 1 ] || [ $noign -eq 1 ] || ignoff=0
  fi
  [ $deref -eq 1 ] && fo=-L
  # Every dotenv found, shallowest first and then by name (find's own order differs between systems), so
  # a deny names the shallowest one it reads. awk reads all of find's output: no reader closes early.
  found=$( cd -- "$cwd" 2>/dev/null && find $fo "${roots[@]}" -mindepth 1 -maxdepth 4 \
    \( \( -type d \( -name node_modules -o -name .git -o -name vendor -o -name .venv \) \) ${hidp[@]+"${hidp[@]}"} \) -prune -o \
    \( -type f \( -iname .env -o -iname '.env.*' -o -iname '*.env' -o -iname .envrc -o -iname '.envrc.*' \) \
       ! -iname '*.example' ! -iname '*.sample' ! -iname '*.template' ! -iname '*.dist' ! -iname '*.defaults' -print \) 2>/dev/null |
    awk -F/ 'NR <= 100000 { printf "%04d %s\n", NF, $0 }' | sort )
  [ -z "$found" ] && return 0
  shopt -u nocasematch
  # rg types apply only to files no glob decides. Several -t types are a union.
  tg_in=""; tg_out=""; t_open=1
  if [ "$t" = rg ] && { [ ${#tnames[@]} -gt 0 ] || [ ${#tnots[@]} -gt 0 ]; }; then rg_types; fi
  IFS=$nl
  for f in $found; do
    f=${f#* }
    b=${f##*/}; covered=0; RB=0; RANC=; fr=
    if [ "$t" = rg ]; then
      for r in "${roots[@]}"; do case "$f" in "$r"/*) fr=$r; break ;; esac; done
      rg_reads "$f" "$fr" || covered=1
    else
      if [ ${#incl[@]} -gt 0 ]; then
        covered=1
        for x in "${incl[@]}"; do glob_cover "$x" "$b" "${f#./}" inc && { covered=0; break; }; done
      fi
      if [ $covered -eq 0 ]; then
        for x in ${excl[@]+"${excl[@]}"}; do glob_cover "$x" "$b" "${f#./}" exc && { covered=1; break; }; done
      fi
      if [ $covered -eq 0 ]; then
        for x in ${excld[@]+"${excld[@]}"}; do glob_cover "$x" "$b" "${f#./}" dir && { covered=1; break; }; done
      fi
    fi
    if [ $covered -eq 0 ]; then cands+=("$f"); croot+=("$fr"); cforce+=("$RB"); canc+=("$RANC"); fi
  done
  IFS=$oi
  # Paths compare byte for byte from here (git's answers included): .ENV is not .env on Linux.
  [ ${#cands[@]} -eq 0 ] && { shopt -s nocasematch; return 0; }
  if [ $ignoff -eq 0 ]; then      # a path in no git repo is not ignored
    iroots=
    for r in "${roots[@]}"; do
      [ "$r" = . ] || ! ignored_root "$r" || iroots="$iroots$nl$r"
    done
    ignored_of "$(printf '%s\n' "${cands[@]}")"; ign=$IGN
    anc=; k=0
    while [ $k -lt ${#cands[@]} ]; do [ "${cforce[$k]}" = 1 ] && anc="$anc${canc[$k]}"; k=$((k+1)); done
    aign=; [ -n "$anc" ] && { ignored_of "$anc"; aign=$IGN; }
    k=0
    while [ $k -lt ${#cands[@]} ]; do
      f=${cands[$k]}
      [ -n "${croot[$k]}" ] && case "$iroots$nl" in *"$nl${croot[$k]}$nl"*) deny_search "$f" ;; esac
      if [ "${cforce[$k]}" = 1 ]; then       # read unless a folder above it is ignored
        x=0; anc=${canc[$k]}
        IFS=$nl; for r in $anc; do case "$nl$aign$nl" in *"$nl$r$nl"*) x=1 ;; esac; done; IFS=$oi
        [ $x -eq 0 ] && deny_search "$f"
        k=$((k+1)); continue
      fi
      case "$nl$ign$nl" in *"$nl$f$nl"*) ;; *) deny_search "$f" ;; esac
      k=$((k+1))
    done
    shopt -s nocasematch
    return 0
  fi
  shopt -s nocasematch
  deny_search "${cands[0]}"
}
# Values of search options: include and exclude globs, -d recurse, and rg's types.
vcheck() {  # option (compared case-sensitively: -T is not -t), value
  local o m=""
  shopt -u nocasematch
  case "$1" in
    -g|--glob|--include) o=inc ;;
    --iglob) o=inc; m=$ic ;;
    --exclude) o=exc ;;
    --exclude-dir) o=exd ;;
    -d|--directories) o=dir ;;
    -t|--type) o=type ;;
    -T|--type-not) o=tnot ;;
    --type-add|--type-clear) o=tadd ;;
    *) o="" ;;
  esac
  shopt -s nocasematch
  case "$o" in
    inc) case "$2" in '!'*) excl+=("$m${2#!}") ;; *) grep_glob_hit "$2" && deny_glob "$2"; incl+=("$m$2") ;; esac
         rglobs+=("$m$2") ;;   # rg: in order, with the "!" (see rg_xlate)
    exc) excl+=("$2") ;;
    exd) [ "$gf" = grep ] && excld+=("$2") ;;
    dir) [ "$gf" = grep ] && [ "$2" = recurse ] && rec=1 ;;
    type) [ "$gf" = rg ] && tnames+=("$2") ;;
    tnot) [ "$gf" = rg ] && tnots+=("$2") ;;
    tadd) [ "$gf" = rg ] && tadd+=("$1" "$2") ;;
  esac
  return 0
}

# Option arity of the search tools (case-sensitive: -E is not -e). Sets kind:
#   dashdash (--: every later word is an operand), pat_next (the next word is the pattern), pat,
#   file_next / file_att (a pattern file, kval holds an attached name), val (the next word is the value
#   of option vopt), opt (kopt/kval hold an attached value, if any), arg;
#   and uncertain=1 for an option this table does not know.
# A short-option bundle runs up to its first letter that takes a value: the rest of the word is that
# value, or the next word when the letter ends the bundle (-rnA 3, -rnA3).
known_long=" recursive dereference-recursive hidden no-ignore no-ignore-vcs no-ignore-dot no-ignore-parent no-ignore-global line-number ignore-case no-messages with-filename no-filename word-regexp line-regexp invert-match fixed-strings extended-regexp perl-regexp basic-regexp only-matching null null-data text binary binary-files color colour no-color smart-case case-sensitive count files-with-matches files-without-match quiet silent include exclude exclude-dir exclude-from glob iglob glob-case-insensitive no-glob-case-insensitive type type-not files heading no-heading column json stats follow max-count context after-context before-context unrestricted pcre2 multiline vimgrep sort sortr no-line-number trim label initial-tab byte-offset no-config debug trace line-buffered mmap no-mmap invert files-with-matches directories "
opt_kind() {  # tool, argument
  local s ch k rest vl sl
  shopt -u nocasematch
  kind=opt; kopt=""; kval=""; vopt=$2
  case "$2" in
    --) kind=dashdash ;;
    --regexp) kind=pat_next ;;
    --regexp=*) kind=pat ;;
    --file|--file=*)
      case "$1" in grep|rg) case "$2" in --file) kind=file_next ;; *) kind=file_att; kval=${2#--file=} ;; esac ;; esac ;;
    --*=*) kopt=${2%%=*}; kval=${2#*=} ;;
    --*)
      case "$1" in
        grep) case "$2" in
                --include|--exclude|--exclude-dir|--exclude-from|--label|--max-count|--after-context|--before-context|--binary-files|--directories|--devices|--context) kind=val ;;
              esac ;;
        rg)   case "$2" in
                --iglob|--glob|--type|--type-not|--type-add|--type-clear|--max-count|--max-columns|--max-filesize|--max-depth|--maxdepth|--threads|--encoding|--replace|--context|--after-context|--before-context|--pre|--pre-glob|--sort|--sortr|--ignore-file|--path-separator|--engine|--colors|--color|--context-separator|--field-context-separator|--field-match-separator|--regex-size-limit|--dfa-size-limit|--hostname-bin|--hyperlink-format) kind=val ;;
              esac ;;
        ag)   case "$2" in
                --ignore|--ignore-dir|--depth|--file-search-regex|--pager|--workers|--after|--before|--context|--max-count|--path-to-ignore|--width|--parallel) kind=val ;;
              esac ;;
        ack)  case "$2" in
                --max-count|--after-context|--before-context|--context|--pager|--output) kind=val ;;
              esac ;;
      esac ;;
    -?*)
      case "$1" in    # vl: letters that take a value; sl: every letter the tool knows
        grep) vl=efABCmdD;       sl=AaBbCcdDEeFfGHhIiJLlmnoPqRrsTUuVvwxyZz ;;
        rg)   vl=efABCmgtTMjErd; sl=AaBbCcdEeFfgHhIijLlMmNnoPpqrSsTtUuVvwxz. ;;
        ag)   vl=eABCGgmpW;      sl=ABCaDfFGgHhiLlmnoQqrSstUuvVWwz ;;
        *)    vl=eABCmg;         sl=ABCcfFgHhiIjklLmnNoOqrRsStTvVwxz ;;
      esac
      s=${2#-}; k=0
      while [ $k -lt ${#s} ]; do
        ch=${s:$k:1}
        case "$vl" in
          *"$ch"*)
            rest=${s:$((k+1))}
            if [ -z "$rest" ]; then
              case "$ch" in e) kind=pat_next ;; f) kind=file_next ;; *) kind=val; vopt=-$ch ;; esac
            else
              case "$ch" in e) kind=pat ;; f) kind=file_att; kval=$rest ;; *) kopt=-$ch; kval=$rest ;; esac
            fi
            break ;;
        esac
        case "$ch" in [0-9]) ;; *) case "$sl" in *"$ch"*) ;; *) uncertain=1 ;; esac ;; esac
        k=$((k+1))
      done ;;
    -) ;;
    *) kind=arg ;;
  esac
  if [ "$kind" = opt ]; then
    case "$2" in --?*) s=${2#--}; s=${s%%=*}; case "$known_long" in *" $s "*) ;; *) uncertain=1 ;; esac ;; esac
  fi
  shopt -s nocasematch
}
# Flags in a short-option bundle (case-sensitive), up to the first letter that takes a value.
bundle_scan() {  # tool, bundle
  local s=${2#-} t=$1 ch k=0
  shopt -u nocasematch
  while [ $k -lt ${#s} ]; do
    ch=${s:$k:1}
    case "$t" in
      grep) case "$ch" in
              r) rec=1 ;;
              R) rec=1; deref=1 ;;
              e|f|A|B|C|m|d|D) break ;;
            esac ;;
      rg)   case "$ch" in
              u) ucount=$((ucount+1)) ;;
              .) hid=1 ;;
              l|c|q) rquiet=1 ;;
              A|B|C|m|g|t|T|M|j|E|r|d|e|f) break ;;
            esac ;;
    esac
    k=$((k+1))
  done
  shopt -s nocasematch
}
# Flags that decide what a search reads: recursion, rg's hidden and ignore rules, rg output without contents.
optcheck() {  # option
  shopt -u nocasematch
  case "$gf" in
    grep) case "$1" in
            --recursive) rec=1 ;;
            --dereference-recursive) rec=1; deref=1 ;;
            --*) ;;
            -*) bundle_scan grep "$1" ;;
          esac ;;
    rg)   case "$1" in
            --no-ignore*) noign=1 ;;
            --hidden) hid=1 ;;
            --glob-case-insensitive) gci=1 ;;
            --no-glob-case-insensitive) gci=0 ;;
            --unrestricted) ucount=$((ucount+1)) ;;
            --quiet|--files-with-matches|--files-without-match|--count|--files) rquiet=1 ;;
            --*) ;;
            -*) bundle_scan rg "$1" ;;
          esac ;;
  esac
  shopt -s nocasematch
}
# -q -l -L -c and their long forms print no file contents; single-dash bundles only, values skipped.
grep_is_quiet() {
  local x skip=0 ch k s
  shopt -u nocasematch
  for x in ${args[@]+"${args[@]}"}; do
    if [ $skip -eq 1 ]; then skip=0; continue; fi
    case "$x" in
      --) break ;;
      --quiet|--silent|--files-with-matches|--files-without-match|--count) quiet=1 ;;
      --*) ;;
      -?*) s=${x#-}; k=0
           while [ $k -lt ${#s} ]; do
             ch=${s:$k:1}
             case "$ch" in
               q|l|L|c) quiet=1 ;;
               e|f|A|B|C|m|d|D) [ $((k+1)) -eq ${#s} ] && skip=1; break ;;
             esac
             k=$((k+1))
           done ;;
    esac
  done
  shopt -s nocasematch
}

# rg reads stdin, not the tree, when stdin is a regular file or a pipe. A process substitution (or a
# path built by a substitution) counts; /dev/null, <&- and a missing file do not.
stdin_from() {  # redirect target
  local f=$1
  case "$f" in "$sb"*|"$st"*) sin=1; return 0 ;; '') return 0 ;; /*) ;; *) f=$cwd/$f ;; esac
  [ -f "$f" ] && sin=1
  return 0
}
has_sub() { local x; for x in ${args[@]+"${args[@]}"}; do [ "$x" = "$1" ] && return 0; done; return 1; }
envask() { [ "$nodump" -eq 1 ] || ask_env=1; }

# git log prints no file contents with these options; anything else may print a patch.
# Case-sensitive: -c, -g and -s are not -C, -G and -S.
git_log_safe() {
  local r=1
  shopt -u nocasematch
  case "$1" in
    --oneline|--stat|--shortstat|--numstat|--name-only|--name-status|--format*|--pretty*|--all|--full-history|--follow|-n*|--max-count*|--since*|--until*|--after*|--before*|--author*|--committer*|--grep*|--graph|--decorate*|--date*|--abbrev*|--no-merges|--merges|--reverse|--first-parent|--simplify-by-decoration|--no-pager|--|-S*|-G*|--pickaxe-all|--diff-filter=*|-M*|-C*) r=0 ;;
    -[0-9]*) r=0 ;;
  esac
  shopt -s nocasematch
  return $r
}


finish() {
  if [ $ask_env -eq 1 ] && has_manifest; then
    decide ask "[keel secrets] This prints environment variables, which can include keys exported in your shell. Confirm it is needed."
  fi
}

# A command string inside this one (sh -c, eval, env -S) is scanned as a command of its own, with its
# placeholder bytes turned back into what they stand for. Returns 0 when it was scanned. Past two levels
# of nesting it is not scanned (returns 1): then a dotenv-like name or a store-read word in it is denied
# (fail closed), and anything else is allowed.
rescan() {  # command text
  local sc sub_out rw
  # One tr turns every placeholder back: bash 3.2's ${x//…} is far too slow on a long string.
  sc=$(printf '%s' "$1" | tr '\001\002\003\004\005\006\007\010\016\024\025\026\027\030' ';&|()<>`\n \t{},')
  if [ "${SCAN_DEPTH:-0}" -ge 2 ]; then
    case "$sc" in *find-generic-password*|*store.ps1*|*secret-tool*lookup*|*secret-tool*search*) deny_store ;; esac
    for rw in $(printf '%s' "$sc" | tr "\"';&|()<>\`" '          '); do is_dotenv "$rw" && deny_dotenv "$rw"; done
    return 1
  fi
  sub_out=$(ask_env=0; SCAN_DEPTH=$((SCAN_DEPTH+1)); scan "$sc"; finish)
  if [ -n "$sub_out" ]; then
    case "$sub_out" in
      *'"permissionDecision":"ask"'*) ask_env=1 ;;
      *) printf '%s\n' "$sub_out"; exit 0 ;;
    esac
  fi
  return 0
}

# Scan one command string. SCAN_DEPTH limits bash -c recursion.
scan() {
  local cmd=$1 segs segarr oldifs seg
# One linear awk pass over the whole command, quote-aware. A context stack tracks '..', "..",
# $( ) (a new command context even inside "..."), backticks and $(( )). Inside quotes, operators
# and newlines become inert placeholder bytes, so a quoted string stays one argument and never
# starts a new segment; so do its spaces and tabs (\024, \025), so a quoted "my app" stays one word,
# and its { } and , (\026, \027, \030), so a quoted or escaped brace list never expands.
# Outside quotes, ; & | ( ) backticks and newlines split the command into
# one segment per line (redirections like 2>&1 and &> stay whole). Quotes are removed.
# Heredoc bodies are dropped when every command that could receive them only stores or
# transforms text; otherwise they are scanned (python/node bodies are marked so env asks skip them).
segs=$(printf '%s\n' "$cmd" | awk -v q="'" '
BEGIN {
  PH[";"] = "\001"; PH["&"] = "\002"; PH["|"] = "\003"; PH["("] = "\004"
  PH[")"] = "\005"; PH["<"] = "\006"; PH[">"] = "\007"; PH["`"] = "\010"
  PH[" "] = "\024"; PH["\t"] = "\025"; PH["{"] = "\026"; PH["}"] = "\027"; PH[","] = "\030"
  SAFE = " cat tee git gh wc sort head tail grep egrep fgrep rg base64 jq yq tr cut uniq column fold nl "
  SHELLS = " sh bash zsh dash ksh fish "
  sp = 1; stk[1] = "N"; nd_end = 0; bd_start = 0; bd_end = 0
}
function ph(x) { return (x in PH) ? PH[x] : x }
function out(s) { cur = cur s }
# A segment whose stdin is a pipe starts with \021 (after \017 for a non-shell heredoc body).
function flush() { if (cur != "") { print (nd_active ? "\017" : "") (pin ? "\021" : "") cur; pin = 0 }; cur = "" }
function push(c) { sp++; stk[sp] = c; pc[sp] = 0; psub[sp] = 0 }
# A substitution keeps the outer word: a placeholder stands for it and the outer segment resumes after it.
function open_sub(t,    saved) { saved = cur "\020"; push(t); psub[sp] = 1; pcur[sp] = saved; ppin[sp] = pin; pin = 0; cur = "" }
# $(git rev-parse --show-toplevel) leaves its own placeholder (\023): it stands for the git top level.
function close_sub(   top) {
  top = (cur ~ /^[ \t]*git[ \t]+rev-parse[ \t]+--show-toplevel([ \t]+2>[ \t]*\/dev\/null)?[ \t]*$/)
  flush()
  if (psub[sp]) { cur = pcur[sp]; pin = ppin[sp]; if (top) cur = substr(cur, 1, length(cur) - 1) "\023" }
  psub[sp] = 0; sp--
}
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
    if (ln == bd_start) {          # scan a body with a fresh tokenizer; the saved stack returns at the terminator
      sv_sp = sp; sv_pin = pin
      for (z = 1; z <= sp; z++) { sv_stk[z] = stk[z]; sv_pc[z] = pc[z]; sv_psub[z] = psub[z]; sv_pcur[z] = pcur[z]; sv_ppin[z] = ppin[z] }
      sp = 1; stk[1] = "N"; cur = ""; pin = 0
    }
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
          if (ch[i + 2] == "(") { push("A"); i += 3 } else { open_sub("N"); i += 2 }
          continue
        }
        if (x == "`") { open_sub("B"); i++; continue }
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
      if (x == "`") { if (c == "B") close_sub(); else open_sub("B"); i++; continue }
      if (x == "$" && nx == "(") {
        if (ch[i + 2] == "(") { push("A"); i += 3 } else { open_sub("N"); i += 2 }
        continue
      }
      if (x == "(") { flush(); push("N"); i++; continue }
      if (x == ")") { if (sp > 1 && c == "N") close_sub(); else flush(); i++; continue }
      if (x == ";") { flush(); pin = 0; i++; continue }
      if (x == "|") {               # | and |& pipe into the next command; || does not
        flush()
        if (nx == "|") { pin = 0; i += 2 } else { pin = 1; i += (nx == "&") ? 2 : 1 }
        continue
      }
      if (x == "&") {
        if (nx == ">") { out("&"); i++ } else { flush(); pin = 0; i++ }
        continue
      }
      if (x == ">") {
        if (nx == "&" && ch[i + 2] ~ /[0-9-]/) { out(">&"); i += 2; continue }
        if (nx == "|") { out(">|"); i += 2; continue }
        out(">"); i++; continue
      }
      if (x == "<") {
        if (nx == "(") { open_sub("N"); i += 2; continue }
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
        } else {
          if (!any_shell(hd_pre, hd_rest)) nd_end = t
          if (ln > bd_end) { bd_start = ln + 1; bd_end = t }
        }
      }
    }
    if (ln == bd_end) {
      cur = ""; sp = sv_sp; pin = sv_pin
      for (z = 1; z <= sp; z++) { stk[z] = sv_stk[z]; pc[z] = sv_pc[z]; psub[z] = sv_psub[z]; pcur[z] = sv_pcur[z]; ppin[z] = sv_ppin[z] }
    }
  }
  flush()
}')

# keel's keychain items, checked over the whole command so a split by $( ) cannot hide a flag.
hx='[0-9a-f]'
case "$segs" in
  *find-generic-password*|*dump-keychain*|*secret-tool*|*store.ps1*)
    sw=$(printf '%s' "$segs" | tr "$phs" ' \t{},')   # quoted spaces split words here, as they always did
    allw=($sw)
    fgp=0 dump=0 keel=0 wg=0 dflag=0 st=0 look=0 ps1=0 psh=0
    for a in ${allw[@]+"${allw[@]}"}; do
      a=${a#"$mk"}; a=${a#"$pm"}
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

oldifs=$IFS; IFS=$nl; segarr=($segs); IFS=$oldifs

for seg in ${segarr[@]+"${segarr[@]}"}; do
  nodump=0; pin=0
  case "$seg" in "$mk"*) nodump=1; seg=${seg#"$mk"} ;; esac
  case "$seg" in "$pm"*) pin=1; seg=${seg#"$pm"} ;; esac
  words=($seg)
  [ ${#words[@]} -eq 0 ] && continue

  # Drop redirections: an input from a dotenv file is a read; output targets are writes.
  # sin=1 when stdin is a heredoc, a here-string or a `<` from a regular file or a pipe.
  ws=(); redir=""; sin=0; j=0; n=${#words[@]}
  while [ $j -lt $n ]; do
    w=${words[$j]}
    case "$w" in
      '<') unph "${words[$((j+1))]-}"; t=$REPLY; j=$((j+2)); stdin_from "$t"; is_dotenv "$t" && redir=$t; continue ;;
      '<<'*) sin=1; ws+=("$w") ;;
      '<'\(*) ws+=("$w") ;;
      '<'*) unph "${w#<}"; t=$REPLY; stdin_from "$t"; is_dotenv "$t" && redir=$t ;;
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
  i=0; n=${#ws[@]}; is_env=0; envs=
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
      # env -S STRING (--split-string, or any prefix of it; S anywhere in a cluster such as -iS) holds the
      # command, its first arguments and maybe more env options: it is scanned as `env STRING …`.
      # -u, -C and -P take an operand, so the word after them is not the command.
      shopt -u nocasematch
      esk=1
      case "$w" in
        --*=*) eo=${w%%=*}; eo=${eo#--}
               case "split-string" in "$eo"*) envs="${w#*=} ${ws[*]:$((i+1))}" ;; esac ;;
        --?*) eo=${w#--}
              case "split-string" in "$eo"*) envs=" ${ws[*]:$((i+1))}" ;; esac
              case "unset" in "$eo"*) esk=2 ;; esac
              case "chdir" in "$eo"*) esk=2 ;; esac ;;
        -?*) ecl=${w#-}; ek=0
             while [ $ek -lt ${#ecl} ]; do
               ech=${ecl:$ek:1}; erest=${ecl:$((ek+1))}
               case "$ech" in
                 S) envs="$erest ${ws[*]:$((i+1))}"; break ;;
                 u|C|P) [ -z "$erest" ] && esk=2; break ;;
               esac
               ek=$((ek+1))
             done ;;
      esac
      shopt -s nocasematch
      [ -n "$envs" ] && break
      case "$w" in -*) i=$((i+esk)); continue ;; esac
    fi
    case "$wrappers" in
      *" $b "*) [ "$b" = xargs ] && pin=0       # xargs turns the pipe into arguments
                wrap_opts "$b"
                continue ;;
    esac
    break
  done

  if [ -n "$envs" ] && rescan "env $envs"; then continue; fi
  if [ $i -ge $n ]; then
    # Nothing after env (and its assignments) means it prints the environment.
    [ $is_env -eq 1 ] && envask
    continue
  fi
  c=${ws[$i]##*/}
  args=("${ws[@]:$((i+1))}")
  nargs=${#args[@]}
  # Readers and git look at their arguments as paths: give them back their quoted spaces, tabs, braces
  # and commas, and keep each such word as the tokenizer left it (aq), for check_word's brace lists.
  aq=()
  case "$seg" in *["$phs"]*)
    case "$readers git " in *" $c "*)
      k=0
      while [ $k -lt $nargs ]; do
        case "${args[$k]}" in *["$phs"]*) aq[$k]=${args[$k]}; unph "${args[$k]}"; args[$k]=$REPLY ;; esac
        k=$((k+1))
      done ;;
    esac ;;
  esac

  # sh -c "script": scan the script as a command
  case "$c" in
    sh|bash|zsh|dash|ksh)
      k=0
      while [ $k -lt $nargs ]; do
        case "${args[$k]}" in --*) ;; -*c*) break ;; esac
        k=$((k+1))
      done
      [ $k -lt $nargs ] && rescan "${args[*]:$((k+1))}" ;;
    eval) [ $nargs -gt 0 ] && rescan "${args[*]}" ;;
  esac

  # dotenv files read by a reader command
  case "$readers" in
    *" $c "*)
      gf=none; case "$c" in grep|egrep|fgrep) gf=grep ;; rg) gf=rg ;; ag) gf=ag ;; ack) gf=ack ;; esac
      quiet=0; [ "$gf" = grep ] && grep_is_quiet
      if [ $quiet -eq 0 ]; then
        pat_given=0; nextis=""; valopt=""; globs=(); excl=(); excld=(); incl=(); pat_arg=""; uncertain=0; rec=0; deref=0; paths=()
        ucount=0; hid=0; noign=0; gci=0; rquiet=0; ddash=0; rglobs=(); tnames=(); tnots=(); tadd=()
        ai=0
        while [ $ai -lt $nargs ]; do
          a=${args[$ai]}; aqa=${aq[$ai]:-}; ai=$((ai+1))
          case "$nextis" in
            pat) nextis=""; pat_arg=$a; continue ;;
            file) nextis=""; exists_dotenv "$a"; check_word "$a" "$aqa"; continue ;;
            val) nextis=""
                 case "$valopt" in -g|--glob|--iglob|--include|--exclude|--exclude-dir) ;; *) exists_dotenv "$a" ;; esac
                 vcheck "$valopt" "$a"; continue ;;
          esac
          if [ "$gf" != none ]; then
            kind=arg; [ $ddash -eq 0 ] && opt_kind "$gf" "$a"
            case "$kind" in arg|dashdash) ;; *) optcheck "$a" ;; esac
            case "$kind" in
              dashdash) ddash=1; continue ;;
              pat_next) pat_given=1; nextis=pat; continue ;;
              pat) pat_given=1; continue ;;
              file_next) pat_given=1; nextis=file; continue ;;
              file_att) pat_given=1; check_word "$kval" "$aqa"; continue ;;
              val) nextis=val; valopt=$vopt; continue ;;
              opt) [ -n "$kopt" ] && vcheck "$kopt" "$kval"; continue ;;
              arg) if [ $pat_given -eq 0 ]; then pat_given=1; pat_arg=$a; continue; fi
                   paths+=("$a") ;;
            esac
          else
            case "$a" in -*=*) a=${a#*=} ;; -*) continue ;; esac
          fi
          [ -n "$a" ] && check_word "$a" "$aqa"
        done
        [ -n "$pat_arg" ] && [ $uncertain -eq 1 ] && exists_dotenv "$pat_arg"
        for a in ${globs[@]+"${globs[@]}"}; do expand_glob "$a"; done
        # The tree search: grep only with -r; rg always, unless its output has no contents or it
        # has no path and reads a pipe or redirect. rg's types are applied per file.
        if [ $pat_given -eq 1 ]; then
          case "$gf" in
            grep) [ $rec -ne 0 ] && search_dotenv grep $deref ${paths[@]+"${paths[@]}"} ;;
            rg) if [ $rquiet -eq 0 ] &&
                   { [ ${#paths[@]} -gt 0 ] || { [ $pin -eq 0 ] && [ $sin -eq 0 ]; }; }; then
                  search_dotenv rg $deref ${paths[@]+"${paths[@]}"}
                fi ;;
          esac
        fi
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
        has=0; unsafe=0; hp=""; lskip=0
        for a in ${rest[@]+"${rest[@]}"}; do
          if [ $lskip -eq 1 ]; then lskip=0; continue; fi
          case "$a" in
            -*) if [ "$a" = -S ] || [ "$a" = -G ]; then lskip=1; continue; fi    # exact: -s and -g take no value
                git_log_safe "$a" || unsafe=1
                case "$a" in *:*) is_dotenv "${a##*:}" && { has=1; hp=${a##*:}; } ;; esac ;;
            *) is_dotenv "${a##*:}" && { has=1; hp=${a##*:}; } ;;
          esac
        done
        [ $has -eq 1 ] && [ $unsafe -eq 1 ] && deny_dotenv "$hp" ;;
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

}

# The Grep tool runs rg. With output_mode "content" it prints the lines it finds, so it gets the same
# recursive check as rg in Bash: its path, glob and type, with hidden files searched (keel can't see
# whether the tool passes --hidden). files_with_matches (the default) and count print no contents.
if [ "$tool" = Grep ]; then
  gf=rg; hid=1; ucount=0; noign=0; gci=0; incl=(); excl=(); excld=(); rglobs=(); tnames=(); tnots=(); tadd=()
  for x in ${GG[@]+"${GG[@]}"}; do vcheck --glob "$x"; done
  [ -n "$g_type" ] && tnames+=("$g_type")
  search_dotenv rg 0 ${g_path:+"$g_path"}
  exit 0
fi

ask_env=0; SCAN_DEPTH=0
scan "$cmd"
finish
exit 0
