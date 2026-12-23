#[cfg(all(feature = "jemalloc", not(target_env = "msvc")))]
#[global_allocator]
static GLOBAL: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;

use hdrhistogram::Histogram;
use moka::sync::Cache;
use rand::rngs::SmallRng;
use rand::{Rng, RngCore, SeedableRng};
use rand_distr::Zipf;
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

const HEX_CHARS: &[u8; 16] = b"0123456789abcdef";
const REGIONS: [&str; 4] = ["us-east-1", "us-west-2", "eu-west-1", "ap-south-1"];

struct SessionSnapshot {
    user_id: u64,
    tenant_id: String,
    roles: Vec<String>,
    attributes: HashMap<String, String>,
    raw_payload: Vec<u8>,
}

#[derive(Clone)]
struct Config {
    threads: usize,
    warmup_sec: u64,
    duration_sec: u64,
    capacity: u64,
    keyspace: u64,
    alpha: f64,
    ttl_sec: u64,
    rate_ops_per_sec: u64,
    seed: u64,
    variant: String,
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
            capacity: 250_000,
            keyspace: 2_000_000,
            alpha: 0.99,
            ttl_sec: 5,
            rate_ops_per_sec: 0,
            seed: 42,
            variant: if cfg!(all(feature = "jemalloc", not(target_env = "msvc"))) {
                String::from("Rust (Moka + jemalloc)")
            } else {
                String::from("Rust (Moka)")
            },
        }
    }
}

struct WorkerResult {
    all_hist: Histogram<u64>,
    get_hist: Histogram<u64>,
    insert_hist: Histogram<u64>,
    inv_hist: Histogram<u64>,
    get_total: u64,
    get_misses: u64,
    insert_total: u64,
    inv_total: u64,
    blackhole: u64,
}

#[inline(always)]
fn splitmix64(x: u64) -> u64 {
    let mut z = x.wrapping_add(0x9e3779b97f4a7c15);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
    z ^ (z >> 31)
}

#[inline(always)]
fn push_hex(out: &mut String, digits: usize, mut val: u64) {
    let mut buf = [0u8; 20];
    for i in (0..digits).rev() {
        buf[i] = HEX_CHARS[(val & 0xF) as usize];
        val >>= 4;
    }
    // SAFETY: buf[..digits] contains only ASCII hex digits.
    let s = unsafe { std::str::from_utf8_unchecked(&buf[..digits]) };
    out.push_str(s);
}

fn create_snapshot(user_id: u64, rng: &mut SmallRng, seq: u64) -> SessionSnapshot {
    let mut tenant_id = String::with_capacity(24);
    tenant_id.push_str("tenant-");
    push_hex(&mut tenant_id, 17, user_id ^ seq.wrapping_mul(0x9e3779b97f4a7c15));

    let roles = vec![
        String::from("ROLE_READ"),
        String::from("ROLE_WRITE"),
        String::from("ROLE_ADMIN"),
        String::from("ROLE_AUDIT"),
    ];

    let mut attributes = HashMap::with_capacity(6);
    attributes.insert(String::from("iss"), String::from("https://auth.example.com"));

    let mut sub_val = String::with_capacity(20);
    sub_val.push_str("usr-");
    push_hex(&mut sub_val, 16, user_id);
    attributes.insert(String::from("sub"), sub_val);

    attributes.insert(String::from("aud"), String::from("api-gateway-v2"));

    let mut jti_val = String::with_capacity(20);
    jti_val.push_str("tok-");
    push_hex(&mut jti_val, 16, rng.next_u64());
    attributes.insert(String::from("jti"), jti_val);

    attributes.insert(
        String::from("region"),
        String::from(REGIONS[(seq & 3) as usize]),
    );
    attributes.insert(String::from("scope"), String::from("read write profile"));

    let mut raw_payload = vec![0u8; 512];
    rng.fill_bytes(&mut raw_payload);

    SessionSnapshot {
        user_id,
        tenant_id,
        roles,
        attributes,
        raw_payload,
    }
}

#[inline(always)]
fn consume_snapshot(snap: &SessionSnapshot, blackhole: &mut u64) {
    let mut h = snap.user_id;
    h ^= snap.tenant_id.len() as u64;
    h ^= snap.roles[(h & 3) as usize].len() as u64;
    if let Some(sub) = snap.attributes.get("sub") {
        h ^= sub.len() as u64;
    }
    h ^= snap.raw_payload[(h & 511) as usize] as u64;
    *blackhole ^= h;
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
            "--capacity" => cfg.capacity = val.parse().expect("invalid --capacity"),
            "--keyspace" => cfg.keyspace = val.parse().expect("invalid --keyspace"),
            "--alpha" => cfg.alpha = val.parse().expect("invalid --alpha"),
            "--ttl" => cfg.ttl_sec = val.parse().expect("invalid --ttl"),
            "--rate" => cfg.rate_ops_per_sec = val.parse().expect("invalid --rate"),
            "--seed" => cfg.seed = val.parse().expect("invalid --seed"),
            "--variant" => cfg.variant = val.clone(),
            _ => panic!("Unknown argument: {flag}"),
        }
        i += 2;
    }
    cfg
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
    cache: Cache<u64, Arc<SessionSnapshot>>,
    zipf: Zipf<f64>,
    phase: Arc<AtomicU8>,
    ready_barrier: Arc<Barrier>,
    epoch: Instant,
    cfg: Config,
) -> WorkerResult {
    let thread_seed = splitmix64(cfg.seed.wrapping_add(tid as u64 + 1));
    let mut rng = SmallRng::seed_from_u64(thread_seed);

    let mut all_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut get_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut insert_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut inv_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();

    let mut seq: u64 = 0;
    let mut get_total: u64 = 0;
    let mut get_misses: u64 = 0;
    let mut insert_total: u64 = 0;
    let mut inv_total: u64 = 0;
    let mut blackhole: u64 = 0;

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
            expected_start_ns = epoch.elapsed().as_nanos() as f64 + (tid as f64 / cfg.threads as f64) * step_ns;
        }

        let rank = (rng.sample(zipf) as u64).clamp(1, cfg.keyspace);
        let key = splitmix64(rank);
        let op = rng.gen_range(0u32..100);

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

        if op < 85 {
            let mut missed = false;
            let snap = cache.get_with(key, || {
                missed = true;
                seq = seq.wrapping_add(1);
                Arc::new(create_snapshot(key, &mut rng, seq))
            });
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            consume_snapshot(&snap, &mut blackhole);
            if current_phase == PHASE_MEASURE && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                get_hist.saturating_record(clamped);
                get_total += 1;
                if missed {
                    get_misses += 1;
                }
            }
        } else if op < 95 {
            seq = seq.wrapping_add(1);
            let snap = Arc::new(create_snapshot(key, &mut rng, seq));
            let uid = snap.user_id;
            cache.insert(key, snap);
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            blackhole ^= uid;
            if current_phase == PHASE_MEASURE && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                insert_hist.saturating_record(clamped);
                insert_total += 1;
            }
        } else {
            cache.invalidate(&key);
            let elapsed_ns = if rate > 0 {
                (start_inst.elapsed().as_nanos() as u64).saturating_sub(target_offset_ns)
            } else {
                start_inst.elapsed().as_nanos() as u64
            };
            blackhole ^= key;
            if current_phase == PHASE_MEASURE && phase.load(Ordering::Relaxed) == PHASE_MEASURE {
                let clamped = elapsed_ns.max(MIN_HIST_NS);
                all_hist.saturating_record(clamped);
                inv_hist.saturating_record(clamped);
                inv_total += 1;
            }
        }
    }

    WorkerResult {
        all_hist,
        get_hist,
        insert_hist,
        inv_hist,
        get_total,
        get_misses,
        insert_total,
        inv_total,
        blackhole: black_box(blackhole),
    }
}

fn main() {
    let cfg = parse_args();

    let cache: Cache<u64, Arc<SessionSnapshot>> = Cache::builder()
        .max_capacity(cfg.capacity)
        .time_to_live(Duration::from_secs(cfg.ttl_sec))
        .build();

    let zipf = Zipf::new(cfg.keyspace, cfg.alpha).expect("valid zipf parameters");
    let phase = Arc::new(AtomicU8::new(PHASE_WARMUP));
    let ready_barrier = Arc::new(Barrier::new(cfg.threads + 1));
    let epoch = Instant::now();

    let mut handles = Vec::with_capacity(cfg.threads);
    for tid in 0..cfg.threads {
        let c = cache.clone();
        let p = Arc::clone(&phase);
        let b = Arc::clone(&ready_barrier);
        let wcfg = cfg.clone();
        let handle = thread::Builder::new()
            .name(format!("bench-worker-{tid}"))
            .spawn(move || run_worker(tid, c, zipf, p, b, epoch, wcfg))
            .expect("failed to spawn worker thread");
        handles.push(handle);
    }

    ready_barrier.wait();
    eprintln!(
        "[{}] Started {} threads (warmup={}s, duration={}s, capacity={}, keyspace={}, alpha={:.2}, ttl={}s, rate={})",
        cfg.variant,
        cfg.threads,
        cfg.warmup_sec,
        cfg.duration_sec,
        cfg.capacity,
        cfg.keyspace,
        cfg.alpha,
        cfg.ttl_sec,
        cfg.rate_ops_per_sec
    );

    if cfg.warmup_sec > 0 {
        thread::sleep(Duration::from_secs(cfg.warmup_sec));
    }

    let (start_user_cpu, start_sys_cpu) = read_proc_cpu();
    let measure_start = Instant::now();
    phase.store(PHASE_MEASURE, Ordering::Release);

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

    phase.store(PHASE_STOP, Ordering::Release);
    let elapsed_sec = measure_start.elapsed().as_secs_f64();

    let mut all_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut get_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut insert_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();
    let mut inv_hist = Histogram::<u64>::new_with_bounds(MIN_HIST_NS, MAX_HIST_NS, HIST_SIG_FIGS).unwrap();

    let mut get_ops = 0u64;
    let mut get_misses = 0u64;
    let mut insert_ops = 0u64;
    let mut inv_ops = 0u64;
    let mut total_blackhole = 0u64;

    for handle in handles {
        let res = handle.join().expect("worker thread panicked");
        all_hist.add(&res.all_hist).unwrap();
        get_hist.add(&res.get_hist).unwrap();
        insert_hist.add(&res.insert_hist).unwrap();
        inv_hist.add(&res.inv_hist).unwrap();
        get_ops += res.get_total;
        get_misses += res.get_misses;
        insert_ops += res.insert_total;
        inv_ops += res.inv_total;
        total_blackhole ^= res.blackhole;
    }

    let (end_user_cpu, end_sys_cpu) = read_proc_cpu();
    let (end_rss_mib, end_hwm_mib) = read_proc_memory_mib();
    if rss_samples == 0 && end_rss_mib > 0.0 {
        rss_sum_mib = end_rss_mib;
        peak_measured_rss_mib = end_rss_mib;
        rss_samples = 1;
    }

    cache.run_pending_tasks();
    let end_cache_size = cache.entry_count();

    let total_ops = get_ops + insert_ops + inv_ops;
    let get_hits = get_ops.saturating_sub(get_misses);
    let hit_rate_pct = if get_ops > 0 {
        (get_hits as f64 * 100.0) / get_ops as f64
    } else {
        0.0
    };
    let ops_per_sec = if elapsed_sec > 0.0 {
        total_ops as f64 / elapsed_sec
    } else {
        0.0
    };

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
         \x20 \"config\": {{\n\
         \x20   \"threads\": {},\n\
         \x20   \"warmup_sec\": {},\n\
         \x20   \"duration_sec\": {},\n\
         \x20   \"capacity\": {},\n\
         \x20   \"keyspace\": {},\n\
         \x20   \"alpha\": {:.4},\n\
         \x20   \"ttl_sec\": {},\n\
         \x20   \"target_rate_ops\": {},\n\
         \x20   \"seed\": {}\n\
         \x20 }},\n\
         \x20 \"throughput\": {{\n\
         \x20   \"elapsed_sec\": {:.6},\n\
         \x20   \"total_ops\": {},\n\
         \x20   \"ops_per_sec\": {:.2},\n\
         \x20   \"get_ops\": {},\n\
         \x20   \"get_hits\": {},\n\
         \x20   \"get_misses\": {},\n\
         \x20   \"get_hit_rate_pct\": {:.2},\n\
         \x20   \"insert_ops\": {},\n\
         \x20   \"invalidate_ops\": {},\n\
         \x20   \"end_cache_size\": {},\n\
         \x20   \"blackhole\": {}\n\
         \x20 }},\n\
         \x20 \"latency_ns\": {{\n\
         \x20   \"all\": {},\n\
         \x20   \"get\": {},\n\
         \x20   \"insert\": {},\n\
         \x20   \"invalidate\": {}\n\
         \x20 }},\n\
         \x20 \"cpu_measured\": {{\n\
         \x20   \"user_sec\": {:.4},\n\
         \x20   \"sys_sec\": {:.4},\n\
         \x20   \"total_sec\": {:.4},\n\
         \x20   \"ns_per_op\": {:.2}\n\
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
        cfg.capacity,
        cfg.keyspace,
        cfg.alpha,
        cfg.ttl_sec,
        cfg.rate_ops_per_sec,
        cfg.seed,
        elapsed_sec,
        total_ops,
        ops_per_sec,
        get_ops,
        get_hits,
        get_misses,
        hit_rate_pct,
        insert_ops,
        inv_ops,
        end_cache_size,
        total_blackhole as i64,
        format_hist_json(&all_hist),
        format_hist_json(&get_hist),
        format_hist_json(&insert_hist),
        format_hist_json(&inv_hist),
        user_cpu_sec,
        sys_cpu_sec,
        total_cpu_sec,
        cpu_ns_per_op,
        avg_rss_mib,
        peak_measured_rss_mib,
        vm_hwm_mib
    );
}
