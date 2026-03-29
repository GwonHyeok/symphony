#!/bin/bash
set -euo pipefail

###############################################################################
# Shortform Video Builder v3 — Voice-cloned narration + BGM separation
#
# Requirements:
#   - ffmpeg, ffprobe, ImageMagick (magick)
#   - Pre-generated TTS clips in tts_clips/ (via fish-audio voice cloning)
#   - Separated BGM in separated/htdemucs/benchmark_audio/no_vocals.wav
#   - Source video: ~/Downloads/IMG_2844.MOV
###############################################################################

WORKDIR="/Users/ghyeok/code/symphony-workspaces/GHY-7"
cd "$WORKDIR"

rm -rf text_overlays segments
mkdir -p text_overlays segments

SOURCE_VIDEO="$HOME/Downloads/IMG_2844.MOV"
BGM_FILE="separated/htdemucs/benchmark_audio/no_vocals.wav"
TTS_DIR="tts_clips"
FONT="/System/Library/Fonts/AppleSDGothicNeo.ttc"

###############################################################################
# Step 1: Measure TTS clip durations and compute timeline
###############################################################################
echo "=== Step 1: Compute timeline from TTS durations ==="

# Subtitle definitions: "text|color|src_start"
# src_start = which second of source video to use (creates jump cuts)
declare -a SUB_TEXTS=(
  "잠깐잠깐!"
  "산책할 때"
  "혹시"
  "이러시나요?"
  "강아지를"
  "산책시킬 때"
  "안되는 행동"
  "세 가지!"
  "하나. 리드줄 너무 짧게"
  "강아지가"
  "자유롭게"
  "둘. 산책 중 핸드폰"
  "위험해요!"
  "셋. 간식 안 챙기기"
  "산책은"
  "최고!"
)

declare -a SUB_COLORS=(
  "yellow" "white" "white" "white"
  "yellow" "yellow" "yellow" "large"
  "white" "white" "white" "white"
  "yellow" "white" "white" "yellow"
)

declare -a SUB_SRC_STARTS=(
  0 2 5 8 10 12 14 16 0 3 6 18 20 22 25 28
)

# Gap between TTS clips (seconds)
GAP=0.08

# Compute start/end times based on actual TTS durations
declare -a STARTS=()
declare -a ENDS=()
declare -a DURATIONS=()

CURRENT_T=0.0
for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  tts_file="${TTS_DIR}/tts_$(printf '%03d' $i)_000.wav"
  dur=$(ffprobe -v quiet -show_entries format=duration -of csv=p=0 "$tts_file")
  STARTS+=("$CURRENT_T")
  ENDS+=("$(python3 -c "print(f'{$CURRENT_T + $dur:.4f}')")")
  DURATIONS+=("$dur")
  CURRENT_T=$(python3 -c "print(f'{$CURRENT_T + $dur + $GAP:.4f}')")
  echo "  [$i] ${SUB_TEXTS[$i]}: start=${STARTS[$i]}s dur=${dur}s"
done

TOTAL_DUR="$CURRENT_T"
echo "  Total video duration: ${TOTAL_DUR}s"

###############################################################################
# Step 2: Create text overlay PNGs
###############################################################################
echo "=== Step 2: Generate text overlays ==="

for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  text="${SUB_TEXTS[$i]}"
  color="${SUB_COLORS[$i]}"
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
# Step 3: Cut source video into segments matching TTS durations
###############################################################################
echo "=== Step 3: Create jump-cut segments ==="

for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  src_start="${SUB_SRC_STARTS[$i]}"
  # Segment duration = TTS duration + gap
  seg_dur=$(python3 -c "print(f'{${DURATIONS[$i]} + $GAP:.4f}')")
  seg_file="segments/seg_$(printf '%03d' $i).mp4"

  ffmpeg -y -ss "$src_start" -i "$SOURCE_VIDEO" \
    -vf "scale=1080:1920:force_original_aspect_ratio=increase,crop=1080:1920,eq=saturation=1.3:brightness=0.03:contrast=1.1" \
    -t "$seg_dur" -r 30 -c:v libx264 -preset fast -crf 18 -an \
    "$seg_file" 2>/dev/null

  echo "  seg[$i]: src@${src_start}s, dur=${seg_dur}s"
done

###############################################################################
# Step 4: Concatenate segments
###############################################################################
echo "=== Step 4: Concatenate jump-cut segments ==="

> segments/concat.txt
for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  echo "file 'seg_$(printf '%03d' $i).mp4'" >> segments/concat.txt
done

ffmpeg -y -f concat -safe 0 -i segments/concat.txt \
  -c:v libx264 -preset fast -crf 18 -r 30 -an \
  source_jumpcut.mp4 2>/dev/null
echo "Jump-cut base video created"

###############################################################################
# Step 5: Mix TTS narration clips into single audio track
###############################################################################
echo "=== Step 5: Mix TTS narration ==="

# Build FFmpeg filter to place each TTS clip at correct timestamp
NARR_INPUTS=""
NARR_FILTER=""
NARR_MIX=""

for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  tts_file="${TTS_DIR}/tts_$(printf '%03d' $i)_000.wav"
  NARR_INPUTS="$NARR_INPUTS -i $tts_file"
  delay_ms=$(python3 -c "print(int(${STARTS[$i]} * 1000))")
  NARR_FILTER="${NARR_FILTER}[$i:a]adelay=${delay_ms}|${delay_ms},aformat=sample_fmts=fltp:sample_rates=44100:channel_layouts=stereo[a${i}];"
  NARR_MIX="${NARR_MIX}[a${i}]"
done

NARR_FILTER="${NARR_FILTER}${NARR_MIX}amix=inputs=${#SUB_TEXTS[@]}:duration=longest:normalize=0[narration]"

ffmpeg -y $NARR_INPUTS \
  -filter_complex "$NARR_FILTER" \
  -map "[narration]" \
  -acodec pcm_s16le -ar 44100 -ac 2 \
  narration_mixed.wav 2>/dev/null
echo "Narration audio mixed"

###############################################################################
# Step 6: Mix narration + BGM
###############################################################################
echo "=== Step 6: Mix narration with BGM ==="

ffmpeg -y \
  -i narration_mixed.wav \
  -i "$BGM_FILE" \
  -filter_complex "[0:a]volume=1.8[narr];[1:a]volume=0.35[bgm];[narr][bgm]amix=inputs=2:duration=first:normalize=0[final]" \
  -map "[final]" \
  -acodec pcm_s16le -ar 44100 -ac 2 \
  -t "$TOTAL_DUR" \
  final_audio.wav 2>/dev/null
echo "Final audio mixed (narration + BGM)"

###############################################################################
# Step 7: Final render — video + text overlays + audio
###############################################################################
echo "=== Step 7: Final render ==="

INPUT_ARGS="-i source_jumpcut.mp4"
for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  INPUT_ARGS="$INPUT_ARGS -i text_overlays/text_$(printf '%03d' $i).png"
done
AUDIO_IDX=$((${#SUB_TEXTS[@]} + 1))
INPUT_ARGS="$INPUT_ARGS -i final_audio.wav"

FILTER_CHAIN=""
PREV="[0:v]"

for i in $(seq 0 $((${#SUB_TEXTS[@]} - 1))); do
  start="${STARTS[$i]}"
  end="${ENDS[$i]}"
  INPUT_N=$((i + 1))
  OUT_LABEL="[v${i}]"
  FILTER_CHAIN="${FILTER_CHAIN}${PREV}[${INPUT_N}:v]overlay=0:0:enable='between(t,${start},${end})'${OUT_LABEL};"
  PREV="${OUT_LABEL}"
done

FILTER_CHAIN="${FILTER_CHAIN%;}"

ffmpeg -y $INPUT_ARGS \
  -filter_complex "${FILTER_CHAIN}" \
  -map "${PREV}" -map "${AUDIO_IDX}:a" \
  -c:v libx264 -preset medium -crf 23 -r 30 \
  -c:a aac -b:a 128k \
  -t "$TOTAL_DUR" -shortest \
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
