# Java vs. Rust (and Go) Concurrent Benchmarks

Benchmarks comparing concurrent data structures and memory reclamation across Java (OpenJDK 28 EA with ZGC/G1GC and Project Valhalla value classes, Oracle GraalVM 25), Rust (`tikv-jemallocator`), and Go (Go 1.27), run on an AMD Ryzen 9 9950X3D (16 physical cores / 32 threads, 91 GiB RAM, Linux 7.3.6).

## 1. `cache-reclamation-bench/` — Concurrent Cache Reclamation

- **Data structures:** Bounded concurrent session cache (`250,000` max entries, `5s` expire-after-write TTL) storing `SessionSnapshot` entries (`userId`, `tenantId`, 4 roles, 6-entry attribute map, 512-byte payload). Java uses Caffeine 3.3.1 on Java 28 EA (`-XX:+UseZGC -XX:+ZAdaptiveHeapSizing`); Rust uses Moka 0.12 (`Arc<SessionSnapshot>`) with jemalloc (plus a glibc run).
- **Task:** 16 workers, 30s warmup + 60s measured, closed-loop over `2,000,000` Zipfian keys ($\alpha = 0.99$): **85% `get`** (compute-on-miss), **10% `insert`**, **5% `invalidate`**.

| Variant | Throughput | Rel. | p50 | p99 | p99.9 | Max | Avg RSS |
|---|---:|---:|---:|---:|---:|---:|---:|
| Java 28 EA (Caffeine + ZGC Adaptive) | 8.25M ops/s | 4.21x | 290 ns | 1.12 us | 1.88 us | 676.33 ms | 13,522 MiB |
| Rust (Moka 0.12 + jemalloc) | 1.96M ops/s | 1.00x | 870 ns | 110.46 us | 882.17 us | 9.58 ms | 493 MiB |
| Rust (Moka 0.12 + glibc) | 1.66M ops/s | 0.85x | 810 ns | 128.90 us | 943.10 us | 13.99 ms | 567 MiB |

Full report: [cache-reclamation-bench/results/BENCHMARK_REPORT.md](cache-reclamation-bench/results/BENCHMARK_REPORT.md)

## 2. `rideshare-bench/` — Ride-Share Geospatial Dispatch & Routing

### Data Structures

All implementations pass parity verification with the identical A* route checksum (`4135016`):

- **`RoadGraph`:** Deterministic 320×320 CSR city road graph (`102,400` nodes) with lock-free atomic traffic multipliers and reusable thread-local A* workspaces backed by an unboxed binary min-heap.
- **`SpatialGrid`:** 128×128 lock-free copy-on-write grid (`16,384` cells, `312.5m` each) storing per-cell driver ID snapshots via `AtomicReference<long[]>` (Java), `atomic.Pointer[[]uint64]` (Go), or `AtomicPtr<u64>` with `seize` epoch reclamation (Rust; earlier baseline used `arc-swap`).
- **`DriverPool`:** Concurrent map of `100,000` immutable `DriverState` snapshots (location, 8-entry GPS `Breadcrumb` trail, status, tier, plate/region) + atomic active-ID table + lock-free en-route ring buffer. Backed by `ConcurrentHashMap` in Java (standard identity `record`s vs. Valhalla `value record`s for `GeoPoint`, `Breadcrumb`, `Candidate`, `RouteResult`), `xsync/v4.Map` in Go, and `papaya::HashMap` (sharing the `seize::Collector` with `SpatialGrid`) in Rust.

### Tasks

30s warmup + 60s measured, with a background 10s stale-driver TTL sweeper:

- **60% `gps_update`:** Advance road edge, update traffic multiplier, shift breadcrumb trail, migrate grid cell.
- **20% `nearby_query`:** Expanding-ring grid scan, filter by tier/status/TTL, sort top-10 by distance.
- **15% `match_and_route`:** Grid scan, A* route top-5 candidates, CAS claim best-ETA driver.
- **5% `pool_churn`:** Complete an active trip or replace a driver.

### Closed-Loop Max Throughput (16 workers)

| Variant | Throughput | Rel. | p50 | p99 | Avg RSS | Mem Mgmt CPU |
|---|---:|---:|---:|---:|---:|---:|
| Java 28 EA (Valhalla, ZGC Adaptive) | 5.79M ops/s | 1.11x | 550 ns | 23.9 us | 9,329 MiB | 2.73% |
| Java 28 EA (Valhalla, G1 `-Xmx8g`) | 5.75M ops/s | 1.11x | 590 ns | 21.9 us | 2,035 MiB | 2.71% |
| Rust (`papaya` + `seize` + jemalloc) | 5.20M ops/s | 1.00x | 790 ns | 24.1 us | 111 MiB | 14.80% |
| Java 28 EA (Identity, ZGC Adaptive) | 5.17M ops/s | 0.99x | 590 ns | 26.8 us | 21,505 MiB | 3.08% |
| Go 1.27 (`xsync/v4` + GC) | 5.11M ops/s | 0.98x | 760 ns | 24.1 us | 180 MiB | 2.62% |
| Oracle GraalVM 25 (ZGC) | 4.38M ops/s | 0.84x | 730 ns | 33.0 us | 18,373 MiB | 2.75% |

- Valhalla halves Java allocation rate (`3.68` vs `7.30 GiB/s`) and RSS (`9.3` vs `21.5 GiB`) compared to Identity.
- Replacing `arc-swap` with `seize` raised Rust from `3.64M` to `5.20M ops/s` and cut reclamation CPU from `50.8%` to `14.8%`.
- ZGC heap sweep (`-Xmx2g`–`-Xmx16g`) scales from `4.73M` to `5.58M ops/s` with 0 allocation stalls.

### Open-Loop Fixed-Rate Latency (12 workers @ 2.5M ops/s, coordinated-omission-free)

| Variant | p50 | p99 | p99.9 | p99.99 | Max | Avg RSS |
|---|---:|---:|---:|---:|---:|---:|
| Rust (`seize` + jemalloc) | 2.1 us | 64.8 us | 279 us | 4.83 ms | 9.67 ms | 95 MiB |
| Valhalla ZGC (Adaptive) | 3.0 us | 110 us | 1.92 ms | 3.26 ms | 5.08 ms | 4,871 MiB |
| Go 1.27 (`xsync/v4` + GC) | 4.3 us | 373 us | 1.16 ms | 2.02 ms | 3.10 ms | 140 MiB |
| Valhalla G1 (`-Xmx8g`) | 3.6 us | 3.51 ms | 5.35 ms | 6.06 ms | 7.09 ms | 1,480 MiB |
| Valhalla G1 (`-Xmx16g`) | 4.0 us | 1.73 ms | 5.97 ms | 9.02 ms | 11.50 ms | 2,768 MiB |

Full reports:
- [rideshare-bench/results/BENCHMARK_REPORT.md](rideshare-bench/results/BENCHMARK_REPORT.md)
- [rideshare-bench/results/LATENCY_BENCHMARK_REPORT.md](rideshare-bench/results/LATENCY_BENCHMARK_REPORT.md)
- [rideshare-bench/results/VALHALLA_HEAP_SWEEP_REPORT.md](rideshare-bench/results/VALHALLA_HEAP_SWEEP_REPORT.md)
- [rideshare-bench/results/VALHALLA_G1_SWEEP_REPORT.md](rideshare-bench/results/VALHALLA_G1_SWEEP_REPORT.md)
- [rideshare-bench/results/BENCHMARK_REPORT_arc_swap.md](rideshare-bench/results/BENCHMARK_REPORT_arc_swap.md)

## 3. Running

```bash
./cache-reclamation-bench/run_bench.sh
./rideshare-bench/run_bench.sh
./rideshare-bench/run_valhalla_heap_sweep.sh
./rideshare-bench/run_latency_bench.sh
```
