package rideshare;

import jdk.jfr.consumer.RecordedClass;
import jdk.jfr.consumer.RecordedEvent;
import jdk.jfr.consumer.RecordedFrame;
import jdk.jfr.consumer.RecordedMethod;
import jdk.jfr.consumer.RecordedStackTrace;
import jdk.jfr.consumer.RecordedThread;
import jdk.jfr.consumer.RecordingFile;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class JfrAnalyzer {

    private static final String B_GC_RECLAIM = "memory_gc_reclaim";
    private static final String B_ALLOC_COPY = "memory_alloc_copy";
    private static final String B_CONCURRENCY = "concurrency_sync";
    private static final String B_APP_LOGIC = "app_logic";
    private static final String B_HARNESS = "harness_overhead";
    private static final String B_RUNTIME_OTHER = "runtime_kernel_other";

    private static final class HotspotAgg {
        final String symbol;
        final String bucket;
        long samples;

        HotspotAgg(String symbol, String bucket) {
            this.symbol = symbol;
            this.bucket = bucket;
        }
    }

    private JfrAnalyzer() {}

    public static void main(String[] args) throws Exception {
        if (args.length < 3) {
            System.err.println("Usage: JfrAnalyzer <jfrPath> <benchJsonPath> <outProfileJsonPath>");
            System.exit(1);
        }

        Path jfrPath = Path.of(args[0]);
        Path benchJsonPath = Path.of(args[1]);
        Path outPath = Path.of(args[2]);

        String benchJson = Files.readString(benchJsonPath);
        double elapsedSec = extractDouble(benchJson, "elapsed_sec", 1.0);
        long totalOps = extractLong(benchJson, "total_ops", 0L);
        double totalMeasuredCpu = extractSectionDouble(benchJson, "cpu_measured", "total_sec", 0.0);
        double gcThreadsCpu = extractSectionDouble(benchJson, "cpu_by_thread_group", "gc_threads_sec", 0.0);
        double jitVmThreadsCpu = extractSectionDouble(benchJson, "cpu_by_thread_group", "jit_vm_threads_sec", 0.0);
        double workerThreadsCpu = extractSectionDouble(benchJson, "cpu_by_thread_group", "worker_threads_sec", 0.0);
        double otherThreadsCpu = extractSectionDouble(benchJson, "cpu_by_thread_group", "other_threads_sec", 0.0);
        long winStartNs = extractSectionLong(benchJson, "measure_window_epoch_ns", "start", 0L);
        long winEndNs = extractSectionLong(benchJson, "measure_window_epoch_ns", "end", Long.MAX_VALUE);
        Instant windowStart = Instant.ofEpochSecond(winStartNs / 1_000_000_000L, winStartNs % 1_000_000_000L);
        Instant windowEnd = winEndNs == Long.MAX_VALUE
            ? Instant.MAX
            : Instant.ofEpochSecond(winEndNs / 1_000_000_000L, winEndNs % 1_000_000_000L);

        Map<String, Long> workerBucketSamples = new HashMap<>();
        workerBucketSamples.put(B_GC_RECLAIM, 0L);
        workerBucketSamples.put(B_ALLOC_COPY, 0L);
        workerBucketSamples.put(B_CONCURRENCY, 0L);
        workerBucketSamples.put(B_APP_LOGIC, 0L);
        workerBucketSamples.put(B_HARNESS, 0L);
        workerBucketSamples.put(B_RUNTIME_OTHER, 0L);

        Map<String, HotspotAgg> hotspots = new HashMap<>();
        Map<String, Long> allocByClass = new HashMap<>();

        long samplesTotal = 0L;
        long samplesWorker = 0L;
        long samplesFailed = 0L;

        long allocTotalBytes = 0L;
        long gcPauseCount = 0L;
        double gcPauseTotalMs = 0.0;
        double gcPauseMaxMs = 0.0;
        long gcConcurrentCount = 0L;
        double gcConcurrentTotalMs = 0.0;
        long zgcStallCount = 0L;
        double zgcStallTotalMs = 0.0;

        try (RecordingFile rf = new RecordingFile(jfrPath)) {
            while (rf.hasMoreEvents()) {
                RecordedEvent ev = rf.readEvent();
                Instant ts = ev.getStartTime();
                if (ts != null && (ts.isBefore(windowStart) || ts.isAfter(windowEnd))) {
                    continue;
                }
                String evName = ev.getEventType().getName();
                switch (evName) {
                    case "jdk.CPUTimeSample" -> {
                        samplesTotal++;
                        RecordedThread th = ev.getThread();
                        String tName = th != null ? th.getJavaName() : "";
                        if (!isWorkerThread(tName)) {
                            continue;
                        }
                        samplesWorker++;

                        boolean failed = ev.hasField("failed") && ev.getBoolean("failed");
                        RecordedStackTrace st = ev.getStackTrace();
                        if (failed || st == null || st.getFrames().isEmpty()) {
                            samplesFailed++;
                            workerBucketSamples.merge(B_RUNTIME_OTHER, 1L, Long::sum);
                            recordHotspot(hotspots, "<unwound/native_vm>", B_RUNTIME_OTHER);
                            continue;
                        }

                        List<RecordedFrame> frames = st.getFrames();
                        ClassifiedFrame cf = classifyFrames(frames);
                        workerBucketSamples.merge(cf.bucket, 1L, Long::sum);
                        recordHotspot(hotspots, cf.symbol, cf.bucket);
                    }
                    case "jdk.ObjectAllocationSample" -> {
                        long weight = ev.getLong("weight");
                        allocTotalBytes += weight;
                        RecordedClass cls = ev.getClass("objectClass");
                        String clsName = cls != null ? normalizeClassName(cls.getName()) : "<unknown>";
                        allocByClass.merge(clsName, weight, Long::sum);
                    }
                    case "jdk.GCPhasePause" -> {
                        gcPauseCount++;
                        double ms = ev.getDuration().toNanos() / 1_000_000.0;
                        gcPauseTotalMs += ms;
                        gcPauseMaxMs = Math.max(gcPauseMaxMs, ms);
                    }
                    case "jdk.GCPhaseConcurrent" -> {
                        gcConcurrentCount++;
                        gcConcurrentTotalMs += ev.getDuration().toNanos() / 1_000_000.0;
                    }
                    case "jdk.ZAllocationStall" -> {
                        zgcStallCount++;
                        zgcStallTotalMs += ev.getDuration().toNanos() / 1_000_000.0;
                    }
                    default -> {
                    }
                }
            }
        }

        double denom = samplesWorker > 0 ? (double) samplesWorker : 1.0;
        double gcReclaimCpu = gcThreadsCpu + workerThreadsCpu * (workerBucketSamples.get(B_GC_RECLAIM) / denom);
        double allocCopyCpu = workerThreadsCpu * (workerBucketSamples.get(B_ALLOC_COPY) / denom);
        double concurrencyCpu = workerThreadsCpu * (workerBucketSamples.get(B_CONCURRENCY) / denom);
        double appLogicCpu = workerThreadsCpu * (workerBucketSamples.get(B_APP_LOGIC) / denom);
        double harnessCpu = workerThreadsCpu * (workerBucketSamples.get(B_HARNESS) / denom);
        double runtimeOtherCpu = jitVmThreadsCpu + otherThreadsCpu
            + workerThreadsCpu * (workerBucketSamples.get(B_RUNTIME_OTHER) / denom);

        double cpuSum = gcReclaimCpu + allocCopyCpu + concurrencyCpu + appLogicCpu + harnessCpu + runtimeOtherCpu;
        if (cpuSum <= 0.0) {
            cpuSum = Math.max(1e-9, totalMeasuredCpu);
        }

        double pctMemMgmt = ((gcReclaimCpu + allocCopyCpu) * 100.0) / cpuSum;
        double pctConc = (concurrencyCpu * 100.0) / cpuSum;
        double pctLogic = (appLogicCpu * 100.0) / cpuSum;
        double pctRuntimeHarness = ((harnessCpu + runtimeOtherCpu) * 100.0) / cpuSum;

        double allocGiBPerSec = elapsedSec > 0.0 ? (allocTotalBytes / (1024.0 * 1024.0 * 1024.0)) / elapsedSec : 0.0;
        double allocBytesPerOp = totalOps > 0 ? (double) allocTotalBytes / (double) totalOps : 0.0;

        List<HotspotAgg> topHotspots = new ArrayList<>(hotspots.values());
        topHotspots.sort(Comparator.comparingLong((HotspotAgg h) -> h.samples).reversed());
        if (topHotspots.size() > 10) {
            topHotspots = topHotspots.subList(0, 10);
        }

        List<Map.Entry<String, Long>> topAllocs = new ArrayList<>(allocByClass.entrySet());
        topAllocs.sort(Map.Entry.<String, Long>comparingByValue().reversed());
        if (topAllocs.size() > 5) {
            topAllocs = topAllocs.subList(0, 5);
        }

        StringBuilder sb = new StringBuilder(2048);
        sb.append("{\n");
        sb.append("  \"profiler\": \"JFR (CPUTimeSample + /proc/self/task)\",\n");
        sb.append(String.format(Locale.ROOT, "  \"total_measured_cpu_sec\": %.4f,\n", cpuSum));
        sb.append(String.format(Locale.ROOT, "  \"total_ops\": %d,\n", totalOps));
        sb.append(String.format(Locale.ROOT, "  \"samples_total\": %d,\n", samplesTotal));
        sb.append(String.format(Locale.ROOT, "  \"samples_worker\": %d,\n", samplesWorker));
        sb.append(String.format(Locale.ROOT, "  \"samples_failed_or_unwound\": %d,\n", samplesFailed));
        sb.append("  \"thread_groups_cpu_sec\": {\n");
        sb.append(String.format(Locale.ROOT, "    \"gc_threads\": %.4f,\n", gcThreadsCpu));
        sb.append(String.format(Locale.ROOT, "    \"jit_vm_threads\": %.4f,\n", jitVmThreadsCpu));
        sb.append(String.format(Locale.ROOT, "    \"worker_threads\": %.4f,\n", workerThreadsCpu));
        sb.append(String.format(Locale.ROOT, "    \"other_threads\": %.4f\n", otherThreadsCpu));
        sb.append("  },\n");
        sb.append("  \"buckets_cpu_sec\": {\n");
        sb.append(String.format(Locale.ROOT, "    \"memory_gc_reclaim\": %.4f,\n", gcReclaimCpu));
        sb.append(String.format(Locale.ROOT, "    \"memory_alloc_copy\": %.4f,\n", allocCopyCpu));
        sb.append(String.format(Locale.ROOT, "    \"concurrency_sync\": %.4f,\n", concurrencyCpu));
        sb.append(String.format(Locale.ROOT, "    \"app_logic\": %.4f,\n", appLogicCpu));
        sb.append(String.format(Locale.ROOT, "    \"harness_overhead\": %.4f,\n", harnessCpu));
        sb.append(String.format(Locale.ROOT, "    \"runtime_kernel_other\": %.4f\n", runtimeOtherCpu));
        sb.append("  },\n");
        sb.append("  \"rollup_pct\": {\n");
        sb.append(String.format(Locale.ROOT, "    \"memory_management\": %.2f,\n", pctMemMgmt));
        sb.append(String.format(Locale.ROOT, "    \"concurrency_sync\": %.2f,\n", pctConc));
        sb.append(String.format(Locale.ROOT, "    \"app_logic\": %.2f,\n", pctLogic));
        sb.append(String.format(Locale.ROOT, "    \"runtime_harness_os\": %.2f\n", pctRuntimeHarness));
        sb.append("  },\n");
        sb.append("  \"jfr_extra\": {\n");
        sb.append("    \"available\": true,\n");
        sb.append(String.format(Locale.ROOT, "    \"alloc_total_bytes\": %d,\n", allocTotalBytes));
        sb.append(String.format(Locale.ROOT, "    \"alloc_gib_per_sec\": %.3f,\n", allocGiBPerSec));
        sb.append(String.format(Locale.ROOT, "    \"alloc_bytes_per_op\": %.1f,\n", allocBytesPerOp));
        sb.append(String.format(Locale.ROOT, "    \"gc_pause_count\": %d,\n", gcPauseCount));
        sb.append(String.format(Locale.ROOT, "    \"gc_pause_total_ms\": %.2f,\n", gcPauseTotalMs));
        sb.append(String.format(Locale.ROOT, "    \"gc_pause_max_ms\": %.3f,\n", gcPauseMaxMs));
        sb.append(String.format(Locale.ROOT, "    \"gc_concurrent_count\": %d,\n", gcConcurrentCount));
        sb.append(String.format(Locale.ROOT, "    \"gc_concurrent_total_ms\": %.2f,\n", gcConcurrentTotalMs));
        sb.append(String.format(Locale.ROOT, "    \"zgc_alloc_stall_count\": %d,\n", zgcStallCount));
        sb.append(String.format(Locale.ROOT, "    \"zgc_alloc_stall_total_ms\": %.2f,\n", zgcStallTotalMs));
        sb.append("    \"top_alloc_classes\": [");
        for (int i = 0; i < topAllocs.size(); i++) {
            Map.Entry<String, Long> e = topAllocs.get(i);
            double pct = allocTotalBytes > 0 ? (e.getValue() * 100.0) / allocTotalBytes : 0.0;
            if (i > 0) sb.append(", ");
            sb.append(String.format(Locale.ROOT, "{\"name\": \"%s\", \"pct\": %.2f}", escapeJson(e.getKey()), pct));
        }
        sb.append("]\n");
        sb.append("  },\n");
        sb.append("  \"top_hotspots\": [\n");
        for (int i = 0; i < topHotspots.size(); i++) {
            HotspotAgg h = topHotspots.get(i);
            double pct = samplesWorker > 0 ? (h.samples * 100.0) / samplesWorker : 0.0;
            sb.append(String.format(
                Locale.ROOT,
                "    {\"symbol\": \"%s\", \"bucket\": \"%s\", \"samples\": %d, \"pct_of_worker\": %.2f}%s\n",
                escapeJson(h.symbol),
                h.bucket,
                h.samples,
                pct,
                (i + 1 < topHotspots.size()) ? "," : ""
            ));
        }
        sb.append("  ]\n");
        sb.append("}\n");

        Files.writeString(outPath, sb.toString());
    }

    private static boolean isWorkerThread(String name) {
        return name != null && (name.startsWith("rideshare-worker-") || name.equals("ttl-sweeper"));
    }

    private static void recordHotspot(Map<String, HotspotAgg> map, String sym, String bucket) {
        map.computeIfAbsent(sym + "|" + bucket, k -> new HotspotAgg(sym, bucket)).samples++;
    }

    private record ClassifiedFrame(String symbol, String bucket) {}

    private static ClassifiedFrame classifyFrames(List<RecordedFrame> frames) {
        RecordedFrame leaf = frames.get(0);
        String leafSym = frameSymbol(leaf);
        String bucket = classifySymbol(leafSym);

        if (leafSym.equals("java.lang.System.arraycopy") || leafSym.equals("java.util.Arrays.copyOf")) {
            for (int i = 1; i < Math.min(4, frames.size()); i++) {
                String caller = frameSymbol(frames.get(i));
                if (caller.startsWith("rideshare.SpatialGrid.")) {
                    return new ClassifiedFrame(caller + " -> " + leafSym, B_CONCURRENCY);
                }
                if (caller.startsWith("rideshare.DriverState.") || caller.startsWith("rideshare.DriverPool.createDriver")) {
                    return new ClassifiedFrame(caller + " -> " + leafSym, B_ALLOC_COPY);
                }
            }
        }
        return new ClassifiedFrame(leafSym, bucket);
    }

    private static String frameSymbol(RecordedFrame frame) {
        RecordedMethod m = frame.getMethod();
        if (m == null) {
            return "<unknown>";
        }
        String cls = m.getType() != null ? normalizeClassName(m.getType().getName()) : "<unknown>";
        return cls + "." + m.getName();
    }

    private static String normalizeClassName(String raw) {
        if (raw == null) return "<unknown>";
        String s = raw.replace('/', '.');
        if (s.startsWith("[L") && s.endsWith(";")) {
            return s.substring(2, s.length() - 1) + "[]";
        }
        if (s.equals("[B")) return "byte[]";
        if (s.equals("[I")) return "int[]";
        if (s.equals("[J")) return "long[]";
        return s;
    }

    private static String classifySymbol(String sym) {
        if (sym.contains("ZBarrier") || sym.contains("CollectedHeap") || sym.contains("MemAllocator") || sym.contains("OptoRuntime::new")) {
            return B_ALLOC_COPY;
        }
        if (sym.startsWith("rideshare.DriverState.withMoved")
            || sym.startsWith("rideshare.DriverState.withStatus")
            || sym.startsWith("rideshare.DriverState.<init>")
            || sym.startsWith("rideshare.DriverPool.createDriver")
            || sym.startsWith("rideshare.model.")
            || sym.equals("java.lang.System.arraycopy")
            || sym.equals("java.util.Arrays.copyOf")
            || sym.startsWith("java.lang.String.<init>")
            || sym.startsWith("java.lang.StringCoding.")
            || sym.startsWith("jdk.internal.misc.Unsafe.allocate")) {
            return B_ALLOC_COPY;
        }
        if (sym.startsWith("java.util.concurrent.")
            || sym.startsWith("rideshare.SpatialGrid.addDriver")
            || sym.startsWith("rideshare.SpatialGrid.removeDriver")
            || sym.startsWith("rideshare.SpatialGrid.snapshot")
            || sym.startsWith("java.lang.invoke.VarHandle")
            || sym.startsWith("jdk.internal.misc.Unsafe.")) {
            return B_CONCURRENCY;
        }
        if (sym.startsWith("org.HdrHistogram.")
            || sym.startsWith("rideshare.RideshareBench")
            || sym.equals("java.lang.System.nanoTime")
            || sym.startsWith("java.util.random.")
            || sym.startsWith("jdk.internal.util.random.")) {
            return B_HARNESS;
        }
        if (sym.startsWith("rideshare.RoadGraph")
            || sym.startsWith("rideshare.PrimitiveMinHeap")
            || sym.startsWith("rideshare.DriverPool")
            || sym.startsWith("rideshare.SpatialGrid")
            || sym.startsWith("org.eclipse.collections.")
            || sym.startsWith("java.lang.Math.")) {
            return B_APP_LOGIC;
        }
        return B_RUNTIME_OTHER;
    }

    private static double extractDouble(String json, String key, double fallback) {
        Pattern p = Pattern.compile("\"" + Pattern.quote(key) + "\"\\s*:\\s*(-?[0-9]+(?:\\.[0-9]+)?)");
        Matcher m = p.matcher(json);
        return m.find() ? Double.parseDouble(m.group(1)) : fallback;
    }

    private static long extractLong(String json, String key, long fallback) {
        Pattern p = Pattern.compile("\"" + Pattern.quote(key) + "\"\\s*:\\s*(-?[0-9]+)");
        Matcher m = p.matcher(json);
        return m.find() ? Long.parseLong(m.group(1)) : fallback;
    }

    private static double extractSectionDouble(String json, String section, String key, double fallback) {
        int idx = json.indexOf("\"" + section + "\"");
        if (idx < 0) return fallback;
        int endIdx = json.indexOf("}", idx);
        if (endIdx < 0) return fallback;
        return extractDouble(json.substring(idx, endIdx + 1), key, fallback);
    }

    private static long extractSectionLong(String json, String section, String key, long fallback) {
        int idx = json.indexOf("\"" + section + "\"");
        if (idx < 0) return fallback;
        int endIdx = json.indexOf("}", idx);
        if (endIdx < 0) return fallback;
        return extractLong(json.substring(idx, endIdx + 1), key, fallback);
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
}
