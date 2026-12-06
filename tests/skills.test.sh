#!/usr/bin/env bash
# Checks the skills and docs: every keelctl command written in code (an inline code span or a fenced block)
# uses /usr/local/bin/keelctl. A keelctl found through PATH can lie about enrollment, so the instructions
# must never teach a bare one. Prose may name the tool.
# Usage: tests/skills.test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/keel-skills.XXXXXX") && [ -d "$TMP" ] || { echo "cannot create a temp dir; set TMPDIR to a writable path" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

check() { # name, expected substring ("" = no output), actual
  if { [ -z "$2" ] && [ -z "$3" ]; } || { [ -n "$2" ] && printf '%s' "$3" | grep -q -- "$2"; }; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "${2:-<no output>}" "${3:-<no output>}"
  fi
}

# offenders <dir>...: one "file:line: text" per line of code that runs a bare keelctl
offenders() {
  local f
  find "$@" -type f -name '*.md' | sort | while IFS= read -r f; do
    awk '
      { sub(/\r$/, "") }
      /^[ \t]*(```|~~~)/ { fence = !fence; next }
      {
        if (fence) code = $0
        else {
          n = split($0, part, "`"); code = ""
          if (n % 2 == 1) for (i = 2; i <= n; i += 2) code = code " " part[i]
        }
        gsub("/usr/local/bin/keelctl", "", code)
        if (code ~ /(^|[^A-Za-z0-9_-])keelctl([^A-Za-z0-9_-]|$)/) printf "%s:%d: %s\n", FILENAME, FNR, $0
      }' "$f"
  done
}

check "the real skills and docs are clean" '' "$(offenders "$ROOT/skills" "$ROOT/docs")"

# a temp copy with offenders: each shape is reported, the allowed shapes are not
cp -R "$ROOT/skills" "$TMP/skills"
sk="$TMP/skills/keel/SKILL.md"
printf '\nRun `keelctl status` first.\n' >> "$sk"
check "a bare keelctl in an inline span is reported" "$sk:" "$(offenders "$TMP/skills")"
check "the report names the line"            'keelctl status' "$(offenders "$TMP/skills")"
cp "$ROOT/skills/keel/SKILL.md" "$sk"
printf '\n```bash\ncd repo && keelctl submit x.yaml\n```\n' >> "$sk"
check "a bare keelctl in a code block is reported" 'keelctl submit' "$(offenders "$TMP/skills")"
cp "$ROOT/skills/keel/SKILL.md" "$sk"
printf '\nRun `sudo keelctl enroll` at your terminal.\n' >> "$sk"
check "a bare keelctl after sudo is reported" 'sudo keelctl enroll' "$(offenders "$TMP/skills")"
cp "$ROOT/skills/keel/SKILL.md" "$sk"
printf '\nRun `/usr/local/bin/keelctl status` first, then:\n\n```bash\n/usr/local/bin/keelctl submit x.yaml\n```\n\nThe keelctl status line is prose, and so is a `keeld` mention.\n' >> "$sk"
check "absolute paths and prose are allowed" '' "$(offenders "$TMP/skills")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
