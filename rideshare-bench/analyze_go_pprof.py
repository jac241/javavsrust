#!/usr/bin/env python3
import json
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

B_GC_RECLAIM = "memory_gc_reclaim"
B_ALLOC_COPY = "memory_alloc_copy"
B_CONCURRENCY = "concurrency_sync"
B_APP_LOGIC = "app_logic"
B_HARNESS = "harness_overhead"
B_RUNTIME_OTHER = "runtime_kernel_other"

ALL_BUCKETS = [
    B_GC_RECLAIM,
    B_ALLOC_COPY,
    B_CONCURRENCY,
    B_APP_LOGIC,
    B_HARNESS,
    B_RUNTIME_OTHER,
]

# Matches rows of `go tool pprof -sample_index=samples -top -nodecount=0`:
#       1234 21.19% 21.19%       1500 25.76%  main.(*DriverPool).collectCandidates
TOP_ROW_RE = re.compile(
    r"^\s*(\d+)\s+([0-9.]+)%\s+[0-9.]+%\s+\d+\s+[0-9.]+%\s+(.+?)\s*$"
)
TOTAL_SAMPLES_RE = re.compile(r"of\s+(\d+)\s+total\s+samples")


def classify_symbol(sym: str) -> str:
    s = sym.lower()

    # 1. Go GC marking, sweeping, write barriers, Green Tea GC, span/scavenge reclamation
    if (
        "runtime.gc" in s
        or "runtime.scanobject" in s
        or "runtime.greyobject" in s
        or "runtime.shade" in s
        or "runtime.markroot" in s
        or "runtime.sweep" in s
        or "runtime.mspan" in s
        or "runtime.spanof" in s
        or "runtime.findobject" in s
        or "runtime.pagealloc" in s
        or "runtime.scavenge" in s
        or "runtime.heapbits" in s
        or "runtime.spaninlinemarkbits" in s
        or "greentea" in s
        or "spanscan" in s
        or "trydefertospanscan" in s
        or "gcbgmarkworker" in s
        or "gcwritebarrier" in s
        or "gcdrain" in s
        or "gcassist" in s
    ):
        return B_GC_RECLAIM

    # 2. Heap allocation, zeroing, slice/copy & immutable snapshot copies
    if (
        "runtime.mallocgc" in s
        or "runtime.newobject" in s
        or "runtime.makeslice" in s
        or "runtime.growslice" in s
        or "runtime.memmove" in s
        or "runtime.memclr" in s
        or "runtime.typedmemmove" in s
        or "runtime.nextfreefast" in s
        or "runtime.mcache" in s
        or "driverstate).withmoved" in s
        or "driverstate).withstatus" in s
        or "driverpool).createdriver" in s
        or "runtime.duffcopy" in s
        or "runtime.duffzero" in s
    ):
        return B_ALLOC_COPY

    # 3. Lock-free concurrent map, spatial grid CAS, atomics & locks
    if (
        "github.com/puzpuzpuz/xsync" in s
        or "spatialgrid).adddriver" in s
        or "spatialgrid).removedriver" in s
        or "spatialgrid).snapshot" in s
        or "sync/atomic." in s
        or "sync.(*mutex)" in s
        or "sync.(*rwmutex)" in s
        or "internal/sync." in s
        or "slices.index" in s
        or "slices.contains" in s
        or "runtime.lock2" in s
        or "runtime.unlock2" in s
        or "runtime.futex" in s
        or "runtime.procyield" in s
    ):
        return B_CONCURRENCY

    # 4. Benchmark harness (HdrHistogram, PRNG, clocks, worker loop)
    if (
        "github.com/hdrhistogram/hdrhistogram-go" in s
        or "math/rand/v2" in s
        or "time.since" in s
        or "time.now" in s
        or "time.runtimenow" in s
        or "runtime.nanotime" in s
        or "main.runworker" in s
    ):
        return B_HARNESS

    # 5. Application logic (A*, heap, spatial scans, matching, math)
    if (
        "main.(*roadgraph)" in s
        or "main.(*primitiveminheap)" in s
        or "main.(*driverpool)" in s
        or "main.cellid" in s
        or "main.cellrow" in s
        or "main.cellcol" in s
        or "main.sortcandidatesbydist" in s
        or "math.sqrt" in s
        or "math.log" in s
        or "math.sin" in s
        or "math.cos" in s
        or "math.sincos" in s
        or "math/bits." in s
    ):
        return B_APP_LOGIC

    # 6. Go scheduler, kernel/syscall, runtime overhead
    return B_RUNTIME_OTHER


def clean_sym(sym: str) -> str:
    s = sym.strip()
    s = s.replace("github.com/puzpuzpuz/xsync/v4.", "xsync.")
    s = s.replace("github.com/HdrHistogram/hdrhistogram-go.", "hdrhistogram.")
    if len(s) > 96:
        s = s[:93] + "..."
    return s


def main():
    if len(sys.argv) < 4:
        print("Usage: analyze_go_pprof.py <cpu.pprof> <bench.json> <out.profile.json>", file=sys.stderr)
        sys.exit(1)

    pprof_path = Path(sys.argv[1])
    bench_json_path = Path(sys.argv[2])
    out_path = Path(sys.argv[3])

    bench = json.loads(bench_json_path.read_text())
    total_ops = int(bench["throughput"]["total_ops"])
    total_measured_cpu = float(bench["cpu_measured"]["total_sec"])

    proc = subprocess.run(
        [
            "go",
            "tool",
            "pprof",
            "-sample_index=samples",
            "-nodefraction=0",
            "-edgefraction=0",
            "-nodecount=0",
            "-top",
            str(pprof_path),
        ],
        capture_output=True,
        text=True,
        check=True,
    )

    bucket_samples = {b: 0 for b in ALL_BUCKETS}
    hotspots = defaultdict(int)
    samples_parsed = 0
    total_header_samples = 0

    for line in proc.stdout.splitlines():
        hm = TOTAL_SAMPLES_RE.search(line)
        if hm:
            total_header_samples = int(hm.group(1))
            continue
        m = TOP_ROW_RE.match(line)
        if not m:
            continue
        flat = int(m.group(1))
        sym = m.group(3).strip()
        if flat <= 0:
            continue
        samples_parsed += flat
        bucket = classify_symbol(sym)
        bucket_samples[bucket] += flat
        hotspots[(clean_sym(sym), bucket)] += flat

    samples_total = max(samples_parsed, total_header_samples)
    denom = float(samples_parsed) if samples_parsed > 0 else 1.0

    gc_reclaim_cpu = total_measured_cpu * (bucket_samples[B_GC_RECLAIM] / denom)
    alloc_copy_cpu = total_measured_cpu * (bucket_samples[B_ALLOC_COPY] / denom)
    concurrency_cpu = total_measured_cpu * (bucket_samples[B_CONCURRENCY] / denom)
    app_logic_cpu = total_measured_cpu * (bucket_samples[B_APP_LOGIC] / denom)
    harness_cpu = total_measured_cpu * (bucket_samples[B_HARNESS] / denom)
    runtime_other_cpu = total_measured_cpu * (bucket_samples[B_RUNTIME_OTHER] / denom)

    cpu_sum = (
        gc_reclaim_cpu
        + alloc_copy_cpu
        + concurrency_cpu
        + app_logic_cpu
        + harness_cpu
        + runtime_other_cpu
    )
    if cpu_sum <= 0.0:
        cpu_sum = max(1e-9, total_measured_cpu)

    go_extra = bench.get("go_extra", {})
    top_hotspots = sorted(hotspots.items(), key=lambda kv: kv[1], reverse=True)[:10]

    result = {
        "profiler": "go tool pprof (runtime/pprof CPU @ 100Hz)",
        "total_measured_cpu_sec": round(cpu_sum, 4),
        "total_ops": total_ops,
        "samples_total": samples_total,
        "samples_worker": samples_parsed,
        "samples_failed_or_unwound": 0,
        "thread_groups_cpu_sec": {
            "gc_threads": 0.0,
            "jit_vm_threads": 0.0,
            "worker_threads": round(total_measured_cpu, 4),
            "other_threads": 0.0,
        },
        "buckets_cpu_sec": {
            B_GC_RECLAIM: round(gc_reclaim_cpu, 4),
            B_ALLOC_COPY: round(alloc_copy_cpu, 4),
            B_CONCURRENCY: round(concurrency_cpu, 4),
            B_APP_LOGIC: round(app_logic_cpu, 4),
            B_HARNESS: round(harness_cpu, 4),
            B_RUNTIME_OTHER: round(runtime_other_cpu, 4),
        },
        "rollup_pct": {
            "memory_management": round(((gc_reclaim_cpu + alloc_copy_cpu) * 100.0) / cpu_sum, 2),
            "concurrency_sync": round((concurrency_cpu * 100.0) / cpu_sum, 2),
            "app_logic": round((app_logic_cpu * 100.0) / cpu_sum, 2),
            "runtime_harness_os": round(((harness_cpu + runtime_other_cpu) * 100.0) / cpu_sum, 2),
        },
        "jfr_extra": {
            "available": bool(go_extra),
            "alloc_total_bytes": int(go_extra.get("alloc_total_bytes", 0)),
            "alloc_gib_per_sec": float(go_extra.get("alloc_gib_per_sec", 0.0)),
            "alloc_bytes_per_op": float(go_extra.get("alloc_bytes_per_op", 0.0)),
            "gc_pause_count": int(go_extra.get("gc_pause_count", 0)),
            "gc_pause_total_ms": float(go_extra.get("gc_pause_total_ms", 0.0)),
            "gc_pause_max_ms": float(go_extra.get("gc_pause_max_ms", 0.0)),
            "gc_concurrent_count": 0,
            "gc_concurrent_total_ms": 0.0,
            "zgc_alloc_stall_count": 0,
            "zgc_alloc_stall_total_ms": 0.0,
            "top_alloc_classes": [],
        },
        "top_hotspots": [
            {
                "symbol": sym,
                "bucket": bucket,
                "samples": count,
                "pct_of_worker": round((count * 100.0) / denom, 2),
            }
            for (sym, bucket), count in top_hotspots
        ],
    }

    out_path.write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
