#!/bin/bash
# vidcopy: copy videos from an Android phone (over adb) into
# ~/Movies/vidcopy/<yyyy-mm-dd>/, by the day each video was recorded.
#
# Run by the VidCopy Spoon when the phone is plugged in; safe to run by hand too.
# `vidcopy.sh --dry-run` lists what would be copied/deleted and changes nothing.
#
# Settings: copy vidcopy.conf.example to vidcopy.conf (next to this script).
# By default it only copies. Optional, off by default:
# - DELETE_FROM_PHONE: delete each video from the phone, only after the copy is
#   verified (same size as on the phone). Also deletes clips <= MIN_DURATION_MS
#   without copying them.
# - CONVERT: make a constant-frame-rate H.264 copy of each for video editors
#   (<name>-30fps.mp4, the same naming Kdenlive uses).
# - TRASH_ORIGINAL: then move the original to the Trash, once the converted copy
#   is verified.
#
# - Videos already copied are remembered in $MANIFEST, so moving or deleting
#   the copies won't cause them to be copied again.
# - Converting happens after all copying, so the phone can be unplugged; an
#   interrupted conversion is picked up again on the next run.

set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

# Defaults; override them in vidcopy.conf, not here.
DEST_ROOT="$HOME/Movies/vidcopy"
DATE_FMT="%Y-%m-%d"             # folder name; '/' can't be used in folder names
SINCE="1970-01-01 00:00:00"     # only videos recorded after this moment
PACKAGES="'com.google.android.GoogleCamera'"  # camera apps to copy from
DELETE_FROM_PHONE=0             # delete each video from the phone once safely copied
MIN_DURATION_MS=1000            # skip clips this short or shorter (deleted if DELETE_FROM_PHONE=1)
CONVERT=0                       # make a constant-frame-rate copy for video editors (needs ffmpeg)
TRASH_ORIGINAL=0                # then move the original to the Trash, once the copy is verified

CONF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/vidcopy.conf"
if [[ -f $CONF ]]; then
  source "$CONF" || { echo "vidcopy: error in $CONF" >&2; exit 1; }
fi

STATE_DIR="$HOME/.local/state/vidcopy"
MANIFEST="$STATE_DIR/copied.txt"
QUEUE="$STATE_DIR/convert-queue.txt"
LOG="$STATE_DIR/vidcopy.log"
LOCK="$STATE_DIR/lock"
CLOCK="$STATE_DIR/convert-lock"
STATUS="$STATE_DIR/status"      # live progress, read by init.lua

DRY_RUN=0; [[ ${1:-} == --dry-run ]] && DRY_RUN=1

mkdir -p "$STATE_DIR"
touch "$MANIFEST" "$QUEUE"
(( DRY_RUN )) || exec >>"$LOG" 2>&1

log()    { echo "$(date '+%F %T') $*"; }
notify() { osascript -e "display notification \"$1\" with title \"vidcopy\"" >/dev/null 2>&1 || true; }
mb()     { awk -v b="$1" 'BEGIN { if (b >= 1e9) printf "%.1f GB", b/1e9; else printf "%.0f MB", b/1e6 }'; }
frac()   { awk -v a="$1" -v b="$2" 'BEGIN { f = (b > 0) ? a/b : 0; if (f > 1) f = 1; printf "%.3f", f }'; }

# Progress for the Hammerspoon panel: one tab-separated line of
# title, detail, fraction done (0-1).
set_status() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >"$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"; }

# Take a lock directory; a lock left by a process that's no longer running is reclaimed.
take_lock() {
  if ! mkdir "$1" 2>/dev/null; then
    local pid; pid=$(cat "$1/pid" 2>/dev/null)
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then return 1; fi
    rm -rf "$1"; mkdir "$1" 2>/dev/null || return 1
  fi
  echo $$ >"$1/pid"
}
drop_lock() { rm -rf "$1"; }

command -v adb >/dev/null || { log "adb not found"; notify "adb not found. Install it with: brew install --cask android-platform-tools"; exit 1; }
if (( CONVERT )) && ! { command -v ffmpeg && command -v ffprobe; } >/dev/null; then
  log "ffmpeg not found, not converting"; notify "ffmpeg not found, so videos won't be converted. Install it with: brew install ffmpeg"
  CONVERT=0
fi

# ---------------------------------------------------------------- converting

# Make <name>-<fps>fps.mp4: constant frame rate H.264 (hardware encoder) + AAC.
convert_one() {
  local in=$1 info codec rfr afr dur vbr fbr kbps fps out prog pid us rc
  [[ -f $in ]] || { log "convert: gone, skipping: $in"; return 0; }
  info=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,r_frame_rate,avg_frame_rate,bit_rate:format=duration,bit_rate \
    -of default=nw=1 "$in")
  codec=$(sed -n 's/^codec_name=//p' <<<"$info")
  rfr=$(sed -n 's/^r_frame_rate=//p' <<<"$info")
  afr=$(sed -n 's/^avg_frame_rate=//p' <<<"$info")
  dur=$(sed -n 's/^duration=//p' <<<"$info")
  vbr=$(sed -n 's/^bit_rate=//p' <<<"$info" | head -1)   # video stream
  fbr=$(sed -n 's/^bit_rate=//p' <<<"$info" | tail -1)   # whole file (fallback)
  if [[ -z $rfr || $rfr == 0/0 ]]; then log "convert: can't read $in"; return 1; fi
  if [[ $codec == h264 && $rfr == "$afr" ]]; then log "convert: already constant-rate H.264: $in"; return 0; fi

  # Bitrate from the source: H.264 needs ~2x HEVC's bitrate for the same
  # quality, and an editing copy should lose as little as possible.
  [[ $vbr =~ ^[0-9]+$ ]] || vbr=$fbr
  [[ $vbr =~ ^[0-9]+$ ]] || vbr=50000000
  kbps=$(awk -v b="$vbr" -v c="$codec" 'BEGIN { printf "%d", b * (c == "hevc" ? 2 : 1.5) / 1000 }')

  # Target rate: phone video is variable-frame-rate, and r_frame_rate is
  # unreliable for it (e.g. 90000/1, the timebase, or 359/12). Use the real
  # average rate, snapped to the nearest standard rate Kdenlive has a profile
  # for. (A 90000 fps target makes ffmpeg duplicate every frame ~3000x and
  # effectively never finish.)
  fps=$(awk -v a="$afr" -v r="$rfr" 'BEGIN {
    split(a, p, "/"); f = (p[2] > 0) ? p[1]/p[2] : 0
    if (f <= 0) { split(r, p, "/"); f = (p[2] > 0) ? p[1]/p[2] : 0 }
    n = split("24 25 30 48 50 60 90 120 240", s, " "); best = 30
    if (f > 0) for (i = 1; i <= n; i++) if ((d = (f > s[i] ? f - s[i] : s[i] - f)) < bd || i == 1) { bd = d; best = s[i] }
    print best }')
  out="${in%.*}-${fps}fps.mp4"
  [[ -e $out ]] && { log "convert: exists: $out"; return 0; }

  log "convert $in -> $out ($((kbps / 1000)) Mbps)"
  prog="$STATE_DIR/ffmpeg-progress"; : >"$prog"
  ffmpeg -nostdin -v error -y -i "$in" -map 0:v:0 -map '0:a?' \
    -c:v h264_videotoolbox -b:v "${kbps}k" -profile:v high -pix_fmt yuvj420p \
    -fps_mode cfr -r "$fps" -c:a aac -b:a 192k \
    -map_metadata 0 -movflags +faststart+use_metadata_tags -progress "$prog" -f mp4 "$out.part" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    us=$(grep '^out_time_us=[0-9]' "$prog" | tail -1 | cut -d= -f2)
    set_status "Converting · $CONV_I of $CONV_N" \
      "$(basename "$in")  →  ${fps} fps" "$(frac "${us:-0}" "$(awk -v d="$dur" 'BEGIN { print d * 1e6 }')")"
    sleep 0.5
  done
  wait "$pid"; rc=$?
  rm -f "$prog"
  if (( rc == 0 )) && [[ -s $out.part ]]; then
    mv "$out.part" "$out"; touch -r "$in" "$out"
    (( TRASH_ORIGINAL )) && trash_original "$in" "$out" "$fps" "$dur"
    return 0
  fi
  rm -f "$out.part"; log "convert FAILED ($rc): $in"; return 1
}

# Move the original to the Trash, but only if the converted copy is the
# requested frame rate and as long as the original (within 1 s).
trash_original() {
  local in=$1 out=$2 fps=$3 dur=$4 orate odur
  orate=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$out")
  odur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$out")
  if [[ $orate != "$fps/1" ]] || ! awk -v a="$dur" -v b="$odur" 'BEGIN { d = a - b; exit !(b > 0 && d < 1 && d > -1) }'; then
    log "kept original, copy didn't verify (rate $orate, ${odur}s vs ${dur}s): $in"; return 1
  fi
  if trash "$in"; then log "moved original to Trash: $in"; else log "could not trash original: $in"; return 1; fi
}

# Work through the queue; only one converter at a time (it re-reads the queue,
# so videos copied by a later run while it works get converted too).
convert_queue() {
  (( CONVERT )) || return 0
  take_lock "$CLOCK" || { log "converter already running"; return 0; }
  local done_n=0 fail_n=0 file
  CONV_I=0
  while file=$(head -1 "$QUEUE") && [[ -n $file ]]; do
    CONV_I=$((CONV_I + 1)); CONV_N=$((CONV_I - 1 + $(grep -c . "$QUEUE")))
    if convert_one "$file"; then done_n=$((done_n + 1)); else fail_n=$((fail_n + 1)); fi
    grep -vFx -- "$file" "$QUEUE" >"$QUEUE.tmp"; mv "$QUEUE.tmp" "$QUEUE"
  done
  rm -f "$STATUS"
  drop_lock "$CLOCK"
  if (( done_n || fail_n )); then
    local s="Converted $done_n video(s)"
    (( fail_n )) && s+=", $fail_n failed (see $LOG)"
    log "$s"; notify "$s"
  fi
}

# ------------------------------------------------------------------- copying

# One copy run at a time (USB events can fire several times per plug-in).
take_lock "$LOCK" || { log "already running"; exit 0; }
trap 'rm -f "$STATUS" "$STATUS.tmp"; [[ $(cat "$LOCK/pid" 2>/dev/null) == $$ ]] && drop_lock "$LOCK"; [[ $(cat "$CLOCK/pid" 2>/dev/null) == $$ ]] && drop_lock "$CLOCK"' EXIT

# Wait up to 30s for an authorized device.
serial=""
for _ in $(seq 30); do
  serial=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
  [[ -n $serial ]] && break
  sleep 1
done
if [[ -z $serial ]]; then
  if adb devices | grep -q unauthorized; then
    log "device unauthorized"; notify "Unlock the phone and allow USB debugging, then replug."
  else
    log "no device"
  fi
  (( DRY_RUN )) || { drop_lock "$LOCK"; convert_queue; }   # finish leftover conversions
  exit 0
fi
A=(adb -s "$serial")
log "device $serial"

since_epoch=$(date -j -f "%Y-%m-%d %H:%M:%S" "$SINCE" +%s)

# Delete a video from the phone (file + MediaStore entry), verify it's gone.
delete_remote() {
  local src=$1
  "${A[@]}" shell "content delete --uri content://media/external/video/media --where \"_data='$src'\"" </dev/null >/dev/null
  if "${A[@]}" shell "[ -e '$src' ]" </dev/null; then
    "${A[@]}" shell "rm -f '$src' && am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d 'file://$src'" </dev/null >/dev/null
  fi
  if "${A[@]}" shell "[ -e '$src' ]" </dev/null; then
    log "could not delete from phone: $src"; return 1
  fi
  log "deleted from phone: $src"
}

# Ask MediaStore for videos made by the camera apps.
rows=$("${A[@]}" shell "content query --uri content://media/external/video/media \
  --projection _data:datetaken:date_modified:_size:duration \
  --where \"owner_package_name IN ($PACKAGES)\"" </dev/null | tr -d '\r')

copied=0; failed=0; bytes=0; deleted=0; short=0
P_SRC=(); P_SIZE=(); P_DEST=(); P_KEY=()    # videos still to copy
S_SRC=(); S_DUR=()                          # too short: delete without copying
D_SRC=()                                    # already copied: just delete

# Pass 1: work out what needs copying.
re='_data=(.*), datetaken=([^,]*), date_modified=([^,]*), _size=([0-9]+), duration=([^,]*)$'
while IFS= read -r line <&3; do
  [[ $line =~ $re ]] || continue
  src=${BASH_REMATCH[1]}; taken=${BASH_REMATCH[2]}; mod=${BASH_REMATCH[3]}
  size=${BASH_REMATCH[4]}; dur=${BASH_REMATCH[5]}

  # Recording time: datetaken (ms) if present, else date_modified (s).
  if [[ $taken =~ ^[0-9]+$ ]]; then ts=$((taken / 1000)); else ts=$mod; fi
  [[ $ts =~ ^[0-9]+$ ]] || { log "no date for $src, skipping"; continue; }
  (( ts < since_epoch )) && continue

  if [[ $dur =~ ^[0-9]+$ ]] && (( dur <= MIN_DURATION_MS )); then
    S_SRC+=("$src"); S_DUR+=("$dur"); continue
  fi

  key="$src|$size"
  if grep -Fxq -- "$key" "$MANIFEST"; then
    # Copied on an earlier run (e.g. before deleting was turned on).
    D_SRC+=("$src"); continue
  fi

  day=$(date -r "$ts" +"$DATE_FMT")
  dest="$DEST_ROOT/$day/$(basename "$src")"

  if [[ -e $dest ]]; then
    if [[ $(stat -f %z "$dest") == "$size" ]]; then
      (( DRY_RUN )) || echo "$key" >>"$MANIFEST"
      D_SRC+=("$src"); continue
    fi
    log "exists with different size, skipping: $dest"; continue
  fi

  P_SRC+=("$src"); P_SIZE+=("$size"); P_DEST+=("$dest"); P_KEY+=("$key")
done 3<<<"$rows"

if (( DRY_RUN )); then
  then_delete=""; short_action="skip"
  (( DELETE_FROM_PHONE )) && then_delete=", then delete from the phone" && short_action="delete from the phone without copying"
  echo "Would copy$then_delete (${#P_SRC[@]} videos):"
  for ((i = 0; i < ${#P_SRC[@]}; i++)); do
    printf '  %6s MB  %s -> %s\n' $((P_SIZE[i] / 1048576)) "$(basename "${P_SRC[i]}")" "${P_DEST[i]#$DEST_ROOT/}"
  done
  echo "Would $short_action, <= ${MIN_DURATION_MS} ms (${#S_SRC[@]} videos):"
  for ((i = 0; i < ${#S_SRC[@]}; i++)); do
    printf '  %6s ms  %s\n' "${S_DUR[i]}" "$(basename "${S_SRC[i]}")"
  done
  if (( DELETE_FROM_PHONE )); then
    echo "Would delete from the phone, already copied on an earlier run (${#D_SRC[@]} videos):"
    for ((i = 0; i < ${#D_SRC[@]}; i++)); do printf '  %s\n' "$(basename "${D_SRC[i]}")"; done
  fi
  exit 0
fi

# Already copied, e.g. before deleting was turned on.
for ((i = 0; i < ${#D_SRC[@]}; i++)); do
  (( DELETE_FROM_PHONE )) && delete_remote "${D_SRC[i]}" && deleted=$((deleted + 1))
done

# Too-short clips: just delete.
for ((i = 0; i < ${#S_SRC[@]}; i++)); do
  log "too short (${S_DUR[i]} ms), not copying: ${S_SRC[i]}"
  (( DELETE_FROM_PHONE )) && delete_remote "${S_SRC[i]}" && short=$((short + 1))
done

# Pass 2: copy, showing progress in the Hammerspoon panel.
n=${#P_SRC[@]}
for ((i = 0; i < n; i++)); do
  src=${P_SRC[i]}; size=${P_SIZE[i]}; dest=${P_DEST[i]}; key=${P_KEY[i]}
  name=$(basename "$src")
  mkdir -p "$(dirname "$dest")"

  log "copy $src -> $dest"
  "${A[@]}" pull -a "$src" "$dest.part" </dev/null >/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    got=$(stat -f %z "$dest.part" 2>/dev/null || echo 0)
    set_status "Copying from phone · $((i + 1)) of $n" "$name   $(mb "$got") / $(mb "$size")" "$(frac "$got" "$size")"
    sleep 0.5
  done
  if wait "$pid" && [[ $(stat -f %z "$dest.part" 2>/dev/null) == "$size" ]]; then
    mv "$dest.part" "$dest"
    echo "$key" >>"$MANIFEST"
    (( CONVERT )) && echo "$dest" >>"$QUEUE"
    copied=$((copied + 1)); bytes=$((bytes + size))
    (( DELETE_FROM_PHONE )) && delete_remote "$src" && deleted=$((deleted + 1))
  else
    rm -f "$dest.part"
    log "FAILED $src"; failed=$((failed + 1))
  fi
done
rm -f "$STATUS"

summary="Copied $copied video(s), $(mb "$bytes"); deleted $deleted from phone"
(( short )) && summary+="; deleted $short too-short clip(s)"
(( failed )) && summary+=", $failed failed (see $LOG)"
(( CONVERT && copied )) && summary+=". Converting…"
log "$summary"
(( copied || failed || deleted || short )) && notify "$summary"

# Copying is done: let a new plug-in copy again while we convert.
drop_lock "$LOCK"
convert_queue
exit 0
