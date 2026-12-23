package bench;

import com.github.benmanes.caffeine.cache.Cache;
import com.github.benmanes.caffeine.cache.Caffeine;
import org.HdrHistogram.Histogram;

import java.io.IOException;
import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Function;
import java.util.random.RandomGenerator;
import java.util.random.RandomGeneratorFactory;

public final class CacheBench {

    private static final int PHASE_WARMUP = 0;
    private static final int PHASE_MEASURE = 1;
    private static final int PHASE_STOP = 2;

    private static final long MIN_HIST_NS = 1L;
    private static final long MAX_HIST_NS = 60_000_000_000L;
    private static final int HIST_SIG_FIGS = 3;
    private static final double CLK_TCK = 100.0;

    private static final byte[] HEX_BYTES = "0123456789abcdef".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] TENANT_PREFIX = "tenant-".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] SUB_PREFIX = "usr-".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] JTI_PREFIX = "tok-".getBytes(StandardCharsets.US_ASCII);

    private static final byte[][] ROLE_TEMPLATES = {
        "ROLE_READ".getBytes(StandardCharsets.UTF_8),
        "ROLE_WRITE".getBytes(StandardCharsets.UTF_8),
        "ROLE_ADMIN".getBytes(StandardCharsets.UTF_8),
        "ROLE_AUDIT".getBytes(StandardCharsets.UTF_8)
    };

    private static final byte[] KEY_ISS = "iss".getBytes(StandardCharsets.UTF_8);
    private static final byte[] VAL_ISS = "https://auth.example.com".getBytes(StandardCharsets.UTF_8);
    private static final byte[] KEY_SUB = "sub".getBytes(StandardCharsets.UTF_8);
    private static final byte[] KEY_AUD = "aud".getBytes(StandardCharsets.UTF_8);
    private static final byte[] VAL_AUD = "api-gateway-v2".getBytes(StandardCharsets.UTF_8);
    private static final byte[] KEY_JTI = "jti".getBytes(StandardCharsets.UTF_8);
    private static final byte[] KEY_REGION = "region".getBytes(StandardCharsets.UTF_8);
    private static final byte[][] REGION_VALUES = {
        "us-east-1".getBytes(StandardCharsets.UTF_8),
        "us-west-2".getBytes(StandardCharsets.UTF_8),
        "eu-west-1".getBytes(StandardCharsets.UTF_8),
        "ap-south-1".getBytes(StandardCharsets.UTF_8)
    };
    private static final byte[] KEY_SCOPE = "scope".getBytes(StandardCharsets.UTF_8);
    private static final byte[] VAL_SCOPE = "read write profile".getBytes(StandardCharsets.UTF_8);

    private CacheBench() {}

    public record SessionSnapshot(
        long userId,
        String tenantId,
        List<String> roles,
        Map<String, String> attributes,
        byte[] rawPayload
    ) {}

    private static final class Config {
        int threads = Runtime.getRuntime().availableProcessors();
        int warmupSec = 30;
        int durationSec = 60;
        long capacity = 250_000L;
        long keyspace = 2_000_000L;
        double alpha = 0.99;
        long ttlSec = 5L;
        long rateOpsPerSec = 0L;
        long seed = 42L;
        String variant = "Java " + System.getProperty("java.version") + " (Caffeine)";
    }

    private static final class ZipfGenerator {
        private final long n;
        private final double s;
        private final double oneMinusS;
        private final double q;
        private final double t;

        ZipfGenerator(long n, double s) {
            if (n < 1) {
                throw new IllegalArgumentException("keyspace must be >= 1");
            }
            if (!(s >= 0.0)) {
                throw new IllegalArgumentException("alpha must be >= 0");
            }
            this.n = n;
            this.s = s;
            this.oneMinusS = 1.0 - s;
            if (s != 1.0) {
                this.q = 1.0 / this.oneMinusS;
                this.t = (Math.pow((double) n, this.oneMinusS) - s) * this.q;
            } else {
                this.q = 0.0;
                this.t = 1.0 + Math.log((double) n);
            }
        }

        private double invCdf(double p) {
            double pt = p * t;
            if (pt <= 1.0) {
                return pt;
            } else if (s != 1.0) {
                return Math.pow(pt * oneMinusS + s, q);
            } else {
                return Math.exp(pt - 1.0);
            }
        }

        long nextRank(RandomGenerator rng) {
            while (true) {
                double invB = invCdf(rng.nextDouble());
                double x = Math.floor(invB + 1.0);
                double ratio = Math.pow(x, -s);
                if (x > 1.0) {
                    ratio *= Math.pow(invB, s);
                }
                if (rng.nextDouble() < ratio) {
                    long rank = (long) x;
                    if (rank < 1L) {
                        return 1L;
                    }
                    return Math.min(rank, n);
                }
            }
        }
    }

    private static final class WorkerState {
        final int tid;
        final Cache<Long, SessionSnapshot> cache;
        final ZipfGenerator zipf;
        final AtomicInteger phase;
        final CountDownLatch readyLatch;
        final Config cfg;
        final RandomGenerator rng;
        final Function<Long, SessionSnapshot> loader;

        final Histogram allHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram getHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram insertHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        final Histogram invHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);

        long seq;
        boolean missed;
        long getTotal;
        long getMisses;
        long insertTotal;
        long invTotal;
        long blackhole;

        WorkerState(
            int tid,
            Cache<Long, SessionSnapshot> cache,
            ZipfGenerator zipf,
            AtomicInteger phase,
            CountDownLatch readyLatch,
            Config cfg
        ) {
            this.tid = tid;
            this.cache = cache;
            this.zipf = zipf;
            this.phase = phase;
            this.readyLatch = readyLatch;
            this.cfg = cfg;
            long threadSeed = splitmix64(cfg.seed + tid + 1L);
            this.rng = RandomGeneratorFactory.of("Xoshiro256PlusPlus").create(threadSeed);
            this.loader = this::computeOnMiss;
        }

        private SessionSnapshot computeOnMiss(Long key) {
            this.missed = true;
            this.seq++;
            return createSnapshot(key, this.rng, this.seq);
        }

        void run() {
            final long rate = cfg.rateOpsPerSec;
            final double stepNs = rate > 0 ? ((double) cfg.threads * 1_000_000_000.0) / (double) rate : 0.0;
            double expectedStartNs = 0.0;
            int lastPhase = PHASE_WARMUP;

            readyLatch.countDown();
            if (rate > 0) {
                expectedStartNs = (double) System.nanoTime() + ((double) tid / (double) cfg.threads) * stepNs;
            }

            while (true) {
                int currentPhase = phase.get();
                if (currentPhase == PHASE_STOP) {
                    break;
                }
                if (rate > 0 && currentPhase != lastPhase) {
                    lastPhase = currentPhase;
                    expectedStartNs = (double) System.nanoTime() + ((double) tid / (double) cfg.threads) * stepNs;
                }

                long rank = zipf.nextRank(rng);
                long key = splitmix64(rank);
                int op = rng.nextInt(100);

                long startNs;
                if (rate > 0) {
                    expectedStartNs += stepNs;
                    long targetNs = (long) expectedStartNs;
                    while (System.nanoTime() < targetNs) {
                        Thread.onSpinWait();
                    }
                    startNs = targetNs;
                } else {
                    startNs = System.nanoTime();
                }

                if (op < 85) {
                    missed = false;
                    SessionSnapshot snap = cache.get(key, loader);
                    long endNs = System.nanoTime();
                    consumeSnapshot(snap);
                    if (currentPhase == PHASE_MEASURE && phase.get() == PHASE_MEASURE) {
                        long elapsed = clampHist(endNs - startNs);
                        allHist.recordValue(elapsed);
                        getHist.recordValue(elapsed);
                        getTotal++;
                        if (missed) {
                            getMisses++;
                        }
                    }
                } else if (op < 95) {
                    seq++;
                    SessionSnapshot snap = createSnapshot(key, rng, seq);
                    cache.put(key, snap);
                    long endNs = System.nanoTime();
                    blackhole ^= snap.userId();
                    if (currentPhase == PHASE_MEASURE && phase.get() == PHASE_MEASURE) {
                        long elapsed = clampHist(endNs - startNs);
                        allHist.recordValue(elapsed);
                        insertHist.recordValue(elapsed);
                        insertTotal++;
                    }
                } else {
                    cache.invalidate(key);
                    long endNs = System.nanoTime();
                    blackhole ^= key;
                    if (currentPhase == PHASE_MEASURE && phase.get() == PHASE_MEASURE) {
                        long elapsed = clampHist(endNs - startNs);
                        allHist.recordValue(elapsed);
                        invHist.recordValue(elapsed);
                        invTotal++;
                    }
                }
            }
        }

        private void consumeSnapshot(SessionSnapshot snap) {
            long h = snap.userId();
            h ^= snap.tenantId().length();
            h ^= snap.roles().get((int) (h & 3L)).length();
            String sub = snap.attributes().get("sub");
            if (sub != null) {
                h ^= sub.length();
            }
            h ^= (snap.rawPayload()[(int) (h & 511L)] & 0xFFL);
            blackhole ^= h;
        }
    }

    private static long clampHist(long ns) {
        if (ns < MIN_HIST_NS) {
            return MIN_HIST_NS;
        }
        return Math.min(ns, MAX_HIST_NS);
    }

    private static long splitmix64(long x) {
        long z = x + 0x9e3779b97f4a7c15L;
        z = (z ^ (z >>> 30)) * 0xbf58476d1ce4e5b9L;
        z = (z ^ (z >>> 27)) * 0x94d049bb133111ebL;
        return z ^ (z >>> 31);
    }

    private static void writeHex(byte[] dst, int offset, int digits, long val) {
        for (int i = digits - 1; i >= 0; i--) {
            dst[offset + i] = HEX_BYTES[(int) (val & 0xFL)];
            val >>>= 4;
        }
    }

    private static SessionSnapshot createSnapshot(long userId, RandomGenerator rng, long seq) {
        byte[] tenantBuf = new byte[24];
        System.arraycopy(TENANT_PREFIX, 0, tenantBuf, 0, TENANT_PREFIX.length);
        writeHex(tenantBuf, TENANT_PREFIX.length, 17, userId ^ (seq * 0x9e3779b97f4a7c15L));
        String tenantId = new String(tenantBuf, StandardCharsets.UTF_8);

        List<String> roles = new ArrayList<>(4);
        for (int i = 0; i < 4; i++) {
            roles.add(new String(ROLE_TEMPLATES[i], StandardCharsets.UTF_8));
        }

        Map<String, String> attributes = HashMap.newHashMap(6);
        attributes.put(
            new String(KEY_ISS, StandardCharsets.UTF_8),
            new String(VAL_ISS, StandardCharsets.UTF_8)
        );

        byte[] subBuf = new byte[20];
        System.arraycopy(SUB_PREFIX, 0, subBuf, 0, SUB_PREFIX.length);
        writeHex(subBuf, SUB_PREFIX.length, 16, userId);
        attributes.put(
            new String(KEY_SUB, StandardCharsets.UTF_8),
            new String(subBuf, StandardCharsets.UTF_8)
        );

        attributes.put(
            new String(KEY_AUD, StandardCharsets.UTF_8),
            new String(VAL_AUD, StandardCharsets.UTF_8)
        );

        byte[] jtiBuf = new byte[20];
        System.arraycopy(JTI_PREFIX, 0, jtiBuf, 0, JTI_PREFIX.length);
        writeHex(jtiBuf, JTI_PREFIX.length, 16, rng.nextLong());
        attributes.put(
            new String(KEY_JTI, StandardCharsets.UTF_8),
            new String(jtiBuf, StandardCharsets.UTF_8)
        );

        attributes.put(
            new String(KEY_REGION, StandardCharsets.UTF_8),
            new String(REGION_VALUES[(int) (seq & 3L)], StandardCharsets.UTF_8)
        );

        attributes.put(
            new String(KEY_SCOPE, StandardCharsets.UTF_8),
            new String(VAL_SCOPE, StandardCharsets.UTF_8)
        );

        byte[] rawPayload = new byte[512];
        rng.nextBytes(rawPayload);

        return new SessionSnapshot(userId, tenantId, roles, attributes, rawPayload);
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
        if (colon < 0) {
            return 0.0;
        }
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
            if (c > 0) {
                count += c;
            }
            if (t > 0) {
                timeMs += t;
            }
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
                case "--capacity" -> cfg.capacity = Long.parseLong(val);
                case "--keyspace" -> cfg.keyspace = Long.parseLong(val);
                case "--alpha" -> cfg.alpha = Double.parseDouble(val);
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

        Cache<Long, SessionSnapshot> cache = Caffeine.newBuilder()
            .maximumSize(cfg.capacity)
            .expireAfterWrite(Duration.ofSeconds(cfg.ttlSec))
            .build();

        ZipfGenerator zipf = new ZipfGenerator(cfg.keyspace, cfg.alpha);
        AtomicInteger phase = new AtomicInteger(PHASE_WARMUP);
        CountDownLatch readyLatch = new CountDownLatch(cfg.threads);

        WorkerState[] workers = new WorkerState[cfg.threads];
        Thread[] threads = new Thread[cfg.threads];

        for (int i = 0; i < cfg.threads; i++) {
            WorkerState ws = new WorkerState(i, cache, zipf, phase, readyLatch, cfg);
            workers[i] = ws;
            threads[i] = Thread.ofPlatform().name("bench-worker-" + i).start(ws::run);
        }

        readyLatch.await();
        System.err.printf(
            Locale.ROOT,
            "[%s] Started %d threads (warmup=%ds, duration=%ds, capacity=%d, keyspace=%d, alpha=%.2f, ttl=%ds, rate=%d)%n",
            cfg.variant, cfg.threads, cfg.warmupSec, cfg.durationSec, cfg.capacity, cfg.keyspace, cfg.alpha, cfg.ttlSec, cfg.rateOpsPerSec
        );

        if (cfg.warmupSec > 0) {
            Thread.sleep(cfg.warmupSec * 1000L);
        }

        CpuStat startCpu = readProcCpu();
        GcSnapshot startGc = readGcSnapshot();
        long measureStartNs = System.nanoTime();
        phase.set(PHASE_MEASURE);

        System.err.printf(Locale.ROOT, "[%s] Warmup complete. Measuring for %ds...%n", cfg.variant, cfg.durationSec);

        long deadlineNs = measureStartNs + cfg.durationSec * 1_000_000_000L;
        double rssSumMiB = 0.0;
        double peakMeasuredRssMiB = 0.0;
        int rssSamples = 0;

        while (true) {
            long nowNs = System.nanoTime();
            long remainingNs = deadlineNs - nowNs;
            if (remainingNs <= 0) {
                break;
            }
            long sleepMs = Math.min(1000L, Math.max(1L, remainingNs / 1_000_000L));
            Thread.sleep(sleepMs);
            MemoryStatus mem = readProcMemoryMiB();
            if (mem.rssMiB() > 0.0) {
                rssSumMiB += mem.rssMiB();
                peakMeasuredRssMiB = Math.max(peakMeasuredRssMiB, mem.rssMiB());
                rssSamples++;
            }
        }

        phase.set(PHASE_STOP);
        long measureEndNs = System.nanoTime();

        for (Thread t : threads) {
            t.join();
        }

        CpuStat endCpu = readProcCpu();
        GcSnapshot endGc = readGcSnapshot();
        MemoryStatus endMem = readProcMemoryMiB();
        if (rssSamples == 0 && endMem.rssMiB() > 0.0) {
            rssSumMiB = endMem.rssMiB();
            peakMeasuredRssMiB = endMem.rssMiB();
            rssSamples = 1;
        }

        cache.cleanUp();
        long endCacheSize = cache.estimatedSize();

        Histogram allHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram getHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram insertHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);
        Histogram invHist = new Histogram(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS);

        long getOps = 0L;
        long getMisses = 0L;
        long insertOps = 0L;
        long invOps = 0L;
        long totalBlackhole = 0L;

        for (WorkerState w : workers) {
            allHist.add(w.allHist);
            getHist.add(w.getHist);
            insertHist.add(w.insertHist);
            invHist.add(w.invHist);
            getOps += w.getTotal;
            getMisses += w.getMisses;
            insertOps += w.insertTotal;
            invOps += w.invTotal;
            totalBlackhole ^= w.blackhole;
        }

        long totalOps = getOps + insertOps + invOps;
        long getHits = getOps - getMisses;
        double hitRatePct = getOps > 0 ? (getHits * 100.0) / (double) getOps : 0.0;
        double elapsedSec = (measureEndNs - measureStartNs) / 1_000_000_000.0;
        double opsPerSec = elapsedSec > 0.0 ? totalOps / elapsedSec : 0.0;

        double userCpuSec = Math.max(0.0, endCpu.userSec() - startCpu.userSec());
        double sysCpuSec = Math.max(0.0, endCpu.sysSec() - startCpu.sysSec());
        double totalCpuSec = userCpuSec + sysCpuSec;
        double cpuNsPerOp = totalOps > 0 ? (totalCpuSec * 1_000_000_000.0) / (double) totalOps : 0.0;

        double avgRssMiB = rssSamples > 0 ? rssSumMiB / rssSamples : 0.0;
        double vmHwmMiB = Math.max(endMem.hwmMiB(), peakMeasuredRssMiB);

        long gcCollections = Math.max(0L, endGc.count() - startGc.count());
        long gcTimeMs = Math.max(0L, endGc.timeMs() - startGc.timeMs());

        String runtimeVer = System.getProperty("java.vm.version", System.getProperty("java.version"));

        String json = String.format(
            Locale.ROOT,
            "{\n" +
            "  \"variant\": \"%s\",\n" +
            "  \"runtime\": \"java\",\n" +
            "  \"runtime_version\": \"%s\",\n" +
            "  \"config\": {\n" +
            "    \"threads\": %d,\n" +
            "    \"warmup_sec\": %d,\n" +
            "    \"duration_sec\": %d,\n" +
            "    \"capacity\": %d,\n" +
            "    \"keyspace\": %d,\n" +
            "    \"alpha\": %.4f,\n" +
            "    \"ttl_sec\": %d,\n" +
            "    \"target_rate_ops\": %d,\n" +
            "    \"seed\": %d\n" +
            "  },\n" +
            "  \"throughput\": {\n" +
            "    \"elapsed_sec\": %.6f,\n" +
            "    \"total_ops\": %d,\n" +
            "    \"ops_per_sec\": %.2f,\n" +
            "    \"get_ops\": %d,\n" +
            "    \"get_hits\": %d,\n" +
            "    \"get_misses\": %d,\n" +
            "    \"get_hit_rate_pct\": %.2f,\n" +
            "    \"insert_ops\": %d,\n" +
            "    \"invalidate_ops\": %d,\n" +
            "    \"end_cache_size\": %d,\n" +
            "    \"blackhole\": %d\n" +
            "  },\n" +
            "  \"latency_ns\": {\n" +
            "    \"all\": %s,\n" +
            "    \"get\": %s,\n" +
            "    \"insert\": %s,\n" +
            "    \"invalidate\": %s\n" +
            "  },\n" +
            "  \"cpu_measured\": {\n" +
            "    \"user_sec\": %.4f,\n" +
            "    \"sys_sec\": %.4f,\n" +
            "    \"total_sec\": %.4f,\n" +
            "    \"ns_per_op\": %.2f\n" +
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
            "  }\n" +
            "}",
            escapeJson(cfg.variant),
            escapeJson(runtimeVer),
            cfg.threads,
            cfg.warmupSec,
            cfg.durationSec,
            cfg.capacity,
            cfg.keyspace,
            cfg.alpha,
            cfg.ttlSec,
            cfg.rateOpsPerSec,
            cfg.seed,
            elapsedSec,
            totalOps,
            opsPerSec,
            getOps,
            getHits,
            getMisses,
            hitRatePct,
            insertOps,
            invOps,
            endCacheSize,
            totalBlackhole,
            formatHistJson(allHist),
            formatHistJson(getHist),
            formatHistJson(insertHist),
            formatHistJson(invHist),
            userCpuSec,
            sysCpuSec,
            totalCpuSec,
            cpuNsPerOp,
            avgRssMiB,
            peakMeasuredRssMiB,
            vmHwmMiB,
            gcCollections,
            gcTimeMs
        );

        System.out.println(json);
    }
}
