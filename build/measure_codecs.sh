#!/bin/bash
# measure_codecs.sh OUTDIR: H.264 vs HEVC 4:2:0 at 5, 10 and 20 Mbps, 1080p60, on synthetic content
# only (never a real desktop). Low-latency settings like a streaming host's: CBR, a one-frame VBV, no
# B-frames, one key frame at the start. For each clip, codec and rate:
#   - VMAF (vmaf_v0.6.1) and SSIM of the whole clip
#   - software decode time per frame on this runner (1 thread and 4 threads)
#   - recovery after a lost frame: the same clip encoded with a forced key frame at 5 s (what a client
#     asks for after a 3 % loss burst); its size in ms of line time at the stream's rate, and how many
#     frames until VMAF is back within 2 points of the clip's own level
# Software encoders (libx264, libx265), not the PC's NVENC: the comparison between the two codecs is
# what counts here, not the absolute numbers.
set -euo pipefail
OUT=${1:?outdir}
mkdir -p "$OUT/clips" "$OUT/enc"
FF=${FFMPEG:-ffmpeg}
"$FF" -hide_banner -version | head -1 > "$OUT/ffmpeg-version.txt"
FONT=$(fc-match -f '%{file}' monospace 2>/dev/null || echo /usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf)

# --- synthetic clips, 10 s, 1080p60, yuv420p
# desktop: windows on a flat background, small text scrolling in one, a pointer moving, a clock
"$FF" -hide_banner -loglevel error -y -f lavfi -i "color=c=0x2c2d30:s=1920x1080:r=60:d=10" -vf "\
drawbox=x=120:y=90:w=1100:h=820:color=0xf4f4f4:t=fill,\
drawbox=x=1280:y=90:w=520:h=520:color=0xffffff:t=fill,\
drawbox=x=120:y=90:w=1100:h=40:color=0x3a6ea5:t=fill,\
drawtext=fontfile=$FONT:textfile=/etc/services:fontsize=18:fontcolor=0x202020:x=140:y=150-t*60:line_spacing=6,\
drawbox=x=120:y=60:w=1100:h=90:color=0x2c2d30:t=fill,\
drawtext=fontfile=$FONT:text='%{pts\:hms}':fontsize=64:fontcolor=0x202020:x=1340:y=300,\
drawbox=x=300+t*90:y=600+t*20:w=18:h=28:color=0x000000:t=fill" -pix_fmt yuv420p "$OUT/clips/desktop.y4m"
# video: full-screen motion (a playing video, a game)
"$FF" -hide_banner -loglevel error -y -f lavfi -i "testsrc2=s=1920x1080:r=60:d=10" -f lavfi -i "mandelbrot=s=960x540:r=60" \
    -filter_complex "[1:v]scale=1920:1080,format=yuv420p[m];[0:v]format=yuv420p[t];[t][m]blend=all_mode=average,trim=duration=10" \
    -pix_fmt yuv420p "$OUT/clips/video.y4m"

enc() {   # enc CLIP CODEC KBPS OUT [forced key frame at 5 s]
    local clip=$1 codec=$2 k=$3 out=$4 kf=${5:-}
    local buf=$(( k / 60 ))                  # one frame of VBV
    local x=( -c:v libx264 -preset veryfast -tune zerolatency -x264-params "nal-hrd=cbr:keyint=infinite:bframes=0" )
    [ "$codec" = hevc ] && x=( -c:v libx265 -preset veryfast -tune zerolatency -x265-params "keyint=-1:bframes=0:strict-cbr=1:log-level=error" )
    "$FF" -hide_banner -loglevel error -y -i "$OUT/clips/$clip.y4m" "${x[@]}" -b:v "${k}k" -minrate "${k}k" -maxrate "${k}k" \
        -bufsize "${buf}k" ${kf:+-force_key_frames 5} -an "$out"
}

echo "clip,codec,kbps,vmaf,ssim,decode_ms_1t,decode_ms_4t,size_kbps,key_ms_at_rate,recovery_frames" > "$OUT/results.csv"
for clip in desktop video; do
  for codec in h264 hevc; do
    for k in 5000 10000 20000; do
      ext=$([ $codec = h264 ] && echo 264 || echo 265)
      e="$OUT/enc/$clip-$codec-$k.$ext"
      enc $clip $codec $k "$e"
      q=$("$FF" -hide_banner -i "$e" -i "$OUT/clips/$clip.y4m" -lavfi "[0:v]setpts=PTS-STARTPTS[d];[1:v]setpts=PTS-STARTPTS[r];[d][r]libvmaf=n_threads=4" -f null - 2>&1 | sed -n 's/.*VMAF score: \([0-9.]*\).*/\1/p' | tail -1)
      s=$("$FF" -hide_banner -i "$e" -i "$OUT/clips/$clip.y4m" -lavfi "[0:v][1:v]ssim" -f null - 2>&1 | sed -n 's/.*All:\([0-9.]*\).*/\1/p' | tail -1)
      d1=$({ /usr/bin/time -f "%e" "$FF" -hide_banner -loglevel error -threads 1 -i "$e" -f null - ; } 2>&1 | tail -1)
      d4=$({ /usr/bin/time -f "%e" "$FF" -hide_banner -loglevel error -threads 4 -i "$e" -f null - ; } 2>&1 | tail -1)
      size=$(( $(stat -c %s "$e") * 8 / 10 / 1000 ))
      # recovery: a key frame forced at 5 s (frame 300); its bits as line time; frames to recover
      ek="$OUT/enc/$clip-$codec-$k-key.$ext"
      enc $clip $codec $k "$ek" kf
      keysz=$(${FFPROBE:-ffprobe} -hide_banner -loglevel error -select_streams v -show_entries packet=size,flags -of csv=p=0 "$ek" | awk -F, 'NR>1 && $2 ~ /K/ {print $1; exit}')
      keyms=$(awk -v b="${keysz:-0}" -v k=$k 'BEGIN{printf "%.1f", b*8/k}')
      "$FF" -hide_banner -loglevel error -i "$ek" -i "$OUT/clips/$clip.y4m" -lavfi "[0:v]setpts=PTS-STARTPTS[d];[1:v]setpts=PTS-STARTPTS[r];[d][r]libvmaf=n_threads=4:log_fmt=csv:log_path=$OUT/enc/vmaf-key.csv" -f null - 2>/dev/null
      rec=$(python3 - "$OUT/enc/vmaf-key.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
v = [float(r["vmaf"]) for r in rows]
base = sorted(v[200:290])[len(v[200:290]) // 2] if len(v) > 290 else 0
n = 0
for i in range(300, len(v)):
    if v[i] >= base - 2:
        break
    n += 1
print(n)
PY
)
      echo "$clip,$codec,$k,$q,$s,$(awk -v t="$d1" 'BEGIN{printf "%.2f", t*1000/600}'),$(awk -v t="$d4" 'BEGIN{printf "%.2f", t*1000/600}'),$size,$keyms,$rec" | tee -a "$OUT/results.csv"
      rm -f "$ek"
    done
  done
done
rm -rf "$OUT/clips"
