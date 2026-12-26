#!/bin/sh
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM

for script in "$repo_dir"/scripts/*.sh; do
  sh -n "$script"
done

playlist_dir="$test_dir/playlist"
mkdir -p "$playlist_dir"

# write_playlist NAME N: point NAME.m3u8 at a fresh segment NAME-N.mp4.
write_playlist() {
  printf 'segment %s\n' "$2" > "$playlist_dir/$1-$2.mp4"
  printf '#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:%s\n#EXTINF:2.0,\n%s-%s.mp4\n' \
    "$2" "$1" "$2" > "$playlist_dir/$1.m3u8"
}

for rendition in audio high; do
  write_playlist "$rendition" 1
done

PLAYLIST_PATHS="$playlist_dir/audio.m3u8 $playlist_dir/high.m3u8"
PLAYLIST_MAX_AGE_SECONDS=30
HEALTH_STATE_PATH="$test_dir/playlist.state"
export PLAYLIST_PATHS PLAYLIST_MAX_AGE_SECONDS HEALTH_STATE_PATH

sh "$repo_dir/scripts/playlist-healthcheck.sh" ready
sh "$repo_dir/scripts/playlist-healthcheck.sh" live

printf 'audio-1.mp4 1\n' > "$HEALTH_STATE_PATH.audio"
printf 'high-1.mp4 1\n' > "$HEALTH_STATE_PATH.high"
if sh "$repo_dir/scripts/playlist-healthcheck.sh" live; then
  echo 'unchanged playlists unexpectedly passed liveness' >&2
  exit 1
fi

# Audio advancing alone must not hide a stalled video rendition.
write_playlist audio 2
if sh "$repo_dir/scripts/playlist-healthcheck.sh" live; then
  echo 'stalled video playlist unexpectedly passed liveness' >&2
  exit 1
fi

write_playlist audio 3
write_playlist high 2
sh "$repo_dir/scripts/playlist-healthcheck.sh" live

# write_dated_playlist NAME N OFFSET: like write_playlist, with the segment's
# program date time OFFSET seconds from now (segment is 2 s long).
write_dated_playlist() {
  start=$(( $(date +%s) + $3 - 2 ))
  pdt=$(date -u -d "@$start" '+%Y-%m-%dT%H:%M:%S.500+0000')
  printf 'segment %s\n' "$2" > "$playlist_dir/$1-$2.mp4"
  printf '#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:%s\n#EXT-X-PROGRAM-DATE-TIME:%s\n#EXTINF:2.000000,\n%s-%s.mp4\n' \
    "$2" "$pdt" "$1" "$2" > "$playlist_dir/$1.m3u8"
}

# In step with each other and with the clock.
write_dated_playlist audio 10 0
write_dated_playlist high 10 1
sh "$repo_dir/scripts/playlist-healthcheck.sh" live
sh "$repo_dir/scripts/playlist-healthcheck.sh" ready

# Both advancing, but audio 16 minutes behind video: the 2026-11-13 wedge.
write_dated_playlist audio 11 -982
write_dated_playlist high 11 0
if sh "$repo_dir/scripts/playlist-healthcheck.sh" live; then
  echo 'renditions 16 minutes apart unexpectedly passed liveness' >&2
  exit 1
fi
# Readiness does not judge sync: a failing liveness probe restarts FFmpeg.
sh "$repo_dir/scripts/playlist-healthcheck.sh" ready

# In step with each other, but far behind the wall clock.
write_dated_playlist audio 12 -4740
write_dated_playlist high 12 -4740
if sh "$repo_dir/scripts/playlist-healthcheck.sh" live; then
  echo 'renditions 79 minutes behind the clock unexpectedly passed liveness' >&2
  exit 1
fi

# Offsets written as Z and +00:00 parse the same way.
write_dated_playlist audio 13 0
sed -i.bak 's/+0000$/Z/' "$playlist_dir/audio.m3u8"
write_dated_playlist high 13 0
sed -i.bak 's/+0000$/+00:00/' "$playlist_dir/high.m3u8"
sh "$repo_dir/scripts/playlist-healthcheck.sh" live

# A non-UTC offset is honoured: 19:00+0200 is 17:00Z.
start=$(( $(date +%s) - 2 ))
local_pdt=$(date -u -d "@$((start + 7200))" '+%Y-%m-%dT%H:%M:%S.500+0200')
write_dated_playlist audio 14 0
write_dated_playlist high 14 0
sed -i.bak "s/^#EXT-X-PROGRAM-DATE-TIME:.*/#EXT-X-PROGRAM-DATE-TIME:$local_pdt/" "$playlist_dir/high.m3u8"
sh "$repo_dir/scripts/playlist-healthcheck.sh" live

snmp_file="$test_dir/snmp"
cubemap_state="$test_dir/cubemap.state"
cat > "$snmp_file" <<'EOF'
Udp: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors SndbufErrors InCsumErrors IgnoredMulti MemErrors
Udp: 100 0 0 0 0 0 0 0 0
EOF
CUBEMAP_INPUT_MAX_AGE_SECONDS=30
CUBEMAP_HEALTH_STATE_PATH="$cubemap_state"
CUBEMAP_SNMP_FILE="$snmp_file"
export CUBEMAP_INPUT_MAX_AGE_SECONDS CUBEMAP_HEALTH_STATE_PATH CUBEMAP_SNMP_FILE

if sh "$repo_dir/scripts/cubemap-input-healthcheck.sh"; then
  echo 'Cubemap passed readiness before observing a datagram' >&2
  exit 1
fi

cat > "$snmp_file" <<'EOF'
Udp: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors SndbufErrors InCsumErrors IgnoredMulti MemErrors
Udp: 101 0 0 0 0 0 0 0 0
EOF
sh "$repo_dir/scripts/cubemap-input-healthcheck.sh"
sh "$repo_dir/scripts/cubemap-input-healthcheck.sh"

printf '101 1\n' > "$cubemap_state"
if sh "$repo_dir/scripts/cubemap-input-healthcheck.sh"; then
  echo 'stale Cubemap input unexpectedly passed readiness' >&2
  exit 1
fi

ffmpeg_dir="$test_dir/ffmpeg"
mkdir -p "$ffmpeg_dir/bin" "$ffmpeg_dir/output"
cat > "$ffmpeg_dir/bin/ffmpeg" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$FFMPEG_ARGS_FILE"
EOF
chmod 0755 "$ffmpeg_dir/bin/ffmpeg"
printf 'stale manifest\n' > "$ffmpeg_dir/output/index.m3u8"
printf 'stale manifest\n' > "$ffmpeg_dir/output/audio.m3u8"
printf 'stale init\n' > "$ffmpeg_dir/output/audio-init.mp4"
printf 'stale segment\n' > "$ffmpeg_dir/output/audio-1.m4s"

OUTPUT_DIR="$ffmpeg_dir/output"
FFMPEG_ARGS_FILE="$ffmpeg_dir/arguments"
PATH="$ffmpeg_dir/bin:$PATH"
export OUTPUT_DIR FFMPEG_ARGS_FILE PATH

sh "$repo_dir/scripts/run-ffmpeg.sh" -hls_start_number_source epoch
[ ! -e "$ffmpeg_dir/output/index.m3u8" ]
[ ! -e "$ffmpeg_dir/output/audio.m3u8" ]
[ ! -e "$ffmpeg_dir/output/audio-init.mp4" ]
[ ! -e "$ffmpeg_dir/output/audio-1.m4s" ]
grep -q '^-hls_start_number_source$' "$FFMPEG_ARGS_FILE"
grep -q '^epoch$' "$FFMPEG_ARGS_FILE"

# Stills: a new picture from the newest segment, none once the stream is old,
# and a failing decoder neither replaces a good picture nor ends the loop.
stills_dir="$test_dir/stills"
mkdir -p "$stills_dir/bin" "$stills_dir/output"
cat > "$stills_dir/bin/ffmpeg" <<'EOF'
#!/bin/sh
[ -z "${STILLS_FFMPEG_FAILS:-}" ] || exit 1
for last; do :; done
cat > "$last"
EOF
chmod 0755 "$stills_dir/bin/ffmpeg"
printf '#EXTM3U\n#EXT-X-MAP:URI="high-init.mp4"\n#EXTINF:2.0,\nhigh-1.m4s\n#EXTINF:2.0,\nhigh-2.m4s\n' \
  > "$stills_dir/output/high.m3u8"
printf 'init ' > "$stills_dir/output/high-init.mp4"
printf 'old' > "$stills_dir/output/high-1.m4s"
printf 'new' > "$stills_dir/output/high-2.m4s"
run_stills() {
  OUTPUT_DIR="$stills_dir/output" PATH="$stills_dir/bin:$PATH" sh "$repo_dir/scripts/run-stills.sh" once
}
run_stills
[ "$(cat "$stills_dir/output/poster.jpg")" = 'init new' ] || { echo 'still is not of the newest segment' >&2; exit 1; }
STILLS_FFMPEG_FAILS=1 run_stills
[ -s "$stills_dir/output/poster.jpg" ] || { echo 'a failed still removed a fresh picture' >&2; exit 1; }
touch -d '@'"$(( $(date +%s) - 300 ))" "$stills_dir/output/high.m3u8" "$stills_dir/output/poster.jpg"
run_stills
[ ! -e "$stills_dir/output/poster.jpg" ] || { echo 'a stopped stream kept its old picture' >&2; exit 1; }

# Told to stop, it stops at once: the next origin waits for this pod to end.
OUTPUT_DIR="$stills_dir/output" PATH="$stills_dir/bin:$PATH" STILL_INTERVAL_SECONDS=20 \
  sh "$repo_dir/scripts/run-stills.sh" &
stills_pid=$!
sleep 1
asked=$(date +%s)
kill -TERM "$stills_pid"
wait "$stills_pid"
[ $(($(date +%s) - asked)) -le 2 ] || { echo 'stills took too long to stop' >&2; exit 1; }

echo 'script tests passed'

# Air log janitor: deletes segments past the retention and the folders they
# leave empty, keeps recent ones.
airlog_dir="$test_dir/airlog"
mkdir -p "$airlog_dir/2026-11-01/10" "$airlog_dir/2026-11-25/16"
old="$airlog_dir/2026-11-01/10/20261101T100000Z.ts"
new="$airlog_dir/2026-11-25/16/20261125T160000Z.ts"
: > "$old"
: > "$new"
touch -d '@'"$(( $(date +%s) - 9 * 86400 ))" "$old"
AIRLOG_DIR="$airlog_dir" AIRLOG_RETENTION_DAYS=7 sh "$repo_dir/scripts/airlog-janitor.sh" once
[ ! -e "$old" ] || { echo 'janitor kept an expired segment' >&2; exit 1; }
[ ! -d "$airlog_dir/2026-11-01" ] || { echo 'janitor kept an empty day folder' >&2; exit 1; }
[ -e "$new" ] || { echo 'janitor deleted a recent segment' >&2; exit 1; }

# Air log liveness follows live.m3u8's age.
printf '#EXTM3U\n' > "$airlog_dir/live.m3u8"
AIRLOG_DIR="$airlog_dir" sh "$repo_dir/scripts/airlog-healthcheck.sh"
touch -d '@'"$(( $(date +%s) - 300 ))" "$airlog_dir/live.m3u8"
if AIRLOG_DIR="$airlog_dir" AIRLOG_MAX_AGE_SECONDS=60 sh "$repo_dir/scripts/airlog-healthcheck.sh" 2>/dev/null; then
  echo 'stale air log playlist unexpectedly passed liveness' >&2
  exit 1
fi
