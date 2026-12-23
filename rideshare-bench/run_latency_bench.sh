#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_DIR="$SCRIPT_DIR/java-bench"
GO_DIR="$SCRIPT_DIR/go-bench"
RUST_DIR="$SCRIPT_DIR/rust-bench"
RESULTS_DIR="$SCRIPT_DIR/results"
LAT_DIR="$RESULTS_DIR/latency_bench"

detect_physical_cores() {
    if command -v lscpu >/dev/null 2>&1; then
        local cores
        cores="$(lscpu -p=CORE,SOCKET 2>/dev/null | grep -v '^#' | sort -u | wc -l || true)"
        if [[ -n "$cores" && "$cores" -gt 0 ]]; then
            echo "$cores"
            return
        fi
    fi
    nproc
}

PHYS_CORES="$(detect_physical_cores)"
if [[ "$PHYS_CORES" -ge 16 ]]; then
    THREADS=12
elif [[ "$PHYS_CORES" -gt 4 ]]; then
    THREADS=$(( PHYS_CORES - 4 ))
else
    THREADS="$PHYS_CORES"
fi
WARMUP=30
DURATION=60
DRIVERS=100000
TTL=10
RATE=2500000
SEED=42
PROFILE=0
ONLY="all"

ALL_CASES=(
    "valhalla_g1_xmx8g"
    "valhalla_g1_xmx16g"
    "valhalla_zgc_xmx8g"
    "valhalla_zgc_xmx16g"
    "valhalla_zgc_adaptive"
    "go_lockfree"
    "rust_lockfree"
)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --rate) RATE="$2"; shift 2 ;;
        --threads) THREADS="$2"; shift 2 ;;
        --warmup) WARMUP="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        --drivers) DRIVERS="$2"; shift 2 ;;
        --ttl) TTL="$2"; shift 2 ;;
        --seed) SEED="$2"; shift 2 ;;
        --only) ONLY="$2"; shift 2 ;;
        --profile) PROFILE=1; shift ;;
        --no-profile) PROFILE=0; shift ;;
        -h|--help)
            cat <<EOF
Usage: $0 [OPTIONS]
  --rate N            Target aggregate ops/sec (default: 2500000)
  --threads N         Worker threads (default: $THREADS; leaves 4 cores free for concurrent GC)
  --warmup S          Warmup duration in seconds (default: 30)
  --duration S        Measured duration in seconds (default: 60)
  --drivers N         Active fleet size (default: 100000)
  --ttl S             Stale GPS TTL in seconds (default: 10)
  --seed N            PRNG & road-graph seed (default: 42)
  --only LIST         Comma/space-separated subset of:
                      ${ALL_CASES[*]} (default: all)
  --profile           Enable JFR + pprof + perf telemetry (may perturb tail latency)
  --no-profile        Disable profiling (default; uses lightweight -Xlog:gc + ReadMemStats)
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

locate_java28() {
    local candidate=""
    if [[ -n "${JAVA28_HOME:-}" && -x "${JAVA28_HOME}/bin/java" ]]; then
        candidate="$JAVA28_HOME"
    elif [[ -x "$HOME/.sdkman/candidates/java/28-ea.21-open/bin/java" ]]; then
        candidate="$HOME/.sdkman/candidates/java/28-ea.21-open"
    else
        local dir
        for dir in $(ls -dt "$HOME/.sdkman/candidates/java"/28* 2>/dev/null || true); do
            if [[ -x "$dir/bin/java" ]]; then
                candidate="$dir"
                break
            fi
        done
    fi

    if [[ -z "$candidate" ]]; then
        echo "ERROR: Could not find a Java 28 EA installation. Set JAVA28_HOME or install under ~/.sdkman/candidates/java/28*." >&2
        exit 1
    fi

    local ver_out
    ver_out="$("$candidate/bin/java" -version 2>&1 || true)"
    if ! echo "$ver_out" | grep -q '"28'; then
        echo "ERROR: Expected Java 28 at $candidate, got:" >&2
        echo "$ver_out" >&2
        exit 1
    fi

    export JAVA_HOME="$candidate"
    export PATH="$JAVA_HOME/bin:$PATH"
}

should_run() {
    local target="$1"
    if [[ "$ONLY" == "all" ]]; then
        return 0
    fi
    local normalized="${ONLY//,/ }"
    local item
    for item in $normalized; do
        if [[ "$item" == "$target" ]]; then
            return 0
        fi
    done
    return 1
}

if [[ "$ONLY" != "all" ]]; then
    normalized="${ONLY//,/ }"
    for item in $normalized; do
        valid=0
        for c in "${ALL_CASES[@]}"; do
            if [[ "$item" == "$c" ]]; then
                valid=1
                break
            fi
        done
        if [[ "$valid" -eq 0 ]]; then
            echo "ERROR: Unknown variant in --only: '$item'. Valid: all, ${ALL_CASES[*]}" >&2
            exit 1
        fi
    done
fi

locate_java28
JAVA_VERSION_STR="$(java -version 2>&1 | tr '\n' ' ' | sed 's/  */ /g')"
GO_VERSION_STR="$(go version)"
RUSTC_VERSION_STR="$(rustc --version)"
export RUSTC_VERSION="$RUSTC_VERSION_STR"

if [[ ! -d "$JAVA_DIR/target-valhalla/classes" || ! -d "$JAVA_DIR/target-valhalla/dependency" ]]; then
    echo "ERROR: Java valhalla build artifacts missing in $JAVA_DIR/target-valhalla." >&2
    exit 1
fi
if [[ ! -x "$GO_DIR/go-bench" ]]; then
    echo "ERROR: Go binary missing at $GO_DIR/go-bench." >&2
    exit 1
fi
if [[ ! -x "$RUST_DIR/target/release/rust-bench" ]]; then
    echo "ERROR: Rust binary missing at $RUST_DIR/target/release/rust-bench." >&2
    exit 1
fi

mkdir -p "$LAT_DIR"
if [[ "$ONLY" == "all" ]]; then
    rm -f "$LAT_DIR"/*.json "$LAT_DIR"/*.time "$LAT_DIR"/*.log "$LAT_DIR"/*.gclog "$LAT_DIR"/*.jfr "$LAT_DIR"/*.pprof "$LAT_DIR"/*.perf.data
fi

COMMON_ARGS=(
    --threads "$THREADS"
    --warmup "$WARMUP"
    --duration "$DURATION"
    --drivers "$DRIVERS"
    --ttl "$TTL"
    --rate "$RATE"
    --seed "$SEED"
)

JAVA_VAL_CP="$JAVA_DIR/target-valhalla/classes:$JAVA_DIR/target-valhalla/dependency/*"

echo "=== Open-Loop Latency Benchmark ===" >&2
echo "Java 28  : $JAVA_VERSION_STR" >&2
echo "Go       : $GO_VERSION_STR" >&2
echo "Rust     : $RUSTC_VERSION_STR" >&2
echo "Workload : rate=${RATE} ops/s threads=$THREADS warmup=${WARMUP}s duration=${DURATION}s drivers=$DRIVERS ttl=${TTL}s seed=$SEED profile=$PROFILE only=$ONLY" >&2

run_case() {
    local id="$1"
    shift
    echo "" >&2
    echo "=== Running [$id] ===" >&2
    /usr/bin/time -v -o "$LAT_DIR/${id}.time" "$@" \
        > "$LAT_DIR/${id}.json" \
        2> >(tee "$LAT_DIR/${id}.log" >&2)
}

run_java_valhalla_case() {
    local id="$1"
    local label="$2"
    shift 2
    local vm_flags=("$@")
    local gclog_file="$LAT_DIR/${id}.gclog"
    local gclog_flag
    if [[ "$id" == *"_g1_"* ]]; then
        gclog_flag="-Xlog:gc=info:file=${gclog_file}:time,uptime,level,tags"
    else
        gclog_flag="-Xlog:gc=info,gc+phases=info:file=${gclog_file}:time,uptime,level,tags"
    fi
    rm -f "$gclog_file"

    if [[ "$PROFILE" -eq 1 ]]; then
        local jfr_opts="-XX:StartFlightRecording=filename=$LAT_DIR/${id}.jfr,jdk.CPUTimeSample#enabled=true,jdk.CPUTimeSample#throttle=10ms,jdk.ObjectAllocationSample#enabled=true,jdk.ObjectAllocationSample#throttle=1000/s,jdk.GCPhasePause#enabled=true,jdk.GCPhaseConcurrent#enabled=true,jdk.ZAllocationStall#enabled=true"
        run_case "$id" \
            java --enable-preview "${vm_flags[@]}" -Xlog:jfr*=off "$gclog_flag" "$jfr_opts" -cp "$JAVA_VAL_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "$label"
        echo "=== Analyzing JFR [$id] ===" >&2
        java --enable-preview -cp "$JAVA_VAL_CP" rideshare.JfrAnalyzer \
            "$LAT_DIR/${id}.jfr" \
            "$LAT_DIR/${id}.json" \
            "$LAT_DIR/${id}.profile.json"
    else
        rm -f "$LAT_DIR/${id}.profile.json"
        run_case "$id" \
            java --enable-preview "${vm_flags[@]}" "$gclog_flag" -cp "$JAVA_VAL_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "$label"
    fi
}

RAN_ANY=0
maybe_sleep() {
    if [[ "$RAN_ANY" -eq 1 ]]; then
        sleep 3
    fi
    RAN_ANY=1
}

if should_run "valhalla_g1_xmx8g"; then
    maybe_sleep
    run_java_valhalla_case "valhalla_g1_xmx8g" "Java 28 EA (G1GC -Xmx8g, Valhalla)" -XX:+UseG1GC -Xmx8g
fi

if should_run "valhalla_g1_xmx16g"; then
    maybe_sleep
    run_java_valhalla_case "valhalla_g1_xmx16g" "Java 28 EA (G1GC -Xmx16g, Valhalla)" -XX:+UseG1GC -Xmx16g
fi

if should_run "valhalla_zgc_xmx8g"; then
    maybe_sleep
    run_java_valhalla_case "valhalla_zgc_xmx8g" "Java 28 EA (ZGC -Xmx8g, Valhalla)" -XX:+UseZGC -Xmx8g
fi

if should_run "valhalla_zgc_xmx16g"; then
    maybe_sleep
    run_java_valhalla_case "valhalla_zgc_xmx16g" "Java 28 EA (ZGC -Xmx16g, Valhalla)" -XX:+UseZGC -Xmx16g
fi

if should_run "valhalla_zgc_adaptive"; then
    maybe_sleep
    run_java_valhalla_case "valhalla_zgc_adaptive" "Java 28 EA (ZGC Adaptive, Valhalla)" -XX:+UseZGC -XX:+ZAdaptiveHeapSizing
fi

if should_run "go_lockfree"; then
    maybe_sleep
    if [[ "$PROFILE" -eq 1 ]]; then
        rm -f "$LAT_DIR/go_lockfree.pprof"
        run_case "go_lockfree" \
            "$GO_DIR/go-bench" \
            "${COMMON_ARGS[@]}" \
            --cpu-profile "$LAT_DIR/go_lockfree.pprof" \
            --variant "Go ($GO_VERSION_STR, xsync + GC)"
        echo "=== Analyzing pprof [go_lockfree] ===" >&2
        python3 "$SCRIPT_DIR/analyze_go_pprof.py" \
            "$LAT_DIR/go_lockfree.pprof" \
            "$LAT_DIR/go_lockfree.json" \
            "$LAT_DIR/go_lockfree.profile.json"
    else
        rm -f "$LAT_DIR/go_lockfree.profile.json"
        run_case "go_lockfree" \
            "$GO_DIR/go-bench" \
            "${COMMON_ARGS[@]}" \
            --variant "Go ($GO_VERSION_STR, xsync + GC)"
    fi
fi

if should_run "rust_lockfree"; then
    maybe_sleep
    if [[ "$PROFILE" -eq 1 ]]; then
        echo "" >&2
        echo "=== Running [rust_lockfree] (with perf attach on measure phase) ===" >&2
        rm -f "$LAT_DIR/rust_lockfree.pid" "$LAT_DIR/rust_lockfree.pid.tmp" "$LAT_DIR/rust_lockfree.perf.data"
        /usr/bin/time -v -o "$LAT_DIR/rust_lockfree.time" \
            "$RUST_DIR/target/release/rust-bench" \
            "${COMMON_ARGS[@]}" --measure-signal "$LAT_DIR/rust_lockfree.pid" \
            --variant "Rust ($RUSTC_VERSION_STR, Lock-Free + jemalloc)" \
            > "$LAT_DIR/rust_lockfree.json" \
            2> >(tee "$LAT_DIR/rust_lockfree.log" >&2) &
        TIME_PID=$!

        while [[ ! -s "$LAT_DIR/rust_lockfree.pid" ]]; do
            if ! kill -0 "$TIME_PID" 2>/dev/null; then
                break
            fi
            sleep 0.1
        done

        if [[ -s "$LAT_DIR/rust_lockfree.pid" ]]; then
            RUST_PID="$(tr -d '[:space:]' < "$LAT_DIR/rust_lockfree.pid")"
            PERF_DUR=$(( DURATION > 1 ? DURATION - 1 : 1 ))
            perf record -F 499 -p "$RUST_PID" -o "$LAT_DIR/rust_lockfree.perf.data" -- sleep "$PERF_DUR" \
                >> "$LAT_DIR/rust_lockfree.log" 2>&1 || true
        fi

        wait "$TIME_PID"
        rm -f "$LAT_DIR/rust_lockfree.pid"
        echo "=== Analyzing perf [rust_lockfree] ===" >&2
        python3 "$SCRIPT_DIR/analyze_perf.py" \
            "$LAT_DIR/rust_lockfree.perf.data" \
            "$LAT_DIR/rust_lockfree.json" \
            "$LAT_DIR/rust_lockfree.profile.json"
    else
        rm -f "$LAT_DIR/rust_lockfree.profile.json"
        run_case "rust_lockfree" \
            "$RUST_DIR/target/release/rust-bench" \
            "${COMMON_ARGS[@]}" \
            --variant "Rust ($RUSTC_VERSION_STR, Lock-Free + jemalloc)"
    fi
fi

CPU_MODEL="$(lscpu | awk -F: '/Model name/ {sub(/^[ \t]+/, "", $2); print $2; exit}')"
LOGICAL_CPUS="$(nproc)"
TOTAL_RAM="$(free -h | awk '/^Mem:/ {print $2}')"
KERNEL_VER="$(uname -r)"

export LAT_CPU_MODEL="$CPU_MODEL"
export LAT_PHYS_CORES="$PHYS_CORES"
export LAT_LOGICAL_CPUS="$LOGICAL_CPUS"
export LAT_TOTAL_RAM="$TOTAL_RAM"
export LAT_KERNEL="$KERNEL_VER"
export LAT_JAVA_VER="$JAVA_VERSION_STR"
export LAT_GO_VER="$GO_VERSION_STR"
export LAT_RUST_VER="$RUSTC_VERSION_STR"
export LAT_RESULTS_DIR="$RESULTS_DIR"
export LAT_DIR="$LAT_DIR"

export LAT_PROFILE="$PROFILE"

python3 - <<'PY'
from datetime import datetime
import json
import os
import re
from pathlib import Path

results_dir = Path(os.environ["LAT_RESULTS_DIR"])
lat_dir = Path(os.environ["LAT_DIR"])

cases = [
    ("valhalla_g1_xmx8g", "Valhalla G1 (-Xmx8g)"),
    ("valhalla_g1_xmx16g", "Valhalla G1 (-Xmx16g)"),
    ("valhalla_zgc_xmx8g", "Valhalla ZGC (-Xmx8g)"),
    ("valhalla_zgc_xmx16g", "Valhalla ZGC (-Xmx16g)"),
    ("valhalla_zgc_adaptive", "Valhalla ZGC (Adaptive)"),
    ("go_lockfree", "Go 1.27 (xsync + GC)"),
    ("rust_lockfree", "Rust (seize + jemalloc)"),
]

def parse_time_file(path: Path) -> dict:
    data = {}
    if not path.exists():
        return data
    for line in path.read_text().splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        data[k.strip()] = v.strip()
    return data

def fmt_ns(ns: float) -> str:
    if ns <= 0:
        return "0 ns"
    if ns < 1_000:
        return f"{ns:.0f} ns"
    if ns < 1_000_000:
        return f"{ns / 1_000.0:.2f} us"
    return f"{ns / 1_000_000.0:.2f} ms"

def fmt_int(v: int) -> str:
    return f"{v:,}"

def fmt_float(v: float, dec: int = 2) -> str:
    return f"{v:,.{dec}f}"

def time_float(tdata: dict, key: str) -> float:
    val = tdata.get(key, "0").rstrip("%")
    try:
        return float(val)
    except ValueError:
        return 0.0

def time_int(tdata: dict, key: str) -> int:
    val = tdata.get(key, "0")
    try:
        return int(val)
    except ValueError:
        return 0

TS_RE = re.compile(r"^\[([^\]]+)\]")
PAUSE_MS_RE = re.compile(r"(\d+(?:\.\d+)?)ms\s*$")
STALL_MS_RE = re.compile(r"(\d+(?:\.\d+)?)ms")

def parse_java_gclog(path: Path, cid: str, start_ns: int, end_ns: int) -> dict:
    out = {
        "available": path.exists(),
        "pause_count": 0,
        "pause_total_ms": 0.0,
        "pause_max_ms": 0.0,
        "stall_count": 0,
        "stall_total_ms": 0.0,
    }
    if not path.exists():
        return out
    lo_ns = start_ns - 1_000_000
    hi_ns = end_ns + 1_000_000
    is_g1 = "_g1_" in cid
    for line in path.read_text(errors="replace").splitlines():
        m_ts = TS_RE.match(line)
        if not m_ts:
            continue
        ts_str = m_ts.group(1)
        try:
            ts_ns = int(datetime.fromisoformat(ts_str).timestamp() * 1_000_000_000)
        except ValueError:
            continue
        if start_ns > 0 and end_ns > 0 and (ts_ns < lo_ns or ts_ns > hi_ns):
            continue
        if is_g1:
            if "Pause " in line:
                m_ms = PAUSE_MS_RE.search(line)
                if m_ms:
                    ms = float(m_ms.group(1))
                    out["pause_count"] += 1
                    out["pause_total_ms"] += ms
                    if ms > out["pause_max_ms"]:
                        out["pause_max_ms"] = ms
        else:
            if "[gc,phases" in line and ": Pause " in line:
                m_ms = PAUSE_MS_RE.search(line)
                if m_ms:
                    ms = float(m_ms.group(1))
                    out["pause_count"] += 1
                    out["pause_total_ms"] += ms
                    if ms > out["pause_max_ms"]:
                        out["pause_max_ms"] = ms
            elif "Allocation Stall" in line:
                m_ms = STALL_MS_RE.search(line)
                out["stall_count"] += 1
                if m_ms:
                    out["stall_total_ms"] += float(m_ms.group(1))
    return out

loaded = []
for cid, short_name in cases:
    jpath = lat_dir / f"{cid}.json"
    if not jpath.exists():
        continue
    jdata = json.loads(jpath.read_text())
    tdata = parse_time_file(lat_dir / f"{cid}.time")
    ppath = lat_dir / f"{cid}.profile.json"
    pdata = json.loads(ppath.read_text()) if ppath.exists() else None
    win = jdata.get("measure_window_epoch_ns", {})
    gc_log = parse_java_gclog(
        lat_dir / f"{cid}.gclog",
        cid,
        int(win.get("start", 0)),
        int(win.get("end", 0)),
    ) if jdata.get("runtime") == "java" else None
    loaded.append((cid, short_name, jdata, tdata, pdata, gc_log))

if not loaded:
    raise SystemExit("ERROR: No latency benchmark results found.")

checksums = {j["parity"]["route_self_check_checksum"] for _, _, j, _, _, _ in loaded}
if len(checksums) != 1:
    raise SystemExit(f"PARITY ERROR: route_self_check_checksum mismatch across variants: {checksums}")

cfg_keys = ["threads", "warmup_sec", "duration_sec", "drivers", "ttl_sec", "target_rate_ops", "seed"]
configs = {tuple(j["config"][k] for k in cfg_keys) for _, _, j, _, _, _ in loaded}
if len(configs) != 1:
    raise SystemExit(f"CONFIG MISMATCH ERROR across variants ({cfg_keys}): {configs}")

cfg = loaded[0][2]["config"]
target_rate = cfg["target_rate_ops"]

lines = []
lines.append("# Ride-Share Open-Loop Fixed-Rate Latency Benchmark")
lines.append("")
lines.append("## 1. Environment, Pacing & Parity Verification")
lines.append("")
lines.append("| Parameter | Value |")
lines.append("|---|---|")
lines.append(f"| CPU | {os.environ['LAT_CPU_MODEL']} ({os.environ['LAT_PHYS_CORES']} physical cores / {os.environ['LAT_LOGICAL_CPUS']} logical threads) |")
lines.append(f"| Memory / Kernel | {os.environ['LAT_TOTAL_RAM']} RAM / Linux {os.environ['LAT_KERNEL']} |")
lines.append(f"| Java 28 Runtime | {os.environ['LAT_JAVA_VER']} (`--enable-preview`, `UseCompactObjectHeaders=true`) |")
lines.append(f"| Go Toolchain | {os.environ['LAT_GO_VER']} (`xsync/v4` + `atomic.Pointer` + concurrent GC) |")
lines.append(f"| Rust Toolchain | {os.environ['LAT_RUST_VER']} (`papaya` + `seize` + `rustc-hash` + `tikv-jemallocator`) |")
lines.append(f"| Concurrency / Duration | {cfg['threads']} workers + 1 TTL sweeper (4 physical cores left free for concurrent GC vs spin-wait harness), {cfg['warmup_sec']}s warmup + {cfg['duration_sec']}s measured |")
lines.append(f"| Fleet & Graph | {fmt_int(cfg['drivers'])} active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL={cfg['ttl_sec']}s |")
rate_str = f"Open-loop fixed rate ({fmt_int(target_rate)} ops/s) — coordinated-omission-free latency = now - scheduled_time" if target_rate > 0 else "Closed-loop"
lines.append(f"| Pacing / Mix | {rate_str}; 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |")
prof_str = "Enabled (`--profile`: JFR + pprof + perf)" if os.environ.get("LAT_PROFILE") == "1" else "Disabled (unperturbed latency run; Java GC pauses via `-Xlog:gc`, Go pauses via `runtime.ReadMemStats`)"
lines.append(f"| Profiling Overhead | {prof_str} |")
lines.append(f"| A* Route Self-Check | PASS — identical checksum `{next(iter(checksums))}` across all {len(loaded)} variants |")
lines.append("")

lines.append("| Parity & Pacing Compliance | " + " | ".join(s for _, s, _, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Achieved Rate (ops/sec) | " + " | ".join(fmt_float(j["throughput"]["ops_per_sec"]) for _, _, j, _, _, _ in loaded) + " |")
if target_rate > 0:
    lines.append("| % of Target Rate | " + " | ".join(f"{(j['throughput']['ops_per_sec'] * 100.0 / target_rate):.2f}%" for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Total Measured Ops | " + " | ".join(fmt_int(j["throughput"]["total_ops"]) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Avg A* Nodes Expanded / Route | " + " | ".join(fmt_float(j["parity"]["avg_astar_nodes_expanded"], 2) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Match Success Rate (%) | " + " | ".join(f"{j['parity']['match_success_rate_pct']:.2f}%" for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Match CAS Retries | " + " | ".join(fmt_int(j["parity"]["match_cas_retries"]) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Spatial Cell Crossings | " + " | ".join(fmt_int(j["parity"]["cell_crossings"]) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| End Active Drivers | " + " | ".join(fmt_int(j["parity"]["end_active_drivers"]) for _, _, j, _, _, _ in loaded) + " |")
lines.append("")

lines.append("## 2. Coordinated-Omission-Free Tail Latency (All Operations)")
lines.append("")
lines.append("| Percentile | " + " | ".join(s for _, s, _, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
for label, key in [
    ("Mean", "mean"),
    ("p50", "p50"),
    ("p90", "p90"),
    ("p99", "p99"),
    ("p99.9", "p999"),
    ("p99.99", "p9999"),
    ("Max", "max"),
]:
    lines.append(f"| {label} | " + " | ".join(fmt_ns(j["latency_ns"]["all"][key]) for _, _, j, _, _, _ in loaded) + " |")
lines.append("")

lines.append("## 3. Per-Operation Tail Latency Breakdown")
lines.append("")
lines.append("| Operation | Metric | " + " | ".join(s for _, s, _, _, _, _ in loaded) + " |")
lines.append("|---|---|" + "|".join("---:" for _ in loaded) + "|")
for op in ["gps_update", "nearby_query", "match_and_route", "pool_churn"]:
    for label, key in [("p50", "p50"), ("p99", "p99"), ("p99.9", "p999"), ("Max", "max")]:
        lines.append(f"| `{op}` | {label} | " + " | ".join(fmt_ns(j["latency_ns"][op][key]) for _, _, j, _, _, _ in loaded) + " |")
lines.append("")

lines.append("## 4. Memory Footprint")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Avg Steady-State RSS (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["avg_rss"], 1) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Measured Peak RSS (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["peak_measured_rss"], 1) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Process VmHWM (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["vm_hwm"], 1) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| OS Max RSS (`/usr/bin/time`, MiB) | " + " | ".join(fmt_float(time_int(t, "Maximum resident set size (kbytes)") / 1024.0, 1) for _, _, _, t, _, _ in loaded) + " |")
lines.append("| Minor Page Faults | " + " | ".join(fmt_int(time_int(t, "Minor (reclaiming a frame) page faults")) for _, _, _, t, _, _ in loaded) + " |")
lines.append("| Major Page Faults | " + " | ".join(fmt_int(time_int(t, "Major (requiring I/O) page faults")) for _, _, _, t, _, _ in loaded) + " |")
lines.append("")

lines.append("## 5. GC Pauses, Stalls & Reclamation Telemetry")
lines.append("")
lines.append("*Note:* Workers spin-wait between scheduled operation timestamps in open-loop mode, so measured user CPU includes idle spin-wait cycles.")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Measured User CPU (s, incl. spin-pace) | " + " | ".join(fmt_float(j["cpu_measured"]["user_sec"], 2) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Measured Sys CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["sys_sec"], 2) for _, _, j, _, _, _ in loaded) + " |")
lines.append("| Voluntary Context Switches | " + " | ".join(fmt_int(time_int(t, "Voluntary context switches")) for _, _, _, t, _, _ in loaded) + " |")
lines.append("| Involuntary Context Switches | " + " | ".join(fmt_int(time_int(t, "Involuntary context switches")) for _, _, _, t, _, _ in loaded) + " |")
lines.append("| GC Collections (Measured) | " + " | ".join(fmt_int(j["gc"]["collections"]) if j["gc"]["available"] else "N/A (seize Epoch)" for _, _, j, _, _, _ in loaded) + " |")
lines.append("| GC Cycles/Pauses Time (Measured, ms) | " + " | ".join(fmt_int(j["gc"]["time_ms"]) if j["gc"]["available"] else "N/A (seize Epoch)" for _, _, j, _, _, _ in loaded) + " |")

def fmt_gc_bg_cpu(cid, j, p):
    if p is not None:
        return f"{p['buckets_cpu_sec']['memory_gc_reclaim']:,.2f}s"
    if j.get("runtime") == "java":
        return f"{j['cpu_by_thread_group']['gc_threads_sec']:,.2f}s"
    return "N/A"

def fmt_stw_pauses(cid, j, p, gclog):
    if j.get("runtime") == "java":
        if p is not None and p["jfr_extra"]["available"]:
            je = p["jfr_extra"]
            return f"{je['gc_pause_count']} / {je['gc_pause_total_ms']:.2f} ms / {je['gc_pause_max_ms']:.3f} ms"
        if gclog is not None and gclog["available"]:
            return f"{gclog['pause_count']} / {gclog['pause_total_ms']:.2f} ms / {gclog['pause_max_ms']:.3f} ms"
        return "N/A"
    if cid == "go_lockfree":
        ge = j.get("go_extra", {})
        if ge:
            return f"{ge['gc_pause_count']} / {ge['gc_pause_total_ms']:.2f} ms / {ge['gc_pause_max_ms']:.3f} ms"
        return "N/A"
    return "N/A (seize Epoch)"

def fmt_zgc_stalls(cid, j, p, gclog):
    if "_zgc_" not in cid:
        return "N/A"
    if p is not None and p["jfr_extra"]["available"]:
        je = p["jfr_extra"]
        return f"{je['zgc_alloc_stall_count']} ({je['zgc_alloc_stall_total_ms']:.2f} ms)"
    if gclog is not None and gclog["available"]:
        return f"{gclog['stall_count']} ({gclog['stall_total_ms']:.2f} ms)"
    return "N/A"

bg_label = "| GC Background Threads / SMR CPU (s) | " if all(p is not None for _, _, _, _, p, _ in loaded) else "| GC Background Threads CPU (s) | "
lines.append(bg_label + " | ".join(fmt_gc_bg_cpu(cid, j, p) for cid, _, j, _, p, _ in loaded) + " |")
lines.append("| GC STW Pauses (Count / Total / Max) | " + " | ".join(fmt_stw_pauses(cid, j, p, g) for cid, _, j, _, p, g in loaded) + " |")
lines.append("| ZGC Allocation Stalls | " + " | ".join(fmt_zgc_stalls(cid, j, p, g) for cid, _, j, _, p, g in loaded) + " |")

if all(p is not None for _, _, _, _, p, _ in loaded):
    lines.append("| Allocation Rate (GiB/s) | " + " | ".join(f"{p['jfr_extra']['alloc_gib_per_sec']:.3f}" if p["jfr_extra"]["available"] else "N/A" for _, _, _, _, p, _ in loaded) + " |")
    lines.append("| Allocated Bytes / Op | " + " | ".join(f"{p['jfr_extra']['alloc_bytes_per_op']:.1f} B" if p["jfr_extra"]["available"] else "N/A" for _, _, _, _, p, _ in loaded) + " |")
    lines.append("| GC Concurrent Phases (Count / Total) | " + " | ".join(f"{p['jfr_extra']['gc_concurrent_count']} / {p['jfr_extra']['gc_concurrent_total_ms']:.1f} ms" if p["jfr_extra"]["available"] and cid != "go_lockfree" else "N/A" for cid, _, _, _, p, _ in loaded) + " |")
lines.append("")

report = "\n".join(lines)
report_path = results_dir / "LATENCY_BENCHMARK_REPORT.md"
report_path.write_text(report + "\n")
print(report)
print(f"\nReport saved to: {report_path}")
PY
