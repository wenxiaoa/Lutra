#!/usr/bin/env bash
set -euo pipefail

# Reproducible Track B performance & stability benchmark for Lutra.
# Synthesizes a local 6s 4K HEVC + bilingual ASS .mkv fixture with ffmpeg,
# serves it over loopback HTTP, measures mpv TTFF / 10x reload RSS delta /
# simulated drop+reconnect recovery, and captures Lutra.app cold-idle RSS.

FFMPEG="${FFMPEG_BIN:-/opt/homebrew/bin/ffmpeg}"
MPV="${MPV_BIN:-/opt/homebrew/bin/mpv}"
APP_PATH="${LUTRA_APP_PATH:-/Applications/Lutra.app}"
WORKDIR="$(mktemp -d -t lutra-bench.XXXXXX)"
SERVER_PID=""

cleanup() {
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

for bin in "$FFMPEG" "$MPV" python3; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "ERROR: Required tool not found: $bin" >&2
    exit 1
  fi
done

echo "==> Lutra Track B Benchmark ($(date '+%Y-%m-%d %H:%M:%S'))"
echo "    Workdir: $WORKDIR"

ASS_FILE="$WORKDIR/bilingual.ass"
cat > "$ASS_FILE" <<'EOF'
[Script Info]
Title: Lutra Benchmark
ScriptType: v4.00+
PlayResX: 3840
PlayResY: 2160

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,PingFang SC,96,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,4,2,2,80,80,100,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:00.20,0:00:02.50,Default,,0,0,0,,测试双语字幕 Benchmark\N4K HEVC Hardware Decode
Dialogue: 0,0:00:02.60,0:00:05.80,Default,,0,0,0,,第二句字幕切换验证\NReconnect & RSS Stability
EOF

MKV_FILE="$WORKDIR/bench_4k_hevc_ass.mkv"
echo "==> [1/5] Generating synthetic 6s 4K HEVC + AAC + ASS fixture..."
"$FFMPEG" -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=3840x2160:rate=24:duration=6" \
  -f lavfi -i "sine=frequency=440:duration=6" \
  -i "$ASS_FILE" \
  -map 0:v -map 1:a -map 2:s \
  -c:v libx265 -preset ultrafast -crf 28 -pix_fmt yuv420p -tag:v hvc1 \
  -c:a aac -b:a 128k \
  -c:s ass -metadata:s:s:0 language=chi \
  "$MKV_FILE"

FILE_BYTES=$(stat -f%z "$MKV_FILE")
echo "    Fixture size: $(( FILE_BYTES / 1024 )) KB ($MKV_FILE)"

echo "==> [2/5] Starting loopback HTTP Range + fault-injection server..."
PORT_FILE="$WORKDIR/port"
DROP_FLAG="$WORKDIR/drop_once"
python3 - "$WORKDIR" "$MKV_FILE" "$PORT_FILE" "$DROP_FLAG" <<'PY' &
import os, sys, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

workdir, mkv_path, port_file, drop_flag = sys.argv[1:5]
data = open(mkv_path, "rb").read()
total = len(data)

class RangeHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def do_GET(self):
        if os.path.exists(drop_flag) and self.path.startswith("/drop"):
            os.remove(drop_flag)
            self.connection.close()
            return
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes="):
            spec = rng[6:].split(",", 1)[0]
            s, e = spec.split("-", 1)
            start = int(s) if s else 0
            end = int(e) if e else total - 1
            end = min(end, total - 1)
            chunk = data[start:end + 1]
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", "video/x-matroska")
            self.send_header("Content-Length", str(len(chunk)))
            self.end_headers()
            try:
                self.wfile.write(chunk)
            except BrokenPipeError:
                pass
        else:
            self.send_response(200)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", "video/x-matroska")
            self.send_header("Content-Length", str(total))
            self.end_headers()
            try:
                self.wfile.write(data)
            except BrokenPipeError:
                pass

httpd = ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
with open(port_file, "w") as f:
    f.write(str(httpd.server_address[1]))
httpd.serve_forever()
PY
SERVER_PID=$!

for _ in $(seq 1 40); do
  if [[ -s "$PORT_FILE" ]]; then break; fi
  sleep 0.05
done
PORT="$(cat "$PORT_FILE")"
BASE_URL="http://127.0.0.1:${PORT}"

echo "==> [3/5] Measuring 4K HEVC+ASS TTFF (3 runs, hwdec=auto-safe, vo=null)..."
python3 - "$MPV" "$BASE_URL/bench.mkv" <<'PY'
import subprocess, sys, time
mpv, url = sys.argv[1], sys.argv[2]
samples = []
for i in range(3):
    t0 = time.monotonic()
    r = subprocess.run(
        [mpv, "--no-config", "--vo=null", "--ao=null", "--hwdec=auto-safe",
         "--frames=1", "--sub-auto=no", "--really-quiet", url],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20
    )
    dt_ms = (time.monotonic() - t0) * 1000.0
    if r.returncode != 0:
        sys.exit(f"mpv TTFF run {i+1} failed: rc={r.returncode}")
    samples.append(dt_ms)
print(f"    TTFF samples (ms): {', '.join(f'{x:.1f}' for x in samples)} | median={sorted(samples)[1]:.1f} ms")
PY

echo "==> [4/5] Measuring 10x rapid reload RSS delta + fault-injection reconnect..."
python3 - "$MPV" "$BASE_URL" "$DROP_FLAG" <<'PY'
import os, resource, subprocess, sys, time
mpv, base_url, drop_flag = sys.argv[1:4]
rss_kb = []
for i in range(10):
    p = subprocess.Popen(
        [mpv, "--no-config", "--vo=null", "--ao=null", "--hwdec=auto-safe",
         "--frames=6", "--really-quiet", f"{base_url}/reload_{i}.mkv"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    _, status, rusage = os.wait4(p.pid, 0)
    if status != 0:
        sys.exit(f"reload {i+1} failed: status={status}")
    # macOS ru_maxrss is in bytes
    rss_kb.append(rusage.ru_maxrss / 1024.0)
print(f"    10x reload peak RSS (MB): first={rss_kb[0]/1024:.2f}, last={rss_kb[-1]/1024:.2f}, delta={(rss_kb[-1]-rss_kb[0])/1024:+.2f}, max={max(rss_kb)/1024:.2f}")

open(drop_flag, "w").write("1")
t0 = time.monotonic()
r1 = subprocess.run([mpv, "--no-config", "--vo=null", "--ao=null", "--frames=1", "--really-quiet", f"{base_url}/drop.mkv"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
r2 = subprocess.run([mpv, "--no-config", "--vo=null", "--ao=null", "--frames=2", "--really-quiet", f"{base_url}/drop.mkv"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
dt_ms = (time.monotonic() - t0) * 1000.0
print(f"    Drop/reconnect recovery: initial_rc={r1.returncode}, retry_rc={r2.returncode}, recovery_total={dt_ms:.1f} ms")
PY

echo "==> [5/5] Measuring Lutra.app cold launch & idle RSS (isolated check)..."
if [[ -x "$APP_PATH/Contents/MacOS/Lutra" ]]; then
  if pgrep -x Lutra >/dev/null 2>&1; then
    RSS_KB=$(ps -o rss= -p "$(pgrep -x Lutra | head -n1)" | tr -d ' ')
    echo "    Lutra.app already running: RSS=$(( RSS_KB / 1024 )) MB"
  else
    "$APP_PATH/Contents/MacOS/Lutra" >/dev/null 2>&1 &
    LUTRA_PID=$!
    sleep 4
    if kill -0 "$LUTRA_PID" 2>/dev/null; then
      RSS_KB=$(ps -o rss= -p "$LUTRA_PID" | tr -d ' ')
      echo "    Lutra.app cold/idle RSS after 4s: $(( RSS_KB / 1024 )) MB"
      kill "$LUTRA_PID" 2>/dev/null || true
      wait "$LUTRA_PID" 2>/dev/null || true
    else
      echo "    Lutra.app exited before 4s RSS sample"
    fi
  fi
else
  echo "    Skipped Lutra.app RSS (not found at $APP_PATH)"
fi

echo "==> Benchmark complete."
