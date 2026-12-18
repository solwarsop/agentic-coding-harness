#!/usr/bin/env bash
# Usage: check-md-structure.sh FILE...
# Checks the Markdown summary-line and table-of-contents convention (see the
# custom-agent-plan skill's "Table-of-contents convention"). Prints
# MISSING-SUMMARY / BAD-SUMMARY / MISSING-TOC / STALE-TOC lines; exit 1 on any.
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: ${0##*/} FILE..." >&2
  exit 2
fi

status=0
for file in "$@"; do
  # LC_ALL=C makes length() count bytes in every awk.
  if ! LC_ALL=C awk -v f="$file" '
    function report(kind, msg) { printf "%s %s: %s\n", kind, f, msg; bad = 1 }
    function skipblank(i) { while (i <= nb && body[i] ~ /^[ \t]*$/) i++; return i }
    NR == 1 && $0 == "---" { infm = 1; next }
    infm { if ($0 == "---") infm = 0; next }
    { nb++; body[nb] = $0; bytes += length($0) + 1 }
    END {
      s = skipblank(1)
      if (body[s] ~ /^# /) s = skipblank(s + 1)
      line = body[s]
      if (s > nb) {
        report("MISSING-SUMMARY", "no summary line")
      } else if (line ~ /^(#|[-*+] |[0-9]+[.)] |>|\||```|~~~|    )/) {
        report("BAD-SUMMARY", "first content line is not plain text")
      } else if (length(line) > 300) {
        report("BAD-SUMMARY", "summary line over 300 bytes")
      } else if (s < nb && body[s + 1] !~ /^[ \t]*$/) {
        report("BAD-SUMMARY", "summary must be a single line followed by a blank line")
      }

      ne = 0; cidx = 0; fence = 0
      for (i = 1; i <= nb; i++) {
        l = body[i]
        if (l ~ /^ *(```|~~~)/) { fence = !fence; continue }
        if (fence) continue
        if (l == "## Contents") { if (!cidx) cidx = i; continue }
        if (l ~ /^## /) want[++ne] = "- " substr(l, 4)
        else if (l ~ /^### /) want[++ne] = "  - " substr(l, 5)
      }
      required = (nb > 100 || bytes > 10000)
      if (!cidx) {
        if (required) report("MISSING-TOC", nb " body lines, " bytes " bytes and no ## Contents")
      } else {
        na = 0
        for (i = skipblank(cidx + 1); i <= nb && body[i] !~ /^[ \t]*$/; i++) act[++na] = body[i]
        stale = (na != ne || cidx != s + 2)
        for (i = 1; i <= ne && !stale; i++) if (act[i] != want[i]) stale = 1
        if (stale) report("STALE-TOC", "Contents does not match headings (or is not right after the summary line)")
      }
      exit bad
    }' "$file"; then
    status=1
  fi
done
exit "$status"
