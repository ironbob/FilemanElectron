#!/usr/bin/env bash
# Rebuilds the bundled 4K HEVC MKV fixture used by the MPVKit Phase 0 POC.
set -euo pipefail

NATIVE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$NATIVE_ROOT/apps/macos/Resources/Samples"
TMP_DIR="${TMPDIR:-/tmp}/fileman-poc-assets"
mkdir -p "$OUT_DIR" "$TMP_DIR"

if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "ffmpeg is required to regenerate the POC fixture." >&2
  exit 1
fi

cat > "$TMP_DIR/subs.srt" <<'SRT'
1
00:00:00,400 --> 00:00:04,000
Fileman Native · MPVKit 4K HEVC

2
00:00:04,200 --> 00:00:08,200
Liquid Glass Controls · Audio Tracks · Subtitles

3
00:00:08,500 --> 00:00:11,800
Hardware Decode · FilemanCore Mock Sample
SRT

echo "→ Generating 4K HEVC video stream (libx265)..."
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "gradients=s=3840x2160:r=30:c0=0x061826:c1=0x0E5A70:c2=0xE8A65C:c3=0x1B3D6B:n=4:type=spiral:speed=0.035:d=12" \
  -t 12 -c:v libx265 -preset ultrafast -threads 4 -x265-params "log-level=error:pools=4" \
  -crf 25 -pix_fmt yuv420p -tag:v hvc1 -r 30 "$TMP_DIR/v4k.mkv"

echo "→ Generating two AAC audio tracks..."
ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=220:sample_rate=48000:duration=12" -c:a aac -b:a 128k -ac 2 "$TMP_DIR/a1.m4a"
ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=330:sample_rate=48000:duration=12" -c:a aac -b:a 128k -ac 2 "$TMP_DIR/a2.m4a"

echo "→ Muxing MKV with embedded subtitles..."
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -i "$TMP_DIR/v4k.mkv" -i "$TMP_DIR/a1.m4a" -i "$TMP_DIR/a2.m4a" -i "$TMP_DIR/subs.srt" \
  -map 0:v:0 -map 1:a:0 -map 2:a:0 -map 3:s:0 \
  -c:v copy -c:a copy -c:s srt \
  -metadata:s:a:0 title="Main Audio · Stereo" -metadata:s:a:0 language=eng \
  -metadata:s:a:1 title="Director Commentary" -metadata:s:a:1 language=eng \
  -metadata:s:s:0 title="中文（简体）" -metadata:s:s:0 language=zho \
  -metadata title="Coastline 4K HEVC" -shortest \
  "$OUT_DIR/coastline-4k-hevc.mkv"

ls -lh "$OUT_DIR/coastline-4k-hevc.mkv"
