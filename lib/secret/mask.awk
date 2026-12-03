# Masks secret values in a stream. Run as:
#   LC_ALL=C KEEL_MASK_DATA="$data" awk -f mask.awk
# KEEL_MASK_DATA is records NAME\037VALUE joined by \036. Matching is byte-literal.
# (split() is avoided: some awks also split on newline when the separator is one character.)
# Each line of a value is a piece; pieces under 8 bytes are never masked. Longest piece first.
function splitat(str, arr, sep,    c, k) {
  c = 0
  while ((k = index(str, sep)) > 0) { arr[++c] = substr(str, 1, k - 1); str = substr(str, k + 1) }
  arr[++c] = str
  return c
}
BEGIN {
  n = 0
  nr = splitat(ENVIRON["KEEL_MASK_DATA"], recs, "\036")
  for (r = 1; r <= nr; r++) {
    k = index(recs[r], "\037")
    if (k == 0) continue
    name = substr(recs[r], 1, k - 1)
    np = splitat(substr(recs[r], k + 1), parts, "\n")
    for (j = 1; j <= np; j++) {
      piece = parts[j]
      sub(/\r$/, "", piece)
      if (length(piece) < 8) continue
      n++
      P[n] = piece; T[n] = "[masked:" name "]"; L[n] = length(piece)
    }
  }
  # insertion sort, longest first
  for (i = 2; i <= n; i++) {
    p = P[i]; t = T[i]; l = L[i]; j = i - 1
    while (j >= 1 && L[j] < l) { P[j+1] = P[j]; T[j+1] = T[j]; L[j+1] = L[j]; j-- }
    P[j+1] = p; T[j+1] = t; L[j+1] = l
  }
  delete recs; delete parts
}
# Find every occurrence of every piece in the ORIGINAL line (overlaps included), merge the
# covered ranges, and print one token per merged range. The token names the longest piece
# that starts at the range's first byte. Pieces are sorted longest first, so the first
# piece recorded at a start position is the longest one.
{
  line = $0
  len = length(line)
  hits = 0
  delete E; delete O
  for (i = 1; i <= n; i++) {
    off = 0
    while ((k = index(substr(line, off + 1), P[i])) > 0) {
      s = off + k
      if (!(s in E)) { E[s] = s + L[i] - 1; O[s] = i; hits++ }
      off = s
    }
  }
  if (hits == 0) { print line; fflush(); next }
  out = ""; pos = 1; plain = 1
  while (pos <= len) {
    if (!(pos in E)) { pos++; continue }
    out = out substr(line, plain, pos - plain) T[O[pos]]
    end = E[pos]; q = pos + 1
    while (q <= end + 1 && q <= len) { if ((q in E) && E[q] > end) end = E[q]; q++ }
    pos = end + 1; plain = pos
  }
  print out substr(line, plain)
  fflush()
}
