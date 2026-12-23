# Ride-Share Open-Loop Fixed-Rate Latency Benchmark

## 1. Environment, Pacing & Parity Verification

| Parameter | Value |
|---|---|
| CPU | AMD Ryzen 9 9950X3D 16-Core Processor (16 physical cores / 32 logical threads) |
| Memory / Kernel | 91Gi RAM / Linux 7.3.6-300.fc45.x86_64 |
| Java 28 Runtime | openjdk version "28-ea" 2027-03-23 OpenJDK Runtime Environment (build 28-ea+21-1707) OpenJDK 64-Bit Server VM (build 28-ea+21-1707, mixed mode, sharing)  (`--enable-preview`, `UseCompactObjectHeaders=true`) |
| Go Toolchain | go version go1.27.4-X:nodwarf5 linux/amd64 (`xsync/v4` + `atomic.Pointer` + concurrent GC) |
| Rust Toolchain | rustc 1.100.1 (20ddd0171 2026-11-25) (`papaya` + `seize` + `rustc-hash` + `tikv-jemallocator`) |
| Concurrency / Duration | 12 workers + 1 TTL sweeper (4 physical cores left free for concurrent GC vs spin-wait harness), 30s warmup + 60s measured |
| Fleet & Graph | 100,000 active drivers, 320x320 CSR road graph (102,400 nodes), 128x128 spatial grid, TTL=10s |
| Pacing / Mix | Open-loop fixed rate (2,500,000 ops/s) — coordinated-omission-free latency = now - scheduled_time; 60% `gps_update`, 20% `nearby_query`, 15% `match_and_route`, 5% `pool_churn` |
| Profiling Overhead | Disabled (unperturbed latency run; Java GC pauses via `-Xlog:gc`, Go pauses via `runtime.ReadMemStats`) |
| A* Route Self-Check | PASS — identical checksum `4135016` across all 7 variants |

| Parity & Pacing Compliance | Valhalla G1 (-Xmx8g) | Valhalla G1 (-Xmx16g) | Valhalla ZGC (-Xmx8g) | Valhalla ZGC (-Xmx16g) | Valhalla ZGC (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Achieved Rate (ops/sec) | 2,499,995.79 | 2,499,995.31 | 2,499,995.63 | 2,499,995.35 | 2,499,993.99 | 2,499,998.93 | 2,499,999.43 |
| % of Target Rate | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% |
| Total Measured Ops | 150,012,563 | 150,012,310 | 150,012,138 | 150,010,033 | 150,020,794 | 150,000,277 | 150,000,911 |
| Avg A* Nodes Expanded / Route | 8.74 | 8.68 | 8.82 | 8.64 | 8.81 | 8.83 | 8.81 |
| Match Success Rate (%) | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% | 100.00% |
| Match CAS Retries | 1,562 | 1,459 | 1,569 | 1,833 | 1,496 | 1,526 | 1,148 |
| Spatial Cell Crossings | 41,450,421 | 41,457,184 | 41,451,058 | 41,455,895 | 41,464,786 | 41,446,421 | 41,456,530 |
| End Active Drivers | 100,000 | 100,000 | 100,000 | 100,001 | 100,000 | 100,001 | 100,001 |

## 2. Coordinated-Omission-Free Tail Latency (All Operations)

| Percentile | Valhalla G1 (-Xmx8g) | Valhalla G1 (-Xmx16g) | Valhalla ZGC (-Xmx8g) | Valhalla ZGC (-Xmx16g) | Valhalla ZGC (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Mean | 80.40 us | 56.44 us | 24.20 us | 80.36 us | 16.49 us | 20.75 us | 7.47 us |
| p50 | 3.60 us | 3.95 us | 4.23 us | 5.86 us | 3.02 us | 4.30 us | 2.12 us |
| p90 | 26.72 us | 29.04 us | 32.19 us | 55.74 us | 22.70 us | 32.37 us | 14.79 us |
| p99 | 3.51 ms | 1.73 ms | 135.68 us | 1.55 ms | 110.27 us | 373.25 us | 64.77 us |
| p99.9 | 5.35 ms | 5.97 ms | 3.43 ms | 11.76 ms | 1.92 ms | 1.16 ms | 279.30 us |
| p99.99 | 6.06 ms | 9.02 ms | 11.02 ms | 20.96 ms | 3.26 ms | 2.02 ms | 4.83 ms |
| Max | 7.09 ms | 11.50 ms | 18.06 ms | 25.79 ms | 5.08 ms | 3.10 ms | 9.67 ms |

## 3. Per-Operation Tail Latency Breakdown

| Operation | Metric | Valhalla G1 (-Xmx8g) | Valhalla G1 (-Xmx16g) | Valhalla ZGC (-Xmx8g) | Valhalla ZGC (-Xmx16g) | Valhalla ZGC (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `gps_update` | p50 | 683 ns | 756 ns | 801 ns | 1.73 us | 625 ns | 954 ns | 664 ns |
| `gps_update` | p99 | 3.51 ms | 1.72 ms | 131.84 us | 1.55 ms | 106.30 us | 369.66 us | 62.37 us |
| `gps_update` | p99.9 | 5.35 ms | 5.96 ms | 3.42 ms | 11.76 ms | 1.92 ms | 1.15 ms | 276.22 us |
| `gps_update` | Max | 7.09 ms | 11.50 ms | 18.06 ms | 25.79 ms | 5.08 ms | 3.09 ms | 9.67 ms |
| `nearby_query` | p50 | 6.73 us | 7.24 us | 7.66 us | 10.01 us | 5.98 us | 7.86 us | 4.17 us |
| `nearby_query` | p99 | 3.53 ms | 1.74 ms | 139.13 us | 1.56 ms | 113.47 us | 378.62 us | 66.69 us |
| `nearby_query` | p99.9 | 5.35 ms | 5.98 ms | 3.45 ms | 11.73 ms | 1.93 ms | 1.16 ms | 284.67 us |
| `nearby_query` | Max | 7.09 ms | 11.50 ms | 18.06 ms | 25.79 ms | 5.07 ms | 3.09 ms | 9.65 ms |
| `match_and_route` | p50 | 7.46 us | 7.93 us | 8.64 us | 11.34 us | 6.98 us | 8.25 us | 5.24 us |
| `match_and_route` | p99 | 3.52 ms | 1.75 ms | 145.28 us | 1.56 ms | 120.13 us | 380.93 us | 71.10 us |
| `match_and_route` | p99.9 | 5.36 ms | 5.98 ms | 3.43 ms | 11.76 ms | 1.93 ms | 1.17 ms | 285.95 us |
| `match_and_route` | Max | 7.09 ms | 11.50 ms | 18.06 ms | 25.79 ms | 5.08 ms | 3.10 ms | 9.67 ms |
| `pool_churn` | p50 | 760 ns | 819 ns | 877 ns | 1.75 us | 704 ns | 1.16 us | 824 ns |
| `pool_churn` | p99 | 3.51 ms | 1.69 ms | 131.33 us | 1.55 ms | 105.73 us | 369.92 us | 62.17 us |
| `pool_churn` | p99.9 | 5.35 ms | 5.96 ms | 3.49 ms | 11.78 ms | 1.91 ms | 1.15 ms | 271.10 us |
| `pool_churn` | Max | 7.05 ms | 11.45 ms | 18.04 ms | 25.76 ms | 5.06 ms | 3.10 ms | 9.66 ms |

## 4. Memory Footprint

| Metric | Valhalla G1 (-Xmx8g) | Valhalla G1 (-Xmx16g) | Valhalla ZGC (-Xmx8g) | Valhalla ZGC (-Xmx16g) | Valhalla ZGC (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Avg Steady-State RSS (MiB) | 1,480.3 | 2,767.8 | 7,763.1 | 14,788.8 | 4,870.8 | 139.7 | 95.1 |
| Measured Peak RSS (MiB) | 1,561.2 | 3,012.4 | 7,849.2 | 15,812.6 | 5,458.2 | 146.3 | 101.5 |
| Process VmHWM (MiB) | 1,649.1 | 3,043.9 | 7,961.6 | 15,978.5 | 5,628.1 | 146.3 | 104.5 |
| OS Max RSS (`/usr/bin/time`, MiB) | 1,649.1 | 3,043.9 | 7,961.6 | 15,978.5 | 5,628.1 | 144.4 | 104.5 |
| Minor Page Faults | 442,765 | 827,761 | 2,591,549 | 4,469,983 | 1,942,572 | 71,979 | 66,549 |
| Major Page Faults | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

## 5. GC Pauses, Stalls & Reclamation Telemetry

*Note:* Workers spin-wait between scheduled operation timestamps in open-loop mode, so measured user CPU includes idle spin-wait cycles.

| Metric | Valhalla G1 (-Xmx8g) | Valhalla G1 (-Xmx16g) | Valhalla ZGC (-Xmx8g) | Valhalla ZGC (-Xmx16g) | Valhalla ZGC (Adaptive) | Go 1.27 (xsync + GC) | Rust (seize + jemalloc) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Measured User CPU (s, incl. spin-pace) | 720.88 | 718.10 | 720.82 | 716.94 | 727.06 | 727.36 | 666.15 |
| Measured Sys CPU (s) | 0.21 | 0.17 | 0.75 | 2.51 | 1.32 | 0.98 | 37.71 |
| Voluntary Context Switches | 73,091 | 58,731 | 71,313 | 132,898 | 121,089 | 230,404 | 3,777 |
| Involuntary Context Switches | 33,869 | 35,456 | 31,049 | 51,424 | 18,058 | 106,693 | 22,403 |
| GC Collections (Measured) | 119 | 57 | 70 | 36 | 146 | 552 | N/A (seize Epoch) |
| GC Cycles/Pauses Time (Measured, ms) | 612 | 332 | 5,439 | 3,132 | 11,535 | 91 | N/A (seize Epoch) |
| GC Background Threads CPU (s) | 12.31s | 6.73s | 5.45s | 4.23s | 11.84s | N/A | N/A |
| GC STW Pauses (Count / Total / Max) | 119 / 613.86 ms / 6.231 ms | 57 / 332.95 ms / 7.538 ms | 54 / 0.53 ms / 0.017 ms | 28 / 0.30 ms / 0.017 ms | 111 / 13.10 ms / 0.211 ms | 552 / 91.31 ms / 1.742 ms | N/A (seize Epoch) |
| ZGC Allocation Stalls | N/A | N/A | 0 (0.00 ms) | 0 (0.00 ms) | 0 (0.00 ms) | N/A | N/A |

