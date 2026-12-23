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

SAMPLE_LINE_RE = re.compile(r"^(\S+)\s+[0-9a-fA-F]+\s+(.*?)\s+\(([^()]+)\)\s*$")


def is_worker_comm(comm: str) -> bool:
    return comm.startswith("rideshare-worke") or comm == "ttl-sweeper"


def format_src_hint(srcline: str) -> str:
    m = re.search(r"/([^/]+)-[0-9]+\.[0-9]+\.[^/]+/src/(.+)$", srcline)
    if m:
        return f"{m.group(1)}/{m.group(2)}"
    m2 = re.search(r"/library/([^/]+/src/.+)$", srcline)
    if m2:
        return m2.group(1)
    return srcline.split("/")[-1]


def clean_sym(sym: str, srcline: str) -> str:
    s = re.sub(r"\+0x[0-9a-fA-F]+$", "", sym).strip()
    if len(s) > 96:
        s = s[:93] + "..."
    if srcline and not srcline.endswith(":0") and not s.startswith("["):
        src_short = format_src_hint(srcline)
        if len(src_short) <= 44:
            return f"{s} ({src_short})"
    return s


def classify_sample(dso: str, sym: str, srcline: str) -> str:
    src_l = srcline.lower()
    sym_l = sym.lower()
    dso_l = dso.lower()

    # 1. SMR / Epoch / ArcSwap Debt / Arc Drop reclamation
    if (
        "/seize-" in src_l
        or "src/raw/collector.rs" in src_l
        or ("arc-swap-" in src_l and ("debt" in src_l or "wait_for_readers" in sym_l or "pay_all" in sym_l))
        or "alloc/src/sync.rs" in src_l
        or "seize::" in sym_l
        or "arc_swap::debt::" in sym_l
        or "wait_for_readers" in sym_l
        or "pay_all" in sym_l
        or "drop_in_place" in sym_l
        or "drop_slow" in sym_l
        or "reclaim_cell_slice" in sym_l
        or ("arc<" in sym_l and "::drop" in sym_l)
    ):
        return B_GC_RECLAIM

    # 2. Heap Allocation / Deallocation / Copy
    if (
        "tikv-jemalloc" in src_l
        or "jemalloc" in src_l
        or "/alloc/src/alloc" in src_l
        or "/alloc/src/raw_vec" in src_l
        or "/alloc/src/vec/" in src_l
        or src_l.startswith("src/model.rs")
        or "/src/model.rs" in src_l
        or "_rjem_je_" in sym_l
        or "tikv_jemallocator" in sym_l
        or "__rust_alloc" in sym_l
        or "__rust_dealloc" in sym_l
        or "__rust_realloc" in sym_l
        or "rawvec" in sym_l
        or "with_moved" in sym_l
        or "with_status" in sym_l
        or "create_driver" in sym_l
        or "memcpy" in sym_l
        or "memmove" in sym_l
        or "memset" in sym_l
    ):
        return B_ALLOC_COPY

    # 3. Lock-free Concurrent Data Structures & Hashing
    if (
        "/papaya-" in src_l
        or "/arc-swap-" in src_l
        or "/rustc-hash-" in src_l
        or src_l.startswith("src/spatial_grid.rs")
        or "/src/spatial_grid.rs" in src_l
        or "papaya::" in sym_l
        or "arc_swap::" in sym_l
        or "fxhasher" in sym_l
        or "spatialgrid>::add_driver" in sym_l
        or "spatialgrid>::remove_driver" in sym_l
        or "spatialgrid>::snapshot" in sym_l
    ):
        return B_CONCURRENCY

    # 4. Benchmark Harness (Histograms, PRNG, Clocks, Worker Loop)
    if (
        "/hdrhistogram-" in src_l
        or "/rand-" in src_l
        or "/rand_chacha-" in src_l
        or "/rand_core-" in src_l
        or src_l.startswith("src/main.rs")
        or "/src/main.rs" in src_l
        or "[vdso]" in dso_l
        or "hdrhistogram::" in sym_l
        or "rand_chacha::" in sym_l
        or "smallrng" in sym_l
        or "clock_gettime" in sym_l
        or "run_worker" in sym_l
    ):
        return B_HARNESS

    # 5. Application Logic (A* Routing, Spatial Grid Scans, Matching, Updates)
    if (
        src_l.startswith("src/road_graph.rs")
        or "/src/road_graph.rs" in src_l
        or src_l.startswith("src/driver_pool.rs")
        or "/src/driver_pool.rs" in src_l
        or "roadgraph" in sym_l
        or "primitiveminheap" in sym_l
        or "driverpool" in sym_l
        or "spatialgrid" in sym_l
        or "sqrt" in sym_l
    ):
        return B_APP_LOGIC

    # 6. Runtime / Kernel / Unknown / Libc
    return B_RUNTIME_OTHER


def iter_perf_samples(stdout: str):
    cur = None
    for raw in stdout.splitlines():
        if not raw.strip():
            continue
        if raw.startswith("  "):
            if cur is not None:
                cur[3] = raw.strip()
            continue
        if cur is not None:
            yield tuple(cur)
            cur = None
        m = SAMPLE_LINE_RE.match(raw.strip())
        if m:
            cur = [m.group(1), m.group(3).strip(), m.group(2).strip(), ""]
    if cur is not None:
        yield tuple(cur)


def main():
    if len(sys.argv) < 4:
        print("Usage: analyze_perf.py <perf.data> <bench.json> <out.profile.json>", file=sys.stderr)
        sys.exit(1)

    perf_path = Path(sys.argv[1])
    bench_json_path = Path(sys.argv[2])
    out_path = Path(sys.argv[3])

    bench = json.loads(bench_json_path.read_text())
    total_ops = int(bench["throughput"]["total_ops"])
    total_measured_cpu = float(bench["cpu_measured"]["total_sec"])
    tg = bench.get("cpu_by_thread_group", {})
    gc_threads_cpu = float(tg.get("gc_threads_sec", 0.0))
    jit_vm_threads_cpu = float(tg.get("jit_vm_threads_sec", 0.0))
    worker_threads_cpu = float(tg.get("worker_threads_sec", total_measured_cpu))
    other_threads_cpu = float(tg.get("other_threads_sec", 0.0))
    if worker_threads_cpu <= 0.0 and total_measured_cpu > 0.0:
        worker_threads_cpu = total_measured_cpu

    proc = subprocess.run(
        [
            "perf",
            "script",
            "-i",
            str(perf_path),
            "--inline",
            "-F",
            "comm,ip,sym,dso,srcline",
            "--full-source-path",
        ],
        capture_output=True,
        text=True,
        check=True,
    )

    bucket_samples = {b: 0 for b in ALL_BUCKETS}
    hotspots = defaultdict(int)
    samples_total = 0
    samples_worker = 0
    samples_unwound = 0

    for comm, dso, sym, srcline in iter_perf_samples(proc.stdout):
        samples_total += 1
        if not is_worker_comm(comm):
            continue
        samples_worker += 1
        if "[unknown]" in sym and "[unknown]" in dso:
            samples_unwound += 1
        bucket = classify_sample(dso, sym, srcline)
        bucket_samples[bucket] += 1
        hotspots[(clean_sym(sym, srcline), bucket)] += 1

    denom = float(samples_worker) if samples_worker > 0 else 1.0
    gc_reclaim_cpu = gc_threads_cpu + worker_threads_cpu * (bucket_samples[B_GC_RECLAIM] / denom)
    alloc_copy_cpu = worker_threads_cpu * (bucket_samples[B_ALLOC_COPY] / denom)
    concurrency_cpu = worker_threads_cpu * (bucket_samples[B_CONCURRENCY] / denom)
    app_logic_cpu = worker_threads_cpu * (bucket_samples[B_APP_LOGIC] / denom)
    harness_cpu = worker_threads_cpu * (bucket_samples[B_HARNESS] / denom)
    runtime_other_cpu = (
        jit_vm_threads_cpu
        + other_threads_cpu
        + worker_threads_cpu * (bucket_samples[B_RUNTIME_OTHER] / denom)
    )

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

    top_hotspots = sorted(hotspots.items(), key=lambda kv: kv[1], reverse=True)[:10]

    result = {
        "profiler": "perf (cpu/cycles + DWARF srcline + /proc/self/task)",
        "total_measured_cpu_sec": round(cpu_sum, 4),
        "total_ops": total_ops,
        "samples_total": samples_total,
        "samples_worker": samples_worker,
        "samples_failed_or_unwound": samples_unwound,
        "thread_groups_cpu_sec": {
            "gc_threads": round(gc_threads_cpu, 4),
            "jit_vm_threads": round(jit_vm_threads_cpu, 4),
            "worker_threads": round(worker_threads_cpu, 4),
            "other_threads": round(other_threads_cpu, 4),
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
            "available": False,
            "alloc_total_bytes": 0,
            "alloc_gib_per_sec": 0.0,
            "alloc_bytes_per_op": 0.0,
            "gc_pause_count": 0,
            "gc_pause_total_ms": 0.0,
            "gc_pause_max_ms": 0.0,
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
