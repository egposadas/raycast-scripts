#!/bin/bash
# Shared helpers for Raycast calendar scripts
# This file is sourced by the productivity scripts — NOT a standalone Raycast command.

# --- PATH & Locale ---
# Raycast Script Commands run with a minimal PATH that omits Homebrew.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export LC_ALL=en_US.UTF-8
export LANG=en_US.UTF-8

# --- Configuration ---
# Pipe-separated list of event titles to exclude (case-insensitive)
EXCLUDE_EVENTS="Lunch"

# Working hours used to compute free gaps in get-my-schedule.sh
WORK_START="09:00"
WORK_END="18:00"
# Only gaps at least this long (minutes) are listed as free time
MIN_FREE_MINUTES=30

# Marker used by -nnr to replace newlines in notes during parsing.
# After extraction, restore_newlines converts it back to real line breaks.
NL_MARKER="{{NL}}"

# --- Dependency check ---
check_icalbuddy() {
  if ! command -v icalBuddy &>/dev/null; then
    echo "❌ icalBuddy is not installed. Install with: brew install ical-buddy"
    exit 1
  fi
}

# --- Event query wrapper ---
# Usage: query_events "$date" [extra_icalbuddy_args...]
# If $date is empty, queries today's events.
# Passes any extra arguments directly to icalBuddy.
# When a date argument is provided, icalBuddy prefixes output with the date label:
#   Timed:   "tomorrow at 07:30 - 08:15: Title"  (instead of "07:30 - 08:15: Title")
#   All-day: "tomorrow: Title"                    (instead of just "Title")
# We strip these prefixes so downstream parsing always sees a consistent format.
query_events() {
  local date="$1"
  shift
  if [[ -n "$date" ]]; then
    icalBuddy "$@" eventsFrom:"$date" to:"$date" | sed -E \
      -e 's/^.+ at ([0-9]{2}:[0-9]{2} - [0-9]{2}:[0-9]{2})/\1/' \
      -e '/^[0-9]{2}:[0-9]{2}/!s/^[^:]+: //'
  else
    icalBuddy "$@" eventsToday
  fi
}

# --- Safe clipboard copy ---
# Usage: safe_copy "text"
# Uses printf to avoid echo -e interpreting escape sequences in event titles/emojis.
safe_copy() {
  printf '%s' "$1" | pbcopy
}

# --- Fuzzy match ---
# Usage: fuzzy_match "search words" "text to match against"
# Returns 0 (true) if ALL words in the search term appear in the text (any order, case-insensitive).
# Tolerates single-character typos (e.g. "debex" matches "devex").
# Example: fuzzy_match "dna sync" "DnA ArGo Sync" → true
fuzzy_match() {
  local search="$1"
  local text="$2"
  local text_lower
  text_lower=$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]')

  # Split search into words and check each
  local word
  while IFS= read -r word; do
    [[ -z "$word" ]] && continue
    word=$(printf '%s' "$word" | tr '[:upper:]' '[:lower:]')

    # 1) Exact substring match
    if [[ "$text_lower" == *"$word"* ]]; then
      continue
    fi

    # 2) Typo-tolerant: try replacing each character with a wildcard (?)
    #    Handles single-character substitutions like "debex" → "de?ex" matches "devex"
    local typo_matched=false
    local len=${#word}
    local i
    for ((i=0; i<len; i++)); do
      local pattern="${word:0:i}?${word:i+1}"
      if [[ "$text_lower" == *${pattern}* ]]; then
        typo_matched=true
        break
      fi
    done

    if [[ "$typo_matched" == false ]]; then
      return 1
    fi
  done <<< "$(printf '%s' "$search" | tr ' ' '\n')"
  return 0
}

# --- Event exclusion check ---
# Usage: is_excluded "Event Title"
# Returns 0 (true) if the title matches any entry in EXCLUDE_EVENTS.
is_excluded() {
  local title="$1"
  local title_lower
  title_lower=$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]')

  local IFS='|'
  local pattern
  for pattern in $EXCLUDE_EVENTS; do
    pattern=$(printf '%s' "$pattern" | tr '[:upper:]' '[:lower:]')
    if [[ "$title_lower" == "$pattern" ]]; then
      return 0
    fi
  done
  return 1
}

# --- Restore newlines ---
# Usage: restore_newlines "text with {{NL}} markers"
# Replaces NL_MARKER back to real newlines after extraction from icalBuddy output.
restore_newlines() {
  local text="$1"
  local newline=$'\n'
  printf '%s' "${text//${NL_MARKER}/${newline}}"
}

# --- Extract first meeting join URL from notes ---
# Prefers Teams, then Zoom, then Google Meet, then any https URL.
extract_join_url() {
  local notes="$1"
  [[ -z "$notes" ]] && return 1

  local url
  url=$(printf '%s' "$notes" | grep -Eo 'https://teams\.microsoft\.com/l/meetup-join/[^[:space:]>"]+' | head -1)
  [[ -n "$url" ]] && { printf '%s' "$url"; return 0; }

  url=$(printf '%s' "$notes" | grep -Eo 'https://[^[:space:]"]*zoom\.us/j/[^[:space:]>"]+' | head -1)
  [[ -n "$url" ]] && { printf '%s' "$url"; return 0; }

  url=$(printf '%s' "$notes" | grep -Eo 'https://meet\.google\.com/[a-zA-Z0-9-]+' | head -1)
  [[ -n "$url" ]] && { printf '%s' "$url"; return 0; }

  url=$(printf '%s' "$notes" | grep -Eo 'https://[^[:space:]>"]+' | head -1)
  [[ -n "$url" ]] && { printf '%s' "$url"; return 0; }

  return 1
}

# --- Schedule day label ---
# Usage: schedule_day_label "$date_arg"
# Returns a human label like "Monday, 20 Jul 2026".
schedule_day_label() {
  local date_arg="$1"
  if [[ -z "$date_arg" || "$date_arg" == "today" ]]; then
    date "+%A, %d %b %Y"
  else
    # Best-effort parse; fall back to the raw argument on failure.
    date -j -f "%Y-%m-%d" "$date_arg" "+%A, %d %b %Y" 2>/dev/null \
      || date -j -v"$date_arg" "+%A, %d %b %Y" 2>/dev/null \
      || printf '%s' "$date_arg"
  fi
}

# --- Convert "HH:MM - HH:MM" to "start_mins end_mins" ---
# Events ending at or before their start (past midnight) end at 24:00.
range_to_minutes() {
  local range="$1"
  [[ "$range" =~ ^([0-9]{2}):([0-9]{2})\ -\ ([0-9]{2}):([0-9]{2}) ]] || { echo "0 0"; return 1; }
  local s=$((10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]}))
  local e=$((10#${BASH_REMATCH[3]} * 60 + 10#${BASH_REMATCH[4]}))
  [[ $e -le $s ]] && e=1440
  echo "$s $e"
}

# --- Smaller of two integers ---
min() { [[ $1 -lt $2 ]] && echo "$1" || echo "$2"; }

# --- Minutes → "HH:MM" ---
minutes_to_hhmm() { printf '%02d:%02d' $(($1 / 60)) $(($1 % 60)); }

# --- Minutes → "1h30" / "45m" ---
format_duration() {
  local m=$1
  if [[ $m -ge 60 ]]; then
    if [[ $((m % 60)) -eq 0 ]]; then printf '%dh' $((m / 60)); else printf '%dh%02d' $((m / 60)) $((m % 60)); fi
  else
    printf '%dm' "$m"
  fi
}

# --- Free gap list entry ---
# Usage: free_gap_entry from_mins to_mins work_end_mins
# Prints "- 🟢 HH:MM - HH:MM: Free (1h30)" if the gap (capped at work end) is >= MIN_FREE_MINUTES.
free_gap_entry() {
  local from=$1 to=$2 cap=$3
  [[ $to -gt $cap ]] && to=$cap
  local len=$((to - from))
  [[ $len -lt ${MIN_FREE_MINUTES:-30} ]] && return 0
  printf -- '- 🟢 %s - %s: Free (%s)' "$(minutes_to_hhmm "$from")" "$(minutes_to_hhmm "$to")" "$(format_duration "$len")"
}
