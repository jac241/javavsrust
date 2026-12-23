# Java 28 Valhalla Max-Heap Sweep (`-XX:+UseZGC -Xmx{...}`, No Adaptive Sizing)

## 1. Environment, Workload & Parity Counters

| Parameter | Value |
|---|---|
| CPU | AMD Ryzen 9 9950X3D 16-Core Processor (16 physical cores / 32 logical threads) |
| Memory / Kernel | 91Gi RAM / Linux 7.3.6-300.fc45.x86_64 |
| Java 28 Runtime | openjdk version "28-ea" 2027-03-23 OpenJDK Runtime Environment (build 28-ea+21-1707) OpenJDK 64-Bit Server VM (build 28-ea+21-1707, mixed mode, sharing)  |
| Sweep Flags | `--enable-preview -XX:+UseZGC -Xmx<cap>` (without -Xms pinned; no `-XX:+ZAdaptiveHeapSizing`) |
| Heaps Swept | `2g 4g 8g 16g` |
| Concurrency / Duration | 16 worker threads + 1 TTL sweeper, 30s warmup + 60s measured |
| Fleet & Graph | 100,000 active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL=10s |
| Pacing / Mix | Closed-loop (max throughput); 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |
| A* Route Self-Check | PASS — identical checksum `4135016` across all 7 columns |

| Parity Metric | Valhalla (-Xmx2g) | Valhalla (-Xmx4g) | Valhalla (-Xmx8g) | Valhalla (-Xmx16g) | Valhalla (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Valhalla Value Classes Active | True | True | True | True | True | False | False |
| A* Self-Check Checksum | `4135016` | `4135016` | `4135016` | `4135016` | `4135016` | `4135016` | `4135016` |
| Avg A* Nodes Expanded / Route | 9.01 | 8.93 | 9.02 | 8.88 | 8.95 | 9.03 | 9.01 |
| Match Success Rate (%) | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% |
| Match CAS Retries | 6,497 | 7,103 | 7,893 | 7,414 | 8,298 | 6,619 | 5,481 |
| Spatial Cell Crossings | 78,341,570 | 85,779,461 | 92,556,016 | 88,777,893 | 96,071,658 | 84,816,798 | 86,160,937 |
| End Active Drivers | 100,001 | 100,000 | 100,000 | 100,000 | 100,002 | 100,003 | 100,005 |

## 2. Throughput & Relative Scaling

| Metric | Valhalla (-Xmx2g) | Valhalla (-Xmx4g) | Valhalla (-Xmx8g) | Valhalla (-Xmx16g) | Valhalla (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Throughput (ops/sec) | 4,725,105.39 | 5,173,571.68 | 5,582,176.23 | 5,353,100.88 | 5,794,475.33 | 5,112,328.00 | 5,196,854.34 |
| Relative vs. `Valhalla (Adaptive)` | 0.82x | 0.89x | 0.96x | 0.92x | 1.00x | 0.88x | 0.90x |
| Total Measured Ops | 283,535,089 | 310,443,244 | 334,961,049 | 321,216,610 | 347,718,513 | 306,931,706 | 311,814,334 |
| `gps_update` Ops | 170,112,390 | 186,273,903 | 200,964,183 | 192,739,837 | 208,618,857 | 184,160,239 | 187,095,594 |
| `nearby_query` Ops | 56,710,396 | 62,088,055 | 66,998,712 | 64,245,194 | 69,555,293 | 61,380,489 | 62,366,853 |
| `match_and_route` Ops | 42,539,041 | 46,563,162 | 50,258,041 | 48,176,793 | 52,163,471 | 46,043,102 | 46,760,600 |
| `pool_churn` Ops | 14,173,262 | 15,518,124 | 16,740,113 | 16,054,786 | 17,380,892 | 15,347,876 | 15,591,287 |

## 3. Latency Breakdown (All Ops & Per-Operation)

| Operation | Metric | Valhalla (-Xmx2g) | Valhalla (-Xmx4g) | Valhalla (-Xmx8g) | Valhalla (-Xmx16g) | Valhalla (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `all` | Mean | 3.31 us | 3.01 us | 2.80 us | 2.91 us | 2.69 us | 3.03 us | 3.00 us |
| `all` | p50 | 880 ns | 680 ns | 590 ns | 581 ns | 550 ns | 760 ns | 790 ns |
| `all` | p99 | 28.35 us | 25.61 us | 24.57 us | 25.61 us | 23.93 us | 24.13 us | 24.06 us |
| `all` | p99.9 | 70.85 us | 61.22 us | 58.08 us | 58.27 us | 57.09 us | 52.83 us | 61.25 us |
| `all` | p99.99 | 146.94 us | 129.79 us | 116.22 us | 115.01 us | 112.70 us | 130.05 us | 117.38 us |
| `all` | Max | 9.80 ms | 2.85 ms | 5.60 ms | 3.17 ms | 4.58 ms | 8.17 ms | 40.44 ms |
| `gps_update` | p50 | 560 ns | 480 ns | 410 ns | 410 ns | 380 ns | 530 ns | 520 ns |
| `gps_update` | p99 | 2.52 us | 1.94 us | 1.33 us | 1.28 us | 1.25 us | 1.96 us | 20.40 us |
| `gps_update` | p99.9 | 4.44 us | 3.62 us | 2.76 us | 2.64 us | 2.71 us | 6.18 us | 60.51 us |
| `gps_update` | Max | 9.58 ms | 1.61 ms | 5.60 ms | 3.17 ms | 2.28 ms | 7.88 ms | 40.44 ms |
| `nearby_query` | p50 | 5.14 us | 4.89 us | 4.59 us | 4.84 us | 4.38 us | 5.05 us | 3.79 us |
| `nearby_query` | p99 | 32.59 us | 29.05 us | 27.61 us | 29.66 us | 26.67 us | 27.76 us | 22.66 us |
| `nearby_query` | p99.9 | 68.93 us | 53.15 us | 47.97 us | 50.94 us | 46.62 us | 42.43 us | 37.92 us |
| `nearby_query` | Max | 9.80 ms | 2.85 ms | 2.85 ms | 3.12 ms | 4.58 ms | 8.17 ms | 36.83 ms |
| `match_and_route` | p50 | 6.26 us | 5.89 us | 5.54 us | 5.75 us | 5.33 us | 5.86 us | 4.81 us |
| `match_and_route` | p99 | 55.65 us | 49.82 us | 48.38 us | 48.45 us | 47.58 us | 42.59 us | 36.48 us |
| `match_and_route` | p99.9 | 121.86 us | 107.65 us | 101.69 us | 100.67 us | 99.58 us | 94.53 us | 79.30 us |
| `match_and_route` | Max | 9.66 ms | 2.66 ms | 2.71 ms | 2.98 ms | 3.74 ms | 7.26 ms | 35.09 ms |
| `pool_churn` | p50 | 560 ns | 540 ns | 480 ns | 480 ns | 450 ns | 680 ns | 630 ns |
| `pool_churn` | p99 | 2.32 us | 1.82 us | 1.66 us | 1.37 us | 1.51 us | 2.21 us | 20.19 us |
| `pool_churn` | p99.9 | 4.82 us | 4.72 us | 5.98 us | 4.77 us | 5.79 us | 6.21 us | 56.77 us |
| `pool_churn` | Max | 1.48 ms | 948.74 us | 1.74 ms | 734.72 us | 853.50 us | 5.42 ms | 1.69 ms |

## 4. Memory Footprint

| Metric | Valhalla (-Xmx2g) | Valhalla (-Xmx4g) | Valhalla (-Xmx8g) | Valhalla (-Xmx16g) | Valhalla (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Avg Steady-State RSS (MiB) | 1,807.5 | 4,039.6 | 7,015.2 | 14,976.3 | 9,329.1 | 180.4 | 110.7 |
| Measured Peak RSS (MiB) | 1,822.7 | 4,056.2 | 7,162.3 | 15,325.2 | 9,766.5 | 195.7 | 118.9 |
| Process VmHWM (MiB) | 1,822.7 | 4,056.2 | 7,184.8 | 15,325.2 | 9,824.2 | 197.8 | 134.6 |
| OS Max RSS (`/usr/bin/time`, MiB) | 1,816.4 | 4,049.4 | 7,184.8 | 15,319.4 | 9,824.2 | 197.8 | 134.6 |
| Minor Page Faults | 692,255 | 1,163,999 | 3,014,872 | 4,569,327 | 3,490,716 | 489,077 | 118,794 |
| Major Page Faults | 21 | 0 | 2 | 1 | 9 | 0 | 0 |

## 5. CPU Efficiency, GC Overhead & Allocation Pressure

| Metric | Valhalla (-Xmx2g) | Valhalla (-Xmx4g) | Valhalla (-Xmx8g) | Valhalla (-Xmx16g) | Valhalla (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Measured User CPU (s) | 1,126.66 | 1,014.63 | 984.19 | 965.02 | 972.48 | 948.24 | 717.99 |
| Measured Sys CPU (s) | 2.14 | 0.84 | 1.71 | 1.15 | 3.66 | 2.97 | 199.75 |
| Measured Total CPU (s) | 1,128.80 | 1,015.47 | 985.90 | 966.17 | 976.14 | 951.21 | 917.74 |
| CPU Cost / Op (ns) | 3,981.2 | 3,271.0 | 2,943.3 | 3,007.8 | 2,807.3 | 3,099.1 | 2,943.2 |
| GC Collections (Measured) | 1,810 | 607 | 282 | 80 | 160 | 926 | N/A (seize Epoch) |
| GC Cycles/Pauses Time (Measured, ms) | 52,907 | 31,436 | 28,023 | 8,670 | 18,328 | 124 | N/A (seize Epoch) |
| Memory Management CPU (% / ns per op) | 16.15% (642.8 ns/op) | 6.53% (213.5 ns/op) | 3.54% (104.2 ns/op) | 1.60% (48.1 ns/op) | 2.73% (76.6 ns/op) | 2.62% (81.2 ns/op) | 14.80% (435.6 ns/op) |
| Concurrency & Sync CPU (% / ns per op) | 29.02% (1,155.0 ns/op) | 31.44% (1,028.0 ns/op) | 62.76% (1,846.7 ns/op) | 34.26% (1,030.1 ns/op) | 34.14% (958.0 ns/op) | 26.74% (828.7 ns/op) | 27.03% (795.5 ns/op) |
| Application Logic CPU (% / ns per op) | 52.99% (2,109.0 ns/op) | 59.88% (1,957.9 ns/op) | 31.31% (921.3 ns/op) | 62.04% (1,865.4 ns/op) | 60.72% (1,703.9 ns/op) | 63.13% (1,956.5 ns/op) | 36.76% (1,081.9 ns/op) |
| Runtime / Harness / OS CPU (% / ns per op) | 1.84% (73.2 ns/op) | 2.15% (70.3 ns/op) | 2.39% (70.3 ns/op) | 2.10% (63.1 ns/op) | 2.42% (67.9 ns/op) | 7.51% (232.7 ns/op) | 21.41% (630.1 ns/op) |
| GC Background Threads / SMR CPU | 15.40% (173.82s) | 5.88% (59.71s) | 2.84% (27.99s) | 0.90% (8.65s) | 1.97% (19.21s) | 1.07% (10.16s) | 12.39% (113.69s) |
| Allocation Rate (GiB/s) | 3.003 | 3.284 | 3.551 | 3.399 | 3.681 | 1.078 | N/A |
| Allocated Bytes / Op | 682.3 B | 681.6 B | 683.0 B | 681.8 B | 682.1 B | 226.4 B | N/A |
| GC STW Pauses (Count / Total / Max) | 1403 / 15.69 ms / 0.040 ms | 466 / 5.14 ms / 0.035 ms | 215 / 2.50 ms / 0.043 ms | 61 / 0.69 ms / 0.028 ms | 122 / 20.52 ms / 0.754 ms | 926 / 124.04 ms / 0.317 ms | N/A |
| ZGC Concurrent Phases (Count / Total) | 2694 / 47845.6 ms | 872 / 30656.2 ms | 392 / 27747.5 ms | 109 / 8661.3 ms | 218 / 16747.0 ms | N/A | N/A |
| **ZGC Allocation Stalls** | 0 (0.00 ms) | 0 (0.00 ms) | 0 (0.00 ms) | 0 (0.00 ms) | 0 (0.00 ms) | N/A | N/A |

## 6. Top-10 Worker Hotspots per Heap Cap (JFR)

**Valhalla (-Xmx2g)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,132):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 35.76% |
| 2 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 22.90% |
| 3 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 13.17% |
| 4 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 5.39% |
| 5 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 5.33% |
| 6 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 5.19% |
| 7 | `rideshare.RoadGraph.route` | `app_logic` | 4.62% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.54% |
| 9 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 1.26% |
| 10 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.11% |

**Valhalla (-Xmx4g)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,222):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 36.77% |
| 2 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 23.11% |
| 3 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 16.82% |
| 4 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 5.92% |
| 5 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 5.51% |
| 6 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 3.59% |
| 7 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.67% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.49% |
| 9 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 1.39% |
| 10 | `rideshare.DriverPool.matchAndRoute` | `app_logic` | 0.61% |

**Valhalla (-Xmx8g)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,444):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 55.78% |
| 2 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 17.35% |
| 3 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 5.72% |
| 4 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 5.24% |
| 5 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 4.22% |
| 6 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 2.93% |
| 7 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.95% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.47% |
| 9 | `org.HdrHistogram.AbstractHistogram.updateMinAndMax` | `harness_overhead` | 1.14% |
| 10 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 0.86% |

**Valhalla (-Xmx16g)** (`JFR (CPUTimeSample + /proc/self/task)`, worker samples=95,397):

| Rank | Symbol / Source | Bucket | % Worker Samples |
|---:|---|---|---:|
| 1 | `rideshare.DriverPool.collectCandidates` | `app_logic` | 35.41% |
| 2 | `java.util.concurrent.ConcurrentHashMap.get` | `concurrency_sync` | 25.95% |
| 3 | `rideshare.PrimitiveMinHeap.push` | `app_logic` | 12.96% |
| 4 | `rideshare.DriverPool.sortCandidatesByDist` | `app_logic` | 5.49% |
| 5 | `rideshare.SpatialGrid.addDriver` | `concurrency_sync` | 5.18% |
| 6 | `rideshare.RoadGraph.route` | `app_logic` | 4.91% |
| 7 | `java.util.concurrent.ConcurrentHashMap.computeIfPresent` | `concurrency_sync` | 2.69% |
| 8 | `rideshare.DriverPool.gpsUpdate` | `app_logic` | 1.39% |
| 9 | `rideshare.RideshareBench$WorkerState.run` | `harness_overhead` | 1.19% |
| 10 | `rideshare.PrimitiveMinHeap.popNode` | `app_logic` | 1.18% |

