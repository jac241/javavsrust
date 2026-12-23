# Ride-Share Geospatial Dispatch & Routing Benchmark

## 1. Environment, Workload & Parity Verification

| Parameter | Value |
|---|---|
| CPU | AMD Ryzen 9 9950X3D 16-Core Processor (16 physical cores / 32 logical threads) |
| Memory / Kernel | 91Gi RAM / Linux 7.3.6-300.fc45.x86_64 |
| Java 28 Runtime | openjdk version "28-ea" 2027-03-23 OpenJDK Runtime Environment (build 28-ea+21-1707) OpenJDK 64-Bit Server VM (build 28-ea+21-1707, mixed mode, sharing)  |
| Java 28 VM Flags | `-XX:+UseZGC -XX:+ZAdaptiveHeapSizing` (Identity vs. `--enable-preview` Valhalla) |
| GraalVM 25 Runtime | java version "25.0.4.1" 2026-08-18 LTS Java(TM) SE Runtime Environment Oracle GraalVM 25.3.4.1+1.1 (build 25.0.4.1+1-LTS-jvmci-25.3-b22) Java HotSpot(TM) 64-Bit Server VM Oracle GraalVM 25.3.4.1+1.1 (build 25.0.4.1+1-LTS-jvmci-25.3-b22, mixed mode, sharing)  |
| GraalVM 25 VM Flags | `-XX:+UseZGC` (Graal Enterprise JIT + Partial Escape Analysis) |
| Go Toolchain | go version go1.27.4-X:nodwarf5 linux/amd64 (`xsync/v4` + `atomic.Pointer` + concurrent GC) |
| Rust Toolchain | rustc 1.100.1 (20ddd0171 2026-11-25) (`papaya` + `seize` + `rustc-hash` + `tikv-jemallocator`) |
| Concurrency / Duration | 16 worker threads + 1 TTL sweeper, 30s warmup + 60s measured |
| Fleet & Graph | 100,000 active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL=10s |
| Pacing / Mix | Closed-loop (max throughput); 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |
| A* Route Self-Check | PASS — identical checksum `4135016` across all 5 variants |

### Parity Counters

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Valhalla Value Classes Active | False | True | False | False | False |
| A* Self-Check Checksum | `4135016` | `4135016` | `4135016` | `4135016` | `4135016` |
| Avg A* Nodes Expanded / Route | 9.02 | 8.95 | 8.97 | 9.03 | 9.01 |
| Match Success Rate (%) | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% |
| Match CAS Retries | 7,128 | 8,298 | 6,115 | 6,619 | 5,481 |
| Spatial Cell Crossings | 85,709,292 | 96,071,658 | 72,544,161 | 84,816,798 | 86,160,937 |
| End Active Drivers | 100,003 | 100,002 | 100,000 | 100,003 | 100,005 |

## 2. Throughput & Operations

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Throughput (ops/sec) | 5,168,190.97 | 5,794,475.33 | 4,375,181.47 | 5,112,328.00 | 5,196,854.34 |
| Relative vs Rust | 0.99x | 1.11x | 0.84x | 0.98x | 1.00x |
| Total Measured Ops | 310,122,895 | 347,718,513 | 262,535,004 | 306,931,706 | 311,814,334 |
| `gps_update` Ops | 186,078,365 | 208,618,857 | 157,518,601 | 184,160,239 | 187,095,594 |
| `nearby_query` Ops | 62,027,287 | 69,555,293 | 52,508,664 | 61,380,489 | 62,366,853 |
| `match_and_route` Ops | 46,518,951 | 52,163,471 | 39,383,897 | 46,043,102 | 46,760,600 |
| `pool_churn` Ops | 15,498,292 | 17,380,892 | 13,123,842 | 15,347,876 | 15,591,287 |
| Blackhole Checksum | `2566866936` | `3708329089` | `3643459877` | `3737816969` | `35078116` |

## 3. Tail Latency (All Operations)

| Percentile | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Mean | 3.02 us | 2.69 us | 3.57 us | 3.03 us | 3.00 us |
| p50 | 590 ns | 550 ns | 730 ns | 760 ns | 790 ns |
| p90 | 7.94 us | 6.98 us | 9.21 us | 7.30 us | 7.53 us |
| p99 | 26.77 us | 23.93 us | 32.96 us | 24.13 us | 24.06 us |
| p99.9 | 60.19 us | 57.09 us | 79.74 us | 52.83 us | 61.25 us |
| p99.99 | 117.89 us | 112.70 us | 159.23 us | 130.05 us | 117.38 us |
| Max | 3.15 ms | 4.58 ms | 2.97 ms | 8.17 ms | 40.44 ms |

## 4. Per-Operation Tail Latency Breakdown

| Operation | Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---|---:|---:|---:|---:|---:|
| `gps_update` | p50 | 410 ns | 380 ns | 510 ns | 530 ns | 520 ns |
| `gps_update` | p99 | 1.35 us | 1.25 us | 1.74 us | 1.96 us | 20.40 us |
| `gps_update` | p99.9 | 2.73 us | 2.71 us | 3.76 us | 6.18 us | 60.51 us |
| `gps_update` | Max | 2.82 ms | 2.28 ms | 1.57 ms | 7.88 ms | 40.44 ms |
| `nearby_query` | p50 | 5.05 us | 4.38 us | 5.51 us | 5.05 us | 3.79 us |
| `nearby_query` | p99 | 32.41 us | 26.67 us | 38.05 us | 27.76 us | 22.66 us |
| `nearby_query` | p99.9 | 56.99 us | 46.62 us | 69.12 us | 42.43 us | 37.92 us |
| `nearby_query` | Max | 2.11 ms | 4.58 ms | 2.83 ms | 8.17 ms | 36.83 ms |
| `match_and_route` | p50 | 5.83 us | 5.33 us | 6.85 us | 5.86 us | 4.81 us |
| `match_and_route` | p99 | 48.96 us | 47.58 us | 65.12 us | 42.59 us | 36.48 us |
| `match_and_route` | p99.9 | 101.95 us | 99.58 us | 139.90 us | 94.53 us | 79.30 us |
| `match_and_route` | Max | 3.15 ms | 3.74 ms | 2.97 ms | 7.26 ms | 35.09 ms |
| `pool_churn` | p50 | 460 ns | 450 ns | 570 ns | 680 ns | 630 ns |
| `pool_churn` | p99 | 1.54 us | 1.51 us | 2.08 us | 2.21 us | 20.19 us |
| `pool_churn` | p99.9 | 6.13 us | 5.79 us | 7.35 us | 6.21 us | 56.77 us |
| `pool_churn` | Max | 743.42 us | 853.50 us | 984.58 us | 5.42 ms | 1.69 ms |

## 5. CPU Time & Efficiency

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Measured User CPU (s) | 972.75 | 972.48 | 982.99 | 948.24 | 717.99 |
| Measured Sys CPU (s) | 8.15 | 3.66 | 2.67 | 2.97 | 199.75 |
| Measured Total CPU (s) | 980.90 | 976.14 | 985.66 | 951.21 | 917.74 |
| CPU Cost / Op (ns) | 3,162.9 | 2,807.3 | 3,754.4 | 3,099.1 | 2,943.2 |
| Process User CPU (`/usr/bin/time`, s) | 1,462.20 | 1,461.64 | 1,463.59 | 1,422.90 | 1,078.10 |
| Process Sys CPU (`/usr/bin/time`, s) | 23.65 | 11.73 | 18.79 | 4.17 | 298.64 |
| Process CPU Utilization (%) | 1627% | 1625% | 1619% | 1580% | 1528% |
| Voluntary Context Switches | 246,021 | 259,809 | 186,122 | 183,811 | 8,271 |
| Involuntary Context Switches | 28,840 | 21,385 | 31,821 | 27,522 | 18,652 |

## 6. Memory & Reclamation Footprint

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Avg Steady-State RSS (MiB) | 21,505.1 | 9,329.1 | 18,373.1 | 180.4 | 110.7 |
| Measured Peak RSS (MiB) | 22,096.7 | 9,766.5 | 18,732.2 | 195.7 | 118.9 |
| Process VmHWM (MiB) | 22,306.7 | 9,824.2 | 18,757.7 | 197.8 | 134.6 |
| OS Max RSS (`/usr/bin/time`, MiB) | 22,306.7 | 9,824.2 | 18,757.7 | 197.8 | 134.6 |
| Minor Page Faults | 7,617,150 | 3,490,716 | 6,760,616 | 489,077 | 118,794 |
| Major Page Faults | 1 | 9 | 2 | 0 | 0 |
| GC Collections (Measured) | 134 | 160 | 205 | 926 | N/A (seize Epoch) |
| GC Cycles/Pauses Time (Measured, ms) | 22,884 | 18,328 | 24,163 | 124 | N/A (seize Epoch) |

## 7. CPU Time Breakdown: Memory Management vs. Application Logic

*Methodology:* Java uses JFR (`jdk.CPUTimeSample` at 10 ms throttle + `jdk.ObjectAllocationSample` + `GCPhase*` + `/proc/self/task/*/stat` for ZGC background threads). Go uses `runtime/pprof` CPU sampling (100 Hz) + `runtime.ReadMemStats`. Rust uses Linux `perf` (`cpu/cycles/Pu` at 499 Hz with DWARF `--inline` source-line resolution + `/proc/self/task/*/stat`). Note: ZGC's inlined 2–3 instruction fast-path load barriers remain attributed to their host methods, while ZGC background threads, allocation stalls, slow-path barriers, and object/array allocation & copying are isolated under Memory Management.

### 7.1 High-Level CPU Attribution (% of Total Measured CPU & CPU ns/op)

| Category | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Memory Management & Reclamation | 3.08% (97.4 ns/op) | 2.73% (76.6 ns/op) | 2.75% (103.1 ns/op) | 2.62% (81.2 ns/op) | 14.80% (435.6 ns/op) |
| Concurrency & Sync (`ConcurrentHashMap` / `xsync` / `papaya` / `SpatialGrid`) | 66.21% (2,093.2 ns/op) | 34.14% (958.0 ns/op) | 23.55% (883.0 ns/op) | 26.74% (828.7 ns/op) | 27.03% (795.5 ns/op) |
| Application Logic (A*, Spatial Scans, Matching, Updates) | 28.36% (896.6 ns/op) | 60.72% (1,703.9 ns/op) | 67.89% (2,545.4 ns/op) | 63.13% (1,956.5 ns/op) | 36.76% (1,081.9 ns/op) |
| Runtime / Harness / OS (JIT/VM, HdrHistogram, RNG, Kernel) | 2.35% (74.3 ns/op) | 2.42% (67.9 ns/op) | 5.81% (217.8 ns/op) | 7.51% (232.7 ns/op) | 21.41% (630.1 ns/op) |

### 7.2 Granular Sub-Bucket Breakdown (% and CPU seconds)

| Sub-Bucket | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| GC Background Threads / SMR & Drop Reclamation | 2.39% (23.44s) | 1.97% (19.21s) | 2.73% (26.85s) | 1.07% (10.16s) | 12.39% (113.69s) |
| In-Worker Allocation, Copying & Allocator (`jemalloc` / TLAB) | 0.69% (6.74s) | 0.76% (7.43s) | 0.02% (0.23s) | 1.55% (14.76s) | 2.41% (22.09s) |
| Concurrent Maps, Hashers & Spatial Grid CAS | 66.21% (649.11s) | 34.14% (333.08s) | 23.55% (231.80s) | 26.74% (254.36s) | 27.03% (248.05s) |
| Application Logic (`RoadGraph`, `DriverPool`, `SpatialGrid` math) | 28.36% (278.08s) | 60.72% (592.46s) | 67.89% (668.28s) | 63.13% (600.45s) | 36.76% (337.38s) |
| Benchmark Harness (`HdrHistogram`, RNG, `nanoTime`, loop) | 2.04% (20.01s) | 2.09% (20.41s) | 5.25% (51.68s) | 4.48% (42.60s) | 13.75% (126.15s) |
| JIT / VM Threads / Kernel / Other | 0.31% (3.06s) | 0.33% (3.18s) | 0.56% (5.48s) | 3.03% (28.87s) | 7.67% (70.36s) |

### 7.3 GC Allocation Pressure & STW Pause Telemetry

| Metric | Java 28 EA (Identity) | Java 28 EA (Valhalla) | Oracle GraalVM 25 (ZGC) | Go 1.27 (xsync + GC) | Rust (Lock-Free + jemalloc) |
|---|---:|---:|---:|---:|---:|
| Allocation Rate (GiB/s) | 7.295 | 3.681 | 8.439 | 1.078 | N/A |
| Allocated Bytes / Op | 1515.6 B | 682.1 B | 2071.1 B | 226.4 B | N/A |
| GC STW Pauses (Count / Total / Max) | 101 / 16.54 ms / 0.365 ms | 122 / 20.52 ms / 0.754 ms | 154 / 1.89 ms / 0.029 ms | 926 / 124.04 ms / 0.317 ms | N/A |
| ZGC Concurrent Phases (Count / Total) | 172 / 17403.8 ms | 218 / 16747.0 ms | 275 / 24140.6 ms | N/A | N/A |
| ZGC Allocation Stalls | 0 (0.00 ms) | 0 (0.00 ms) | 0 (0.00 ms) | N/A | N/A |
| Top Allocating Classes | `java.lang.Long` (61.9%), `rideshare.model.Candidate` (20.9%), `long[]` (4.3%) | `rideshare.model.Candidate` (59.9%), `long[]` (9.9%), `rideshare.DriverState` (8.4%) | `java.lang.Long` (67.1%), `rideshare.model.Candidate` (20.4%), `long[]` (3.4%) | N/A | N/A |

### 7.4 Top-10 CPU Hotspots per Variant (Worker Threads)

**Java 28 EA (Identity)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,371):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 59.60% |
| 2 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 15.11% |
| 3 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 5.01% |
| 4 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 4.59% |
| 5 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 4.12% |
| 6 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 2.53% |
| 7 | `rideshare.DriverPool.matchAndRoute` | `app_logic` | 1.40% |
| 8 | `rideshare.RoadGraph.route` | `app_logic` | 1.33% |
| 9 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.28% |
| 10 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.05% |

**Java 28 EA (Valhalla)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,338):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 33.21% |
| 2 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 26.20% |
| 3 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 13.63% |
| 4 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 6.01% |
| 5 | `rideshare.RoadGraph.route` | `app_logic` | 5.20% |
| 6 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 4.93% |
| 7 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 2.88% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.53% |
| 9 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 1.51% |
| 10 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.31% |

**Oracle GraalVM 25 (ZGC)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,224):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 42.96% |
| 2 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 17.68% |
| 3 | `rideshare.RoadGraph.route` | `app_logic` | 13.38% |
| 4 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 4.41% |
| 5 | `org.eclipse.collections.impl.list.mutable.primitive.IntArrayList.add` | `app_logic` | 4.20% |
| 6 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 2.94% |
| 7 | `java.util.random.RandomGenerator.nextInt` | `harness_overhead` | 1.83% |
| 8 | `org.eclipse.collections.impl.list.mutable.primitive.IntArrayList.set` | `app_logic` | 1.70% |
| 9 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.59% |
| 10 | `jdk.internal.util.random.RandomSupport.boundedNextInt` | `harness_overhead` | 1.44% |

**Go 1.27 (xsync + GC)** (`go tool pprof (runtime/pprof CPU @ 100Hz)`, worker samples=95,030):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `main.(*DriverPool).collectCandidates` | `app_logic` | 39.13% |
| 2 | `xsync.(*Map[go.shape.uint64,go.shape.*uint8]).Load` | `concurrency_sync` | 16.24% |
| 3 | `main.(*RoadGraph).Route` | `app_logic` | 7.16% |
| 4 | `main.(*RoadGraph).heuristic (inline)` | `app_logic` | 4.69% |
| 5 | `main.sortCandidatesByDist (inline)` | `app_logic` | 4.65% |
| 6 | `main.(*PrimitiveMinHeap).PopNode` | `app_logic` | 2.33% |
| 7 | `sync/atomic.CompareAndSwapPointer` | `concurrency_sync` | 1.75% |
| 8 | `main.(*SpatialGrid).Snapshot (inline)` | `concurrency_sync` | 1.66% |
| 9 | `main.(*DriverPool).GpsUpdate` | `app_logic` | 1.36% |
| 10 | `internal/sync.(*Mutex).Lock (inline)` | `concurrency_sync` | 1.33% |

**Rust (Lock-Free + jemalloc)** (`perf (cpu/cycles + DWARF srcline + /proc/self/task)`, worker samples=462,156):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (papaya/raw/mod.rs:361)` | `concurrency_sync` | 17.64% |
| 2 | `[unknown]` | `runtime_kernel_other` | 6.78% |
| 3 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (core/src/ptr/non_null.rs:1663)` | `app_logic` | 4.97% |
| 4 | `<rust_bench::road_graph::RoadGraph>::route (road_graph.rs:260)` | `app_logic` | 4.96% |
| 5 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (core/src/ptr/const_ptr.rs:38)` | `app_logic` | 4.95% |
| 6 | `<rust_bench::driver_pool::DriverPool>::collect_candidates` | `app_logic` | 4.44% |
| 7 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (papaya/raw/mod.rs:341)` | `concurrency_sync` | 2.73% |
| 8 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (driver_pool.rs:351)` | `app_logic` | 2.73% |
| 9 | `<rust_bench::driver_pool::DriverPool>::collect_candidates (driver_pool.rs:354)` | `app_logic` | 2.64% |
| 10 | `rust_bench::run_worker (seize/raw/collector.rs:120)` | `memory_gc_reclaim` | 2.25% |

