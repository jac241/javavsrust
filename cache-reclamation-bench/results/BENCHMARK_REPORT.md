# Concurrent Cache Benchmark Report: Java 28 EA (Caffeine) vs. Rust (Moka)

## 1. Environment & Workload Configuration

| Parameter | Value |
|---|---|
| CPU | AMD Ryzen 9 9950X3D 16-Core Processor (16 physical cores / 32 logical threads) |
| Memory / Kernel | 91Gi RAM / Linux 7.3.6-300.fc45.x86_64 |
| Java Runtime | openjdk version "28-ea" 2027-03-23 OpenJDK Runtime Environment (build 28-ea+21-1707) OpenJDK 64-Bit Server VM (build 28-ea+21-1707, mixed mode, sharing) |
| Java VM Flags | `-XX:+UseZGC -XX:+ZAdaptiveHeapSizing` (JEP 546 automatic heap sizing; no `-Xms`/`-Xmx`) |
| Rust Toolchain | rustc 1.90.0 (1159e78c4 2025-09-14) (with `tikv-jemallocator 0.6.1`) |
| Concurrency / Duration | 16 worker threads, 30s warmup + 60s measured |
| Cache Capacity & Keyspace | 250,000 max entries, 2,000,000 keys, Zipf alpha=0.99, TTL=5s |
| Pacing / Mix | Closed-loop (max throughput); 85% `get` (compute-on-miss), 10% `insert`, 5% `invalidate` |

## 2. Throughput & Operations

| Metric | Java 28 EA (ZGC Adaptive) | Rust (Moka 0.12 + jemalloc) |
|---|---:|---:|
| Throughput (ops/sec) | 8,245,053.80 | 1,958,288.83 |
| Relative vs Rust | 4.21x | 1.00x |
| Total Measured Ops | 494,705,551 | 117,497,595 |
| `get` Ops | 420,493,340 | 99,861,773 |
| `get` Hit Rate (%) | 75.66% | 72.17% |
| `insert` Ops | 49,471,251 | 11,756,117 |
| `invalidate` Ops | 24,740,960 | 5,879,705 |
| End Cache Size | 249,998 | 247,952 |
| Blackhole Checksum | `1478399152552436343` | `4773380975432352942` |

## 3. Tail Latency (All Operations)

| Percentile | Java 28 EA (ZGC Adaptive) | Rust (Moka 0.12 + jemalloc) |
|---|---:|---:|
| Mean | 1.78 us | 7.94 us |
| p50 | 290 ns | 870 ns |
| p90 | 700 ns | 5.75 us |
| p99 | 1.12 us | 110.46 us |
| p99.9 | 1.88 us | 882.17 us |
| p99.99 | 7.32 us | 2.44 ms |
| Max | 676.33 ms | 9.58 ms |

## 4. Per-Operation Tail Latency Breakdown

| Operation | Metric | Java 28 EA (ZGC Adaptive) | Rust (Moka 0.12 + jemalloc) |
|---|---|---:|---:|
| `get` | p50 | 210 ns | 750 ns |
| `get` | p99 | 1.09 us | 108.54 us |
| `get` | p99.9 | 1.76 us | 848.38 us |
| `get` | Max | 676.33 ms | 9.58 ms |
| `insert` | p50 | 490 ns | 2.24 us |
| `insert` | p99 | 1.29 us | 619.01 us |
| `insert` | p99.9 | 2.56 us | 923.65 us |
| `insert` | Max | 671.09 ms | 6.35 ms |
| `invalidate` | p50 | 240 ns | 1.14 us |
| `invalidate` | p99 | 990 ns | 117.82 us |
| `invalidate` | p99.9 | 2.71 us | 907.77 us |
| `invalidate` | Max | 676.33 ms | 5.79 ms |

## 5. CPU Time & Efficiency

| Metric | Java 28 EA (ZGC Adaptive) | Rust (Moka 0.12 + jemalloc) |
|---|---:|---:|
| Measured User CPU (s) | 344.46 | 380.13 |
| Measured Sys CPU (s) | 6.36 | 2.09 |
| Measured Total CPU (s) | 350.82 | 382.22 |
| CPU Cost / Op (ns) | 709.1 | 3,253.0 |
| Process User CPU (`/usr/bin/time`, s) | 577.62 | 572.36 |
| Process Sys CPU (`/usr/bin/time`, s) | 19.11 | 3.26 |
| Process CPU Utilization (%) | 656% | 637% |
| Voluntary Context Switches | 1,195,466 | 7,881,062 |
| Involuntary Context Switches | 57,187 | 109,328 |

## 6. Memory & Reclamation Footprint

| Metric | Java 28 EA (ZGC Adaptive) | Rust (Moka 0.12 + jemalloc) |
|---|---:|---:|
| Avg Steady-State RSS (MiB) | 13,521.5 | 493.1 |
| Measured Peak RSS (MiB) | 14,719.0 | 495.4 |
| Process VmHWM (MiB) | 14,719.0 | 495.4 |
| OS Max RSS (`/usr/bin/time`, MiB) | 14,711.6 | 494.2 |
| Minor Page Faults | 4,299,532 | 188,012 |
| Major Page Faults | 6 | 0 |
| GC Collections (Measured) | 168 | N/A (ARC) |
| GC Cycles/Pauses Time (Measured, ms) | 40,478 | N/A (ARC) |

