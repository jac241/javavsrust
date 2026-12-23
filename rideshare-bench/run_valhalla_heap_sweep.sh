#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_DIR="$SCRIPT_DIR/java-bench"
RESULTS_DIR="$SCRIPT_DIR/results"
SWEEP_DIR="$RESULTS_DIR/heap_sweep"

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

HEAPS="2g 4g 8g 16g"
GC_MODE="zgc"
THREADS="$(detect_physical_cores)"
WARMUP=30
DURATION=60
DRIVERS=100000
TTL=10
RATE=0
SEED=42
PIN_XMS=0
SKIP_BUILD=0
PROFILE=1
INCLUDE_REFS=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --heaps) HEAPS="$2"; shift 2 ;;
        --gc) GC_MODE="$2"; shift 2 ;;
        --threads) THREADS="$2"; shift 2 ;;
        --warmup) WARMUP="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        --drivers) DRIVERS="$2"; shift 2 ;;
        --ttl) TTL="$2"; shift 2 ;;
        --rate) RATE="$2"; shift 2 ;;
        --seed) SEED="$2"; shift 2 ;;
        --pin-xms) PIN_XMS=1; shift ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        --profile) PROFILE=1; shift ;;
        --no-profile) PROFILE=0; shift ;;
        --no-refs) INCLUDE_REFS=0; shift ;;
        -h|--help)
            cat <<EOF
Usage: $0 [OPTIONS]
  --heaps "2g 4g 8g 16g"  Space-separated -Xmx heap caps to sweep (default: "2g 4g 8g 16g")
  --gc zgc|g1             GC collector to sweep: zgc (default) or g1 (CompressedOops + CompactHeaders on)
  --threads N             Worker threads (default: physical cores = $THREADS)
  --warmup S              Warmup duration in seconds (default: 30)
  --duration S            Measured duration in seconds (default: 60)
  --drivers N             Active fleet size (default: 100000)
  --ttl S                 Stale GPS TTL in seconds (default: 10)
  --rate N                Target aggregate ops/sec, 0=closed-loop (default: 0)
  --seed N                PRNG & road-graph seed (default: 42)
  --pin-xms               Also pass -Xms<heap> alongside -Xmx<heap> (default: off)
  --skip-build            Skip Maven -Pvalhalla build
  --profile               Enable JFR + JfrAnalyzer profiling (default)
  --no-profile            Disable profiling
  --no-refs               Omit reference columns (Adaptive Valhalla / Go / Rust) from report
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

case "$GC_MODE" in
    zgc|g1) ;;
    *)
        echo "ERROR: Invalid --gc '$GC_MODE'. Expected zgc or g1." >&2
        exit 1
        ;;
esac

locate_java28
JAVA_VERSION_STR="$(java -version 2>&1 | tr '\n' ' ' | sed 's/  */ /g')"

read -r -a HEAP_ARR <<< "$HEAPS"
if [[ "${#HEAP_ARR[@]}" -eq 0 ]]; then
    echo "ERROR: --heaps must specify at least one heap limit (e.g. \"2g 4g 8g 16g\")." >&2
    exit 1
fi

if [[ "$GC_MODE" == "g1" ]]; then
    GC_FLAG="-XX:+UseG1GC"
    GC_DISPLAY="G1GC"
    GC_VERIFIED_NOTE="$(java --enable-preview -XX:+UseG1GC -Xmx"${HEAP_ARR[0]}" -XX:+PrintFlagsFinal -version 2>&1 | awk '/UseCompressedOops|UseCompactObjectHeaders/ {printf "%s=%s ", $2, $4}' | sed 's/ *$//')"
else
    GC_FLAG="-XX:+UseZGC"
    GC_DISPLAY="ZGC"
    GC_VERIFIED_NOTE="no ZAdaptiveHeapSizing"
fi

echo "=== Valhalla Max-Heap Sweep Verification ===" >&2
echo "JAVA_HOME : $JAVA_HOME" >&2
echo "Java 28   : $JAVA_VERSION_STR" >&2
echo "GC Mode   : $GC_DISPLAY ($GC_FLAG; $GC_VERIFIED_NOTE; pin_xms=$PIN_XMS)" >&2
echo "Heaps     : ${HEAP_ARR[*]}" >&2
echo "Workload  : threads=$THREADS warmup=${WARMUP}s duration=${DURATION}s drivers=$DRIVERS ttl=${TTL}s rate=$RATE seed=$SEED profile=$PROFILE" >&2

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    echo "=== Building Java benchmark [valhalla --enable-preview profile] ===" >&2
    (cd "$JAVA_DIR" && mvn -q -Pvalhalla clean package)
fi

if [[ ! -d "$JAVA_DIR/target-valhalla/classes" || ! -d "$JAVA_DIR/target-valhalla/dependency" ]]; then
    echo "ERROR: Java valhalla build artifacts missing. Run without --skip-build." >&2
    exit 1
fi

mkdir -p "$SWEEP_DIR"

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

run_case() {
    local id="$1"
    shift
    echo "" >&2
    echo "=== Running [$id] ===" >&2
    /usr/bin/time -v -o "$SWEEP_DIR/${id}.time" "$@" \
        > "$SWEEP_DIR/${id}.json" \
        2> >(tee "$SWEEP_DIR/${id}.log" >&2)
}

SWEEP_CASES=()
for idx in "${!HEAP_ARR[@]}"; do
    heap="${HEAP_ARR[$idx]}"
    heap_tag="$(echo "$heap" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
    if [[ "$GC_MODE" == "g1" ]]; then
        case_id="valhalla_g1_xmx${heap_tag}"
        SWEEP_CASES+=("${case_id}|Valhalla G1 (-Xmx${heap})")
        VARIANT_LABEL="Java 28 EA (G1GC -Xmx${heap}, Valhalla)"
    else
        case_id="valhalla_xmx${heap_tag}"
        SWEEP_CASES+=("${case_id}|Valhalla (-Xmx${heap})")
        VARIANT_LABEL="Java 28 EA (ZGC -Xmx${heap}, Valhalla)"
    fi

    VM_FLAGS=(--enable-preview "$GC_FLAG" "-Xmx${heap}")
    if [[ "$PIN_XMS" -eq 1 ]]; then
        VM_FLAGS+=("-Xms${heap}")
    fi

    if [[ "$PROFILE" -eq 1 ]]; then
        JFR_OPTS="-XX:StartFlightRecording=filename=$SWEEP_DIR/${case_id}.jfr,jdk.CPUTimeSample#enabled=true,jdk.CPUTimeSample#throttle=10ms,jdk.ObjectAllocationSample#enabled=true,jdk.ObjectAllocationSample#throttle=1000/s,jdk.GCPhasePause#enabled=true,jdk.GCPhaseConcurrent#enabled=true,jdk.ZAllocationStall#enabled=true"
        run_case "$case_id" \
            java "${VM_FLAGS[@]}" -Xlog:jfr*=off "$JFR_OPTS" -cp "$JAVA_VAL_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "$VARIANT_LABEL"
        echo "=== Analyzing JFR [$case_id] ===" >&2
        java --enable-preview -cp "$JAVA_VAL_CP" rideshare.JfrAnalyzer \
            "$SWEEP_DIR/${case_id}.jfr" \
            "$SWEEP_DIR/${case_id}.json" \
            "$SWEEP_DIR/${case_id}.profile.json"
    else
        rm -f "$SWEEP_DIR/${case_id}.profile.json"
        run_case "$case_id" \
            java "${VM_FLAGS[@]}" -cp "$JAVA_VAL_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "$VARIANT_LABEL"
    fi

    if [[ "$idx" -lt $(( ${#HEAP_ARR[@]} - 1 )) ]]; then
        sleep 3
    fi
done

CPU_MODEL="$(lscpu | awk -F: '/Model name/ {sub(/^[ \t]+/, "", $2); print $2; exit}')"
LOGICAL_CPUS="$(nproc)"
TOTAL_RAM="$(free -h | awk '/^Mem:/ {print $2}')"
KERNEL_VER="$(uname -r)"

export SWEEP_CPU_MODEL="$CPU_MODEL"
export SWEEP_PHYS_CORES="$THREADS"
export SWEEP_LOGICAL_CPUS="$LOGICAL_CPUS"
export SWEEP_TOTAL_RAM="$TOTAL_RAM"
export SWEEP_KERNEL="$KERNEL_VER"
export SWEEP_JAVA_VER="$JAVA_VERSION_STR"
export SWEEP_GC_MODE="$GC_MODE"
export SWEEP_GC_FLAG="$GC_FLAG"
export SWEEP_GC_DISPLAY="$GC_DISPLAY"
export SWEEP_GC_NOTE="$GC_VERIFIED_NOTE"
export SWEEP_HEAPS="${HEAP_ARR[*]}"
export SWEEP_PIN_XMS="$PIN_XMS"
export SWEEP_RESULTS_DIR="$RESULTS_DIR"
export SWEEP_DIR="$SWEEP_DIR"
export SWEEP_INCLUDE_REFS="$INCLUDE_REFS"
export SWEEP_CASES_SPEC="$(IFS=';'; echo "${SWEEP_CASES[*]}")"

python3 - <<'PY'
import json
import os
from pathlib import Path

results_dir = Path(os.environ["SWEEP_RESULTS_DIR"])
sweep_dir = Path(os.environ["SWEEP_DIR"])
include_refs = os.environ["SWEEP_INCLUDE_REFS"] == "1"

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

sweep_loaded = []
for item in os.environ["SWEEP_CASES_SPEC"].split(";"):
    cid, short_name = item.split("|", 1)
    jdata = json.loads((sweep_dir / f"{cid}.json").read_text())
    tdata = parse_time_file(sweep_dir / f"{cid}.time")
    ppath = sweep_dir / f"{cid}.profile.json"
    pdata = json.loads(ppath.read_text()) if ppath.exists() else None
    sweep_loaded.append((cid, short_name, jdata, tdata, pdata))

cfg_keys = ["threads", "warmup_sec", "duration_sec", "drivers", "ttl_sec", "target_rate_ops", "seed"]
sweep_cfgs = {tuple(j["config"][k] for k in cfg_keys) for _, _, j, _, _ in sweep_loaded}
if len(sweep_cfgs) != 1:
    raise SystemExit(f"CONFIG MISMATCH within heap sweep: {sweep_cfgs}")
target_cfg = next(iter(sweep_cfgs))
cfg = sweep_loaded[0][2]["config"]

gc_mode = os.environ["SWEEP_GC_MODE"]
loaded = list(sweep_loaded)
if include_refs:
    if gc_mode == "g1":
        ref_candidates = [
            (sweep_dir / "valhalla_xmx8g", "valhalla_xmx8g", "Valhalla ZGC (-Xmx8g)"),
            (sweep_dir / "valhalla_xmx16g", "valhalla_xmx16g", "Valhalla ZGC (-Xmx16g)"),
            (results_dir / "java_valhalla", "java_valhalla", "Valhalla ZGC (Adaptive)"),
            (results_dir / "go_lockfree", "go_lockfree", "Go 1.27 (xsync + GC)"),
            (results_dir / "rust_lockfree", "rust_lockfree", "Rust (seize + jemalloc)"),
        ]
    else:
        ref_candidates = [
            (results_dir / "java_valhalla", "java_valhalla", "Valhalla (Adaptive)"),
            (results_dir / "go_lockfree", "go_lockfree", "Go 1.27 (xsync + GC)"),
            (results_dir / "rust_lockfree", "rust_lockfree", "Rust (seize + jemalloc)"),
        ]
    for stem, cid, short_name in ref_candidates:
        jpath = Path(f"{stem}.json")
        if not jpath.exists():
            continue
        jdata = json.loads(jpath.read_text())
        ref_cfg = tuple(jdata["config"][k] for k in cfg_keys)
        if ref_cfg != target_cfg:
            continue
        tdata = parse_time_file(Path(f"{stem}.time"))
        ppath = Path(f"{stem}.profile.json")
        pdata = json.loads(ppath.read_text()) if ppath.exists() else None
        loaded.append((cid, short_name, jdata, tdata, pdata))

checksums = {j["parity"]["route_self_check_checksum"] for _, _, j, _, _ in loaded}
if len(checksums) != 1:
    raise SystemExit(f"PARITY ERROR: route_self_check_checksum mismatch across variants: {checksums}")

base_cid, base_name, base_j, _, _ = next(
    (entry for entry in loaded if entry[0] == "java_valhalla"),
    sweep_loaded[-1],
)
base_ops = base_j["throughput"]["ops_per_sec"]

lines = []
lines.append(f"# Java 28 Valhalla {os.environ['SWEEP_GC_DISPLAY']} Max-Heap Sweep (`{os.environ['SWEEP_GC_FLAG']} -Xmx{{...}}`)")
lines.append("")
lines.append("## 1. Environment, Workload & Parity Counters")
lines.append("")
lines.append("| Parameter | Value |")
lines.append("|---|---|")
lines.append(f"| CPU | {os.environ['SWEEP_CPU_MODEL']} ({os.environ['SWEEP_PHYS_CORES']} physical cores / {os.environ['SWEEP_LOGICAL_CPUS']} logical threads) |")
lines.append(f"| Memory / Kernel | {os.environ['SWEEP_TOTAL_RAM']} RAM / Linux {os.environ['SWEEP_KERNEL']} |")
lines.append(f"| Java 28 Runtime | {os.environ['SWEEP_JAVA_VER']} |")
xms_note = "with -Xms pinned to -Xmx" if os.environ["SWEEP_PIN_XMS"] == "1" else "without -Xms pinned"
lines.append(f"| Sweep Flags | `--enable-preview {os.environ['SWEEP_GC_FLAG']} -Xmx<cap>` ({xms_note}; `{os.environ['SWEEP_GC_NOTE']}`) |")
lines.append(f"| Heaps Swept | `{os.environ['SWEEP_HEAPS']}` |")
lines.append(f"| Concurrency / Duration | {cfg['threads']} worker threads + 1 TTL sweeper, {cfg['warmup_sec']}s warmup + {cfg['duration_sec']}s measured |")
lines.append(f"| Fleet & Graph | {fmt_int(cfg['drivers'])} active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL={cfg['ttl_sec']}s |")
rate_label = "Closed-loop (max throughput)" if cfg["target_rate_ops"] == 0 else f"Open-loop ({fmt_int(cfg['target_rate_ops'])} ops/s)"
lines.append(f"| Pacing / Mix | {rate_label}; 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |")
lines.append(f"| A* Route Self-Check | PASS — identical checksum `{next(iter(checksums))}` across all {len(loaded)} columns |")
lines.append("")

lines.append("| Parity Metric | " + " | ".join(s for _, s, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Valhalla Value Classes Active | " + " | ".join(str(j["valhalla_enabled"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| A* Self-Check Checksum | " + " | ".join(f"`{j['parity']['route_self_check_checksum']}`" for _, _, j, _, _ in loaded) + " |")
lines.append("| Avg A* Nodes Expanded / Route | " + " | ".join(fmt_float(j["parity"]["avg_astar_nodes_expanded"], 2) for _, _, j, _, _ in loaded) + " |")
lines.append("| Match Success Rate (%) | " + " | ".join(f"{j['parity']['match_success_rate_pct']:.2f}%" for _, _, j, _, _ in loaded) + " |")
lines.append("| Match CAS Retries | " + " | ".join(fmt_int(j["parity"]["match_cas_retries"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| Spatial Cell Crossings | " + " | ".join(fmt_int(j["parity"]["cell_crossings"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| End Active Drivers | " + " | ".join(fmt_int(j["parity"]["end_active_drivers"]) for _, _, j, _, _ in loaded) + " |")
lines.append("")

lines.append("## 2. Throughput & Relative Scaling")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Throughput (ops/sec) | " + " | ".join(fmt_float(j["throughput"]["ops_per_sec"]) for _, _, j, _, _ in loaded) + " |")
lines.append(f"| Relative vs. `{base_name}` | " + " | ".join(f"{(j['throughput']['ops_per_sec'] / base_ops if base_ops else 0.0):.2f}x" for _, _, j, _, _ in loaded) + " |")
lines.append("| Total Measured Ops | " + " | ".join(fmt_int(j["throughput"]["total_ops"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| `gps_update` Ops | " + " | ".join(fmt_int(j["throughput"]["gps_ops"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| `nearby_query` Ops | " + " | ".join(fmt_int(j["throughput"]["nearby_ops"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| `match_and_route` Ops | " + " | ".join(fmt_int(j["throughput"]["match_ops"]) for _, _, j, _, _ in loaded) + " |")
lines.append("| `pool_churn` Ops | " + " | ".join(fmt_int(j["throughput"]["churn_ops"]) for _, _, j, _, _ in loaded) + " |")
lines.append("")

lines.append("## 3. Latency Breakdown (All Ops & Per-Operation)")
lines.append("")
lines.append("| Operation | Metric | " + " | ".join(s for _, s, _, _, _ in loaded) + " |")
lines.append("|---|---|" + "|".join("---:" for _ in loaded) + "|")
for label, key in [("Mean", "mean"), ("p50", "p50"), ("p99", "p99"), ("p99.9", "p999"), ("p99.99", "p9999"), ("Max", "max")]:
    lines.append(f"| `all` | {label} | " + " | ".join(fmt_ns(j["latency_ns"]["all"][key]) for _, _, j, _, _ in loaded) + " |")
for op in ["gps_update", "nearby_query", "match_and_route", "pool_churn"]:
    for label, key in [("p50", "p50"), ("p99", "p99"), ("p99.9", "p999"), ("Max", "max")]:
        lines.append(f"| `{op}` | {label} | " + " | ".join(fmt_ns(j["latency_ns"][op][key]) for _, _, j, _, _ in loaded) + " |")
lines.append("")

lines.append("## 4. Memory Footprint")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Avg Steady-State RSS (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["avg_rss"], 1) for _, _, j, _, _ in loaded) + " |")
lines.append("| Measured Peak RSS (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["peak_measured_rss"], 1) for _, _, j, _, _ in loaded) + " |")
lines.append("| Process VmHWM (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["vm_hwm"], 1) for _, _, j, _, _ in loaded) + " |")
lines.append("| OS Max RSS (`/usr/bin/time`, MiB) | " + " | ".join(fmt_float(time_int(t, "Maximum resident set size (kbytes)") / 1024.0, 1) for _, _, _, t, _ in loaded) + " |")
lines.append("| Minor Page Faults | " + " | ".join(fmt_int(time_int(t, "Minor (reclaiming a frame) page faults")) for _, _, _, t, _ in loaded) + " |")
lines.append("| Major Page Faults | " + " | ".join(fmt_int(time_int(t, "Major (requiring I/O) page faults")) for _, _, _, t, _ in loaded) + " |")
lines.append("")

lines.append("## 5. CPU Efficiency, GC Overhead & Allocation Pressure")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Measured User CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["user_sec"], 2) for _, _, j, _, _ in loaded) + " |")
lines.append("| Measured Sys CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["sys_sec"], 2) for _, _, j, _, _ in loaded) + " |")
lines.append("| Measured Total CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["total_sec"], 2) for _, _, j, _, _ in loaded) + " |")
lines.append("| CPU Cost / Op (ns) | " + " | ".join(fmt_float(j["cpu_measured"]["ns_per_op"], 1) for _, _, j, _, _ in loaded) + " |")
lines.append("| GC Collections (Measured) | " + " | ".join(fmt_int(j["gc"]["collections"]) if j["gc"]["available"] else "N/A (seize Epoch)" for _, _, j, _, _ in loaded) + " |")
lines.append("| GC Cycles/Pauses Time (Measured, ms) | " + " | ".join(fmt_int(j["gc"]["time_ms"]) if j["gc"]["available"] else "N/A (seize Epoch)" for _, _, j, _, _ in loaded) + " |")

if all(p is not None for _, _, _, _, p in loaded):
    for label, key in [
        ("Memory Management CPU (% / ns per op)", "memory_management"),
        ("Concurrency & Sync CPU (% / ns per op)", "concurrency_sync"),
        ("Application Logic CPU (% / ns per op)", "app_logic"),
        ("Runtime / Harness / OS CPU (% / ns per op)", "runtime_harness_os"),
    ]:
        row = []
        for _, _, j, _, p in loaded:
            pct = p["rollup_pct"][key]
            tot_cpu = p["total_measured_cpu_sec"]
            tot_ops = max(1, j["throughput"]["total_ops"])
            ns_op = (tot_cpu * (pct / 100.0) * 1_000_000_000.0) / tot_ops
            row.append(f"{pct:.2f}% ({ns_op:,.1f} ns/op)")
        lines.append(f"| {label} | " + " | ".join(row) + " |")

    lines.append("| GC Background Threads / SMR CPU | " + " | ".join(f"{(p['buckets_cpu_sec']['memory_gc_reclaim'] * 100.0 / max(1e-9, p['total_measured_cpu_sec'])):.2f}% ({p['buckets_cpu_sec']['memory_gc_reclaim']:,.2f}s)" for _, _, _, _, p in loaded) + " |")
    lines.append("| Allocation Rate (GiB/s) | " + " | ".join(f"{p['jfr_extra']['alloc_gib_per_sec']:.3f}" if p["jfr_extra"]["available"] else "N/A" for _, _, _, _, p in loaded) + " |")
    lines.append("| Allocated Bytes / Op | " + " | ".join(f"{p['jfr_extra']['alloc_bytes_per_op']:.1f} B" if p["jfr_extra"]["available"] else "N/A" for _, _, _, _, p in loaded) + " |")
    lines.append("| GC STW Pauses (Count / Total / Max) | " + " | ".join(f"{p['jfr_extra']['gc_pause_count']} / {p['jfr_extra']['gc_pause_total_ms']:.2f} ms / {p['jfr_extra']['gc_pause_max_ms']:.3f} ms" if p["jfr_extra"]["available"] else "N/A" for _, _, _, _, p in loaded) + " |")
    lines.append("| GC Concurrent Phases (Count / Total) | " + " | ".join(f"{p['jfr_extra']['gc_concurrent_count']} / {p['jfr_extra']['gc_concurrent_total_ms']:.1f} ms" if p["jfr_extra"]["available"] and cid != "go_lockfree" else "N/A" for cid, _, _, _, p in loaded) + " |")
    lines.append("| **ZGC Allocation Stalls** | " + " | ".join(f"{p['jfr_extra']['zgc_alloc_stall_count']} ({p['jfr_extra']['zgc_alloc_stall_total_ms']:.2f} ms)" if p["jfr_extra"]["available"] and cid != "go_lockfree" and not cid.startswith("valhalla_g1_") else "N/A" for cid, _, _, _, p in loaded) + " |")
lines.append("")

sweep_profiled = [(cid, short_name, p) for cid, short_name, _, _, p in sweep_loaded if p is not None]
if sweep_profiled:
    lines.append("## 6. Top-10 Worker Hotspots per Heap Cap (JFR)")
    lines.append("")
    for _, short_name, p in sweep_profiled:
        lines.append(f"**{short_name}** (`{p['profiler']}`, worker samples={fmt_int(p['samples_worker'])}):")
        lines.append("")
        lines.append("| Rank | Symbol / Source | Bucket | % Worker Samples |")
        lines.append("|---:|---|---|---:|")
        for idx, h in enumerate(p["top_hotspots"], 1):
            sym_clean = h["symbol"].replace("|", "\\|")
            lines.append(f"| {idx} | `{sym_clean}` | `{h['bucket']}` | {h['pct_of_worker']:.2f}% |")
        lines.append("")

report = "\n".join(lines)
report_name = "VALHALLA_G1_SWEEP_REPORT.md" if gc_mode == "g1" else "VALHALLA_HEAP_SWEEP_REPORT.md"
report_path = results_dir / report_name
report_path.write_text(report + "\n")
print(report)
print(f"\nReport saved to: {report_path}")
PY
