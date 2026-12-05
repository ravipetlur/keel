# Shared by careful.sh and track.sh (sourced, never run): reads a shell command line as commands.
#   walk_segments <command> <callback>
# calls <callback> once per command segment, with the segment's words in WA (quoted text is one word, its
# spaces held as the placeholder byte $'\003'), the command word's index in WI, the command word in W0 and
# the words after it in WR. A callback that returns non-zero stops the walk. A segment that starts a shell
# (bash -c '...', eval, ssh, or a heredoc fed to one) is read again for the commands it carries, and not
# passed to the callback. When that nesting reaches 8 levels of work, WALK_DEEP is set to 1 and the walk ends.
# A shell whose script source is not known (stdin, a here-string, a process substitution) sets SHELL_OPAQUE=1.

# SPLIT_AWK leaves heredoc bodies out of the segments, strips quotes (a quoted string stays one word, its
# spaces and newlines turned into \003), and ends a segment at ; & | ( ) ` or an unquoted newline. A heredoc's
# body follows the segment that opened it, after \004. Segments come out each ended by \036.
SPLIT_AWK='
BEGIN { RS = "\001"; ORS = ""; SEP = sprintf("%c", 30); PH = sprintf("%c", 3); HD = sprintf("%c", 4) }
function qadd(c) { seg = seg ((c == " " || c == "\t") ? PH : c) }
function flush() {
  if (seg ~ /[^ \t\n]/ || curhd) { ns++; S[ns] = seg }
  seg = ""; curhd = 0
}
{
  n = split($0, L, "\n"); q = ""; seg = ""; np = 0; ns = 0; curhd = 0
  for (ln = 1; ln <= n; ln++) {
    line = L[ln]
    if (np > 0) {
      t = line; if (hdash[1]) sub(/^\t+/, "", t)
      if (t == hdel[1]) { for (k = 1; k < np; k++) { hdel[k] = hdel[k+1]; hdash[k] = hdash[k+1]; hown[k] = hown[k+1] }; np-- }
      else HB[hown[1]] = HB[hown[1]] line "\n"
      continue
    }
    len = length(line); cont = 0
    for (i = 1; i <= len; i++) {
      ch = substr(line, i, 1)
      if (q == "\047") { if (ch == q) q = ""; else qadd(ch); continue }
      if (q == "\"") {
        if (ch == "\\" && i < len) { i++; qadd(substr(line, i, 1)) }
        else if (ch == q) q = ""
        else qadd(ch)
        continue
      }
      if (ch == "\\") { if (i == len) cont = 1; else { i++; seg = seg substr(line, i, 1) }; continue }
      if (ch == "\047" || ch == "\"") { q = ch; continue }
      if (ch == "#" && (seg == "" || substr(seg, length(seg), 1) ~ /[ \t]/)) break
      if (ch == "<" && substr(line, i, 2) == "<<" && substr(line, i, 3) != "<<<" && substr(line, i - 1, 1) != "<") {
        j = i + 2; d = 0
        if (substr(line, j, 1) == "-") { d = 1; j++ }
        while (substr(line, j, 1) ~ /[ \t]/) j++
        w = ""
        while (j <= len && substr(line, j, 1) !~ /[ \t;&|()<>]/) {
          c2 = substr(line, j, 1); if (c2 != "\047" && c2 != "\"" && c2 != "\\") w = w c2; j++
        }
        np++; hdel[np] = w; hdash[np] = d; hown[np] = ns + 1; curhd = 1
        HB[ns + 1] = HB[ns + 1] HD
        seg = seg " "; i = j - 1; continue
      }
      if (ch == "&" && substr(line, i - 1, 1) ~ /[<>]/) { seg = seg ch; continue }   # 2>&1, >&2, <&3; &>f ends the segment
      if (ch ~ /[;&|()`]/) { flush(); continue }
      seg = seg ch
    }
    if (q != "") seg = seg PH; else if (!cont) flush()
  }
  flush()
  for (s = 1; s <= ns; s++) print S[s] HB[s] SEP
}'

# wrapper_name <word> sets WN to sudo, env, time, exec, nohup, nice, builtin or command when the word's
# basename is that (/usr/bin/env too), in any letter case, else to "".
wrapper_name() {
  local t=${1##*/}
  WN=""
  shopt -s nocasematch
  case $t in
    sudo) WN=sudo ;; env) WN=env ;; time) WN=time ;; exec) WN=exec ;; nohup) WN=nohup ;; nice) WN=nice ;;
    builtin) WN=builtin ;; command) WN=command ;;
  esac
  shopt -u nocasematch
}

# cmd_words <segment>: sets WA (the words), WI (the index of the command word, past environment assignments
# and wrappers such as sudo and env), W0 (the command word) and WR (its arguments, each led by a space).
# A wrapper's short options are walked letter by letter: the first letter that takes a value (sudo: u g C D h p
# r t U T; env: u C S; others: u g) ends the walk, and its value is the rest of the bundle, else the next word.
# WCD is 1 when a wrapper changes directory (-C, -D, --chdir or an abbreviation of it); WS is the string given
# to env -S. Returns 1 for `command -v`, a lookup.
cmd_words() {
  local i=0 n w wrap=0 wn="" vals letters p ch val
  set -f; WA=($1); set +f; n=${#WA[@]}; WCD=0; WS=""
  while [ "$i" -lt "$n" ]; do
    w=${WA[i]}; wrapper_name "$w"
    case ${WN:-$w} in
      [A-Za-z_]*=*|'!'|'{'|if|then|else|elif|do|while|until) ;;
      sudo|env|time|exec|nohup|nice|builtin) wrap=1; wn=$WN ;;
      command) wrap=1; wn=$WN; case ${WA[i+1]:-} in -v|-V) return 1 ;; esac ;;
      --split-string=*) [ "$wrap" = 1 ] || break; WS=${w#*=} ;;
      --split-string) [ "$wrap" = 1 ] || break; WS=${WA[i+1]:-}; i=$((i+1)) ;;
      --ch*=*) [ "$wrap" = 1 ] || break; WCD=1 ;;
      --ch*) [ "$wrap" = 1 ] || break; WCD=1; i=$((i+1)) ;;
      --*) [ "$wrap" = 1 ] || break ;;
      -?*)
        [ "$wrap" = 1 ] || break
        case $wn in sudo) vals=ugCDhprtUT ;; env) vals=uCS ;; *) vals=ug ;; esac
        letters=${w#-}; p=0
        while [ "$p" -lt "${#letters}" ]; do
          ch=${letters:p:1}
          case $vals in *"$ch"*)
            [ "$ch" = C ] || [ "$ch" = D ] && WCD=1
            if [ $((p+1)) -lt "${#letters}" ]; then val=${letters:p+1}; else val=${WA[i+1]:-}; i=$((i+1)); fi
            [ "$ch" = S ] && WS=$val
            break ;;
          esac
          p=$((p+1))
        done ;;
      *) break ;;
    esac
    i=$((i+1))
  done
  WI=$i; W0=${WA[i]:-}; WR=""
  for ((i=i+1; i<n; i++)); do WR+=" ${WA[i]}"; done
  return 0
}

# shell_name <word> sets SH_NAME to bash, sh, zsh, dash, ksh, eval or ssh when the word's basename is that,
# in any letter case, else to "". Only this function turns case matching off: callers match flags exactly.
shell_name() {
  local t=${1##*/}
  SH_NAME=""
  shopt -s nocasematch
  case $t in
    bash) SH_NAME=bash ;; sh) SH_NAME=sh ;; zsh) SH_NAME=zsh ;; dash) SH_NAME=dash ;; ksh) SH_NAME=ksh ;;
    eval) SH_NAME=eval ;; ssh) SH_NAME=ssh ;;
  esac
  shopt -u nocasematch
}

# shell_script (for the shell in SH_NAME) sets SH_SCRIPT to the commands a shell segment is given on its command line and SH_KNOWN to 1
# when its script source is known: a -c string (after option arguments: -o X, +o X, -O X, +O X), a script
# file, a heredoc, ssh's remote command or eval's words. Stdin, a here-string, a process substitution and
# anything unparsed are not known.
shell_script() {   # shell_script <index of the first word after the shell>
  local j=$1 n=${#WA[@]} t re='^[0-9]*[<>&]+$'
  SH_SCRIPT=""; SH_KNOWN=0; SH_C=0
  case $SH_NAME in
    eval) while [ "$j" -lt "$n" ]; do SH_SCRIPT+=" ${WA[j]}"; j=$((j+1)); done; SH_KNOWN=1 ;;
    ssh)
      while [ "$j" -lt "$n" ]; do
        case ${WA[j]} in
          -[bcDEeFIiJLlmOopQRSWw]) j=$((j+2)) ;;
          -?*|+?*) j=$((j+1)) ;;
          *) break ;;
        esac
      done
      for ((j=j+1; j<n; j++)); do SH_SCRIPT+=" ${WA[j]}"; done   # past the host
      [[ $SH_SCRIPT == *[![:space:]]* ]] && SH_KNOWN=1 ;;
    *)
      while [ "$j" -lt "$n" ]; do
        t=${WA[j]}
        case $t in
          -o|+o|-O|+O) j=$((j+2)) ;;
          --*) j=$((j+1)) ;;
          -*c*) SH_SCRIPT=${WA[j+1]:-}; SH_KNOWN=1; SH_C=1; break ;;
          -*|+*) j=$((j+1)) ;;
          '<'*|'>'*|[0-9]'>'*|'&'*) if [[ $t =~ $re ]]; then j=$((j+2)); else j=$((j+1)); fi ;;
          *) SH_KNOWN=1; break ;;   # a script file on disk: not scanned
        esac
      done ;;
  esac
}

WALK_DEEP=0; SHELL_OPAQUE=0
walk_segments() {
  local -a todo=("$1"); local qi=0 seg head body hd=$'\004' ph=$'\003' k j t str found
  WALK_DEEP=0; SHELL_OPAQUE=0
  while [ "$qi" -lt "${#todo[@]}" ]; do
    if [ "$qi" -ge 8 ]; then WALK_DEEP=1; return 0; fi
    while IFS= read -r -d $'\x1e' seg; do
      head=${seg%%"$hd"*}
      cmd_words "$head" || continue
      shell_name "$W0"
      if [ -n "$SH_NAME" ]; then
        shell_script $((WI+1))
        SH_SCRIPT=${SH_SCRIPT//"$ph"/ }
        [[ $SH_SCRIPT == *[![:space:]]* ]] && todo+=("$SH_SCRIPT")
        if [ "$seg" != "$head" ]; then
          body=${seg#*"$hd"}; body=${body//"$hd"/$'\n'}
          [[ $body == *[![:space:]]* ]] && todo+=("$body")
          SH_KNOWN=1
        fi
        [ "$SH_KNOWN" = 1 ] || SHELL_OPAQUE=1
        continue
      fi
      case $W0 in source|.) SHELL_OPAQUE=1 ;; esac
      # env -S 'cmd args' runs the string as a command line.
      str=${WS//"$ph"/ }
      [[ $str == *[![:space:]]* ]] && todo+=("$str")
      # A shell behind a wrapper (timeout 10 bash -c '...', timeout 10 ssh host '...'): its -c string or remote
      # command is read; any other script source is opaque.
      for ((k=0; k<${#WA[@]}; k++)); do
        shell_name "${WA[k]}"
        case $SH_NAME in ''|eval) continue ;; esac
        shell_script $((k+1))
        if [ "$SH_NAME" = ssh ] && [ "$SH_KNOWN" = 1 ] || [ "$SH_C" = 1 ]; then
          SH_SCRIPT=${SH_SCRIPT//"$ph"/ }
          [[ $SH_SCRIPT == *[![:space:]]* ]] && todo+=("$SH_SCRIPT")
        else SHELL_OPAQUE=1
        fi
        break
      done
      # Backstop: env -S / --split-string anywhere after a word whose basename is env (behind a wrapper cmd_words
      # does not know, or past an unmodelled option). The string is read as a command line, once; if it cannot
      # be found the line is opaque.
      for ((k=0; k<${#WA[@]}; k++)); do
        wrapper_name "${WA[k]}"
        [ "$WN" = env ] || continue
        for ((j=k+1; j<${#WA[@]}; j++)); do
          t=${WA[j]}; str=""; found=0
          case $t in
            --split-string=*) found=1; str=${t#*=} ;;
            --split-string) found=1; str=${WA[j+1]:-}; [ "$((j+1))" -lt "${#WA[@]}" ] || str="" ; [ -n "$str" ] || SHELL_OPAQUE=1 ;;
            --*) ;;
            -*S*) found=1; str=${t#*S}; [ -n "$str" ] || str=${WA[j+1]:-}; [ -n "$str" ] || SHELL_OPAQUE=1 ;;
          esac
          [ "$found" = 1 ] || continue
          [ -z "$str" ] || [ "$str" = "$WS" ] || { str=${str//"$ph"/ }; [[ $str == *[![:space:]]* ]] && todo+=("$str"); }
          break
        done
      done
      "$2" || return 0
    done < <(printf '%s' "${todo[qi]}" | awk "$SPLIT_AWK")
    qi=$((qi+1))
  done
}
