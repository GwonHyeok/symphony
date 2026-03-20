#!/bin/bash
set -euo pipefail

WORKDIR="/Users/ghyeok/code/symphony-workspaces/GHY-7"
cd "$WORKDIR"

rm -rf text_overlays segments
mkdir -p text_overlays segments

FONT="/System/Library/Fonts/AppleSDGothicNeo.ttc"

###############################################################################
# Step 1: Extract BGM from benchmark (first 15 seconds)
###############################################################################
echo "=== Step 1: Extract BGM ==="
ffmpeg -y -i benchmark_tiktok.mp4 -t 15 -vn -acodec aac -b:a 128k benchmark_bgm_15s.aac 2>/dev/null

###############################################################################
# Step 2: Create text overlay PNGs
###############################################################################
echo "=== Step 2: Generate text overlays ==="

# Subtitle timeline: "start|end|text|color|src_start"
# src_start = which second of source video to use (creates jump cuts)
declare -a SUBS=(
  "0.0|0.7|잠깐잠깐!|yellow|0"
  "0.7|1.2|산책할 때|white|2"
  "1.2|1.7|혹시|white|5"
  "1.7|2.3|이러시나요?|white|8"
  "2.3|3.0|강아지|yellow|10"
  "3.0|3.7|산책시킬 때|yellow|12"
  "3.7|4.4|안되는 행동|yellow|14"
  "4.4|5.5|3가지!|large|16"
  "5.5|7.0|1. 리드줄 너무 짧게|white|0"
  "7.0|8.0|강아지가|white|3"
  "8.0|9.0|자유롭게|white|6"
  "9.0|10.5|2. 산책 중 핸드폰|white|18"
  "10.5|11.5|위험해요!|yellow|20"
  "11.5|13.0|3. 간식 안 챙기기|white|22"
  "13.0|14.0|산책은|white|25"
  "14.0|15.0|최고!|yellow|28"
)

for i in $(seq 0 $((${#SUBS[@]} - 1))); do
  sub="${SUBS[$i]}"
  IFS='|' read -r start end text color src_start <<< "$sub"
  outfile="text_overlays/text_$(printf '%03d' $i).png"

  fill="#FFFFFF"
  fontsize=72
  sw=5

  case "$color" in
    yellow) fill="#FFE500" ;;
    large)
      fill="#FFFFFF"
      fontsize=140
      sw=8
      ;;
  esac

  magick -size 1080x1920 "xc:rgba(0,0,0,0)" \
    -font "$FONT" -pointsize "$fontsize" \
    -gravity South \
    -fill "$fill" -stroke black -strokewidth "$sw" \
    -annotate +0+550 "$text" \
    -stroke none -fill "$fill" \
    -annotate +0+550 "$text" \
    "PNG32:$outfile"

  echo "  [$i] $text ($color)"
done

###############################################################################
# Step 3: Cut source video into segments (jump cuts like benchmark)
###############################################################################
echo "=== Step 3: Create jump-cut segments ==="

# Create individual clips from source video at different timestamps
for i in $(seq 0 $((${#SUBS[@]} - 1))); do
  sub="${SUBS[$i]}"
  IFS='|' read -r start end text color src_start <<< "$sub"

  duration=$(python3 -c "print(f'{$end - $start:.3f}')")
  seg_file="segments/seg_$(printf '%03d' $i).mp4"

  ffmpeg -y -ss "$src_start" -i source_video.mov \
    -vf "scale=1080:1920:force_original_aspect_ratio=increase,crop=1080:1920,eq=saturation=1.3:brightness=0.03:contrast=1.1" \
    -t "$duration" -r 30 -c:v libx264 -preset fast -crf 18 -an \
    "$seg_file" 2>/dev/null

  echo "  seg[$i]: src@${src_start}s, dur=${duration}s"
done

###############################################################################
# Step 4: Concatenate segments
###############################################################################
echo "=== Step 4: Concatenate jump-cut segments ==="

# Create concat list
> segments/concat.txt
for i in $(seq 0 $((${#SUBS[@]} - 1))); do
  echo "file 'seg_$(printf '%03d' $i).mp4'" >> segments/concat.txt
done

ffmpeg -y -f concat -safe 0 -i segments/concat.txt \
  -c:v libx264 -preset fast -crf 18 -r 30 -an \
  source_jumpcut.mp4 2>/dev/null
echo "Jump-cut base video created"

###############################################################################
# Step 5: Overlay text + BGM onto jump-cut video
###############################################################################
echo "=== Step 5: Final render with text overlays + BGM ==="

INPUT_ARGS="-i source_jumpcut.mp4"
for i in $(seq 0 $((${#SUBS[@]} - 1))); do
  INPUT_ARGS="$INPUT_ARGS -i text_overlays/text_$(printf '%03d' $i).png"
done
BGM_IDX=$((${#SUBS[@]} + 1))
INPUT_ARGS="$INPUT_ARGS -i benchmark_bgm_15s.aac"

FILTER_CHAIN=""
PREV="[0:v]"

for i in $(seq 0 $((${#SUBS[@]} - 1))); do
  sub="${SUBS[$i]}"
  IFS='|' read -r start end text color src_start <<< "$sub"
  INPUT_N=$((i + 1))
  OUT_LABEL="[v${i}]"
  FILTER_CHAIN="${FILTER_CHAIN}${PREV}[${INPUT_N}:v]overlay=0:0:enable='between(t,${start},${end})'${OUT_LABEL};"
  PREV="${OUT_LABEL}"
done

FILTER_CHAIN="${FILTER_CHAIN%;}"

ffmpeg -y $INPUT_ARGS \
  -filter_complex "${FILTER_CHAIN}" \
  -map "${PREV}" -map "${BGM_IDX}:a" \
  -c:v libx264 -preset medium -crf 23 -r 30 \
  -c:a aac -b:a 128k \
  -t 15 -shortest \
  -movflags +faststart \
  output_shortform.mp4 2>/dev/null

echo ""
echo "=== BUILD COMPLETE ==="
ffprobe -v quiet -print_format json -show_format -show_streams output_shortform.mp4 | python3 -c "
import json,sys
d = json.load(sys.stdin)
vs = [s for s in d['streams'] if s['codec_type']=='video'][0]
a_s = [s for s in d['streams'] if s['codec_type']=='audio'][0]
fmt = d['format']
print(f'Resolution: {vs[\"width\"]}x{vs[\"height\"]}')
print(f'Duration: {fmt[\"duration\"]}s')
print(f'Video: {vs[\"codec_name\"]}, {vs[\"r_frame_rate\"]} fps')
print(f'Audio: {a_s[\"codec_name\"]}, {a_s[\"sample_rate\"]}Hz')
print(f'Size: {int(fmt[\"size\"])/1024/1024:.1f}MB')
"
