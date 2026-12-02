# Parse a dotenv file into records "NAME\037VALUE\036" (first-seen order, last duplicate wins).
# Warnings go to stderr and name line numbers only: never a key and never a value.
# Run with LC_ALL=C. Must work in BSD awk, mawk and gawk.

function warn(n, msg) { print "keel-secret: line " n ": " msg > "/dev/stderr" }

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

BEGIN { RS_CH = sprintf("%c", 30); US_CH = sprintf("%c", 31); inq = 0 }

{
  line = $0
  sub(/\r$/, "", line)
  if (inq) {
    raw = raw "\n" line
    close_at = unquote(q, raw)
    if (close_at) { inq = 0; store(startn, key, DEC) }
    next
  }
  line = trim(line)
  if (line == "" || substr(line, 1, 1) == "#") next
  if (line ~ /^export[ \t]/) { sub(/^export[ \t]+/, "", line) }
  eq = index(line, "=")
  if (!eq) { warn(NR, "not a KEY=VALUE line, skipped"); next }
  key = trim(substr(line, 1, eq - 1))
  rest = trim(substr(line, eq + 1))
  if (key !~ /^[A-Z_][A-Z0-9_]*$/) { warn(NR, "invalid name, skipped"); next }
  c = substr(rest, 1, 1)
  if (c == "'" || c == "\"") {
    q = c; raw = substr(rest, 2); startn = NR
    close_at = unquote(q, raw)
    if (close_at) store(NR, key, DEC)
    else inq = 1
    next
  }
  # Unquoted: ends at the first # that follows whitespace (or starts the value).
  if (c == "#") rest = ""
  else if (match(rest, /[ \t]#/)) rest = substr(rest, 1, RSTART - 1)
  store(NR, key, trim(rest))
}

END {
  if (inq) warn(startn, "quoted value is never closed, skipped")
  for (i = 1; i <= COUNT; i++) printf "%s%s%s%s", ORDER[i], US_CH, VAL[ORDER[i]], RS_CH
}
