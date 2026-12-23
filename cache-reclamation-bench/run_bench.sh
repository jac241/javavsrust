#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_DIR="$SCRIPT_DIR/java-bench"
RUST_DIR="$SCRIPT_DIR/rust-bench"
RESULTS_DIR="$SCRIPT_DIR/results"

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

THREADS="$(detect_physical_cores)"
WARMUP=30
DURATION=60
CAPACITY=250000
KEYSPACE=2000000
ALPHA="0.99"
TTL=5
RATE=0
SEED=42
JAVA_VM_OPTS="-XX:+UseZGC -XX:+ZAdaptiveHeapSizing"
SKIP_BUILD=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --threads) THREADS="$2"; shift 2 ;;
        --warmup) WARMUP="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        --capacity) CAPACITY="$2"; shift 2 ;;
        --keyspace) KEYSPACE="$2"; shift 2 ;;
        --alpha) ALPHA="$2"; shift 2 ;;
        --ttl) TTL="$2"; shift 2 ;;
        --rate) RATE="$2"; shift 2 ;;
        --seed) SEED="$2"; shift 2 ;;
        --java-vm-opts) JAVA_VM_OPTS="$2"; shift 2 ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        -h|--help)
            cat <<EOF
Usage: $0 [OPTIONS]
  --threads N           Worker threads (default: physical cores = $THREADS)
  --warmup S            Warmup duration in seconds (default: 30)
  --duration S          Measured duration in seconds (default: 60)
  --capacity N          Max cache entries (default: 250000)
  --keyspace N          Zipfian key space size (default: 2000000)
  --alpha F             Zipfian exponent alpha (default: 0.99)
  --ttl S               Expire-after-write TTL in seconds (default: 5)
  --rate N              Target aggregate ops/sec, 0=closed-loop (default: 0)
  --seed N              PRNG base seed (default: 42)
  --java-vm-opts STR    JVM VM options (default: "-XX:+UseZGC -XX:+ZAdaptiveHeapSizing")
  --skip-build          Skip Maven and Cargo builds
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

locate_java28

JAVA_VERSION_STR="$(java -version 2>&1 | tr '\n' ' ' | sed 's/  */ /g')"
RUSTC_VERSION_STR="$(rustc --version)"
export RUSTC_VERSION="$RUSTC_VERSION_STR"

echo "=== Toolchain Verification ===" >&2
echo "JAVA_HOME : $JAVA_HOME" >&2
echo "Java      : $JAVA_VERSION_STR" >&2
echo "Rust      : $RUSTC_VERSION_STR" >&2
echo "Workload  : threads=$THREADS warmup=${WARMUP}s duration=${DURATION}s capacity=$CAPACITY keyspace=$KEYSPACE alpha=$ALPHA ttl=${TTL}s rate=$RATE seed=$SEED" >&2

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    echo "=== Building Java benchmark (Maven + Java 28 EA) ===" >&2
    (cd "$JAVA_DIR" && mvn -q clean package)

    echo "=== Building Rust benchmark (Cargo release) ===" >&2
    (cd "$RUST_DIR" && cargo build --release --quiet)
fi

if [[ ! -d "$JAVA_DIR/target/classes" || ! -d "$JAVA_DIR/target/dependency" ]]; then
    echo "ERROR: Java build artifacts missing under $JAVA_DIR/target. Run without --skip-build." >&2
    exit 1
fi
if [[ ! -x "$RUST_DIR/target/release/rust-bench" ]]; then
    echo "ERROR: Rust binary missing at $RUST_DIR/target/release/rust-bench. Run without --skip-build." >&2
    exit 1
fi

mkdir -p "$RESULTS_DIR"
rm -f "$RESULTS_DIR"/java_g1gc.*

COMMON_ARGS=(
    --threads "$THREADS"
    --warmup "$WARMUP"
    --duration "$DURATION"
    --capacity "$CAPACITY"
    --keyspace "$KEYSPACE"
    --alpha "$ALPHA"
    --ttl "$TTL"
    --rate "$RATE"
    --seed "$SEED"
)

JAVA_CP="$JAVA_DIR/target/classes:$JAVA_DIR/target/dependency/*"
read -r -a JAVA_VM_ARR <<< "$JAVA_VM_OPTS"

run_case() {
    local id="$1"
    shift
    echo "" >&2
    echo "=== Running [$id] ===" >&2
    /usr/bin/time -v -o "$RESULTS_DIR/${id}.time" "$@" \
        > "$RESULTS_DIR/${id}.json" \
        2> >(tee "$RESULTS_DIR/${id}.log" >&2)
}

run_case "java_zgc" \
    java "${JAVA_VM_ARR[@]}" -cp "$JAVA_CP" bench.CacheBench \
    "${COMMON_ARGS[@]}" --variant "Java 28 EA (Caffeine 3.3.1, ZGC Adaptive Heap)"

sleep 3

run_case "rust_moka" \
    "$RUST_DIR/target/release/rust-bench" \
    "${COMMON_ARGS[@]}" --variant "Rust ($RUSTC_VERSION_STR, Moka 0.12 + jemalloc)"

CPU_MODEL="$(lscpu | awk -F: '/Model name/ {sub(/^[ \t]+/, "", $2); print $2; exit}')"
LOGICAL_CPUS="$(nproc)"
TOTAL_RAM="$(free -h | awk '/^Mem:/ {print $2}')"
KERNEL_VER="$(uname -r)"

export BENCH_CPU_MODEL="$CPU_MODEL"
export BENCH_PHYS_CORES="$THREADS"
export BENCH_LOGICAL_CPUS="$LOGICAL_CPUS"
export BENCH_TOTAL_RAM="$TOTAL_RAM"
export BENCH_KERNEL="$KERNEL_VER"
export BENCH_JAVA_VER="$JAVA_VERSION_STR"
export BENCH_RUST_VER="$RUSTC_VERSION_STR"
export BENCH_JAVA_VM_OPTS="$JAVA_VM_OPTS"
export BENCH_RESULTS_DIR="$RESULTS_DIR"

python3 - <<'PY'
import json
import os
import re
from pathlib import Path

results_dir = Path(os.environ["BENCH_RESULTS_DIR"])
cases = [
    ("java_zgc", "Java 28 EA (ZGC Adaptive)"),
    ("rust_moka", "Rust (Moka 0.12 + jemalloc)"),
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

loaded = []
for cid, short_name in cases:
    jpath = results_dir / f"{cid}.json"
    tpath = results_dir / f"{cid}.time"
    jdata = json.loads(jpath.read_text())
    tdata = parse_time_file(tpath)
    loaded.append((cid, short_name, jdata, tdata))

rust_ops = next(j["throughput"]["ops_per_sec"] for cid, _, j, _ in loaded if cid == "rust_moka")
cfg = loaded[0][2]["config"]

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

lines = []
lines.append("# Concurrent Cache Benchmark Report: Java 28 EA (Caffeine) vs. Rust (Moka)")
lines.append("")
lines.append("## 1. Environment & Workload Configuration")
lines.append("")
lines.append("| Parameter | Value |")
lines.append("|---|---|")
lines.append(f"| CPU | {os.environ['BENCH_CPU_MODEL']} ({os.environ['BENCH_PHYS_CORES']} physical cores / {os.environ['BENCH_LOGICAL_CPUS']} logical threads) |")
lines.append(f"| Memory / Kernel | {os.environ['BENCH_TOTAL_RAM']} RAM / Linux {os.environ['BENCH_KERNEL']} |")
lines.append(f"| Java Runtime | {os.environ['BENCH_JAVA_VER']} |")
lines.append(f"| Java VM Flags | `{os.environ['BENCH_JAVA_VM_OPTS']}` (JEP 546 automatic heap sizing; no `-Xms`/`-Xmx`) |")
lines.append(f"| Rust Toolchain | {os.environ['BENCH_RUST_VER']} |")
lines.append(f"| Concurrency / Duration | {cfg['threads']} worker threads, {cfg['warmup_sec']}s warmup + {cfg['duration_sec']}s measured |")
lines.append(f"| Cache Capacity & Keyspace | {fmt_int(cfg['capacity'])} max entries, {fmt_int(cfg['keyspace'])} keys, Zipf alpha={cfg['alpha']:.2f}, TTL={cfg['ttl_sec']}s |")
rate_label = "Closed-loop (max throughput)" if cfg["target_rate_ops"] == 0 else f"Open-loop ({fmt_int(cfg['target_rate_ops'])} ops/s)"
lines.append(f"| Pacing / Mix | {rate_label}; 85% `get` (compute-on-miss), 10% `insert`, 5% `invalidate` |")
lines.append("")

lines.append("## 2. Throughput & Operations")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Throughput (ops/sec) | " + " | ".join(fmt_float(j["throughput"]["ops_per_sec"]) for _, _, j, _ in loaded) + " |")
lines.append("| Relative vs Rust | " + " | ".join(f"{(j['throughput']['ops_per_sec'] / rust_ops if rust_ops else 0.0):.2f}x" for _, _, j, _ in loaded) + " |")
lines.append("| Total Measured Ops | " + " | ".join(fmt_int(j["throughput"]["total_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `get` Ops | " + " | ".join(fmt_int(j["throughput"]["get_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `get` Hit Rate (%) | " + " | ".join(f"{j['throughput']['get_hit_rate_pct']:.2f}%" for _, _, j, _ in loaded) + " |")
lines.append("| `insert` Ops | " + " | ".join(fmt_int(j["throughput"]["insert_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `invalidate` Ops | " + " | ".join(fmt_int(j["throughput"]["invalidate_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| End Cache Size | " + " | ".join(fmt_int(j["throughput"]["end_cache_size"]) for _, _, j, _ in loaded) + " |")
lines.append("| Blackhole Checksum | " + " | ".join(f"`{j['throughput']['blackhole']}`" for _, _, j, _ in loaded) + " |")
lines.append("")

lines.append("## 3. Tail Latency (All Operations)")
lines.append("")
lines.append("| Percentile | " + " | ".join(s for _, s, _, _ in loaded) + " |")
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
    lines.append(f"| {label} | " + " | ".join(fmt_ns(j["latency_ns"]["all"][key]) for _, _, j, _ in loaded) + " |")
lines.append("")

lines.append("## 4. Per-Operation Tail Latency Breakdown")
lines.append("")
lines.append("| Operation | Metric | " + " | ".join(s for _, s, _, _ in loaded) + " |")
lines.append("|---|---|" + "|".join("---:" for _ in loaded) + "|")
for op in ["get", "insert", "invalidate"]:
    for label, key in [("p50", "p50"), ("p99", "p99"), ("p99.9", "p999"), ("Max", "max")]:
        lines.append(f"| `{op}` | {label} | " + " | ".join(fmt_ns(j["latency_ns"][op][key]) for _, _, j, _ in loaded) + " |")
lines.append("")

lines.append("## 5. CPU Time & Efficiency")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Measured User CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["user_sec"], 2) for _, _, j, _ in loaded) + " |")
lines.append("| Measured Sys CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["sys_sec"], 2) for _, _, j, _ in loaded) + " |")
lines.append("| Measured Total CPU (s) | " + " | ".join(fmt_float(j["cpu_measured"]["total_sec"], 2) for _, _, j, _ in loaded) + " |")
lines.append("| CPU Cost / Op (ns) | " + " | ".join(fmt_float(j["cpu_measured"]["ns_per_op"], 1) for _, _, j, _ in loaded) + " |")
lines.append("| Process User CPU (`/usr/bin/time`, s) | " + " | ".join(fmt_float(time_float(t, "User time (seconds)"), 2) for _, _, _, t in loaded) + " |")
lines.append("| Process Sys CPU (`/usr/bin/time`, s) | " + " | ".join(fmt_float(time_float(t, "System time (seconds)"), 2) for _, _, _, t in loaded) + " |")
lines.append("| Process CPU Utilization (%) | " + " | ".join(t.get("Percent of CPU this job got", "N/A") for _, _, _, t in loaded) + " |")
lines.append("| Voluntary Context Switches | " + " | ".join(fmt_int(time_int(t, "Voluntary context switches")) for _, _, _, t in loaded) + " |")
lines.append("| Involuntary Context Switches | " + " | ".join(fmt_int(time_int(t, "Involuntary context switches")) for _, _, _, t in loaded) + " |")
lines.append("")

lines.append("## 6. Memory & Reclamation Footprint")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Avg Steady-State RSS (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["avg_rss"], 1) for _, _, j, _ in loaded) + " |")
lines.append("| Measured Peak RSS (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["peak_measured_rss"], 1) for _, _, j, _ in loaded) + " |")
lines.append("| Process VmHWM (MiB) | " + " | ".join(fmt_float(j["memory_mib"]["vm_hwm"], 1) for _, _, j, _ in loaded) + " |")
lines.append("| OS Max RSS (`/usr/bin/time`, MiB) | " + " | ".join(fmt_float(time_int(t, "Maximum resident set size (kbytes)") / 1024.0, 1) for _, _, _, t in loaded) + " |")
lines.append("| Minor Page Faults | " + " | ".join(fmt_int(time_int(t, "Minor (reclaiming a frame) page faults")) for _, _, _, t in loaded) + " |")
lines.append("| Major Page Faults | " + " | ".join(fmt_int(time_int(t, "Major (requiring I/O) page faults")) for _, _, _, t in loaded) + " |")
lines.append("| GC Collections (Measured) | " + " | ".join(fmt_int(j["gc"]["collections"]) if j["gc"]["available"] else "N/A (ARC)" for _, _, j, _ in loaded) + " |")
lines.append("| GC Cycles/Pauses Time (Measured, ms) | " + " | ".join(fmt_int(j["gc"]["time_ms"]) if j["gc"]["available"] else "N/A (ARC)" for _, _, j, _ in loaded) + " |")
lines.append("")

report = "\n".join(lines)
report_path = results_dir / "BENCHMARK_REPORT.md"
report_path.write_text(report + "\n")
print(report)
print(f"\nReport saved to: {report_path}")
PY
