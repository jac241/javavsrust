#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAVA_DIR="$SCRIPT_DIR/java-bench"
GO_DIR="$SCRIPT_DIR/go-bench"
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
DRIVERS=100000
TTL=10
RATE=0
SEED=42
JAVA_VM_OPTS="-XX:+UseZGC -XX:+ZAdaptiveHeapSizing"
GRAAL_VM_OPTS="-XX:+UseZGC"
ONLY_VARIANT="all"
SKIP_BUILD=0
PROFILE=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --threads) THREADS="$2"; shift 2 ;;
        --warmup) WARMUP="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        --drivers) DRIVERS="$2"; shift 2 ;;
        --ttl) TTL="$2"; shift 2 ;;
        --rate) RATE="$2"; shift 2 ;;
        --seed) SEED="$2"; shift 2 ;;
        --java-vm-opts) JAVA_VM_OPTS="$2"; shift 2 ;;
        --graal-vm-opts) GRAAL_VM_OPTS="$2"; shift 2 ;;
        --only) ONLY_VARIANT="$2"; shift 2 ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        --profile) PROFILE=1; shift ;;
        --no-profile) PROFILE=0; shift ;;
        -h|--help)
            cat <<EOF
Usage: $0 [OPTIONS]
  --threads N         Worker threads (default: physical cores = $THREADS)
  --warmup S          Warmup duration in seconds (default: 30)
  --duration S        Measured duration in seconds (default: 60)
  --drivers N         Active fleet size (default: 100000)
  --ttl S             Stale GPS TTL in seconds (default: 10)
  --rate N            Target aggregate ops/sec, 0=closed-loop (default: 0)
  --seed N            PRNG & road-graph seed (default: 42)
  --java-vm-opts STR  Java 28 VM options (default: "-XX:+UseZGC -XX:+ZAdaptiveHeapSizing")
  --graal-vm-opts STR GraalVM 25 VM options (default: "-XX:+UseZGC")
  --only VARIANT      Run only one variant: all|java_identity|java_valhalla|java_graal25|go_lockfree|rust_lockfree (default: all)
  --skip-build        Skip Maven and Cargo builds
  --profile           Enable JFR + perf memory-vs-logic profiling (default)
  --no-profile        Disable profiling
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

locate_graal25() {
    local candidate=""
    if [[ -n "${GRAAL25_HOME:-}" && -x "${GRAAL25_HOME}/bin/java" ]]; then
        candidate="$GRAAL25_HOME"
    elif [[ -x "$HOME/.sdkman/candidates/java/25.3.4+1.r25-graal/bin/java" ]]; then
        candidate="$HOME/.sdkman/candidates/java/25.3.4+1.r25-graal"
    else
        local dir
        for dir in $(ls -dt "$HOME/.sdkman/candidates/java"/25*graal* 2>/dev/null || true); do
            if [[ -x "$dir/bin/java" ]]; then
                candidate="$dir"
                break
            fi
        done
    fi

    if [[ -z "$candidate" ]]; then
        echo "ERROR: Could not find an Oracle GraalVM 25 installation. Set GRAAL25_HOME or install under ~/.sdkman/candidates/java/25*graal*." >&2
        exit 1
    fi

    local ver_out
    ver_out="$("$candidate/bin/java" -version 2>&1 || true)"
    if ! echo "$ver_out" | grep -q '"25' || ! echo "$ver_out" | grep -qE 'GraalVM|jvmci'; then
        echo "ERROR: Expected Oracle GraalVM 25 at $candidate, got:" >&2
        echo "$ver_out" >&2
        exit 1
    fi

    export GRAAL25_HOME="$candidate"
    GRAAL25_VERSION_STR="$(echo "$ver_out" | tr '\n' ' ' | sed 's/  */ /g')"
}

case "$ONLY_VARIANT" in
    all|java_identity|java_valhalla|java_graal25|go_lockfree|rust_lockfree) ;;
    *)
        echo "ERROR: Invalid --only value '$ONLY_VARIANT'. Expected all|java_identity|java_valhalla|java_graal25|go_lockfree|rust_lockfree." >&2
        exit 1
        ;;
esac

locate_java28
locate_graal25

JAVA_VERSION_STR="$(java -version 2>&1 | tr '\n' ' ' | sed 's/  */ /g')"
GO_VERSION_STR="$(go version)"
RUSTC_VERSION_STR="$(rustc --version)"
export RUSTC_VERSION="$RUSTC_VERSION_STR"

echo "=== Toolchain Verification ===" >&2
echo "JAVA_HOME   : $JAVA_HOME" >&2
echo "Java 28     : $JAVA_VERSION_STR" >&2
echo "GRAAL25_HOME: $GRAAL25_HOME" >&2
echo "GraalVM 25  : $GRAAL25_VERSION_STR" >&2
echo "Go          : $GO_VERSION_STR" >&2
echo "Rust        : $RUSTC_VERSION_STR" >&2
echo "Workload    : threads=$THREADS warmup=${WARMUP}s duration=${DURATION}s drivers=$DRIVERS ttl=${TTL}s rate=$RATE seed=$SEED profile=$PROFILE only=$ONLY_VARIANT" >&2

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_identity" ]]; then
        echo "=== Building Java benchmark [identity profile] ===" >&2
        (cd "$JAVA_DIR" && mvn -q -Pidentity clean package)
    fi

    if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_valhalla" ]]; then
        echo "=== Building Java benchmark [valhalla --enable-preview profile] ===" >&2
        (cd "$JAVA_DIR" && mvn -q -Pvalhalla clean package)
    fi

    if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_graal25" ]]; then
        echo "=== Building Java benchmark [jdk25 profile with GraalVM 25] ===" >&2
        (cd "$JAVA_DIR" && JAVA_HOME="$GRAAL25_HOME" PATH="$GRAAL25_HOME/bin:$PATH" mvn -q -Pjdk25 clean package)
    fi

    if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "go_lockfree" ]]; then
        echo "=== Building Go benchmark ===" >&2
        (cd "$GO_DIR" && go build -o "$GO_DIR/go-bench" .)
    fi

    if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "rust_lockfree" ]]; then
        echo "=== Building Rust benchmark [release + jemalloc] ===" >&2
        (cd "$RUST_DIR" && cargo build --release --quiet)
    fi
fi

if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_identity" ]]; then
    if [[ ! -d "$JAVA_DIR/target-identity/classes" || ! -d "$JAVA_DIR/target-identity/dependency" ]]; then
        echo "ERROR: Java identity build artifacts missing. Run without --skip-build." >&2
        exit 1
    fi
fi
if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_valhalla" ]]; then
    if [[ ! -d "$JAVA_DIR/target-valhalla/classes" || ! -d "$JAVA_DIR/target-valhalla/dependency" ]]; then
        echo "ERROR: Java valhalla build artifacts missing. Run without --skip-build." >&2
        exit 1
    fi
fi
if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_graal25" ]]; then
    if [[ ! -d "$JAVA_DIR/target-jdk25/classes" || ! -d "$JAVA_DIR/target-jdk25/dependency" ]]; then
        echo "ERROR: Java jdk25 build artifacts missing. Run without --skip-build." >&2
        exit 1
    fi
fi
if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "go_lockfree" ]]; then
    if [[ ! -x "$GO_DIR/go-bench" ]]; then
        echo "ERROR: Go binary missing at $GO_DIR/go-bench. Run without --skip-build." >&2
        exit 1
    fi
fi
if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "rust_lockfree" ]]; then
    if [[ ! -x "$RUST_DIR/target/release/rust-bench" ]]; then
        echo "ERROR: Rust binary missing at $RUST_DIR/target/release/rust-bench. Run without --skip-build." >&2
        exit 1
    fi
fi

mkdir -p "$RESULTS_DIR"

COMMON_ARGS=(
    --threads "$THREADS"
    --warmup "$WARMUP"
    --duration "$DURATION"
    --drivers "$DRIVERS"
    --ttl "$TTL"
    --rate "$RATE"
    --seed "$SEED"
)

JAVA_ID_CP="$JAVA_DIR/target-identity/classes:$JAVA_DIR/target-identity/dependency/*"
JAVA_VAL_CP="$JAVA_DIR/target-valhalla/classes:$JAVA_DIR/target-valhalla/dependency/*"
JAVA_GRAAL25_CP="$JAVA_DIR/target-jdk25/classes:$JAVA_DIR/target-jdk25/dependency/*"
read -r -a JAVA_VM_ARR <<< "$JAVA_VM_OPTS"
read -r -a GRAAL_VM_ARR <<< "$GRAAL_VM_OPTS"

run_case() {
    local id="$1"
    shift
    echo "" >&2
    echo "=== Running [$id] ===" >&2
    /usr/bin/time -v -o "$RESULTS_DIR/${id}.time" "$@" \
        > "$RESULTS_DIR/${id}.json" \
        2> >(tee "$RESULTS_DIR/${id}.log" >&2)
}

if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_identity" ]]; then
    if [[ "$PROFILE" -eq 1 ]]; then
        JFR_OPTS_ID="-XX:StartFlightRecording=filename=$RESULTS_DIR/java_identity.jfr,jdk.CPUTimeSample#enabled=true,jdk.CPUTimeSample#throttle=10ms,jdk.ObjectAllocationSample#enabled=true,jdk.ObjectAllocationSample#throttle=1000/s,jdk.GCPhasePause#enabled=true,jdk.GCPhaseConcurrent#enabled=true,jdk.ZAllocationStall#enabled=true"
        run_case "java_identity" \
            java "${JAVA_VM_ARR[@]}" -Xlog:jfr*=off "$JFR_OPTS_ID" -cp "$JAVA_ID_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "Java 28 EA (ZGC Adaptive, Identity)"
        echo "=== Analyzing JFR [java_identity] ===" >&2
        java -cp "$JAVA_ID_CP" rideshare.JfrAnalyzer \
            "$RESULTS_DIR/java_identity.jfr" \
            "$RESULTS_DIR/java_identity.json" \
            "$RESULTS_DIR/java_identity.profile.json"
    else
        rm -f "$RESULTS_DIR/java_identity.profile.json"
        run_case "java_identity" \
            java "${JAVA_VM_ARR[@]}" -cp "$JAVA_ID_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" --variant "Java 28 EA (ZGC Adaptive, Identity)"
    fi
fi

if [[ "$ONLY_VARIANT" == "all" ]]; then
    sleep 3
fi

if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_valhalla" ]]; then
    if [[ "$PROFILE" -eq 1 ]]; then
        JFR_OPTS_VAL="-XX:StartFlightRecording=filename=$RESULTS_DIR/java_valhalla.jfr,jdk.CPUTimeSample#enabled=true,jdk.CPUTimeSample#throttle=10ms,jdk.ObjectAllocationSample#enabled=true,jdk.ObjectAllocationSample#throttle=1000/s,jdk.GCPhasePause#enabled=true,jdk.GCPhaseConcurrent#enabled=true,jdk.ZAllocationStall#enabled=true"
        run_case "java_valhalla" \
            java --enable-preview "${JAVA_VM_ARR[@]}" -Xlog:jfr*=off "$JFR_OPTS_VAL" -cp "$JAVA_VAL_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "Java 28 EA (ZGC Adaptive, Valhalla)"
        echo "=== Analyzing JFR [java_valhalla] ===" >&2
        java --enable-preview -cp "$JAVA_VAL_CP" rideshare.JfrAnalyzer \
            "$RESULTS_DIR/java_valhalla.jfr" \
            "$RESULTS_DIR/java_valhalla.json" \
            "$RESULTS_DIR/java_valhalla.profile.json"
    else
        rm -f "$RESULTS_DIR/java_valhalla.profile.json"
        run_case "java_valhalla" \
            java --enable-preview "${JAVA_VM_ARR[@]}" -cp "$JAVA_VAL_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" --variant "Java 28 EA (ZGC Adaptive, Valhalla)"
    fi
fi

if [[ "$ONLY_VARIANT" == "all" ]]; then
    sleep 3
fi

if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "java_graal25" ]]; then
    if [[ "$PROFILE" -eq 1 ]]; then
        JFR_OPTS_G25="-XX:StartFlightRecording=filename=$RESULTS_DIR/java_graal25.jfr,jdk.CPUTimeSample#enabled=true,jdk.CPUTimeSample#throttle=10ms,jdk.ObjectAllocationSample#enabled=true,jdk.ObjectAllocationSample#throttle=1000/s,jdk.GCPhasePause#enabled=true,jdk.GCPhaseConcurrent#enabled=true,jdk.ZAllocationStall#enabled=true"
        run_case "java_graal25" \
            "$GRAAL25_HOME/bin/java" "${GRAAL_VM_ARR[@]}" -Xlog:jfr*=off "$JFR_OPTS_G25" -cp "$JAVA_GRAAL25_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" \
            --variant "Oracle GraalVM 25 (ZGC, Graal JIT)"
        echo "=== Analyzing JFR [java_graal25] ===" >&2
        "$GRAAL25_HOME/bin/java" -cp "$JAVA_GRAAL25_CP" rideshare.JfrAnalyzer \
            "$RESULTS_DIR/java_graal25.jfr" \
            "$RESULTS_DIR/java_graal25.json" \
            "$RESULTS_DIR/java_graal25.profile.json"
    else
        rm -f "$RESULTS_DIR/java_graal25.profile.json"
        run_case "java_graal25" \
            "$GRAAL25_HOME/bin/java" "${GRAAL_VM_ARR[@]}" -cp "$JAVA_GRAAL25_CP" rideshare.RideshareBench \
            "${COMMON_ARGS[@]}" --variant "Oracle GraalVM 25 (ZGC, Graal JIT)"
    fi
fi

if [[ "$ONLY_VARIANT" == "all" ]]; then
    sleep 3
fi

if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "go_lockfree" ]]; then
    if [[ "$PROFILE" -eq 1 ]]; then
        rm -f "$RESULTS_DIR/go_lockfree.pprof"
        run_case "go_lockfree" \
            "$GO_DIR/go-bench" \
            "${COMMON_ARGS[@]}" \
            --cpu-profile "$RESULTS_DIR/go_lockfree.pprof" \
            --variant "Go ($GO_VERSION_STR, xsync + GC)"
        echo "=== Analyzing pprof [go_lockfree] ===" >&2
        python3 "$SCRIPT_DIR/analyze_go_pprof.py" \
            "$RESULTS_DIR/go_lockfree.pprof" \
            "$RESULTS_DIR/go_lockfree.json" \
            "$RESULTS_DIR/go_lockfree.profile.json"
    else
        rm -f "$RESULTS_DIR/go_lockfree.profile.json"
        run_case "go_lockfree" \
            "$GO_DIR/go-bench" \
            "${COMMON_ARGS[@]}" --variant "Go ($GO_VERSION_STR, xsync + GC)"
    fi
fi

if [[ "$ONLY_VARIANT" == "all" ]]; then
    sleep 3
fi

if [[ "$ONLY_VARIANT" == "all" || "$ONLY_VARIANT" == "rust_lockfree" ]]; then
    if [[ "$PROFILE" -eq 1 ]]; then
        echo "" >&2
        echo "=== Running [rust_lockfree] (with perf attach on measure phase) ===" >&2
        rm -f "$RESULTS_DIR/rust_lockfree.pid" "$RESULTS_DIR/rust_lockfree.pid.tmp" "$RESULTS_DIR/rust_lockfree.perf.data"
        /usr/bin/time -v -o "$RESULTS_DIR/rust_lockfree.time" \
            "$RUST_DIR/target/release/rust-bench" \
            "${COMMON_ARGS[@]}" --measure-signal "$RESULTS_DIR/rust_lockfree.pid" \
            --variant "Rust ($RUSTC_VERSION_STR, Lock-Free + jemalloc)" \
            > "$RESULTS_DIR/rust_lockfree.json" \
            2> >(tee "$RESULTS_DIR/rust_lockfree.log" >&2) &
        TIME_PID=$!

        while [[ ! -s "$RESULTS_DIR/rust_lockfree.pid" ]]; do
            if ! kill -0 "$TIME_PID" 2>/dev/null; then
                break
            fi
            sleep 0.1
        done

        if [[ -s "$RESULTS_DIR/rust_lockfree.pid" ]]; then
            RUST_PID="$(tr -d '[:space:]' < "$RESULTS_DIR/rust_lockfree.pid")"
            PERF_DUR=$(( DURATION > 1 ? DURATION - 1 : 1 ))
            perf record -F 499 -p "$RUST_PID" -o "$RESULTS_DIR/rust_lockfree.perf.data" -- sleep "$PERF_DUR" \
                >> "$RESULTS_DIR/rust_lockfree.log" 2>&1 || true
        fi

        wait "$TIME_PID"
        rm -f "$RESULTS_DIR/rust_lockfree.pid"
        echo "=== Analyzing perf [rust_lockfree] ===" >&2
        python3 "$SCRIPT_DIR/analyze_perf.py" \
            "$RESULTS_DIR/rust_lockfree.perf.data" \
            "$RESULTS_DIR/rust_lockfree.json" \
            "$RESULTS_DIR/rust_lockfree.profile.json"
    else
        rm -f "$RESULTS_DIR/rust_lockfree.profile.json"
        run_case "rust_lockfree" \
            "$RUST_DIR/target/release/rust-bench" \
            "${COMMON_ARGS[@]}" --variant "Rust ($RUSTC_VERSION_STR, Lock-Free + jemalloc)"
    fi
fi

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
export BENCH_JAVA_VM_OPTS="$JAVA_VM_OPTS"
export BENCH_GRAAL25_VER="$GRAAL25_VERSION_STR"
export BENCH_GRAAL25_VM_OPTS="$GRAAL_VM_OPTS"
export BENCH_GO_VER="$GO_VERSION_STR"
export BENCH_RUST_VER="$RUSTC_VERSION_STR"
export BENCH_RESULTS_DIR="$RESULTS_DIR"

python3 - <<'PY'
import json
import os
from pathlib import Path

results_dir = Path(os.environ["BENCH_RESULTS_DIR"])
cases = [
    ("java_identity", "Java 28 EA (Identity)"),
    ("java_valhalla", "Java 28 EA (Valhalla)"),
    ("java_graal25", "Oracle GraalVM 25 (ZGC)"),
    ("go_lockfree", "Go 1.27 (xsync + GC)"),
    ("rust_lockfree", "Rust (Lock-Free + jemalloc)"),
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
    jdata = json.loads((results_dir / f"{cid}.json").read_text())
    tdata = parse_time_file(results_dir / f"{cid}.time")
    loaded.append((cid, short_name, jdata, tdata))

checksums = {j["parity"]["route_self_check_checksum"] for _, _, j, _ in loaded}
if len(checksums) != 1:
    raise SystemExit(f"PARITY ERROR: route_self_check_checksum mismatch across variants: {checksums}")

cfg_keys = ["threads", "warmup_sec", "duration_sec", "drivers", "ttl_sec", "target_rate_ops", "seed"]
configs = {tuple(j["config"][k] for k in cfg_keys) for _, _, j, _ in loaded}
if len(configs) != 1:
    raise SystemExit(f"CONFIG MISMATCH ERROR across variants ({cfg_keys}): {configs}")

rust_ops = next(j["throughput"]["ops_per_sec"] for cid, _, j, _ in loaded if cid == "rust_lockfree")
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
lines.append("# Ride-Share Geospatial Dispatch & Routing Benchmark")
lines.append("")
lines.append("## 1. Environment, Workload & Parity Verification")
lines.append("")
lines.append("| Parameter | Value |")
lines.append("|---|---|")
lines.append(f"| CPU | {os.environ['BENCH_CPU_MODEL']} ({os.environ['BENCH_PHYS_CORES']} physical cores / {os.environ['BENCH_LOGICAL_CPUS']} logical threads) |")
lines.append(f"| Memory / Kernel | {os.environ['BENCH_TOTAL_RAM']} RAM / Linux {os.environ['BENCH_KERNEL']} |")
lines.append(f"| Java 28 Runtime | {os.environ['BENCH_JAVA_VER']} |")
lines.append(f"| Java 28 VM Flags | `{os.environ['BENCH_JAVA_VM_OPTS']}` (Identity vs. `--enable-preview` Valhalla) |")
lines.append(f"| GraalVM 25 Runtime | {os.environ['BENCH_GRAAL25_VER']} |")
lines.append(f"| GraalVM 25 VM Flags | `{os.environ['BENCH_GRAAL25_VM_OPTS']}` (Graal Enterprise JIT + Partial Escape Analysis) |")
lines.append(f"| Go Toolchain | {os.environ['BENCH_GO_VER']} (`xsync/v4` + `atomic.Pointer` + concurrent GC) |")
lines.append(f"| Rust Toolchain | {os.environ['BENCH_RUST_VER']} (`papaya` + `seize` + `rustc-hash` + `tikv-jemallocator`) |")
lines.append(f"| Concurrency / Duration | {cfg['threads']} worker threads + 1 TTL sweeper, {cfg['warmup_sec']}s warmup + {cfg['duration_sec']}s measured |")
lines.append(f"| Fleet & Graph | {fmt_int(cfg['drivers'])} active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL={cfg['ttl_sec']}s |")
rate_label = "Closed-loop (max throughput)" if cfg["target_rate_ops"] == 0 else f"Open-loop ({fmt_int(cfg['target_rate_ops'])} ops/s)"
lines.append(f"| Pacing / Mix | {rate_label}; 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |")
lines.append(f"| A* Route Self-Check | PASS — identical checksum `{next(iter(checksums))}` across all {len(loaded)} variants |")
lines.append("")

lines.append("### Parity Counters")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Valhalla Value Classes Active | " + " | ".join(str(j["valhalla_enabled"]) for _, _, j, _ in loaded) + " |")
lines.append("| A* Self-Check Checksum | " + " | ".join(f"`{j['parity']['route_self_check_checksum']}`" for _, _, j, _ in loaded) + " |")
lines.append("| Avg A* Nodes Expanded / Route | " + " | ".join(fmt_float(j["parity"]["avg_astar_nodes_expanded"], 2) for _, _, j, _ in loaded) + " |")
lines.append("| Match Success Rate (%) | " + " | ".join(f"{j['parity']['match_success_rate_pct']:.2f}%" for _, _, j, _ in loaded) + " |")
lines.append("| Match CAS Retries | " + " | ".join(fmt_int(j["parity"]["match_cas_retries"]) for _, _, j, _ in loaded) + " |")
lines.append("| Spatial Cell Crossings | " + " | ".join(fmt_int(j["parity"]["cell_crossings"]) for _, _, j, _ in loaded) + " |")
lines.append("| End Active Drivers | " + " | ".join(fmt_int(j["parity"]["end_active_drivers"]) for _, _, j, _ in loaded) + " |")
lines.append("")

lines.append("## 2. Throughput & Operations")
lines.append("")
lines.append("| Metric | " + " | ".join(s for _, s, _, _ in loaded) + " |")
lines.append("|---|" + "|".join("---:" for _ in loaded) + "|")
lines.append("| Throughput (ops/sec) | " + " | ".join(fmt_float(j["throughput"]["ops_per_sec"]) for _, _, j, _ in loaded) + " |")
lines.append("| Relative vs Rust | " + " | ".join(f"{(j['throughput']['ops_per_sec'] / rust_ops if rust_ops else 0.0):.2f}x" for _, _, j, _ in loaded) + " |")
lines.append("| Total Measured Ops | " + " | ".join(fmt_int(j["throughput"]["total_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `gps_update` Ops | " + " | ".join(fmt_int(j["throughput"]["gps_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `nearby_query` Ops | " + " | ".join(fmt_int(j["throughput"]["nearby_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `match_and_route` Ops | " + " | ".join(fmt_int(j["throughput"]["match_ops"]) for _, _, j, _ in loaded) + " |")
lines.append("| `pool_churn` Ops | " + " | ".join(fmt_int(j["throughput"]["churn_ops"]) for _, _, j, _ in loaded) + " |")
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
for op in ["gps_update", "nearby_query", "match_and_route", "pool_churn"]:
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
lines.append("| GC Collections (Measured) | " + " | ".join(fmt_int(j["gc"]["collections"]) if j["gc"]["available"] else "N/A (seize Epoch)" for _, _, j, _ in loaded) + " |")
lines.append("| GC Cycles/Pauses Time (Measured, ms) | " + " | ".join(fmt_int(j["gc"]["time_ms"]) if j["gc"]["available"] else "N/A (seize Epoch)" for _, _, j, _ in loaded) + " |")
lines.append("")

profiles = []
for cid, short_name, j, _ in loaded:
    ppath = results_dir / f"{cid}.profile.json"
    if ppath.exists():
        profiles.append((cid, short_name, j, json.loads(ppath.read_text())))

if len(profiles) == len(loaded):
    lines.append("## 7. CPU Time Breakdown: Memory Management vs. Application Logic")
    lines.append("")
    lines.append("*Methodology:* Java uses JFR (`jdk.CPUTimeSample` at 10 ms throttle + `jdk.ObjectAllocationSample` + `GCPhase*` + `/proc/self/task/*/stat` for ZGC background threads). Go uses `runtime/pprof` CPU sampling (100 Hz) + `runtime.ReadMemStats`. Rust uses Linux `perf` (`cpu/cycles/Pu` at 499 Hz with DWARF `--inline` source-line resolution + `/proc/self/task/*/stat`). Note: ZGC's inlined 2–3 instruction fast-path load barriers remain attributed to their host methods, while ZGC background threads, allocation stalls, slow-path barriers, and object/array allocation & copying are isolated under Memory Management.")
    lines.append("")

    lines.append("### 7.1 High-Level CPU Attribution (% of Total Measured CPU & CPU ns/op)")
    lines.append("")
    lines.append("| Category | " + " | ".join(s for _, s, _, _ in profiles) + " |")
    lines.append("|---|" + "|".join("---:" for _ in profiles) + "|")
    for label, key in [
        ("Memory Management & Reclamation", "memory_management"),
        ("Concurrency & Sync (`ConcurrentHashMap` / `xsync` / `papaya` / `SpatialGrid`)", "concurrency_sync"),
        ("Application Logic (A*, Spatial Scans, Matching, Updates)", "app_logic"),
        ("Runtime / Harness / OS (JIT/VM, HdrHistogram, RNG, Kernel)", "runtime_harness_os"),
    ]:
        row = []
        for _, _, j, p in profiles:
            pct = p["rollup_pct"][key]
            tot_cpu = p["total_measured_cpu_sec"]
            tot_ops = max(1, j["throughput"]["total_ops"])
            ns_op = (tot_cpu * (pct / 100.0) * 1_000_000_000.0) / tot_ops
            row.append(f"{pct:.2f}% ({ns_op:,.1f} ns/op)")
        lines.append(f"| {label} | " + " | ".join(row) + " |")
    lines.append("")

    lines.append("### 7.2 Granular Sub-Bucket Breakdown (% and CPU seconds)")
    lines.append("")
    lines.append("| Sub-Bucket | " + " | ".join(s for _, s, _, _ in profiles) + " |")
    lines.append("|---|" + "|".join("---:" for _ in profiles) + "|")
    for label, key in [
        ("GC Background Threads / SMR & Drop Reclamation", "memory_gc_reclaim"),
        ("In-Worker Allocation, Copying & Allocator (`jemalloc` / TLAB)", "memory_alloc_copy"),
        ("Concurrent Maps, Hashers & Spatial Grid CAS", "concurrency_sync"),
        ("Application Logic (`RoadGraph`, `DriverPool`, `SpatialGrid` math)", "app_logic"),
        ("Benchmark Harness (`HdrHistogram`, RNG, `nanoTime`, loop)", "harness_overhead"),
        ("JIT / VM Threads / Kernel / Other", "runtime_kernel_other"),
    ]:
        row = []
        for _, _, _, p in profiles:
            sec = p["buckets_cpu_sec"][key]
            tot = max(1e-9, p["total_measured_cpu_sec"])
            pct = (sec * 100.0) / tot
            row.append(f"{pct:.2f}% ({sec:,.2f}s)")
        lines.append(f"| {label} | " + " | ".join(row) + " |")
    lines.append("")

    lines.append("### 7.3 GC Allocation Pressure & STW Pause Telemetry")
    lines.append("")
    lines.append("| Metric | " + " | ".join(s for _, s, _, _ in profiles) + " |")
    lines.append("|---|" + "|".join("---:" for _ in profiles) + "|")
    lines.append("| Allocation Rate (GiB/s) | " + " | ".join(f"{p['jfr_extra']['alloc_gib_per_sec']:.3f}" if p["jfr_extra"]["available"] else "N/A" for _, _, _, p in profiles) + " |")
    lines.append("| Allocated Bytes / Op | " + " | ".join(f"{p['jfr_extra']['alloc_bytes_per_op']:.1f} B" if p["jfr_extra"]["available"] else "N/A" for _, _, _, p in profiles) + " |")
    lines.append("| GC STW Pauses (Count / Total / Max) | " + " | ".join(f"{p['jfr_extra']['gc_pause_count']} / {p['jfr_extra']['gc_pause_total_ms']:.2f} ms / {p['jfr_extra']['gc_pause_max_ms']:.3f} ms" if p["jfr_extra"]["available"] else "N/A" for _, _, _, p in profiles) + " |")
    lines.append("| ZGC Concurrent Phases (Count / Total) | " + " | ".join(f"{p['jfr_extra']['gc_concurrent_count']} / {p['jfr_extra']['gc_concurrent_total_ms']:.1f} ms" if p["jfr_extra"]["available"] and cid != "go_lockfree" else "N/A" for cid, _, _, p in profiles) + " |")
    lines.append("| ZGC Allocation Stalls | " + " | ".join(f"{p['jfr_extra']['zgc_alloc_stall_count']} ({p['jfr_extra']['zgc_alloc_stall_total_ms']:.2f} ms)" if p["jfr_extra"]["available"] and cid != "go_lockfree" else "N/A" for cid, _, _, p in profiles) + " |")
    lines.append("| Top Allocating Classes | " + " | ".join((", ".join(f"`{c['name']}` ({c['pct']:.1f}%)" for c in p["jfr_extra"]["top_alloc_classes"][:3]) or "N/A") if p["jfr_extra"]["available"] else "N/A" for _, _, _, p in profiles) + " |")
    lines.append("")

    lines.append("### 7.4 Top-10 CPU Hotspots per Variant (Worker Threads)")
    lines.append("")
    for _, short_name, _, p in profiles:
        lines.append(f"**{short_name}** (`{p['profiler']}`, worker samples={fmt_int(p['samples_worker'])}):")
        lines.append("")
        lines.append("| Rank | Symbol / Source | Bucket | % Worker Samples |")
        lines.append("|---:|---|---|---:|")
        for idx, h in enumerate(p["top_hotspots"], 1):
            sym_clean = h["symbol"].replace("|", "\\|")
            lines.append(f"| {idx} | `{sym_clean}` | `{h['bucket']}` | {h['pct_of_worker']:.2f}% |")
        lines.append("")

report = "\n".join(lines)
report_path = results_dir / "BENCHMARK_REPORT.md"
report_path.write_text(report + "\n")
print(report)
print(f"\nReport saved to: {report_path}")
PY
