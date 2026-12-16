#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Script : scripts/build.sh
# Purpose: Deterministically assemble src/[0-9][0-9]_*.sh into root s.sh
# Usage  : ./scripts/build.sh [--check]
# ------------------------------------------------------------------------------
set -euo pipefail
export LC_ALL=C

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC_DIR="$ROOT_DIR/src"
OUT_FILE="$ROOT_DIR/s.sh"

CHECK_ONLY=0
if [ "${1:-}" = "--check" ]; then
  CHECK_ONLY=1
elif [ "$#" -gt 0 ]; then
  echo "Usage: $0 [--check]" >&2
  exit 2
fi

mapfile -t MODULES < <(find "$SRC_DIR" -maxdepth 1 -type f -name '[0-9][0-9]_*.sh' | sort)
if [ "${#MODULES[@]}" -eq 0 ]; then
  echo "Error: no modules found in $SRC_DIR" >&2
  exit 1
fi

RAW_FILE=$(mktemp)
TMP_FILE=$(mktemp)
trap 'rm -f "$RAW_FILE" "$TMP_FILE"' EXIT

for idx in "${!MODULES[@]}"; do
  mod="${MODULES[$idx]}"
  if [ "$idx" -gt 0 ]; then
    printf '\n' >>"$RAW_FILE"
  fi
  cat "$mod" >>"$RAW_FILE"
done

awk '
  NR == 1 { print; prev_blank = 1; next }
  in_heredoc {
    print
    if ($0 == heredoc_end) { in_heredoc = 0; heredoc_end = "" }
    prev_blank = 0
    next
  }
  /^[[:space:]]*#/ { next }
  /^[[:space:]]*$/ {
    if (!prev_blank) { print ""; prev_blank = 1 }
    next
  }
  {
    print
    prev_blank = 0
    if (match($0, /<<-?[[:space:]]*[\047"]?([A-Za-z_][A-Za-z0-9_]*)[\047"]?[[:space:]]*$/)) {
      line_tail = substr($0, RSTART, RLENGTH)
      sub(/^<<-?[[:space:]]*[\047"]?/, "", line_tail)
      sub(/[\047"]?[[:space:]]*$/, "", line_tail)
      in_heredoc = 1
      heredoc_end = line_tail
    }
  }
' "$RAW_FILE" >"$TMP_FILE"

bash -n "$TMP_FILE"

SCRIPT_VER=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)"/\1/p' "$TMP_FILE" | head -n 1)
if [ -z "$SCRIPT_VER" ]; then
  echo "Error: SCRIPT_VERSION declaration missing at column 0 in assembled s.sh" >&2
  exit 1
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  if [ ! -f "$OUT_FILE" ] || ! cmp -s "$TMP_FILE" "$OUT_FILE"; then
    echo "Error: s.sh is out of date with src/*.sh. Run ./scripts/build.sh to regenerate." >&2
    exit 1
  fi
  echo "OK: s.sh (v${SCRIPT_VER}) is up to date with ${#MODULES[@]} modules."
  exit 0
fi

install -m 755 "$TMP_FILE" "$OUT_FILE"
echo "Built $OUT_FILE (v${SCRIPT_VER}) from ${#MODULES[@]} modules ($(wc -l <"$OUT_FILE") lines)."
