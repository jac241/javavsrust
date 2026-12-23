package rideshare;

import org.HdrHistogram.Histogram;
import rideshare.model.GeoPoint;
import rideshare.model.ModelInfo;

import java.io.IOException;
import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.random.RandomGenerator;
import java.util.random.RandomGeneratorFactory;
import java.util.stream.Stream;

public final class RideshareBench {
    private static final int PHASE_WARMUP = 0;
    private static final int PHASE_WARMUP_2 = 1;
    private static final int PHASE_WARMUP_DONE = 2;
    private static final int PHASE_MEASURE = 3;
    private static final int PHASE_STOP = 4;

    private static final long MIN_HIST_NS = 1L;
    private static final long MAX_HIST_NS = 60_000_000_000L;
    private static final int HIST_SIG_FIGS = 3;
    private static final double CLK_TCK = 100.0;

    private RideshareBench() {}

    private static final class Config {
        int threads = Runtime.getRuntime().availableProcessors();
        int warmupSec = 30;
        int durationSec = 60;
        int drivers = 100_000;
        long ttlSec = 10L;
        long rateOpsPerSec = 0L;
        long seed = 42L;
        String variant = ModelInfo.isValhallaEnabled()
            ? "Java " + System.getProperty("java.version") + " (Valhalla)"
            : "Java " + System.getProperty("java.version") + " (Identity)";
    }

    private static final class WorkerState {
        final int tid;
        final DriverPool pool;
        final AtomicInteger phase;
        final CountDownLatch readyLatch;
        final CountDownLatch warmupDoneLatch;
        final CountDownLatch measureGoLatch;
        final Config cfg;
        final RandomGenerator rng;
        final DriverPool.WorkerCounters counters = new DriverPool.WorkerCounters();

        final Histogram allHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram gpsHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram nearbyHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram matchHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram churnHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);

        WorkerState(
            int tid,
            DriverPool pool,
            AtomicInteger phase,
            CountDownLatch readyLatch,
            CountDownLatch warmupDoneLatch,
            CountDownLatch measureGoLatch,
            Config cfg
        ) {
            this.tid = tid;
            this.pool = pool;
            this.phase = phase;
            this.readyLatch = readyLatch;
            this.warmupDoneLatch = warmupDoneLatch;
            this.measureGoLatch = measureGoLatch;
            this.cfg = cfg;
            long threadSeed = RoadGraph.splitmix64(cfg.seed + tid + 1L);
            this.rng = RandomGeneratorFactory.of("Xoshiro256PlusPlus").create(threadSeed);
        }

        private void resetMetrics() {
            allHist.reset();
            gpsHist.reset();
            nearbyHist.reset();
            matchHist.reset();
            churnHist.reset();
            counters.resetCounters();
        }

        private void runPhase(int expectedPhase) {
            final long rate = cfg.rateOpsPerSec;
            final double stepNs = rate > 0 ? ((double) cfg.threads * 1_000_000_000.0) / (double) rate : 0.0;
            double expectedStartNs = 0.0;
            if (rate > 0) {
                expectedStartNs = (double) System.nanoTime() + ((double) tid / (double) cfg.threads) * stepNs;
            }

            while (phase.get() == expectedPhase) {
                int op = rng.nextInt(100);
                GeoPoint riderLoc = null;
                byte tier = 0;
                if (op >= 60 && op < 95) {
                    riderLoc = DriverPool.sampleLocation(rng, 70);
                    tier = DriverPool.sampleTier(rng);
                }

                long startNs;
                if (rate > 0) {
                    expectedStartNs += stepNs;
                    long targetNs = (long) expectedStartNs;
                    while (System.nanoTime() < targetNs) {
                        if (phase.get() != expectedPhase) {
                            return;
                        }
                        Thread.onSpinWait();
                    }
                    startNs = targetNs;
                } else {
                    startNs = System.nanoTime();
                }

                if (op < 60) {
                    pool.gpsUpdate(rng, counters, true);
                    long endNs = System.nanoTime();
                    long elapsed = clampHist(endNs - startNs);
                    allHist.recordValue(elapsed);
                    gpsHist.recordValue(elapsed);
                    counters.gpsTotal++;
                } else if (op < 80) {
                    pool.nearbyQuery(riderLoc, tier, counters);
                    long endNs = System.nanoTime();
                    long elapsed = clampHist(endNs - startNs);
                    allHist.recordValue(elapsed);
                    nearbyHist.recordValue(elapsed);
                    counters.nearbyTotal++;
                } else if (op < 95) {
                    pool.matchAndRoute(riderLoc, tier, counters, true);
                    long endNs = System.nanoTime();
                    long elapsed = clampHist(endNs - startNs);
                    allHist.recordValue(elapsed);
                    matchHist.recordValue(elapsed);
                    counters.matchTotal++;
                } else {
                    pool.poolChurn(rng, counters);
                    long endNs = System.nanoTime();
                    long elapsed = clampHist(endNs - startNs);
                    allHist.recordValue(elapsed);
                    churnHist.recordValue(elapsed);
                    counters.churnTotal++;
                }
            }
        }

        void run() {
            readyLatch.countDown();
            if (cfg.warmupSec >= 3) {
                runPhase(PHASE_WARMUP);
                runPhase(PHASE_WARMUP_2);
                resetMetrics();
            } else if (cfg.warmupSec > 0) {
                runPhase(PHASE_WARMUP);
                resetMetrics();
            }
            warmupDoneLatch.countDown();
            try {
                measureGoLatch.await();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            }
            runPhase(PHASE_MEASURE);
        }
    }

    private static long clampHist(long ns) {
        if (ns < MIN_HIST_NS) return MIN_HIST_NS;
        return Math.min(ns, MAX_HIST_NS);
    }

    private record CpuStat(double userSec, double sysSec) {}

    private static CpuStat readProcCpu() {
        try {
            String stat = Files.readString(Path.of("/proc/self/stat"));
            int closeParen = stat.lastIndexOf(')');
            if (closeParen < 0 || closeParen + 2 >= stat.length()) {
                return new CpuStat(0.0, 0.0);
            }
            String[] fields = stat.substring(closeParen + 2).trim().split("\\s+");
            if (fields.length <= 12) {
                return new CpuStat(0.0, 0.0);
            }
            long utime = Long.parseLong(fields[11]);
            long stime = Long.parseLong(fields[12]);
            return new CpuStat(utime / CLK_TCK, stime / CLK_TCK);
        } catch (IOException | NumberFormatException e) {
            return new CpuStat(0.0, 0.0);
        }
    }

    private record ThreadCpuSample(String comm, long ticks) {}

    private record ThreadGroupCpu(double gcSec, double jitVmSec, double workerSec, double otherSec) {}

    private static Map<Integer, ThreadCpuSample> snapshotTaskCpu() {
        Map<Integer, ThreadCpuSample> out = new HashMap<>();
        try (Stream<Path> entries = Files.list(Path.of("/proc/self/task"))) {
            for (Path dir : (Iterable<Path>) entries::iterator) {
                Path namePath = dir.getFileName();
                if (namePath == null) continue;
                int tid;
                try {
                    tid = Integer.parseInt(namePath.toString());
                } catch (NumberFormatException e) {
                    continue;
                }
                try {
                    String stat = Files.readString(dir.resolve("stat"));
                    int openParen = stat.indexOf('(');
                    int closeParen = stat.lastIndexOf(')');
                    if (openParen < 0 || closeParen <= openParen || closeParen + 2 >= stat.length()) {
                        continue;
                    }
                    String comm = stat.substring(openParen + 1, closeParen);
                    String[] fields = stat.substring(closeParen + 2).trim().split("\\s+");
                    if (fields.length <= 12) continue;
                    long ticks = Long.parseLong(fields[11]) + Long.parseLong(fields[12]);
                    out.put(tid, new ThreadCpuSample(comm, ticks));
                } catch (IOException | NumberFormatException ignored) {
                }
            }
        } catch (IOException ignored) {
        }
        return out;
    }

    private static ThreadGroupCpu diffTaskCpu(
        Map<Integer, ThreadCpuSample> start,
        Map<Integer, ThreadCpuSample> end
    ) {
        long gcTicks = 0L;
        long jitVmTicks = 0L;
        long workerTicks = 0L;
        long otherTicks = 0L;

        for (Map.Entry<Integer, ThreadCpuSample> e : end.entrySet()) {
            ThreadCpuSample cur = e.getValue();
            ThreadCpuSample prev = start.get(e.getKey());
            long prevTicks = (prev != null && prev.comm().equals(cur.comm())) ? prev.ticks() : 0L;
            long delta = Math.max(0L, cur.ticks() - prevTicks);
            String c = cur.comm();
            if (c.startsWith("Z") || c.startsWith("XWorker") || c.startsWith("G1 ")
                || c.startsWith("GC ") || c.startsWith("Shenandoah")) {
                gcTicks += delta;
            } else if (c.startsWith("ridesha") || c.equals("ttl-sweeper")) {
                workerTicks += delta;
            } else if (c.startsWith("C1 Comp") || c.startsWith("C2 Comp")
                || c.startsWith("JVMCI") || c.startsWith("LibJVMC") || c.startsWith("Graal")
                || c.startsWith("VM ") || c.startsWith("JFR") || c.startsWith("Sweeper")
                || c.startsWith("Monitor") || c.startsWith("Service") || c.startsWith("Notific")
                || c.startsWith("Referen") || c.startsWith("Finaliz") || c.startsWith("Signal")
                || c.startsWith("Common-") || c.startsWith("Attach")) {
                jitVmTicks += delta;
            } else {
                otherTicks += delta;
            }
        }
        return new ThreadGroupCpu(
            gcTicks / CLK_TCK,
            jitVmTicks / CLK_TCK,
            workerTicks / CLK_TCK,
            otherTicks / CLK_TCK
        );
    }

    private record MemoryStatus(double rssMiB, double hwmMiB) {}

    private static MemoryStatus readProcMemoryMiB() {
        double rssMiB = 0.0;
        double hwmMiB = 0.0;
        try {
            for (String line : Files.readAllLines(Path.of("/proc/self/status"))) {
                if (line.startsWith("VmRSS:")) {
                    rssMiB = parseKbLineMiB(line);
                } else if (line.startsWith("VmHWM:")) {
                    hwmMiB = parseKbLineMiB(line);
                }
            }
        } catch (IOException ignored) {
        }
        return new MemoryStatus(rssMiB, hwmMiB);
    }

    private static double parseKbLineMiB(String line) {
        int colon = line.indexOf(':');
        if (colon < 0) return 0.0;
        String rest = line.substring(colon + 1).trim();
        int space = rest.indexOf(' ');
        String numStr = space > 0 ? rest.substring(0, space) : rest;
        try {
            return Long.parseLong(numStr) / 1024.0;
        } catch (NumberFormatException e) {
            return 0.0;
        }
    }

    private record GcSnapshot(long count, long timeMs) {}

    private static GcSnapshot readGcSnapshot() {
        long count = 0L;
        long timeMs = 0L;
        for (GarbageCollectorMXBean bean : ManagementFactory.getGarbageCollectorMXBeans()) {
            long c = bean.getCollectionCount();
            long t = bean.getCollectionTime();
            if (c > 0) count += c;
            if (t > 0) timeMs += t;
        }
        return new GcSnapshot(count, timeMs);
    }

    private static Config parseArgs(String[] args) {
        Config cfg = new Config();
        for (int i = 0; i < args.length; i++) {
            String flag = args[i];
            if (i + 1 >= args.length) {
                throw new IllegalArgumentException("Missing value for argument: " + flag);
            }
            String val = args[++i];
            switch (flag) {
                case "--threads" -> cfg.threads = Integer.parseInt(val);
                case "--warmup" -> cfg.warmupSec = Integer.parseInt(val);
                case "--duration" -> cfg.durationSec = Integer.parseInt(val);
                case "--drivers" -> cfg.drivers = Integer.parseInt(val);
                case "--ttl" -> cfg.ttlSec = Long.parseLong(val);
                case "--rate" -> cfg.rateOpsPerSec = Long.parseLong(val);
                case "--seed" -> cfg.seed = Long.parseLong(val);
                case "--variant" -> cfg.variant = val;
                default -> throw new IllegalArgumentException("Unknown argument: " + flag);
            }
        }
        return cfg;
    }

    private static String escapeJson(String s) {
        StringBuilder sb = new StringBuilder(s.length() + 8);
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"' -> sb.append("\\\"");
                case '\\' -> sb.append("\\\\");
                case '\n' -> sb.append("\\n");
                case '\r' -> sb.append("\\r");
                case '\t' -> sb.append("\\t");
                default -> sb.append(c);
            }
        }
        return sb.toString();
    }

    private static String formatHistJson(Histogram h) {
        long count = h.getTotalCount();
        if (count == 0L) {
            return "{\"count\":0,\"mean\":0.0,\"p50\":0,\"p90\":0,\"p99\":0,\"p999\":0,\"p9999\":0,\"max\":0}";
        }
        return String.format(
            Locale.ROOT,
            "{\"count\":%d,\"mean\":%.2f,\"p50\":%d,\"p90\":%d,\"p99\":%d,\"p999\":%d,\"p9999\":%d,\"max\":%d}",
            count,
            h.getMean(),
            h.getValueAtPercentile(50.0),
            h.getValueAtPercentile(90.0),
            h.getValueAtPercentile(99.0),
            h.getValueAtPercentile(99.9),
            h.getValueAtPercentile(99.99),
            h.getMaxValue()
        );
    }

    public static void main(String[] args) throws Exception {
        Config cfg = parseArgs(args);
        boolean valhallaEnabled = ModelInfo.isValhallaEnabled();

        RoadGraph graph = RoadGraph.build(cfg.seed);
        long selfCheckChecksum = graph.selfCheck(cfg.seed);

        DriverPool pool = new DriverPool(graph, cfg.drivers, cfg.ttlSec);
        RandomGenerator initRng = RandomGeneratorFactory.of("Xoshiro256PlusPlus").create(RoadGraph.splitmix64(cfg.seed));
        pool.initFleet(initRng);

        System.err.printf(
            Locale.ROOT,
            "[%s] Graph ready (nodes=%d, edges=%d, selfCheck=%d, valhalla=%s, fleet=%d)%n",
            cfg.variant, RoadGraph.NUM_NODES, graph.target.length, selfCheckChecksum, valhallaEnabled, cfg.drivers
        );

        AtomicInteger phase = new AtomicInteger(cfg.warmupSec > 0 ? PHASE_WARMUP : PHASE_WARMUP_DONE);
        CountDownLatch readyLatch = new CountDownLatch(cfg.threads);
        CountDownLatch warmupDoneLatch = new CountDownLatch(cfg.threads);
        CountDownLatch measureGoLatch = new CountDownLatch(1);

        Thread sweeper = Thread.ofPlatform().daemon(true).name("ttl-sweeper").start(() -> {
            int cursor = 0;
            while (phase.get() != PHASE_STOP) {
                try {
                    Thread.sleep(250L);
                } catch (InterruptedException e) {
                    break;
                }
                if (phase.get() == PHASE_STOP) break;
                pool.sweepCells(cursor, 256);
                cursor = (cursor + 256) & (SpatialGrid.NUM_CELLS - 1);
            }
        });

        WorkerState[] workers = new WorkerState[cfg.threads];
        Thread[] threads = new Thread[cfg.threads];
        for (int i = 0; i < cfg.threads; i++) {
            WorkerState ws = new WorkerState(i, pool, phase, readyLatch, warmupDoneLatch, measureGoLatch, cfg);
            workers[i] = ws;
            threads[i] = Thread.ofPlatform().name("rideshare-worker-" + i).start(ws::run);
        }

        readyLatch.await();
        System.err.printf(
            Locale.ROOT,
            "[%s] Started %d workers (warmup=%ds, duration=%ds, drivers=%d, ttl=%ds, rate=%d)%n",
            cfg.variant, cfg.threads, cfg.warmupSec, cfg.durationSec, cfg.drivers, cfg.ttlSec, cfg.rateOpsPerSec
        );

        if (cfg.warmupSec >= 3) {
            Thread.sleep((cfg.warmupSec - 2) * 1000L);
            phase.set(PHASE_WARMUP_2);
            Thread.sleep(2000L);
            phase.set(PHASE_WARMUP_DONE);
        } else if (cfg.warmupSec > 0) {
            Thread.sleep(cfg.warmupSec * 1000L);
            phase.set(PHASE_WARMUP_DONE);
        }
        warmupDoneLatch.await();

        CpuStat startCpu = readProcCpu();
        Map<Integer, ThreadCpuSample> startTasks = snapshotTaskCpu();
        GcSnapshot startGc = readGcSnapshot();
        Instant measureStartWall = Instant.now();
        long measureStartNs = System.nanoTime();
        phase.set(PHASE_MEASURE);
        measureGoLatch.countDown();

        System.err.printf(Locale.ROOT, "[%s] Warmup complete. Measuring for %ds...%n", cfg.variant, cfg.durationSec);

        long deadlineNs = measureStartNs + cfg.durationSec * 1_000_000_000L;
        double rssSumMiB = 0.0;
        double peakMeasuredRssMiB = 0.0;
        int rssSamples = 0;

        while (true) {
            long nowNs = System.nanoTime();
            long remainingNs = deadlineNs - nowNs;
            if (remainingNs <= 0) break;
            long sleepMs = Math.min(1000L, Math.max(1L, remainingNs / 1_000_000L));
            Thread.sleep(sleepMs);
            MemoryStatus mem = readProcMemoryMiB();
            if (mem.rssMiB() > 0.0) {
                rssSumMiB += mem.rssMiB();
                peakMeasuredRssMiB = Math.max(peakMeasuredRssMiB, mem.rssMiB());
                rssSamples++;
            }
        }

        Map<Integer, ThreadCpuSample> endTasks = snapshotTaskCpu();
        phase.set(PHASE_STOP);
        long measureEndNs = System.nanoTime();
        Instant measureEndWall = Instant.now();

        for (Thread t : threads) {
            t.join();
        }
        sweeper.join(1000L);

        CpuStat endCpu = readProcCpu();
        ThreadGroupCpu taskGroups = diffTaskCpu(startTasks, endTasks);
        GcSnapshot endGc = readGcSnapshot();
        MemoryStatus endMem = readProcMemoryMiB();
        if (rssSamples == 0 && endMem.rssMiB() > 0.0) {
            rssSumMiB = endMem.rssMiB();
            peakMeasuredRssMiB = endMem.rssMiB();
            rssSamples = 1;
        }

        Histogram allHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram gpsHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram nearbyHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram matchHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram churnHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);

        long gpsOps = 0L;
        long cellCrossings = 0L;
        long nearbyOps = 0L;
        long matchOps = 0L;
        long matchSuccess = 0L;
        long matchCasRetries = 0L;
        long astarNodes = 0L;
        long astarRoutes = 0L;
        long churnOps = 0L;
        long totalBlackhole = 0L;

        for (WorkerState w : workers) {
            allHist.add(w.allHist);
            gpsHist.add(w.gpsHist);
            nearbyHist.add(w.nearbyHist);
            matchHist.add(w.matchHist);
            churnHist.add(w.churnHist);

            gpsOps += w.counters.gpsTotal;
            cellCrossings += w.counters.cellCrossings;
            nearbyOps += w.counters.nearbyTotal;
            matchOps += w.counters.matchTotal;
            matchSuccess += w.counters.matchSuccess;
            matchCasRetries += w.counters.matchCasRetries;
            astarNodes += w.counters.astarNodesExpanded;
            astarRoutes += w.counters.astarRoutes;
            churnOps += w.counters.churnTotal;
            totalBlackhole ^= w.counters.blackhole;
        }

        long totalOps = gpsOps + nearbyOps + matchOps + churnOps;
        double elapsedSec = (measureEndNs - measureStartNs) / 1_000_000_000.0;
        double opsPerSec = elapsedSec > 0.0 ? totalOps / elapsedSec : 0.0;
        double matchSuccessRatePct = matchOps > 0 ? (matchSuccess * 100.0) / (double) matchOps : 0.0;
        double avgAstarNodes = astarRoutes > 0 ? (double) astarNodes / (double) astarRoutes : 0.0;
        long endActiveDrivers = pool.drivers.size();

        double userCpuSec = Math.max(0.0, endCpu.userSec() - startCpu.userSec());
        double sysCpuSec = Math.max(0.0, endCpu.sysSec() - startCpu.sysSec());
        double totalCpuSec = userCpuSec + sysCpuSec;
        double cpuNsPerOp = totalOps > 0 ? (totalCpuSec * 1_000_000_000.0) / (double) totalOps : 0.0;

        double avgRssMiB = rssSamples > 0 ? rssSumMiB / rssSamples : 0.0;
        double vmHwmMiB = Math.max(endMem.hwmMiB(), peakMeasuredRssMiB);

        long gcCollections = Math.max(0L, endGc.count() - startGc.count());
        long gcTimeMs = Math.max(0L, endGc.timeMs() - startGc.timeMs());
        String runtimeVer = System.getProperty("java.vm.version", System.getProperty("java.version"));

        long windowStartEpochNs = measureStartWall.getEpochSecond() * 1_000_000_000L + measureStartWall.getNano();
        long windowEndEpochNs = measureEndWall.getEpochSecond() * 1_000_000_000L + measureEndWall.getNano();

        String json = String.format(
            Locale.ROOT,
            "{\n" +
            "  \"variant\": \"%s\",\n" +
            "  \"runtime\": \"java\",\n" +
            "  \"runtime_version\": \"%s\",\n" +
            "  \"valhalla_enabled\": %s,\n" +
            "  \"config\": {\n" +
            "    \"threads\": %d,\n" +
            "    \"warmup_sec\": %d,\n" +
            "    \"duration_sec\": %d,\n" +
            "    \"drivers\": %d,\n" +
            "    \"ttl_sec\": %d,\n" +
            "    \"target_rate_ops\": %d,\n" +
            "    \"seed\": %d\n" +
            "  },\n" +
            "  \"parity\": {\n" +
            "    \"route_self_check_checksum\": %d,\n" +
            "    \"avg_astar_nodes_expanded\": %.2f,\n" +
            "    \"match_success_rate_pct\": %.2f,\n" +
            "    \"match_cas_retries\": %d,\n" +
            "    \"cell_crossings\": %d,\n" +
            "    \"end_active_drivers\": %d\n" +
            "  },\n" +
            "  \"throughput\": {\n" +
            "    \"elapsed_sec\": %.6f,\n" +
            "    \"total_ops\": %d,\n" +
            "    \"ops_per_sec\": %.2f,\n" +
            "    \"gps_ops\": %d,\n" +
            "    \"nearby_ops\": %d,\n" +
            "    \"match_ops\": %d,\n" +
            "    \"churn_ops\": %d,\n" +
            "    \"blackhole\": %d\n" +
            "  },\n" +
            "  \"latency_ns\": {\n" +
            "    \"all\": %s,\n" +
            "    \"gps_update\": %s,\n" +
            "    \"nearby_query\": %s,\n" +
            "    \"match_and_route\": %s,\n" +
            "    \"pool_churn\": %s\n" +
            "  },\n" +
            "  \"cpu_measured\": {\n" +
            "    \"user_sec\": %.4f,\n" +
            "    \"sys_sec\": %.4f,\n" +
            "    \"total_sec\": %.4f,\n" +
            "    \"ns_per_op\": %.2f\n" +
            "  },\n" +
            "  \"cpu_by_thread_group\": {\n" +
            "    \"gc_threads_sec\": %.4f,\n" +
            "    \"jit_vm_threads_sec\": %.4f,\n" +
            "    \"worker_threads_sec\": %.4f,\n" +
            "    \"other_threads_sec\": %.4f\n" +
            "  },\n" +
            "  \"memory_mib\": {\n" +
            "    \"avg_rss\": %.2f,\n" +
            "    \"peak_measured_rss\": %.2f,\n" +
            "    \"vm_hwm\": %.2f\n" +
            "  },\n" +
            "  \"gc\": {\n" +
            "    \"available\": true,\n" +
            "    \"collections\": %d,\n" +
            "    \"time_ms\": %d\n" +
            "  },\n" +
            "  \"measure_window_epoch_ns\": {\n" +
            "    \"start\": %d,\n" +
            "    \"end\": %d\n" +
            "  }\n" +
            "}",
            escapeJson(cfg.variant),
            escapeJson(runtimeVer),
            valhallaEnabled ? "true" : "false",
            cfg.threads,
            cfg.warmupSec,
            cfg.durationSec,
            cfg.drivers,
            cfg.ttlSec,
            cfg.rateOpsPerSec,
            cfg.seed,
            selfCheckChecksum,
            avgAstarNodes,
            matchSuccessRatePct,
            matchCasRetries,
            cellCrossings,
            endActiveDrivers,
            elapsedSec,
            totalOps,
            opsPerSec,
            gpsOps,
            nearbyOps,
            matchOps,
            churnOps,
            totalBlackhole,
            formatHistJson(allHist),
            formatHistJson(gpsHist),
            formatHistJson(nearbyHist),
            formatHistJson(matchHist),
            formatHistJson(churnHist),
            userCpuSec,
            sysCpuSec,
            totalCpuSec,
            cpuNsPerOp,
            taskGroups.gcSec(),
            taskGroups.jitVmSec(),
            taskGroups.workerSec(),
            taskGroups.otherSec(),
            avgRssMiB,
            peakMeasuredRssMiB,
            vmHwmMiB,
            gcCollections,
            gcTimeMs,
            windowStartEpochNs,
            windowEndEpochNs
        );

        System.out.println(json);
    }
}
