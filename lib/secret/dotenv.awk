# Parse a dotenv file into a record stream; fields split by byte 037, records end with byte 036:
#   NAME 037 VALUE      a secret (first-seen order, last duplicate wins), emitted at the end
#   (empty) 037 Wtext   a warning; text names a line number only, never a key or a value
#   (empty) 037 E<n>    terminator: the parse finished; n entries were skipped
# Nothing is written to stderr, so the caller decides when warnings are shown.
# After the first quote error nothing later in the file is imported: a bad quote makes every
# following line ambiguous (it may be inside another key's quoted value).
# Run with LC_ALL=C. Must work in BSD awk, mawk and gawk.

function emit(name, val) { printf "%s%s%s%s", name, US_CH, val, RS_CH }

function warn(n, msg) { emit("", "Wline " n ": " msg); SKIPPED++ }

# A note about an entry that was stored all the same (not counted as skipped).
function note(n, msg) { emit("", "Wline " n ": " msg) }

function stop(n) {
  emit("", "Wstopped at line " n ": unbalanced quote; nothing after it was imported")
  if (!skip) SKIPPED++   # an invalid key was already counted
  stopped = 1; inq = 0; skip = 0
}

function ltrim(s) { sub(/^[ \t]+/, "", s); return s }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }

# Decode one more piece (the text after an opening quote, or a continuation line) into DEC,
# carrying the state in q (quote kind) and escp (a backslash is pending). Each byte is
# looked at once, so a long value costs time linear in its length.
# Returns the index of the closing quote in s, or 0 if the value goes on.
function feed(s,   i, c, len, out) {
  len = length(s)
  if (q == "'") {
    i = index(s, "'")
    if (i) { DEC = DEC substr(s, 1, i - 1); return i }
    DEC = DEC s
    return 0
  }
  out = ""
  for (i = 1; i <= len; i++) {
    c = substr(s, i, 1)
    if (escp) {
      if (c == "n") out = out "\n"
      else if (c == "\"" || c == "\\" || c == "$") out = out c
      else out = out "\\" c
      escp = 0
    } else if (c == "\\") escp = 1
    else if (c == "$" && substr(s, i + 1, 1) ~ /[{A-Za-z_]/) { REF = 1; out = out c }
    else if (c == "\"") { DEC = DEC out; return i }
    else out = out c
  }
  DEC = DEC out
  return 0
}

function store(n, key, val) {
  while (substr(val, length(val), 1) == "\n") val = substr(val, 1, length(val) - 1)
  if (val == "") { warn(n, "empty value, skipped"); return }
  if (index(val, RS_CH) || index(val, US_CH)) { warn(n, "value contains a control character that keel-secret cannot import, skipped"); return }
  if (!(key in VAL)) ORDER[++COUNT] = key
  VAL[key] = val
  # dotenv-expand, Vite and Compose would expand these; keel stores the text as written
  if (REF) note(n, "contains a ${...} or $NAME reference; stored as written, not expanded")
}

# A quoted value just closed at index at of s: only whitespace or a # comment may follow.
function finish(at, s) {
  if (substr(s, at + 1) !~ /^[ \t]*(#.*)?$/) { stop(startn); return }
  if (!skip) store(startn, key, DEC)
  inq = 0; skip = 0
}

BEGIN { RS_CH = sprintf("%c", 30); US_CH = sprintf("%c", 31); inq = 0; skip = 0; stopped = 0 }

stopped { next }

{
  line = $0
  sub(/\r$/, "", line)
  if (inq) {
    if (escp) { DEC = DEC "\\"; escp = 0 }
    DEC = DEC "\n"
    at = feed(line)
    if (at) finish(at, line)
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
    q = c; startn = NR; DEC = ""; escp = 0; REF = 0
    rest = substr(rest, 2)
    at = feed(rest)
    if (at) finish(at, rest)
    else inq = 1
    next
  }
  if (skip) next
  # Unquoted: ends at the first # that follows whitespace (or starts the value).
  if (c == "#") rest = ""
  else if (match(rest, /[ \t]#/)) rest = substr(rest, 1, RSTART - 1)
  REF = (rest ~ /\$[{A-Za-z_]/)
  store(NR, key, trim(rest))
}

END {
  if (inq) stop(startn)
  for (i = 1; i <= COUNT; i++) emit(ORDER[i], VAL[ORDER[i]])
  emit("", "E" SKIPPED + 0)
}
