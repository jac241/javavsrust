package main

import (
	"flag"
	"fmt"
	"math/rand/v2"
	"os"
	"runtime"
	"runtime/pprof"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/HdrHistogram/hdrhistogram-go"
)

const (
	phaseWarmup  int32 = 0
	phaseMeasure int32 = 1
	phaseStop    int32 = 2

	minHistNs   int64 = 1
	maxHistNs   int64 = 60_000_000_000
	histSigFigs       = 3
	clkTck            = 100.0
)

type Config struct {
	Threads    int
	WarmupSec  int
	DurationSec int
	Drivers    int
	TTLSec     uint64
	RateOpsSec uint64
	Seed       uint64
	Variant    string
	CpuProfile string
}

type WorkerResult struct {
	allHist    *hdrhistogram.Histogram
	gpsHist    *hdrhistogram.Histogram
	nearbyHist *hdrhistogram.Histogram
	matchHist  *hdrhistogram.Histogram
	churnHist  *hdrhistogram.Histogram
	counters   *WorkerCounters
}

func clampHist(ns int64) int64 {
	if ns < minHistNs {
		return minHistNs
	}
	if ns > maxHistNs {
		return maxHistNs
	}
	return ns
}

func readProcCPU() (userSec, sysSec float64) {
	b, err := os.ReadFile("/proc/self/stat")
	if err != nil {
		return 0, 0
	}
	s := string(b)
	idx := strings.LastIndexByte(s, ')')
	if idx < 0 || idx+2 >= len(s) {
		return 0, 0
	}
	fields := strings.Fields(s[idx+2:])
	if len(fields) <= 12 {
		return 0, 0
	}
	utime, _ := strconv.ParseUint(fields[11], 10, 64)
	stime, _ := strconv.ParseUint(fields[12], 10, 64)
	return float64(utime) / clkTck, float64(stime) / clkTck
}

func readProcMemoryMiB() (rssMiB, hwmMiB float64) {
	b, err := os.ReadFile("/proc/self/status")
	if err != nil {
		return 0, 0
	}
	for _, line := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(line, "VmRSS:") {
			rssMiB = parseKbLineMiB(line)
		} else if strings.HasPrefix(line, "VmHWM:") {
			hwmMiB = parseKbLineMiB(line)
		}
	}
	return rssMiB, hwmMiB
}

func parseKbLineMiB(line string) float64 {
	colon := strings.IndexByte(line, ':')
	if colon < 0 {
		return 0
	}
	fields := strings.Fields(line[colon+1:])
	if len(fields) == 0 {
		return 0
	}
	kb, err := strconv.ParseUint(fields[0], 10, 64)
	if err != nil {
		return 0
	}
	return float64(kb) / 1024.0
}

func formatHistJSON(h *hdrhistogram.Histogram) string {
	count := h.TotalCount()
	if count == 0 {
		return `{"count":0,"mean":0.0,"p50":0,"p90":0,"p99":0,"p999":0,"p9999":0,"max":0}`
	}
	return fmt.Sprintf(
		`{"count":%d,"mean":%.2f,"p50":%d,"p90":%d,"p99":%d,"p999":%d,"p9999":%d,"max":%d}`,
		count,
		h.Mean(),
		h.ValueAtQuantile(50.0),
		h.ValueAtQuantile(90.0),
		h.ValueAtQuantile(99.0),
		h.ValueAtQuantile(99.9),
		h.ValueAtQuantile(99.99),
		h.Max(),
	)
}

func escapeJSON(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\\':
			b.WriteString(`\\`)
		case '"':
			b.WriteString(`\"`)
		default:
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

func runWorker(
	tid int,
	pool *DriverPool,
	phase *atomic.Int32,
	readyWG *sync.WaitGroup,
	epoch time.Time,
	cfg Config,
) WorkerResult {
	s1 := SplitMix64(cfg.Seed + uint64(tid) + 1)
	s2 := SplitMix64(cfg.Seed + uint64(tid) + 10007)
	rng := rand.New(rand.NewPCG(s1, s2))
	counters := NewWorkerCounters()

	allHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	gpsHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	nearbyHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	matchHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	churnHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)

	rate := cfg.RateOpsSec
	var stepNs float64
	if rate > 0 {
		stepNs = (float64(cfg.Threads) * 1_000_000_000.0) / float64(rate)
	}

	readyWG.Done()
	readyWG.Wait()

	var expectedStartNs float64
	if rate > 0 {
		expectedStartNs = float64(time.Since(epoch)) + (float64(tid)/float64(cfg.Threads))*stepNs
	}
	lastPhase := phaseWarmup

	for {
		curPhase := phase.Load()
		if curPhase == phaseStop {
			break
		}
		if rate > 0 && curPhase != lastPhase {
			lastPhase = curPhase
			expectedStartNs = float64(time.Since(epoch)) + (float64(tid)/float64(cfg.Threads))*stepNs
		}

		op := rng.IntN(100)
		var riderLoc GeoPoint
		var tier byte
		if op >= 60 && op < 95 {
			riderLoc = SampleLocation(rng, 70)
			tier = SampleTier(rng)
		}

		var targetOffsetNs int64
		var startTime time.Time
		if rate > 0 {
			expectedStartNs += stepNs
			targetOffsetNs = int64(expectedStartNs)
			for int64(time.Since(epoch)) < targetOffsetNs {
				// Spin without calling runtime.Gosched(), avoiding global runq lock contention
				// at multi-million ops/s while keeping non-leaf GC preemption active via time.Since.
			}
			startTime = epoch
		} else {
			startTime = time.Now()
		}

		measure := curPhase == phaseMeasure

		if op < 60 {
			pool.GpsUpdate(rng, counters, measure)
			var elapsedNs int64
			if rate > 0 {
				elapsedNs = int64(time.Since(startTime)) - targetOffsetNs
			} else {
				elapsedNs = int64(time.Since(startTime))
			}
			if measure && phase.Load() == phaseMeasure {
				clamped := clampHist(elapsedNs)
				_ = allHist.RecordValue(clamped)
				_ = gpsHist.RecordValue(clamped)
				counters.GpsTotal++
			}
		} else if op < 80 {
			pool.NearbyQuery(riderLoc, tier, counters)
			var elapsedNs int64
			if rate > 0 {
				elapsedNs = int64(time.Since(startTime)) - targetOffsetNs
			} else {
				elapsedNs = int64(time.Since(startTime))
			}
			if measure && phase.Load() == phaseMeasure {
				clamped := clampHist(elapsedNs)
				_ = allHist.RecordValue(clamped)
				_ = nearbyHist.RecordValue(clamped)
				counters.NearbyTotal++
			}
		} else if op < 95 {
			pool.MatchAndRoute(riderLoc, tier, counters, measure)
			var elapsedNs int64
			if rate > 0 {
				elapsedNs = int64(time.Since(startTime)) - targetOffsetNs
			} else {
				elapsedNs = int64(time.Since(startTime))
			}
			if measure && phase.Load() == phaseMeasure {
				clamped := clampHist(elapsedNs)
				_ = allHist.RecordValue(clamped)
				_ = matchHist.RecordValue(clamped)
				counters.MatchTotal++
			}
		} else {
			pool.PoolChurn(rng, counters)
			var elapsedNs int64
			if rate > 0 {
				elapsedNs = int64(time.Since(startTime)) - targetOffsetNs
			} else {
				elapsedNs = int64(time.Since(startTime))
			}
			if measure && phase.Load() == phaseMeasure {
				clamped := clampHist(elapsedNs)
				_ = allHist.RecordValue(clamped)
				_ = churnHist.RecordValue(clamped)
				counters.ChurnTotal++
			}
		}
	}

	return WorkerResult{
		allHist:    allHist,
		gpsHist:    gpsHist,
		nearbyHist: nearbyHist,
		matchHist:  matchHist,
		churnHist:  churnHist,
		counters:   counters,
	}
}

func main() {
	cfg := Config{}
	flag.IntVar(&cfg.Threads, "threads", runtime.NumCPU(), "worker goroutines")
	flag.IntVar(&cfg.WarmupSec, "warmup", 30, "warmup seconds")
	flag.IntVar(&cfg.DurationSec, "duration", 60, "measured seconds")
	flag.IntVar(&cfg.Drivers, "drivers", 100_000, "active driver count")
	flag.Uint64Var(&cfg.TTLSec, "ttl", 10, "stale GPS TTL seconds")
	flag.Uint64Var(&cfg.RateOpsSec, "rate", 0, "target aggregate ops/sec (0=closed-loop)")
	flag.Uint64Var(&cfg.Seed, "seed", 42, "seed")
	flag.StringVar(&cfg.Variant, "variant", fmt.Sprintf("Go (%s, xsync + GC)", runtime.Version()), "variant label")
	flag.StringVar(&cfg.CpuProfile, "cpu-profile", "", "optional pprof CPU profile output path")
	flag.Parse()

	// Keep Go's default GOMAXPROCS so concurrent GC workers can utilize spare physical cores
	// even when cfg.Threads < physical cores (matching JVM GC ergonomics).
	epoch := time.Now()

	graph := BuildRoadGraph(cfg.Seed)
	numEdges := len(graph.target)
	selfCheckChecksum := graph.SelfCheck(cfg.Seed)

	pool := NewDriverPool(graph, cfg.Drivers, cfg.TTLSec, epoch)
	initRng := rand.New(rand.NewPCG(SplitMix64(cfg.Seed), SplitMix64(cfg.Seed^0x55555555)))
	pool.InitFleet(initRng)

	fmt.Fprintf(os.Stderr, "[%s] Graph ready (nodes=%d, edges=%d, selfCheck=%d, valhalla=false, fleet=%d)\n",
		cfg.Variant, NumNodes, numEdges, selfCheckChecksum, cfg.Drivers)

	var phase atomic.Int32
	phase.Store(phaseWarmup)

	var sweeperWG sync.WaitGroup
	sweeperWG.Add(1)
	go func() {
		defer sweeperWG.Done()
		cursor := 0
		for phase.Load() != phaseStop {
			time.Sleep(250 * time.Millisecond)
			if phase.Load() == phaseStop {
				break
			}
			pool.SweepCells(cursor, 256)
			cursor = (cursor + 256) & (NumCells - 1)
		}
	}()

	var readyWG sync.WaitGroup
	readyWG.Add(cfg.Threads + 1)

	results := make([]WorkerResult, cfg.Threads)
	var workersWG sync.WaitGroup
	workersWG.Add(cfg.Threads)
	for tid := 0; tid < cfg.Threads; tid++ {
		go func(id int) {
			defer workersWG.Done()
			results[id] = runWorker(id, pool, &phase, &readyWG, epoch, cfg)
		}(tid)
	}

	readyWG.Done()
	readyWG.Wait()
	fmt.Fprintf(os.Stderr, "[%s] Started %d workers (warmup=%ds, duration=%ds, drivers=%d, ttl=%ds, rate=%d)\n",
		cfg.Variant, cfg.Threads, cfg.WarmupSec, cfg.DurationSec, cfg.Drivers, cfg.TTLSec, cfg.RateOpsSec)

	if cfg.WarmupSec > 0 {
		time.Sleep(time.Duration(cfg.WarmupSec) * time.Second)
	}

	var startMS, endMS runtime.MemStats
	runtime.ReadMemStats(&startMS)
	startUserCPU, startSysCPU := readProcCPU()

	var profFile *os.File
	if cfg.CpuProfile != "" {
		var err error
		profFile, err = os.Create(cfg.CpuProfile)
		if err != nil {
			fmt.Fprintf(os.Stderr, "Failed to create CPU profile %s: %v\n", cfg.CpuProfile, err)
			os.Exit(1)
		}
		if err := pprof.StartCPUProfile(profFile); err != nil {
			fmt.Fprintf(os.Stderr, "Failed to start CPU profile: %v\n", err)
			os.Exit(1)
		}
	}

	measureStart := time.Now()
	phase.Store(phaseMeasure)
	fmt.Fprintf(os.Stderr, "[%s] Warmup complete. Measuring for %ds...\n", cfg.Variant, cfg.DurationSec)

	deadline := measureStart.Add(time.Duration(cfg.DurationSec) * time.Second)
	var rssSumMiB, peakMeasuredRssMiB float64
	var rssSamples uint64

	for {
		now := time.Now()
		if !now.Before(deadline) {
			break
		}
		rem := deadline.Sub(now)
		if rem > 500*time.Millisecond {
			rem = 500 * time.Millisecond
		}
		time.Sleep(rem)
		rssMiB, _ := readProcMemoryMiB()
		if rssMiB > 0 {
			rssSumMiB += rssMiB
			if rssMiB > peakMeasuredRssMiB {
				peakMeasuredRssMiB = rssMiB
			}
			rssSamples++
		}
	}

	if profFile != nil {
		pprof.StopCPUProfile()
		_ = profFile.Close()
	}

	phase.Store(phaseStop)
	elapsedSec := time.Since(measureStart).Seconds()
	endUserCPU, endSysCPU := readProcCPU()

	workersWG.Wait()
	sweeperWG.Wait()

	runtime.ReadMemStats(&endMS)
	_, endHwmMiB := readProcMemoryMiB()
	if rssSamples == 0 {
		endRss, _ := readProcMemoryMiB()
		if endRss > 0 {
			rssSumMiB = endRss
			peakMeasuredRssMiB = endRss
			rssSamples = 1
		}
	}

	allHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	gpsHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	nearbyHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	matchHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)
	churnHist := hdrhistogram.New(minHistNs, maxHistNs, histSigFigs)

	var gpsOps, cellCrossings, nearbyOps, matchOps, matchSuccess, matchCasRetries uint64
	var astarNodes, astarRoutes, churnOps, totalBlackhole uint64

	for i := range results {
		r := &results[i]
		allHist.Merge(r.allHist)
		gpsHist.Merge(r.gpsHist)
		nearbyHist.Merge(r.nearbyHist)
		matchHist.Merge(r.matchHist)
		churnHist.Merge(r.churnHist)

		gpsOps += r.counters.GpsTotal
		cellCrossings += r.counters.CellCrossings
		nearbyOps += r.counters.NearbyTotal
		matchOps += r.counters.MatchTotal
		matchSuccess += r.counters.MatchSuccess
		matchCasRetries += r.counters.MatchCasRetries
		astarNodes += r.counters.AstarNodesExpanded
		astarRoutes += r.counters.AstarRoutes
		churnOps += r.counters.ChurnTotal
		totalBlackhole ^= r.counters.Blackhole
	}

	totalOps := gpsOps + nearbyOps + matchOps + churnOps
	var opsPerSec float64
	if elapsedSec > 0 {
		opsPerSec = float64(totalOps) / elapsedSec
	}
	var matchSuccessRatePct float64
	if matchOps > 0 {
		matchSuccessRatePct = (float64(matchSuccess) * 100.0) / float64(matchOps)
	}
	var avgAstarNodes float64
	if astarRoutes > 0 {
		avgAstarNodes = float64(astarNodes) / float64(astarRoutes)
	}
	endActiveDrivers := pool.drivers.Size()

	userCPUSec := endUserCPU - startUserCPU
	if userCPUSec < 0 {
		userCPUSec = 0
	}
	sysCPUSec := endSysCPU - startSysCPU
	if sysCPUSec < 0 {
		sysCPUSec = 0
	}
	totalCPUSec := userCPUSec + sysCPUSec
	var cpuNsPerOp float64
	if totalOps > 0 {
		cpuNsPerOp = (totalCPUSec * 1_000_000_000.0) / float64(totalOps)
	}
	var avgRssMiB float64
	if rssSamples > 0 {
		avgRssMiB = rssSumMiB / float64(rssSamples)
	}
	vmHwmMiB := endHwmMiB
	if peakMeasuredRssMiB > vmHwmMiB {
		vmHwmMiB = peakMeasuredRssMiB
	}

	gcCount := endMS.NumGC - startMS.NumGC
	gcPauseTotalNs := endMS.PauseTotalNs - startMS.PauseTotalNs
	var gcPauseMaxNs uint64
	nRecent := gcCount
	if nRecent > 256 {
		nRecent = 256
	}
	for i := uint32(0); i < nRecent; i++ {
		idx := (endMS.NumGC - 1 - i) % 256
		if endMS.PauseNs[idx] > gcPauseMaxNs {
			gcPauseMaxNs = endMS.PauseNs[idx]
		}
	}
	allocTotalBytes := endMS.TotalAlloc - startMS.TotalAlloc
	var allocGiBPerSec, allocBytesPerOp float64
	if elapsedSec > 0 {
		allocGiBPerSec = (float64(allocTotalBytes) / (1024.0 * 1024.0 * 1024.0)) / elapsedSec
	}
	if totalOps > 0 {
		allocBytesPerOp = float64(allocTotalBytes) / float64(totalOps)
	}

	gcPauseTotalMs := float64(gcPauseTotalNs) / 1_000_000.0
	gcPauseMaxMs := float64(gcPauseMaxNs) / 1_000_000.0

	fmt.Printf(`{
  "variant": "%s",
  "runtime": "go",
  "runtime_version": "%s",
  "valhalla_enabled": false,
  "config": {
    "threads": %d,
    "warmup_sec": %d,
    "duration_sec": %d,
    "drivers": %d,
    "ttl_sec": %d,
    "target_rate_ops": %d,
    "seed": %d
  },
  "parity": {
    "route_self_check_checksum": %d,
    "avg_astar_nodes_expanded": %.2f,
    "match_success_rate_pct": %.2f,
    "match_cas_retries": %d,
    "cell_crossings": %d,
    "end_active_drivers": %d
  },
  "throughput": {
    "elapsed_sec": %.6f,
    "total_ops": %d,
    "ops_per_sec": %.2f,
    "gps_ops": %d,
    "nearby_ops": %d,
    "match_ops": %d,
    "churn_ops": %d,
    "blackhole": %d
  },
  "latency_ns": {
    "all": %s,
    "gps_update": %s,
    "nearby_query": %s,
    "match_and_route": %s,
    "pool_churn": %s
  },
  "cpu_measured": {
    "user_sec": %.4f,
    "sys_sec": %.4f,
    "total_sec": %.4f,
    "ns_per_op": %.2f
  },
  "cpu_by_thread_group": {
    "gc_threads_sec": 0.0000,
    "jit_vm_threads_sec": 0.0000,
    "worker_threads_sec": %.4f,
    "other_threads_sec": 0.0000
  },
  "memory_mib": {
    "avg_rss": %.2f,
    "peak_measured_rss": %.2f,
    "vm_hwm": %.2f
  },
  "gc": {
    "available": true,
    "collections": %d,
    "time_ms": %d
  },
  "go_extra": {
    "alloc_total_bytes": %d,
    "alloc_gib_per_sec": %.3f,
    "alloc_bytes_per_op": %.1f,
    "gc_pause_count": %d,
    "gc_pause_total_ms": %.2f,
    "gc_pause_max_ms": %.3f
  }
}
`,
		escapeJSON(cfg.Variant),
		escapeJSON(runtime.Version()),
		cfg.Threads,
		cfg.WarmupSec,
		cfg.DurationSec,
		cfg.Drivers,
		cfg.TTLSec,
		cfg.RateOpsSec,
		cfg.Seed,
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
		int64(totalBlackhole),
		formatHistJSON(allHist),
		formatHistJSON(gpsHist),
		formatHistJSON(nearbyHist),
		formatHistJSON(matchHist),
		formatHistJSON(churnHist),
		userCPUSec,
		sysCPUSec,
		totalCPUSec,
		cpuNsPerOp,
		totalCPUSec,
		avgRssMiB,
		peakMeasuredRssMiB,
		vmHwmMiB,
		gcCount,
		gcPauseTotalNs/1_000_000,
		allocTotalBytes,
		allocGiBPerSec,
		allocBytesPerOp,
		gcCount,
		gcPauseTotalMs,
		gcPauseMaxMs,
	)
}
