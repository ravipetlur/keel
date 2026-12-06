#!/usr/bin/env bash
# PreToolUse hook. Denies a write to a keel tracker or a keel decision log (.work/<slug>/decisions.tsv)
# that holds a UTC time more than 2 minutes after this machine's clock: a time typed from memory runs
# ahead. Times read are YYYY-MM-DDTHH:MM[:SS[.fff]]Z. A mistake catcher, not a boundary: without jq, with
# a payload it cannot parse or KEEL_CLOCK_GUARD=off it lets the call through. See docs/hooks.md.
set -uo pipefail
[ "${KEEL_CLOCK_GUARD:-on}" = "off" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

input=$(cat)
# Most calls cannot be a target; skip the parsing for them.
case $input in *ArtifactData*|*db_write*|*decisions.tsv*) ;; *) exit 0 ;; esac

fields=$(printf '%s' "$input" | jq -r '[.tool_name, .cwd, .tool_input.url, .tool_input.slug, .tool_input.file_path]
  | map(if . == null then "" else tostring end) | join("\u001f")' 2>/dev/null) || exit 0
IFS=$'\x1f' read -r tool cwd url slug fpath <<< "$fields"
now=$(date -u +%s)

# A time is a whole string in the form above; a fraction is dropped and a missing :SS read as :00 before
# jq's fromdateiso8601, and a match that still does not parse (month 13, hour 25) is null.
DEFS='def epoch: if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?Z$")
  then (sub("\\.[0-9]+Z$"; "Z") | sub("T(?<a>[0-9]{2}:[0-9]{2})Z$"; "T\(.a):00Z") | try fromdateiso8601 catch null) else null end;'

deny() { # time, where, seconds ahead
  local d=$(( $3 )) ahead
  if [ "$d" -ge 86400 ]; then ahead="$((d / 86400)) days"
  elif [ "$d" -ge 3600 ]; then ahead="$((d / 3600)) hours"
  else ahead="$(((d + 30) / 60)) minutes"; fi
  jq -cn --arg t "$1" --arg w "$2" --arg a "$ahead" --argjson n "$now" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:
      ("[keel clock] \($t) in \($w) is about \($a) ahead of the clock (now \($n | todate)). Run `date -u +%FT%TZ` in a call of its own and write that time. A time meant to be in the future goes in a planned*, expected*, *Until or *Eta field on the tracker, or in words in the decision log.")}}'
  exit 0
}

text_check() { # text, where: deny when it holds a literal time over 2 minutes ahead
  local r
  r=$(printf '%s' "$1" | jq -Rsr --argjson now "$now" "$DEFS"'
    first(match("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?Z"; "g").string
      | . as $s | (epoch) as $e | select($e != null and $e > $now + 120) | "\($s)\u001f\($e - $now)") // empty' 2>/dev/null) || return 0
  [ -n "$r" ] && deny "${r%%$'\x1f'*}" "$2" "${r##*$'\x1f'}"
  return 0
}

item_check() { # one {l, v} JSON line: deny on the first string in v that is a time over 2 minutes ahead
  local r
  r=$(printf '%s' "$1" | jq -r --argjson now "$now" "$DEFS"'
    .l as $l | .v as $v
    | first($v | paths(type == "string") as $p
        | select(($p | map(strings) | any(test("^(planned|expected)|(Until|Eta)$"))) | not)
        | ($v | getpath($p)) as $s | ($s | epoch) as $e
        | select($e != null and $e > $now + 120)
        | "\($s)\u001f\($l)\($p | map(if type == "number" then "[\(.)]" else ".\(.)" end) | join(""))\u001f\($e - $now)") // empty' 2>/dev/null) || return 0
  [ -n "$r" ] || return 0
  local t=${r%%$'\x1f'*} rest=${r#*$'\x1f'}
  deny "$t" "${rest%%$'\x1f'*}" "${rest##*$'\x1f'}"
}

# Tracker ids: the `tracker:` line of every task.md in the repo, read as track.sh reads it. Links are skipped.
tracker_ids() {
  local root t task id u
  [ -n "$cwd" ] || cwd=$PWD
  root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || root=$cwd
  [ -L "$root/.work" ] && return 0
  for task in "$root"/.work/*/task.md; do
    [ -L "${task%/task.md}" ] || [ -L "$task" ] || [ ! -f "$task" ] && continue
    t=$(sed -n 's/^tracker:[[:space:]]*//p' "$task" | head -n1 | tr -d "[:space:]\"'")
    case $t in http*) u=${t%%\?*}; u=${u%/}; printf ' %s' "${u##*/}" ;; esac
  done
}
slug_id() { local u=${1%%\?*}; u=${u%/}; printf '%s' "${u##*/}"; }

case $tool in
  ArtifactData|mcp__*__db_write)
    ids=$(tracker_ids)
    [ -n "$ids" ] || exit 0
    if [ "$tool" = ArtifactData ]; then
      [ -n "$url" ] || exit 0
      case "$ids " in *" $(slug_id "$url") "*) ;; *) exit 0 ;; esac
    else
      [ -n "$slug" ] || exit 0
      case $slug in
        http*) case "$ids " in *" $(slug_id "$slug") "*) ;; *) exit 0 ;; esac ;;
        *) # the database slug is a UUID, not the URL's id: a write is a tracker write when every path is a keel collection
           ok=$(printf '%s' "$input" | jq -r '[.tool_input.ops[]?.path // ""] | all(test("^(project|status|milestones|tasks|assignments|asks)/"))' 2>/dev/null)
           [ "$ok" = true ] || exit 0 ;;
      esac
    fi
    items=$(printf '%s' "$input" | jq -c '.tool_input as $t
      | if (.tool_name | test("^mcp__.*__db_write$")) then
          ($t.ops // [] | to_entries[] | select(.value.data != null) | {k:"D", l:"ops[\(.key)].data", v:.value.data})
        else
          (if $t.data != null then {k:"D", l:"data", v:$t.data} else empty end),
          (if ($t.file_path // "") != "" then {k:"F", l:"file_path", v:$t.file_path} else empty end),
          ($t.writes // [] | to_entries[] | .key as $i | .value
            | (if .data != null then {k:"D", l:"writes[\($i)].data", v:.data} else empty end),
              (if (.file_path // "") != "" then {k:"F", l:"writes[\($i)].file_path", v:.file_path} else empty end))
        end' 2>/dev/null) || exit 0
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      if [ "$(printf '%s' "$line" | jq -r .k)" = F ]; then
        f=$(printf '%s' "$line" | jq -r .v); lbl=$(printf '%s' "$line" | jq -r .l)
        case $f in /*) ;; *) f="$cwd/$f" ;; esac
        [ -f "$f" ] && [ ! -L "$f" ] && [ "$(wc -c < "$f")" -le 1048576 ] || continue
        line=$(jq -c --arg l "$lbl" '{l:$l, v:.}' "$f" 2>/dev/null) || continue
      fi
      item_check "$line"
    done <<< "$items"
    ;;
  Bash)
    cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // ""' 2>/dev/null) || exit 0
    case $cmd in *decisions.tsv*) text_check "$cmd" "a command that writes the decision log" ;; esac
    ;;
  Write|Edit|MultiEdit)
    re='(^|/)\.work/[^/]+/decisions\.tsv$'
    [[ $fpath =~ $re ]] || exit 0
    text=$(printf '%s' "$input" | jq -r '.tool_input | [.content, .new_string, (.edits[]?.new_string)] | map(select(. != null)) | join("\n")' 2>/dev/null) || exit 0
    text_check "$text" "the decision log"
    ;;
esac
exit 0
