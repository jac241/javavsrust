#[cfg(all(feature = "jemalloc", not(target_env = "msvc")))]
#[global_allocator]
static GLOBAL: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;

mod driver_pool;
mod model;
mod road_graph;
mod spatial_grid;

use driver_pool::{DriverPool, WorkerCounters};
use hdrhistogram::Histogram;
use model::GeoPoint;
use rand::rngs::SmallRng;
use rand::{Rng, SeedableRng};
use road_graph::{splitmix64, RoadGraph, NUM_NODES};
use spatial_grid::NUM_CELLS;
use std::collections::HashMap;
use std::fs;
use std::hint::black_box;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Barrier};
use std::thread;
use std::time::{Duration, Instant};

const PHASE_WARMUP: u8 = 0;
const PHASE_MEASURE: u8 = 1;
const PHASE_STOP: u8 = 2;

const MIN_HIST_NS: u64 = 1;
const MAX_HIST_NS: u64 = 60_000_000_000;
const HIST_SIG_FIGS: u8 = 3;
const CLK_TCK: f64 = 100.0;

#[derive(Clone)]
struct Config {
    threads: usize,
    warmup_sec: u64,
    duration_sec: u64,
    drivers: usize,
    ttl_sec: u64,
    rate_ops_per_sec: u64,
    seed: u64,
    variant: String,
    measure_signal: Option<String>,
}

impl Default for Config {
    fn default() -> Self {
        let threads = thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(16);
        Self {
            threads,
            warmup_sec: 30,
            duration_sec: 60,
            drivers: 100_000,
            ttl_sec: 10,
            rate_ops_per_sec: 0,
            seed: 42,
            variant: if cfg!(all(feature = "jemalloc", not(target_env = "msvc"))) {
                String::from("Rust (Lock-Free + jemalloc)")
            } else {
                String::from("Rust (Lock-Free)")
            },
            measure_signal: None,
        }
    }
}

struct WorkerResult {
    all_hist: Histogram<u64>,
    gps_hist: Histogram<u64>,
    nearby_hist: Histogram<u64>,
    match_hist: Histogram<u64>,
    churn_hist: Histogram<u64>,
    counters: WorkerCounters,
}

fn parse_args() -> Config {
    let mut cfg = Config::default();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut i = 0;
    while i < args.len() {
        let flag = args[i].as_str();
        if i + 1 >= args.len() {
            panic!("Missing value for argument: {flag}");
        }
        let val = &args[i + 1];
        match flag {
            "--threads" => cfg.threads = val.parse().expect("invalid --threads"),
            "--warmup" => cfg.warmup_sec = val.parse().expect("invalid --warmup"),
            "--duration" => cfg.duration_sec = val.parse().expect("invalid --duration"),
            "--drivers" => cfg.drivers = val.parse().expect("invalid --drivers"),
            "--ttl" => cfg.ttl_sec = val.parse().expect("invalid --ttl"),
            "--rate" => cfg.rate_ops_per_sec = val.parse().expect("invalid --rate"),
            "--seed" => cfg.seed = val.parse().expect("invalid --seed"),
            "--variant" => cfg.variant = val.clone(),
            "--measure-signal" => cfg.measure_signal = Some(val.clone()),
            _ => panic!("Unknown argument: {flag}"),
        }
        i += 2;
    }
    cfg
}

fn read_proc_cpu() -> (f64, f64) {
    let Ok(stat) = fs::read_to_string("/proc/self/stat") else {
        return (0.0, 0.0);
    };
    let Some(close_paren) = stat.rfind(')') else {
        return (0.0, 0.0);
    };
    let rest = &stat[close_paren + 1..];
    let fields: Vec<&str> = rest.split_whitespace().collect();
    if fields.len() <= 12 {
        return (0.0, 0.0);
    }
    let utime: u64 = fields[11].parse().unwrap_or(0);
    let stime: u64 = fields[12].parse().unwrap_or(0);
    (utime as f64 / CLK_TCK, stime as f64 / CLK_TCK)
}

fn snapshot_task_cpu() -> HashMap<u64, (String, u64)> {
    let mut out = HashMap::new();
    let Ok(entries) = fs::read_dir("/proc/self/task") else {
        return out;
    };
    for entry in entries.flatten() {
        let Ok(tid) = entry.file_name().to_string_lossy().parse::<u64>() else {
            continue;
        };
        let Ok(stat) = fs::read_to_string(entry.path().join("stat")) else {
            continue;
        };
        let Some(open_paren) = stat.find('(') else {
            continue;
        };
        let Some(close_paren) = stat.rfind(')') else {
            continue;
        };
        if close_paren <= open_paren || close_paren + 2 >= stat.len() {
            continue;
        }
        let comm = stat[open_paren + 1..close_paren].to_string();
        let fields: Vec<&str> = stat[close_paren + 2..].split_whitespace().collect();
        if fields.len() <= 12 {
            continue;
        }
        let utime: u64 = fields[11].parse().unwrap_or(0);
        let stime: u64 = fields[12].parse().unwrap_or(0);
        out.insert(tid, (comm, utime + stime));
    }
    out
}

fn diff_task_cpu(
    start: &HashMap<u64, (String, u64)>,
    end: &HashMap<u64, (String, u64)>,
) -> (f64, f64, f64, f64) {
    let mut worker_ticks = 0u64;
    let mut other_ticks = 0u64;
    for (tid, (comm, end_ticks)) in end {
        let prev_ticks = match start.get(tid) {
            Some((prev_comm, t)) if prev_comm == comm => *t,
            _ => 0,
        };
        let delta = end_ticks.saturating_sub(prev_ticks);
        if comm.starts_with("rideshare-w") || comm == "ttl-sweeper" {
            worker_ticks += delta;
        } else {
            other_ticks += delta;
        }
    }
    (
        0.0,
        0.0,
        worker_ticks as f64 / CLK_TCK,
        other_ticks as f64 / CLK_TCK,
    )
}

fn parse_kb_line_mib(line: &str) -> f64 {
    let Some((_, rest)) = line.split_once(':') else {
        return 0.0;
    };
    let num_str = rest.split_whitespace().next().unwrap_or("0");
    num_str.parse::<u64>().unwrap_or(0) as f64 / 1024.0
}

fn read_proc_memory_mib() -> (f64, f64) {
    let Ok(status) = fs::read_to_string("/proc/self/status") else {
        return (0.0, 0.0);
    };
    let mut rss_mib = 0.0;
    let mut hwm_mib = 0.0;
    for line in status.lines() {
        if line.starts_with("VmRSS:") {
            rss_mib = parse_kb_line_mib(line);
        } else if line.starts_with("VmHWM:") {
            hwm_mib = parse_kb_line_mib(line);
        }
    }
    (rss_mib, hwm_mib)
}

fn escape_json(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}

fn format_hist_json(h: &Histogram<u64>) -> String {
    let count = h.len();
    if count == 0 {
        return String::from(
            "{\"count\":0,\"mean\":0.0,\"p50\":0,\"p90\":0,\"p99\":0,\"p999\":0,\"p9999\":0,\"max\":0}",
        );
    }
    format!(
        "{{\"count\":{},\"mean\":{:.2},\"p50\":{},\"p90\":{},\"p99\":{},\"p999\":{},\"p9999\":{},\"max\":{}}}",
        count,
        h.mean(),
        h.value_at_quantile(0.50),
        h.value_at_quantile(0.90),
        h.value_at_quantile(0.99),
        h.value_at_quantile(0.999),
        h.value_at_quantile(0.9999),
        h.max()
    )
}

fn run_worker(
    tid: usize,
    pool: Arc<DriverPool>,
    phase: Arc<AtomicU8>,
    ready_barrier: Arc<Barrier>,
    epoch: Instant,
    cfg: Config,
) -> WorkerResult {
    let thread_seed = splitmix64(cfg.seed.wrapping_add(tid as u64 + 1));
    let mut rng = SmallRng::seed_from_u64(thread_seed);
    let mut counters = WorkerCounters::new();

    let mut all_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut gps_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut nearby_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut match_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut churn_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();

    let rate = cfg.rate_ops_per_sec;
    let step_ns = if rate > 0 {
        (cfg.threads as f64 * 1_000_000_000.0) / rate as f64
    } else {
        0.0
    };

    ready_barrier.wait();

    let mut expected_start_ns = if rate > 0 {
        epoch.elapsed().as_nanos() as f64 + (tid as f64 / cfg.threads as f64) * step_ns
    } else {
        0.0
    };
    let mut last_phase = PHASE_WARMUP;

    loop {
        let current_phase = phase.load(Ordering::Acquire);
        if current_phase == PHASE_STOP {
            break;
        }
        if rate > 0 && current_phase != last_phase {
            last_phase = current_phase;
            expected_start_ns =
                epoch.elapsed().as_nanos() as f64 + (tid as f64 / cfg.threads as f64) * step_ns;
        }

        let op = rng.gen_range(0u32..100);
        let mut rider_loc = GeoPoint { x: 0.0, y: 0.0 };
        let mut tier = 0u8;
        if (60..95).contains(&op) {
            rider_loc = DriverPool::sample_location(&mut rng, 70);
            tier = DriverPool::sample_tier(&mut rng);
        }

        let target_offset_ns: u64;
        let start_inst: Instant;
        if rate > 0 {
            expected_start_ns += step_ns;
            target_offset_ns = expected_start_ns as u64;
            while (epoch.elapsed().as_nanos() as u64) < target_offset_ns {
                std::hint::spin_loop();
            }
            start_inst = epoch;
        } else {
            target_offset_ns = 0;
            start_inst = Instant::now();
        }

        let measure = current_phase == PHASE_MEASURE;

        if op < 60 {
            pool.gps_update(&mut rng, &mut counters, measure);
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            if measure && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                gps_hist.saturating_record(clamped);
                counters.gps_total += 1;
            }
        } else if op < 80 {
            pool.nearby_query(rider_loc, tier, &mut counters);
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            if measure && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                nearby_hist.saturating_record(clamped);
                counters.nearby_total += 1;
            }
        } else if op < 95 {
            pool.match_and_route(rider_loc, tier, &mut counters, measure);
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            if measure && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                match_hist.saturating_record(clamped);
                counters.match_total += 1;
            }
        } else {
            pool.pool_churn(&mut rng, &mut counters);
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            if measure && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                churn_hist.saturating_record(clamped);
                counters.churn_total += 1;
            }
        }
    }

    counters.blackhole = black_box(counters.blackhole);
    WorkerResult {
        all_hist,
        gps_hist,
        nearby_hist,
        match_hist,
        churn_hist,
        counters,
    }
}

fn main() {
    let cfg = parse_args();
    let epoch = Instant::now();

    let graph = RoadGraph::build(cfg.seed);
    let num_edges = graph.target.len();
    let self_check_checksum = graph.self_check(cfg.seed);

    let pool = Arc::new(DriverPool::new(graph, cfg.drivers, cfg.ttl_sec, epoch));
    let mut init_rng = SmallRng::seed_from_u64(splitmix64(cfg.seed));
    pool.init_fleet(&mut init_rng);

    eprintln!(
        "[{}] Graph ready (nodes={}, edges={}, selfCheck={}, valhalla=false, fleet={})",
        cfg.variant, NUM_NODES, num_edges, self_check_checksum, cfg.drivers
    );

    let phase = Arc::new(AtomicU8::new(PHASE_WARMUP));
    let ready_barrier = Arc::new(Barrier::new(cfg.threads + 1));

    let sweeper_pool = Arc::clone(&pool);
    let sweeper_phase = Arc::clone(&phase);
    let sweeper_handle = thread::Builder::new()
        .name(String::from("ttl-sweeper"))
        .spawn(move || {
            let mut cursor = 0usize;
            while sweeper_phase.load(Ordering::Acquire) != PHASE_STOP {
                thread::sleep(Duration::from_millis(250));
                if sweeper_phase.load(Ordering::Acquire) == PHASE_STOP {
                    break;
                }
                sweeper_pool.sweep_cells(cursor, 256);
                cursor = (cursor + 256) & (NUM_CELLS - 1);
            }
        })
        .expect("failed to spawn sweeper");

    let mut handles = Vec::with_capacity(cfg.threads);
    for tid in 0..cfg.threads {
        let p = Arc::clone(&pool);
        let ph = Arc::clone(&phase);
        let rb = Arc::clone(&ready_barrier);
        let wcfg = cfg.clone();
        let h = thread::Builder::new()
            .name(format!("rideshare-worker-{tid}"))
            .spawn(move || run_worker(tid, p, ph, rb, epoch, wcfg))
            .expect("failed to spawn worker");
        handles.push(h);
    }

    ready_barrier.wait();
    eprintln!(
        "[{}] Started {} workers (warmup={}s, duration={}s, drivers={}, ttl={}s, rate={})",
        cfg.variant,
        cfg.threads,
        cfg.warmup_sec,
        cfg.duration_sec,
        cfg.drivers,
        cfg.ttl_sec,
        cfg.rate_ops_per_sec
    );

    if cfg.warmup_sec > 0 {
        thread::sleep(Duration::from_secs(cfg.warmup_sec));
    }

    let (start_user_cpu, start_sys_cpu) = read_proc_cpu();
    let start_tasks = snapshot_task_cpu();
    let measure_start = Instant::now();
    phase.store(PHASE_MEASURE, Ordering::Release);
    if let Some(ref sig_path) = cfg.measure_signal {
        let tmp_path = format!("{sig_path}.tmp");
        let _ = fs::write(&tmp_path, format!("{}\n", std::process::id()));
        let _ = fs::rename(&tmp_path, sig_path);
    }

    eprintln!(
        "[{}] Warmup complete. Measuring for {}s...",
        cfg.variant, cfg.duration_sec
    );

    let deadline = measure_start + Duration::from_secs(cfg.duration_sec);
    let mut rss_sum_mib = 0.0;
    let mut peak_measured_rss_mib = 0.0_f64;
    let mut rss_samples = 0u64;

    loop {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let rem = deadline.saturating_duration_since(now);
        thread::sleep(rem.min(Duration::from_secs(1)));
        let (rss_mib, _) = read_proc_memory_mib();
        if rss_mib > 0.0 {
            rss_sum_mib += rss_mib;
            peak_measured_rss_mib = peak_measured_rss_mib.max(rss_mib);
            rss_samples += 1;
        }
    }

    let end_tasks = snapshot_task_cpu();
    phase.store(PHASE_STOP, Ordering::Release);
    let elapsed_sec = measure_start.elapsed().as_secs_f64();

    let mut all_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut gps_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut nearby_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut match_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut churn_hist =
        Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();

    let mut gps_ops = 0u64;
    let mut cell_crossings = 0u64;
    let mut nearby_ops = 0u64;
    let mut match_ops = 0u64;
    let mut match_success = 0u64;
    let mut match_cas_retries = 0u64;
    let mut astar_nodes = 0u64;
    let mut astar_routes = 0u64;
    let mut churn_ops = 0u64;
    let mut total_blackhole = 0u64;

    for h in handles {
        let res = h.join().expect("worker panicked");
        all_hist.add(&res.all_hist).unwrap();
        gps_hist.add(&res.gps_hist).unwrap();
        nearby_hist.add(&res.nearby_hist).unwrap();
        match_hist.add(&res.match_hist).unwrap();
        churn_hist.add(&res.churn_hist).unwrap();

        gps_ops += res.counters.gps_total;
        cell_crossings += res.counters.cell_crossings;
        nearby_ops += res.counters.nearby_total;
        match_ops += res.counters.match_total;
        match_success += res.counters.match_success;
        match_cas_retries += res.counters.match_cas_retries;
        astar_nodes += res.counters.astar_nodes_expanded;
        astar_routes += res.counters.astar_routes;
        churn_ops += res.counters.churn_total;
        total_blackhole ^= res.counters.blackhole;
    }
    let _ = sweeper_handle.join();

    let (end_user_cpu, end_sys_cpu) = read_proc_cpu();
    let (gc_threads_sec, jit_vm_threads_sec, worker_threads_sec, other_threads_sec) =
        diff_task_cpu(&start_tasks, &end_tasks);
    let (end_rss_mib, end_hwm_mib) = read_proc_memory_mib();
    if rss_samples == 0 && end_rss_mib > 0.0 {
        rss_sum_mib = end_rss_mib;
        peak_measured_rss_mib = end_rss_mib;
        rss_samples = 1;
    }

    let total_ops = gps_ops + nearby_ops + match_ops + churn_ops;
    let ops_per_sec = if elapsed_sec > 0.0 {
        total_ops as f64 / elapsed_sec
    } else {
        0.0
    };
    let match_success_rate_pct = if match_ops > 0 {
        (match_success as f64 * 100.0) / match_ops as f64
    } else {
        0.0
    };
    let avg_astar_nodes = if astar_routes > 0 {
        astar_nodes as f64 / astar_routes as f64
    } else {
        0.0
    };
    let end_active_drivers = pool.drivers.len();

    let user_cpu_sec = (end_user_cpu - start_user_cpu).max(0.0);
    let sys_cpu_sec = (end_sys_cpu - start_sys_cpu).max(0.0);
    let total_cpu_sec = user_cpu_sec + sys_cpu_sec;
    let cpu_ns_per_op = if total_ops > 0 {
        (total_cpu_sec * 1_000_000_000.0) / total_ops as f64
    } else {
        0.0
    };
    let avg_rss_mib = if rss_samples > 0 {
        rss_sum_mib / rss_samples as f64
    } else {
        0.0
    };
    let vm_hwm_mib = end_hwm_mib.max(peak_measured_rss_mib);
    let runtime_ver = option_env!("RUSTC_VERSION").unwrap_or("stable");

    println!(
        "{{\n\
         \x20 \"variant\": \"{}\",\n\
         \x20 \"runtime\": \"rust\",\n\
         \x20 \"runtime_version\": \"{}\",\n\
         \x20 \"valhalla_enabled\": false,\n\
         \x20 \"config\": {{\n\
         \x20   \"threads\": {},\n\
         \x20   \"warmup_sec\": {},\n\
         \x20   \"duration_sec\": {},\n\
         \x20   \"drivers\": {},\n\
         \x20   \"ttl_sec\": {},\n\
         \x20   \"target_rate_ops\": {},\n\
         \x20   \"seed\": {}\n\
         \x20 }},\n\
         \x20 \"parity\": {{\n\
         \x20   \"route_self_check_checksum\": {},\n\
         \x20   \"avg_astar_nodes_expanded\": {:.2},\n\
         \x20   \"match_success_rate_pct\": {:.2},\n\
         \x20   \"match_cas_retries\": {},\n\
         \x20   \"cell_crossings\": {},\n\
         \x20   \"end_active_drivers\": {}\n\
         \x20 }},\n\
         \x20 \"throughput\": {{\n\
         \x20   \"elapsed_sec\": {:.6},\n\
         \x20   \"total_ops\": {},\n\
         \x20   \"ops_per_sec\": {:.2},\n\
         \x20   \"gps_ops\": {},\n\
         \x20   \"nearby_ops\": {},\n\
         \x20   \"match_ops\": {},\n\
         \x20   \"churn_ops\": {},\n\
         \x20   \"blackhole\": {}\n\
         \x20 }},\n\
         \x20 \"latency_ns\": {{\n\
         \x20   \"all\": {},\n\
         \x20   \"gps_update\": {},\n\
         \x20   \"nearby_query\": {},\n\
         \x20   \"match_and_route\": {},\n\
         \x20   \"pool_churn\": {}\n\
         \x20 }},\n\
         \x20 \"cpu_measured\": {{\n\
         \x20   \"user_sec\": {:.4},\n\
         \x20   \"sys_sec\": {:.4},\n\
         \x20   \"total_sec\": {:.4},\n\
         \x20   \"ns_per_op\": {:.2}\n\
         \x20 }},\n\
         \x20 \"cpu_by_thread_group\": {{\n\
         \x20   \"gc_threads_sec\": {:.4},\n\
         \x20   \"jit_vm_threads_sec\": {:.4},\n\
         \x20   \"worker_threads_sec\": {:.4},\n\
         \x20   \"other_threads_sec\": {:.4}\n\
         \x20 }},\n\
         \x20 \"memory_mib\": {{\n\
         \x20   \"avg_rss\": {:.2},\n\
         \x20   \"peak_measured_rss\": {:.2},\n\
         \x20   \"vm_hwm\": {:.2}\n\
         \x20 }},\n\
         \x20 \"gc\": {{\n\
         \x20   \"available\": false,\n\
         \x20   \"collections\": 0,\n\
         \x20   \"time_ms\": 0\n\
         \x20 }}\n\
         }}",
        escape_json(&cfg.variant),
        escape_json(runtime_ver),
        cfg.threads,
        cfg.warmup_sec,
        cfg.duration_sec,
        cfg.drivers,
        cfg.ttl_sec,
        cfg.rate_ops_per_sec,
        cfg.seed,
        self_check_checksum,
        avg_astar_nodes,
        match_success_rate_pct,
        match_cas_retries,
        cell_crossings,
        end_active_drivers,
        elapsed_sec,
        total_ops,
        ops_per_sec,
        gps_ops,
        nearby_ops,
        match_ops,
        churn_ops,
        total_blackhole as i64,
        format_hist_json(&all_hist),
        format_hist_json(&gps_hist),
        format_hist_json(&nearby_hist),
        format_hist_json(&match_hist),
        format_hist_json(&churn_hist),
        user_cpu_sec,
        sys_cpu_sec,
        total_cpu_sec,
        cpu_ns_per_op,
        gc_threads_sec,
        jit_vm_threads_sec,
        worker_threads_sec,
        other_threads_sec,
        avg_rss_mib,
        peak_measured_rss_mib,
        vm_hwm_mib
    );
}
