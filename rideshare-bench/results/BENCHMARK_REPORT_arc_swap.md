# Ride-Share Geospatial Dispatch & Routing Benchmark

## 1. Environment, Workload & Parity Verification

| Parameter | Value |
|---|---|
| CPU | AMD Ryzen 9 9950X3D 16-Core Processor (16 physical cores / 32 logical threads) |
| Memory / Kernel | 91Gi RAM / Linux 7.3.6-300.fc45.x86_64 |
| Java Runtime | openjdk version "28-ea" 2027-03-23 OpenJDK Runtime Environment (build 28-ea+21-1707) OpenJDK 64-Bit Server VM (build 28-ea+21-1707, mixed mode, sharing)  |
| Java VM Flags | `-XX:+UseZGC -XX:+ZAdaptiveHeapSizing` (Identity vs. `--enable-preview` Valhalla) |
| Rust Toolchain | rustc 1.100.1 (20ddd0171 2026-11-25) (`papaya` + `arc-swap` + `rustc-hash` + `tikv-jemallocator`) |
| Concurrency / Duration | 16 worker threads + 1 TTL sweeper, 30s warmup + 60s measured |
| Fleet & Graph | 100,000 active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL=10s |
| Pacing / Mix | Closed-loop (max throughput); 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |
| A* Route Self-Check | PASS — identical checksum `4135016` across all 3 variants |

### Parity Counters

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Valhalla Value Classes Active | False | True | False |
| A* Self-Check Checksum | `4135016` | `4135016` | `4135016` |
| Avg A* Nodes Expanded / Route | 9.03 | 9.01 | 8.93 |
| Match Success Rate (%) | 100.00% | 100.00% | 100.00% |
| Match CAS Retries | 7,418 | 8,874 | 2,539 |
| Spatial Cell Crossings | 89,105,077 | 101,612,250 | 60,413,563 |
| End Active Drivers | 100,000 | 100,003 | 100,006 |

## 2. Throughput & Operations

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Throughput (ops/sec) | 5,374,202.27 | 6,127,815.96 | 3,643,404.85 |
| Relative vs Rust | 1.48x | 1.68x | 1.00x |
| Total Measured Ops | 322,484,531 | 367,721,495 | 218,605,983 |
| `gps_update` Ops | 193,486,111 | 220,626,603 | 131,179,790 |
| `nearby_query` Ops | 64,495,174 | 73,550,034 | 43,711,498 |
| `match_and_route` Ops | 48,378,219 | 55,162,870 | 32,790,039 |
| `pool_churn` Ops | 16,125,027 | 18,381,988 | 10,924,656 |
| Blackhole Checksum | `1144983987` | `16757344` | `2079883570` |

## 3. Tail Latency (All Operations)

| Percentile | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Mean | 2.90 us | 2.54 us | 4.32 us |
| p50 | 580 ns | 530 ns | 3.74 us |
| p90 | 7.58 us | 6.54 us | 9.18 us |
| p99 | 25.57 us | 22.21 us | 20.78 us |
| p99.9 | 57.98 us | 53.76 us | 46.30 us |
| p99.99 | 114.30 us | 108.99 us | 134.40 us |
| Max | 9.44 ms | 2.83 ms | 15.58 ms |

## 4. Per-Operation Tail Latency Breakdown

| Operation | Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---|---:|---:|---:|
| `gps_update` | p50 | 410 ns | 370 ns | 790 ns |
| `gps_update` | p99 | 1.31 us | 1.18 us | 13.49 us |
| `gps_update` | p99.9 | 2.68 us | 2.55 us | 23.58 us |
| `gps_update` | Max | 3.04 ms | 2.01 ms | 14.98 ms |
| `nearby_query` | p50 | 4.85 us | 4.15 us | 3.87 us |
| `nearby_query` | p99 | 30.14 us | 23.71 us | 24.35 us |
| `nearby_query` | p99.9 | 52.19 us | 40.00 us | 37.89 us |
| `nearby_query` | Max | 9.44 ms | 2.83 ms | 15.58 ms |
| `match_and_route` | p50 | 5.67 us | 5.14 us | 4.57 us |
| `match_and_route` | p99 | 47.81 us | 45.47 us | 33.98 us |
| `match_and_route` | p99.9 | 99.58 us | 95.68 us | 72.51 us |
| `match_and_route` | Max | 5.91 ms | 2.83 ms | 1.06 ms |
| `pool_churn` | p50 | 450 ns | 450 ns | 3.33 us |
| `pool_churn` | p99 | 1.52 us | 1.39 us | 13.94 us |
| `pool_churn` | p99.9 | 6.28 us | 5.43 us | 23.93 us |
| `pool_churn` | Max | 570.88 us | 807.93 us | 1.09 ms |

## 5. CPU Time & Efficiency

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Measured User CPU (s) | 975.13 | 974.67 | 886.56 |
| Measured Sys CPU (s) | 8.24 | 3.58 | 53.48 |
| Measured Total CPU (s) | 983.37 | 978.25 | 940.04 |
| CPU Cost / Op (ns) | 3,049.4 | 2,660.3 | 4,300.2 |
| Process User CPU (`/usr/bin/time`, s) | 1,464.37 | 1,466.30 | 1,332.41 |
| Process Sys CPU (`/usr/bin/time`, s) | 23.42 | 11.70 | 78.13 |
| Process CPU Utilization (%) | 1632% | 1631% | 1565% |
| Voluntary Context Switches | 242,843 | 252,264 | 1,206 |
| Involuntary Context Switches | 21,149 | 14,996 | 7,313 |

## 6. Memory & Reclamation Footprint

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Avg Steady-State RSS (MiB) | 21,234.9 | 9,753.9 | 104.9 |
| Measured Peak RSS (MiB) | 22,216.3 | 10,296.9 | 112.0 |
| Process VmHWM (MiB) | 22,327.8 | 10,314.6 | 115.8 |
| OS Max RSS (`/usr/bin/time`, MiB) | 22,327.8 | 10,314.6 | 115.8 |
| Minor Page Faults | 7,547,565 | 3,914,989 | 86,884 |
| Major Page Faults | 4 | 0 | 0 |
| GC Collections (Measured) | 146 | 166 | N/A (Epoch/ARC) |
| GC Cycles/Pauses Time (Measured, ms) | 25,054 | 19,210 | N/A (Epoch/ARC) |

## 7. CPU Time Breakdown: Memory Management vs. Application Logic

*Methodology:* Java uses JFR (`jdk.CPUTimeSample` at 10 ms throttle + `jdk.ObjectAllocationSample` + `GCPhase*` + `/proc/self/task/*/stat` for ZGC background threads). Rust uses Linux `perf` (`cpu/cycles/Pu` at 499 Hz with DWARF `--inline` source-line resolution + `/proc/self/task/*/stat`). Note: ZGC's inlined 2–3 instruction fast-path load barriers remain attributed to their host methods, while ZGC background threads, allocation stalls, slow-path barriers, and object/array allocation & copying are isolated under Memory Management.

### 7.1 High-Level CPU Attribution (% of Total Measured CPU & CPU ns/op)

| Category | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Memory Management & Reclamation | 3.31% (100.9 ns/op) | 2.77% (73.7 ns/op) | 50.83% (2,185.8 ns/op) |
| Concurrency & Sync (`ConcurrentHashMap` / `papaya` / `ArcSwap`) | 65.33% (1,991.7 ns/op) | 34.94% (929.1 ns/op) | 23.54% (1,012.3 ns/op) |
| Application Logic (A*, Spatial Scans, Matching, Updates) | 28.83% (878.9 ns/op) | 59.95% (1,594.1 ns/op) | 14.95% (642.9 ns/op) |
| Runtime / Harness / OS (JIT/VM, HdrHistogram, RNG, Kernel) | 2.53% (77.1 ns/op) | 2.34% (62.2 ns/op) | 10.67% (458.8 ns/op) |

### 7.2 Granular Sub-Bucket Breakdown (% and CPU seconds)

| Sub-Bucket | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| GC Background Threads / SMR & Drop Reclamation | 2.63% (25.82s) | 2.02% (19.80s) | 49.55% (465.76s) |
| In-Worker Allocation, Copying & Allocator (`jemalloc` / TLAB) | 0.68% (6.70s) | 0.75% (7.32s) | 1.29% (12.11s) |
| Concurrent Maps, Hashers & Spatial Grid CAS | 65.33% (642.26s) | 34.94% (341.65s) | 23.54% (221.28s) |
| Application Logic (`RoadGraph`, `DriverPool`, `SpatialGrid` math) | 28.83% (283.44s) | 59.95% (586.16s) | 14.95% (140.58s) |
| Benchmark Harness (`HdrHistogram`, RNG, `nanoTime`, loop) | 2.21% (21.74s) | 2.03% (19.81s) | 7.27% (68.33s) |
| JIT / VM Threads / Kernel / Other | 0.32% (3.18s) | 0.32% (3.09s) | 3.40% (31.99s) |

### 7.3 Java JFR Allocation Pressure & ZGC Pause Telemetry

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|
| Allocation Rate (GiB/s) | 7.588 | 3.889 | N/A |
| Allocated Bytes / Op | 1516.1 B | 681.4 B | N/A |
| ZGC STW Pauses (Count / Total / Max) | 110 / 17.46 ms / 0.285 ms | 126 / 21.20 ms / 0.712 ms | N/A |
| ZGC Concurrent Phases (Count / Total) | 187 / 19558.9 ms | 221 / 17489.5 ms | N/A |
| ZGC Allocation Stalls | 0 (0.00 ms) | 0 (0.00 ms) | N/A |
| Top Allocating Classes | `java.lang.Long` (62.6%), `rideshare.model.Candidate` (20.1%), `long[]` (4.0%) | `rideshare.model.Candidate` (60.0%), `long[]` (9.9%), `rideshare.DriverState` (8.5%) | N/A |

### 7.4 Top-10 CPU Hotspots per Variant (Worker Threads)

**Java 28 EA (Identity)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,408):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 58.84% |
| 2 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 15.97% |
| 3 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 5.69% |
| 4 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 4.98% |
| 5 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 3.97% |
| 6 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 2.57% |
| 7 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.66% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.25% |
| 9 | `org.HdrHistogram.AbstractHistogram.updateMinAndMax` | `harness_overhead` | 1.09% |
| 10 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 1.07% |

**Java 28 EA (Valhalla)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,514):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 30.98% |
| 2 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 26.81% |
| 3 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 14.40% |
| 4 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 6.30% |
| 5 | `rideshare.RoadGraph.route` | `app_logic` | 5.48% |
| 6 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 5.14% |
| 7 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 3.01% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.63% |
| 9 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 1.44% |
| 10 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.30% |

**Rust (Lock-Free + jemalloc)** (`perf (cpu/cycles + DWARF srcline + /proc/self/task)`, worker samples=465,347):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `<arc_swap::debt::Debt>::pay_all::<alloc::sync::Arc<alloc::vec::Vec<u64>>, <arc_swap::strategy... (arc-swap/debt/list.rs:107)` | `memory_gc_reclaim` | 15.90% |
| 2 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (arc-swap/strategy/hybrid.rs:120)` | `concurrency_sync` | 11.65% |
| 3 | `<arc_swap::strategy::hybrid::HybridStrategy<arc_swap::strategy::hybrid::DefaultConfig> as arc... (arc-swap/debt/fast.rs:65)` | `memory_gc_reclaim` | 6.84% |
| 4 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (papaya/raw/mod.rs:361)` | `concurrency_sync` | 6.47% |
| 5 | `<arc_swap::debt::Debt>::pay_all::<alloc::sync::Arc<alloc::vec::Vec<u64>>, <arc_swap::strategy... (arc-swap/debt/mod.rs:121)` | `memory_gc_reclaim` | 6.44% |
| 6 | `<arc_swap::debt::Debt>::pay_all::<alloc::sync::Arc<alloc::vec::Vec<u64>>, <arc_swap::strategy... (core/src/sync/atomic.rs:3143)` | `memory_gc_reclaim` | 5.81% |
| 7 | `<arc_swap::debt::Debt>::pay_all::<alloc::sync::Arc<alloc::vec::Vec<u64>>, <arc_swap::strategy... (arc-swap/debt/mod.rs:148)` | `memory_gc_reclaim` | 4.11% |
| 8 | `[unknown]` | `runtime_kernel_other` | 2.96% |
| 9 | `<rust_bench::road_graph::RoadGraph>::route (road_graph.rs:260)` | `app_logic` | 2.50% |
| 10 | `<arc_swap::debt::Debt>::pay_all::<alloc::sync::Arc<alloc::vec::Vec<u64>>, <arc_swap::strategy... (arc-swap/debt/list.rs:102)` | `memory_gc_reclaim` | 1.79% |

