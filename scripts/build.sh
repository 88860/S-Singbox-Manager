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

TMP_FILE=$(mktemp)
trap 'rm -f "$TMP_FILE"' EXIT

for idx in "${!MODULES[@]}"; do
  mod="${MODULES[$idx]}"
  if [ "$idx" -gt 0 ]; then
    printf '\n' >>"$TMP_FILE"
  fi
  cat "$mod" >>"$TMP_FILE"
done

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
