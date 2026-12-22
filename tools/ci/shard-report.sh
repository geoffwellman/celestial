#!/usr/bin/env bash
# A regression shard that ran past its 10-minute mark says so as a CI warning, naming the files that grew against the
# seconds tests/shard-times.txt records for them (the planner's own weights). It reads the shard's raw per-test times
# (tests/run.sh's CEL_TEST_TIMES: "<milliseconds> <file> <test>", several rows per file) and sums them per file, rounded
# to whole seconds as CI's "Seconds per file" step does. Only a warning: it always exits 0.
#
#   tools/ci/shard-report.sh <shard elapsed seconds> <raw test times> <shard-times.txt>
set -u
elapsed="${1:-0}" raw="${2:-}" recorded="${3:-}"
limit="${SHARD_LIMIT_SECS:-600}"
case "$elapsed" in ''|*[!0-9]*) elapsed=0 ;; esac
[ "$elapsed" -ge "$limit" ] || exit 0
[ -r "$raw" ] && [ -r "$recorded" ] || { echo "::warning title=Shard over 10 minutes::this shard took ${elapsed}s; its per-test times or tests/shard-times.txt could not be read, so no file is named"; exit 0; }

LC_ALL=C awk -v elapsed="$elapsed" '
  BEGIN { FS = "[ \t]+" }
  FNR == NR {
    if ($0 ~ /^[ \t]*(#|$)/) next
    w[$2] = $1 + 0; next
  }
  NF >= 2 { ms[$2] += $1 }
  END {
    for (f in ms) a[f] = int((ms[f] + 500) / 1000)
    n = 0; newn = 0
    for (f in a) {
      if (!(f in w)) { newn++; continue }
      g = a[f] - w[f]
      if (g >= 30 && a[f] >= 1.25 * w[f]) { n++; key[n] = f; grew[n] = g; was[n] = w[f]; now[n] = a[f] }
    }
    # largest growth first, name breaking ties
    for (i = 2; i <= n; i++) {
      j = i
      while (j > 1 && (grew[j-1] < grew[j] || (grew[j-1] == grew[j] && key[j-1] > key[j]))) {
        t = key[j]; key[j] = key[j-1]; key[j-1] = t
        t = grew[j]; grew[j] = grew[j-1]; grew[j-1] = t
        t = was[j]; was[j] = was[j-1]; was[j-1] = t
        t = now[j]; now[j] = now[j-1]; now[j-1] = t
        j--
      }
    }
    printf "::warning title=Shard over 10 minutes::this shard took %dm%02ds (limit 10m). ", int(elapsed / 60), elapsed % 60
    if (n == 0) printf "No file grew by 30 s or more against tests/shard-times.txt"
    else {
      printf "Files that grew against tests/shard-times.txt:"
      for (i = 1; i <= n && i <= 8; i++) printf " %s (+%d s, %d s -> %d s);", key[i], grew[i], was[i], now[i]
    }
    if (newn > 0) printf " %d file(s) not in tests/shard-times.txt.", newn
    printf "\n"
  }
' "$recorded" "$raw"
exit 0
