#!/bin/bash
# deployment-history.sh — Prints a table of blue/green traffic switch history
#
# Parses git log (current branch) using GitOps commit conventions to reconstruct:
#   DATE  — when the traffic switch happened
#   IMAGE — image tag that went live with that switch
#   LABEL — color traffic was switched TO (printed in blue or green ANSI color)
#
# Commit format produced by switch-traffic.sh:
#   ops: live traffic → <color> image=<tag>
#
# Usage: ./deployment-history.sh [MAX_RECORDS]
#   MAX_RECORDS — max rows to display, newest first (default: 50)
#
# Prerequisites: git must be available; run from inside the repo.

set -euo pipefail

MAX_RECORDS="${1:-50}"

# ANSI colors
BLUE_COLOR="\033[1;34m"
GREEN_COLOR="\033[1;32m"
RESET="\033[0m"

# ── Collect traffic-switch commits (oldest → newest) ─────────────────────────
mapfile -t LOG_LINES < <(
  git log --reverse --format="%ai|||%s" \
    --grep="^ops: live traffic" \
    2>/dev/null || true
)

if [[ "${#LOG_LINES[@]}" -eq 0 ]]; then
  echo "━━━ DEPLOYMENT HISTORY ━━━━━━━━━━━━━━━━━━━"
  echo "  No traffic-switch commits found on this branch."
  echo "  (Expected: 'ops: live traffic → <color> image=<tag>')"
  echo ""
  exit 0
fi

# ── Build rows array ─────────────────────────────────────────────────────────
declare -a ROWS

for LINE in "${LOG_LINES[@]}"; do
  DATE_RAW="${LINE%%|||*}"
  SUBJECT="${LINE##*|||}"

  # Normalise to YYYY-MM-DD HH:MM UTC
  DATE_DISPLAY=$(date -d "$DATE_RAW" -u "+%Y-%m-%d %H:%M UTC" 2>/dev/null \
                 || echo "$DATE_RAW")

  # Parse: ops: live traffic → <color> image=<tag>
  # The → character may be stored as → or as the raw UTF-8 bytes; use a broad match.
  if [[ "$SUBJECT" =~ (blue|green)[[:space:]]+image=([^[:space:]]+) ]]; then
    ACTIVE="${BASH_REMATCH[1]}"
    IMAGE="${BASH_REMATCH[2]}"

    ROWS+=("${DATE_DISPLAY}|${IMAGE}|${ACTIVE}")
  fi
done

if [[ "${#ROWS[@]}" -eq 0 ]]; then
  echo "━━━ DEPLOYMENT HISTORY ━━━━━━━━━━━━━━━━━━━"
  echo "  Commits found but none matched expected format."
  echo "  Expected: 'ops: live traffic → <color> image=<tag>'"
  echo ""
  exit 0
fi

# ── Print table (newest first) ───────────────────────────────────────────────
W_DATE=22
W_IMAGE=36
W_LABEL=10   # "Blue" or "Green" — short, colored

DASH_DATE=$(printf '%0.s─' $(seq 1 $W_DATE))
DASH_IMAGE=$(printf '%0.s─' $(seq 1 $W_IMAGE))
DASH_LABEL=$(printf '%0.s─' $(seq 1 $W_LABEL))

echo "━━━ DEPLOYMENT HISTORY ━━━━━━━━━━━━━━━━━━━"
printf "  %-${W_DATE}s  %-${W_IMAGE}s  %-${W_LABEL}s\n" \
  "DATE (UTC)" "IMAGE" "LABEL"
printf "  %s  %s  %s\n" "$DASH_DATE" "$DASH_IMAGE" "$DASH_LABEL"

COUNT=0
# ROWS is oldest-first; iterate in reverse for newest-first display
for (( i=${#ROWS[@]}-1; i>=0; i-- )); do
  IFS='|' read -r D IMG ACT <<< "${ROWS[$i]}"

  # Print label in its actual color
  if [[ "$ACT" == "blue" ]]; then
    LABEL_COLORED="${BLUE_COLOR}Blue${RESET}"
  else
    LABEL_COLORED="${GREEN_COLOR}Green${RESET}"
  fi

  printf "  %-${W_DATE}s  %-${W_IMAGE}s  " "$D" "$IMG"
  printf "%b\n" "${LABEL_COLORED}"

  COUNT=$(( COUNT + 1 ))
  if [[ $COUNT -ge $MAX_RECORDS ]]; then
    echo ""
    echo "  (showing ${MAX_RECORDS} of ${#ROWS[@]} records — pass a higher limit to see more)"
    break
  fi
done

echo ""
echo "  Total traffic switches: ${#ROWS[@]}"
echo ""
