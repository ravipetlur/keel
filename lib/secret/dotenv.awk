# Parse a dotenv file into a record stream; fields split by byte 037, records end with byte 036:
#   NAME 037 VALUE      a secret (first-seen order, last duplicate wins), emitted at the end
#   (empty) 037 Wtext   a warning; text names a line number only, never a key or a value
#   (empty) 037 E<n>    terminator: the parse finished; n entries were skipped
# Nothing is written to stderr, so the caller decides when warnings are shown.
# Run with LC_ALL=C. Must work in BSD awk, mawk and gawk.

function emit(name, val) { printf "%s%s%s%s", name, US_CH, val, RS_CH }

function warn(n, msg) { emit("", "Wline " n ": " msg); SKIPPED++ }

function ltrim(s) { sub(/^[ \t]+/, "", s); return s }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }

# Decode the text after an opening quote q. Sets DEC; returns the index of the closing quote or 0.
function unquote(q, s,   i, c, d, len, out) {
  len = length(s)
  if (q == "'") {
    i = index(s, "'")
    if (i) DEC = substr(s, 1, i - 1)
    return i
  }
  out = ""
  for (i = 1; i <= len; i++) {
    c = substr(s, i, 1)
    if (c == "\\" && i < len) {
      d = substr(s, i + 1, 1)
      if (d == "n") out = out "\n"
      else if (d == "\"" || d == "\\" || d == "$") out = out d
      else out = out c d
      i++
    } else if (c == "\"") { DEC = out; return i }
    else out = out c
  }
  return 0
}

function store(n, key, val) {
  while (substr(val, length(val), 1) == "\n") val = substr(val, 1, length(val) - 1)
  if (val == "") { warn(n, "empty value, skipped"); return }
  if (index(val, RS_CH) || index(val, US_CH)) { warn(n, "value contains a control character that keel-secret cannot import, skipped"); return }
  if (!(key in VAL)) ORDER[++COUNT] = key
  VAL[key] = val
}

# A quoted value just closed at index at of s: only whitespace or a # comment may follow.
function finish(at, s) {
  if (substr(s, at + 1) !~ /^[ \t]*(#.*)?$/) {
    if (!skip) warn(startn, "unexpected text after the closing quote, skipped")
  } else if (!skip) store(startn, key, DEC)
  inq = 0; skip = 0
}

BEGIN { RS_CH = sprintf("%c", 30); US_CH = sprintf("%c", 31); inq = 0; skip = 0 }

{
  line = $0
  sub(/\r$/, "", line)
  if (inq) {
    raw = raw "\n" line
    at = unquote(q, raw)
    if (at) finish(at, raw)
    next
  }
  line = ltrim(line)
  if (line == "" || substr(line, 1, 1) == "#") next
  if (line ~ /^export[ \t]/) { sub(/^export[ \t]+/, "", line) }
  eq = index(line, "=")
  if (!eq) { warn(NR, "not a KEY=VALUE line, skipped"); next }
  key = trim(substr(line, 1, eq - 1))
  rest = ltrim(substr(line, eq + 1))
  skip = 0
  if (key !~ /^[A-Z_][A-Z0-9_]*$/) { warn(NR, "invalid name, skipped"); skip = 1 }
  c = substr(rest, 1, 1)
  if (c == "'" || c == "\"") {
    q = c; raw = substr(rest, 2); startn = NR
    at = unquote(q, raw)
    if (at) finish(at, raw)
    else inq = 1
    next
  }
  if (skip) next
  # Unquoted: ends at the first # that follows whitespace (or starts the value).
  if (c == "#") rest = ""
  else if (match(rest, /[ \t]#/)) rest = substr(rest, 1, RSTART - 1)
  store(NR, key, trim(rest))
}

END {
  if (inq && !skip) warn(startn, "quoted value is never closed, skipped")
  for (i = 1; i <= COUNT; i++) emit(ORDER[i], VAL[ORDER[i]])
  emit("", "E" SKIPPED + 0)
}
