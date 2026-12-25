#!/usr/bin/env bash
# Batch scrape educative courses into local learn server.
# Scrapes N courses from catalog.json, verifies images, updates status.
#
# Usage: ./batch-scrape.sh [count] [api_key]
# Stops and exits with code 2 if a course has <10 images (needs investigation).

set -euo pipefail

COUNT="${1:-100}"
[[ $COUNT =~ ^[0-9]+$ ]] || { echo "Usage: $0 [count] [api_key]" >&2; exit 1; }
API_KEY="${2:-}"
CATALOG="$HOME/.config/go-educative/catalog.json"
COOKIE_FILE="$HOME/.config/go-educative/cookie.txt"
API_URL="http://localhost:8080"
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Auto-refresh cookie from Chrome's cookie database
echo "Refreshing cookie from Chrome..."
(cd "$PROJECT_DIR" && go run ./cmd/chrome-cookie educative.io)

# Get JWT for verification
export LEARN_ADMIN_PASSWORD="${LEARN_ADMIN_PASSWORD:?Set it first}"
JWT=$(jq -n '{email: "anshuman@biswas.me", password: env.LEARN_ADMIN_PASSWORD}' \
  | curl -s -X POST "$API_URL/api/auth/login" -H 'Content-Type: application/json' --data-binary @- \
  | jq -er .token)

# Auto-create a fresh API key if none provided (the scraper needs an lrn_ key, not a JWT)
if [ -z "$API_KEY" ]; then
  API_KEY=$(curl -s -X POST "$API_URL/api/api-keys" \
    -H "Authorization: Bearer $JWT" \
    -H "Content-Type: application/json" \
    -d '{"name":"batch-scrape-auto"}' \
    | jq -er .key)
fi

echo "=== Batch scrape: $COUNT courses ==="
echo "API Key: ${API_KEY:0:15}..."
echo "JWT: ${JWT:0:15}..."
echo ""

# Extract pending courses
# SORT_BY: catalog (default), smallest, random
# COURSE_IDS: comma-separated IDs to scrape specific courses
SORT_BY="${SORT_BY:-catalog}"
COURSE_IDS="${COURSE_IDS:-}"
PENDING=$(jq -r --arg ids "$COURSE_IDS" --arg sort "$SORT_BY" '
  ($ids | split(",") | map(gsub("^\\s+|\\s+$"; "") | tonumber)) as $ids
  | .courses
  | if ($ids | length) > 0 then map(select(.id as $id | $ids | index($id)))
    else map(select((.status // "pending") == "pending"))
      | if $sort == "catalog" then . else map(select((.page_count // 0) > 0)) end
      | if $sort == "smallest" then sort_by(.page_count) else . end
    end
  | .[] | "\(.id)|\(.author_id)|\(.slug)|\(.title)"' "$CATALOG" \
  | if [ "$SORT_BY" = random ] && [ -z "$COURSE_IDS" ]; then sort -R; else cat; fi \
  | awk -v count="$COUNT" 'NR <= count')
[ -n "$PENDING" ] || { echo "No pending courses"; exit 0; }

TOTAL=$(echo "$PENDING" | wc -l | tr -d ' ')
echo "Found $TOTAL pending courses to scrape"
echo ""

SUCCESS=0
FAILED=0

while IFS='|' read -r COURSE_ID AUTHOR_ID SLUG TITLE; do
  # Re-extract cookie from Chrome before each course (session may have refreshed)
  (cd "$PROJECT_DIR" && go run ./cmd/chrome-cookie educative.io) 2>/dev/null || true

  SUCCESS=$((SUCCESS + 1))
  echo "===================================================================="
  echo "[$SUCCESS/$TOTAL] $TITLE"
  echo "  slug=$SLUG author=$AUTHOR_ID id=$COURSE_ID"
  echo "===================================================================="

  # Delete existing course with same slug (in case of partial previous run)
  EXISTING_ID=$(curl -sf -H "Authorization: Bearer $JWT" "$API_URL/api/courses" \
    | jq -r --arg slug "$SLUG" \
      'first(.[] | select((.slug // "" | gsub("-"; "")) == ($slug | gsub("[-_]"; ""))) | .id)')
  if [ -n "$EXISTING_ID" ]; then
    echo "  Deleting existing course id=$EXISTING_ID (partial previous run)"
    curl -s -X DELETE -H "Authorization: Bearer $JWT" "$API_URL/api/courses/$EXISTING_ID" > /dev/null
  fi

  # Run the scraper
  cd "$PROJECT_DIR"
  SCRAPE_OUTPUT=$(EDU_COOKIE_FILE="$COOKIE_FILE" \
    EDU_AUTHOR_ID="$AUTHOR_ID" \
    EDU_COLLECTION_ID="$COURSE_ID" \
    EDU_COURSE_URL="https://www.educative.io/courses/$SLUG/" \
    LEARN_API_KEY="$API_KEY" \
    LEARN_API_URL="$API_URL" \
    go run ./cmd/scrape-and-import 2>&1) || true

  echo "$SCRAPE_OUTPUT" | tail -5

  # Check for fatal errors (cookie expired, API errors)
  if echo "$SCRAPE_OUTPUT" | grep -q "FATAL\|cookie may be expired"; then
    echo ""
    echo "!!! FATAL ERROR — cookie may be expired. Stopping."
    echo "!!! Get a fresh cookie and restart."
    exit 1
  fi

  # Check if course was created (look for "Done!" or "Course published")
  if ! echo "$SCRAPE_OUTPUT" | grep -q "Done!\|Course published"; then
    echo "  ⚠ Course may not have been created properly. Skipping verification."
    FAILED=$((FAILED + 1))
    continue
  fi

  # Extract the course slug from scraper output
  COURSE_SLUG=$(echo "$SCRAPE_OUTPUT" | grep -o 'slug=[a-z0-9-]*' | head -1 | cut -d= -f2)
  if [ -z "$COURSE_SLUG" ]; then
    # Try to find it from the "Course published" line
    COURSE_SLUG=$(echo "$SCRAPE_OUTPUT" | grep "Course published" | grep -o '/courses/[^"]*' | sed 's|/courses/||')
  fi

  # Verify images
  echo "  Verifying images..."
  # Count the images of the first 5 pages that have images.
  IMG_COUNT=0
  SAMPLED=0
  PAGES=""
  if [ -n "$COURSE_SLUG" ]; then
    PAGES=$(curl -sf -H "Authorization: Bearer $JWT" "$API_URL/api/courses/$COURSE_SLUG" \
      | jq -r '.sections[]? | .slug as $section | .pages[]? | "sections/\($section)/pages/\(.slug)"') || true
  fi
  while read -r PAGE && [ "$SAMPLED" -lt 5 ]; do
    [ -n "$PAGE" ] || continue
    IMAGES=$(curl -sf -H "Authorization: Bearer $JWT" "$API_URL/api/courses/$COURSE_SLUG/$PAGE" \
      | jq '[.content // "" | scan("<img[^>]+src=\"[^\"]+\"")] | length') || continue
    IMG_COUNT=$((IMG_COUNT + IMAGES))
    [ "$IMAGES" -eq 0 ] || SAMPLED=$((SAMPLED + 1))
  done <<< "$PAGES"

  echo "  Images found (sampled): $IMG_COUNT"

  # Count total pages and images from scraper output
  TOTAL_IMGS=$(echo "$SCRAPE_OUTPUT" | grep -c "imgs)" || true)
  TOTAL_PAGES=$(echo "$SCRAPE_OUTPUT" | grep -c "Uploading:" || true)

  echo "  Pages scraped: $TOTAL_PAGES, Pages with images: $TOTAL_IMGS"

  # Warn on low image count but continue (some courses are text/code-only)
  if [ "$IMG_COUNT" -lt 10 ] && [ "$TOTAL_IMGS" -lt 3 ]; then
    echo "  ⚠ LOW IMAGE COUNT (sampled: $IMG_COUNT, pages with images: $TOTAL_IMGS) — may be text-only course"
  fi

  # Update catalog.json
  jq --argjson id "$COURSE_ID" '
    (.courses[] | select(.id == $id) | .status) = "downloaded"
    | .downloaded = ([.courses[] | select(.status == "downloaded")] | length)
    | .pending = ([.courses[] | select((.status // "pending") == "pending")] | length)' "$CATALOG" > "$CATALOG.new"
  mv "$CATALOG.new" "$CATALOG"

  echo "  ✓ Marked as downloaded in catalog (downloaded: $(jq .downloaded "$CATALOG"))"
  echo ""

done <<< "$PENDING"

echo "===================================================================="
echo "Batch complete: $SUCCESS courses processed, $FAILED failed"
echo "===================================================================="
