#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Get My Schedule
# @raycast.mode silent

# Optional parameters:
# @raycast.icon ../images/calendar.png
# @raycast.packageName Calendar
# @raycast.needsConfirmation false
# @raycast.argument1 { "type": "text", "placeholder": "Date (e.g. today+3, 2026-05-14)", "optional": true }
# @raycast.argument2 { "type": "dropdown", "placeholder": "Scope", "optional": true, "data": [{"title": "Whole day", "value": "day"}, {"title": "Rest of day (today only)", "value": "rest"}] }

# Documentation:
# @raycast.description Copy today's schedule (or a given date) as a list for the Reflect Timebox section
# @raycast.author egposadas
# @raycast.authorURL https://github.com/egposadas

# Load shared helpers
source "$(dirname "$0")/_calendar_helpers.sh"
check_icalbuddy

# --- Query ALL events (timed + all-day) in one call ---
date_arg="$1"
raw_schedule=$(query_events "$date_arg" \
  -nc -ps "|: |" \
  -iep "datetime,title" -po "datetime,title" \
  -tf "%H:%M" -b "")

# For testing purposes, uncomment the next line
# raw_schedule=$(cat test_data.md)

# Check if the schedule is empty
if [[ -z "$raw_schedule" ]]; then
  if [[ -n "$date_arg" ]]; then
    echo "No events scheduled for $date_arg!"
  else
    echo "No events scheduled for today!"
  fi
  exit 0
fi

scope="${2:-day}"
is_today=false
[[ -z "$date_arg" || "$date_arg" == "today" ]] && is_today=true
rest_of_day=false
[[ "$scope" == "rest" && "$is_today" == true ]] && rest_of_day=true
now_mins=$((10#$(date +%H) * 60 + 10#$(date +%M)))

allday_schedule=""
timed_titles=()
timed_ranges=()
busy_ranges=()   # includes excluded events (e.g. Lunch) so they don't show up as free time
event_count=0

while IFS= read -r line; do
  [[ -z "$line" ]] && continue

  # Detect timed vs all-day: timed events start with "HH:MM - HH:MM: ..."
  if [[ "$line" =~ ^([0-9]{2}:[0-9]{2}\ -\ [0-9]{2}:[0-9]{2}):\ ?(.*)$ ]]; then
    time_part="${BASH_REMATCH[1]}"
    local_title=$(printf '%s' "${BASH_REMATCH[2]}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

    if [[ "$rest_of_day" == true ]]; then
      read -r _ end_m <<< "$(range_to_minutes "$time_part")"
      [[ $end_m -le $now_mins ]] && continue
    fi

    busy_ranges+=("$time_part")
    is_excluded "$local_title" && continue

    timed_ranges+=("$time_part")
    timed_titles+=("$local_title")
    ((event_count++))
  else
    local_title=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    # Strip leading date labels that can remain on all-day lines
    local_title=$(printf '%s' "$local_title" | sed -E 's/^[^:]+: //')
    is_excluded "$local_title" && continue

    allday_schedule+="- ☀️ All Day: ${local_title}"$'\n'
    ((event_count++))
  fi
done <<< "$raw_schedule"

if [[ $event_count -eq 0 ]]; then
  if [[ "$rest_of_day" == true ]]; then
    echo "Nothing left on today's schedule!"
  else
    echo "No events scheduled for ${date_arg:-today}!"
  fi
  exit 0
fi

# --- Build timed entries (chronological), flagging overlaps and inserting free gaps ---
read -r work_start _ <<< "$(range_to_minutes "${WORK_START} - ${WORK_END}")"
read -r _ work_end <<< "$(range_to_minutes "${WORK_START} - ${WORK_END}")"
cursor=$work_start
if [[ "$rest_of_day" == true && $now_mins -gt $cursor ]]; then
  cursor=$now_mins
fi

timed_schedule=""
conflict_count=0
free_mins_total=0
b=0
n=${#timed_ranges[@]}
nb=${#busy_ranges[@]}

for ((i=0; i<n; i++)); do
  range="${timed_ranges[$i]}"
  title="${timed_titles[$i]}"
  read -r s_i e_i <<< "$(range_to_minutes "$range")"

  # Advance through busy blocks that start before this event, emitting gaps between them
  while [[ $b -lt $nb ]]; do
    read -r bs be <<< "$(range_to_minutes "${busy_ranges[$b]}")"
    [[ $bs -gt $s_i ]] && break
    gap=$(free_gap_entry "$cursor" "$bs" "$work_end")
    if [[ -n "$gap" ]]; then
      timed_schedule+="${gap}"$'\n'
      free_mins_total=$((free_mins_total + $(min "$bs" "$work_end") - cursor))
    fi
    [[ $be -gt $cursor ]] && cursor=$be
    ((b++))
  done

  overlaps=false
  for ((j=0; j<n; j++)); do
    [[ $i -eq $j ]] && continue
    read -r s_j e_j <<< "$(range_to_minutes "${timed_ranges[$j]}")"
    if [[ $s_i -lt $e_j && $s_j -lt $e_i ]]; then
      overlaps=true
      break
    fi
  done

  icon="📅"
  if [[ "$overlaps" == true ]]; then
    icon="⚠️"
    ((conflict_count++))
  fi

  timed_schedule+="- ${icon} ${range}: ${title}"$'\n'
done

# Remaining busy blocks (e.g. excluded events after the last meeting), then the end-of-day gap
while [[ $b -lt $nb ]]; do
  read -r bs be <<< "$(range_to_minutes "${busy_ranges[$b]}")"
  gap=$(free_gap_entry "$cursor" "$bs" "$work_end")
  if [[ -n "$gap" ]]; then
    timed_schedule+="${gap}"$'\n'
    free_mins_total=$((free_mins_total + $(min "$bs" "$work_end") - cursor))
  fi
  [[ $be -gt $cursor ]] && cursor=$be
  ((b++))
done
gap=$(free_gap_entry "$cursor" "$work_end" "$work_end")
if [[ -n "$gap" ]]; then
  timed_schedule+="${gap}"$'\n'
  free_mins_total=$((free_mins_total + work_end - cursor))
fi

# Plain list (no heading) so it nests under the bullet you paste into,
# e.g. the empty "-" under "## Timebox" in the Reflect daily template.
formatted_schedule="${allday_schedule}${timed_schedule}"
formatted_schedule="${formatted_schedule%$'\n'}"

# Copy the formatted schedule to clipboard (printf avoids echo -e emoji corruption)
safe_copy "$formatted_schedule"

# Display success message
extras=""
[[ $conflict_count -gt 0 ]] && extras+=" · ⚠️ ${conflict_count} overlapping"
[[ $free_mins_total -gt 0 ]] && extras+=" · 🟢 $(format_duration "$free_mins_total") free"
label="${date_arg:-today}"
[[ "$rest_of_day" == true ]] && label="rest of today"
echo "✅ ${event_count} event(s) for ${label} copied${extras}"
