#!/bin/sh
# Keep poster.jpg a recent still of what is on air, for the website to show in
# the player before anyone has pressed play. Every segment starts with a
# keyframe, so one still costs a single decoded frame of the newest segment,
# not a third encode.
#
# This loop must not exit: it shares a pod with the origin, and a container
# that is not running makes the whole pod unready, which takes the stream off
# the air. So no `set -e`; a still that fails is skipped.
#
# "once" makes one still and returns, for the tests.
set -u

output_dir=${OUTPUT_DIR:-/stream}
playlist=$output_dir/${STILL_RENDITION:-high}.m3u8
interval=${STILL_INTERVAL_SECONDS:-10}
max_age=${STILL_MAX_AGE_SECONDS:-60}
poster=$output_dir/poster.jpg
partial=$output_dir/.poster.partial.jpg

still() {
  segment=$(awk '!/^#/ && NF { segment=$0 } END { print segment }' "$playlist" 2>/dev/null)
  init=$(sed -n 's/^#EXT-X-MAP:URI="\([^"]*\)".*/\1/p' "$playlist" 2>/dev/null | tail -n 1)
  [ -n "$segment" ] && [ -n "$init" ] || return 1
  [ -s "$output_dir/$segment" ] && [ -s "$output_dir/$init" ] || return 1

  # A playlist that has stopped would give the same old frame a new date.
  modified=$(stat -c %Y "$playlist") || return 1
  [ $(($(date +%s) - modified)) -lt "$max_age" ] || return 1

  cat "$output_dir/$init" "$output_dir/$segment" |
    timeout 10 ffmpeg -hide_banner -nostats -loglevel error -y -threads 1 \
      -noautorotate -skip_frame nokey -i pipe:0 \
      -frames:v 1 -q:v 5 -f image2 -update 1 "$partial" || return 1
  [ -s "$partial" ] || return 1
  # Renamed into place, so Nginx never serves half a picture.
  mv -f "$partial" "$poster"
}

# No picture is better than one from a programme that ended long ago.
drop_stale() {
  [ -e "$poster" ] || return 0
  modified=$(stat -c %Y "$poster") || return 0
  [ $(($(date +%s) - modified)) -lt "$max_age" ] || rm -f "$poster"
}

# As the container's first process, a shell ignores TERM unless it asks for it,
# and the origin's Recreate rollout would wait out the whole grace period with
# the stream down. Waiting on a background sleep lets the trap run at once.
trap 'exit 0' TERM INT

while :; do
  still || drop_stale
  [ "${1:-}" != once ] || exit 0
  sleep "$interval" &
  wait $!
done
