#!/usr/bin/env bash
set -euo pipefail

# Reproducible Track B performance & stability benchmark for Lutra.
# Synthesizes a local 6s 4K HEVC + bilingual ASS .mkv fixture with ffmpeg,
# serves it over loopback HTTP Range with fault injection, measures:
#   - standalone mpv 3-run TTFF (baseline)
#   - same-process single libmpv handle 10x loadfile/stop RSS stability
#   - simulated drop + retry recovery (asserts retry_rc == 0)
#   - optional Lutra.app cold/idle RSS (ONLY when BENCH_LAUNCH_APP=1)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FFMPEG="${FFMPEG_BIN:-/opt/homebrew/bin/ffmpeg}"
MPV="${MPV_BIN:-/opt/homebrew/bin/mpv}"
CLANG="${CLANG_BIN:-clang}"
APP_PATH="${LUTRA_APP_PATH:-/Applications/Lutra.app}"
BENCH_LAUNCH_APP="${BENCH_LAUNCH_APP:-0}"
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

for bin in "$FFMPEG" "$MPV" "$CLANG" python3; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "ERROR: Required tool not found: $bin" >&2
    exit 1
  fi
done

if [[ -f "$APP_PATH/Contents/Frameworks/libmpv.2.dylib" ]]; then
  LIBMPV_DIR="$APP_PATH/Contents/Frameworks"
elif [[ -f "/opt/homebrew/lib/libmpv.2.dylib" ]]; then
  LIBMPV_DIR="/opt/homebrew/lib"
elif [[ -f "/usr/local/lib/libmpv.2.dylib" ]]; then
  LIBMPV_DIR="/usr/local/lib"
else
  echo "ERROR: libmpv.2.dylib not found in $APP_PATH or Homebrew." >&2
  exit 1
fi

echo "==> Lutra Track B Benchmark ($(date '+%Y-%m-%d %H:%M:%S'))"
echo "    Workdir: $WORKDIR"
echo "    libmpv:  $LIBMPV_DIR/libmpv.2.dylib"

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
import os, sys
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

echo "==> [4/5] Measuring same-process single libmpv handle 10x load/stop RSS + fault-injection reconnect..."
PROBE_SRC="$WORKDIR/same_handle_probe.c"
PROBE_BIN="$WORKDIR/same_handle_probe"
cat > "$PROBE_SRC" <<'C'
#include <mpv/client.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <time.h>

static double rss_mib(void) {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) != KERN_SUCCESS) exit(6);
    return info.resident_size / 1048576.0;
}

static long long now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static void check_rc(int rc) {
    if (rc < 0) {
        fprintf(stderr, "libmpv error: %s\n", mpv_error_string(rc));
        exit(2);
    }
}

static void wait_event(mpv_handle *h, mpv_event_id id) {
    long long until = now_ms() + 12000;
    while (now_ms() < until) {
        mpv_event *e = mpv_wait_event(h, 0.25);
        if (e->event_id == id) return;
        if (e->event_id == MPV_EVENT_SHUTDOWN || (id == MPV_EVENT_PLAYBACK_RESTART && e->event_id == MPV_EVENT_END_FILE)) break;
    }
    fprintf(stderr, "Missing libmpv event %s\n", mpv_event_name(id));
    exit(3);
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    mpv_handle *h = mpv_create();
    if (!h) return 4;
    const char *opts[][2] = {
        {"config", "no"},
        {"load-scripts", "no"},
        {"idle", "yes"},
        {"vo", "null"},
        {"ao", "null"},
        {"terminal", "no"},
        {"hwdec", "auto-safe"},
        {"sub-auto", "no"},
        {"audio-file-auto", "no"}
    };
    for (size_t i = 0; i < sizeof(opts) / sizeof(*opts); i++) {
        check_rc(mpv_set_option_string(h, opts[i][0], opts[i][1]));
    }
    check_rc(mpv_initialize(h));
    printf("round,restart_event_ms,rss_playing_MiB,rss_after_stop_MiB,hwdec_current\n");
    for (int i = 1; i <= 10; i++) {
        const char *cmd[] = {"loadfile", argv[1], "replace", NULL};
        long long start = now_ms();
        check_rc(mpv_command(h, cmd));
        wait_event(h, MPV_EVENT_FILE_LOADED);
        wait_event(h, MPV_EVENT_PLAYBACK_RESTART);
        long long dt = now_ms() - start;
        usleep(500000);
        char *hw = mpv_get_property_string(h, "hwdec-current");
        double playing_rss = rss_mib();
        const char *stop[] = {"stop", NULL};
        check_rc(mpv_command(h, stop));
        wait_event(h, MPV_EVENT_END_FILE);
        usleep(500000);
        double stopped_rss = rss_mib();
        printf("%d,%lld,%.2f,%.2f,%s\n", i, dt, playing_rss, stopped_rss, hw ? hw : "unavailable");
        fflush(stdout);
        mpv_free(hw);
    }
    mpv_terminate_destroy(h);
    return 0;
}
C

"$CLANG" -Wall -I "$REPO_ROOT/Sources/CMPV/include" "$PROBE_SRC" "$LIBMPV_DIR/libmpv.2.dylib" -Wl,-rpath,"$LIBMPV_DIR" -o "$PROBE_BIN"
PROBE_CSV="$WORKDIR/same_handle.csv"
"$PROBE_BIN" "$BASE_URL/same_handle.mkv" | tee "$PROBE_CSV"
python3 - "$PROBE_CSV" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
if len(rows) != 10:
    sys.exit(f"Expected 10 rounds, got {len(rows)}")
after = [float(r["rss_after_stop_MiB"]) for r in rows]
print(f"    Same-handle 10/10 RSS after stop (MiB): first={after[0]:.2f}, last={after[-1]:.2f}, delta={after[-1]-after[0]:+.2f}, max={max(after):.2f}")
PY

python3 - "$MPV" "$BASE_URL" "$DROP_FLAG" <<'PY'
import subprocess, sys, time
mpv, base_url, drop_flag = sys.argv[1:4]
open(drop_flag, "w").write("1")
t0 = time.monotonic()
r1 = subprocess.run([mpv, "--no-config", "--vo=null", "--ao=null", "--frames=1", "--really-quiet", f"{base_url}/drop.mkv"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
r2 = subprocess.run([mpv, "--no-config", "--vo=null", "--ao=null", "--frames=2", "--really-quiet", f"{base_url}/drop.mkv"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
dt_ms = (time.monotonic() - t0) * 1000.0
print(f"    Drop/reconnect recovery: initial_rc={r1.returncode}, retry_rc={r2.returncode}, recovery_total={dt_ms:.1f} ms")
if r2.returncode != 0:
    sys.exit(f"Drop/reconnect retry failed with rc={r2.returncode}")
PY

echo "==> [5/5] Lutra.app RSS check (opt-in launch via BENCH_LAUNCH_APP=1)..."
if pgrep -x Lutra >/dev/null 2>&1; then
  RSS_KB=$(ps -o rss= -p "$(pgrep -x Lutra | head -n1)" | tr -d ' ')
  echo "    Lutra.app already running: RSS=$(( RSS_KB / 1024 )) MB (untouched)"
elif [[ "$BENCH_LAUNCH_APP" == "1" && -x "$APP_PATH/Contents/MacOS/Lutra" ]]; then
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
else
  echo "    Skipped launching Lutra.app (set BENCH_LAUNCH_APP=1 to measure cold launch RSS)"
fi

echo "==> Benchmark complete."
