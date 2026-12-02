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
{
  line = $0
  for (i = 1; i <= n; i++) {
    if (index(line, P[i]) == 0) continue
    out = ""; rest = line
    while ((k = index(rest, P[i])) > 0) {
      out = out substr(rest, 1, k - 1) T[i]
      rest = substr(rest, k + L[i])
    }
    line = out rest
  }
  print line
  fflush()
}
