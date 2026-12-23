use crate::model::{
    Breadcrumb, Candidate, DriverState, GeoPoint, STATUS_AVAILABLE, STATUS_EN_ROUTE, TRAIL_LEN,
};
use crate::road_graph::{splitmix64, AStarWorkspace, RoadGraph, MAP_SIZE};
use crate::spatial_grid::{SpatialGrid, GRID_DIM, NUM_CELLS};
use papaya::{HashMap, Operation};
use rand::rngs::SmallRng;
use rand::Rng;
use rustc_hash::FxBuildHasher;
use std::f64::consts::TAU;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Instant;

const HOTSPOTS: [(f32, f32, f32); 5] = [
    (20000.0, 20000.0, 3200.0),
    (8500.0, 11000.0, 2600.0),
    (29000.0, 15000.0, 2800.0),
    (16000.0, 31000.0, 2800.0),
    (31000.0, 29500.0, 2500.0),
];
const ALNUM: &[u8] = b"0123456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const REGIONS: [&str; 4] = ["metro-core", "metro-north", "metro-east", "metro-west"];
const EN_ROUTE_RING_SIZE: usize = 65536;
const EN_ROUTE_RING_MASK: usize = EN_ROUTE_RING_SIZE - 1;
const MAX_SCAN_RADIUS: isize = 8;

pub struct WorkerCounters {
    pub gps_total: u64,
    pub cell_crossings: u64,
    pub nearby_total: u64,
    pub match_total: u64,
    pub match_success: u64,
    pub match_cas_retries: u64,
    pub astar_nodes_expanded: u64,
    pub astar_routes: u64,
    pub churn_total: u64,
    pub blackhole: u64,

    cand_buf: Vec<Candidate>,
    top5: [Candidate; 5],
    top5_eta: [i32; 5],
    astar: AStarWorkspace,
    seq: u64,
}

impl WorkerCounters {
    pub fn new() -> Self {
        Self {
            gps_total: 0,
            cell_crossings: 0,
            nearby_total: 0,
            match_total: 0,
            match_success: 0,
            match_cas_retries: 0,
            astar_nodes_expanded: 0,
            astar_routes: 0,
            churn_total: 0,
            blackhole: 0,
            cand_buf: Vec::with_capacity(64),
            top5: [Candidate {
                driver_id: 0,
                dist_meters: 0.0,
                road_node: 0,
            }; 5],
            top5_eta: [0; 5],
            astar: AStarWorkspace::new(),
            seq: 0,
        }
    }
}

pub struct DriverPool {
    pub graph: RoadGraph,
    pub grid: SpatialGrid,
    pub drivers: HashMap<u64, DriverState, FxBuildHasher>,
    pub active_ids: Box<[AtomicU64]>,
    pub next_driver_id: AtomicU64,
    pub en_route_ring: Box<[AtomicU64]>,
    pub en_route_write_cursor: AtomicU64,
    pub en_route_read_cursor: AtomicU64,
    pub num_drivers: usize,
    pub ttl_ns: u64,
    pub epoch: Instant,
}

impl DriverPool {
    pub fn new(graph: RoadGraph, num_drivers: usize, ttl_sec: u64, epoch: Instant) -> Self {
        let mut active_ids = Vec::with_capacity(num_drivers);
        for _ in 0..num_drivers {
            active_ids.push(AtomicU64::new(0));
        }
        let mut en_route_ring = Vec::with_capacity(EN_ROUTE_RING_SIZE);
        for _ in 0..EN_ROUTE_RING_SIZE {
            en_route_ring.push(AtomicU64::new(0));
        }
        let collector = Arc::new(seize::Collector::new());
        let drivers = HashMap::builder()
            .capacity(num_drivers * 2)
            .hasher(FxBuildHasher)
            .shared_collector(Arc::clone(&collector))
            .build();
        Self {
            graph,
            grid: SpatialGrid::new(collector),
            drivers,
            active_ids: active_ids.into_boxed_slice(),
            next_driver_id: AtomicU64::new(num_drivers as u64 + 1),
            en_route_ring: en_route_ring.into_boxed_slice(),
            en_route_write_cursor: AtomicU64::new(0),
            en_route_read_cursor: AtomicU64::new(0),
            num_drivers,
            ttl_ns: ttl_sec * 1_000_000_000,
            epoch,
        }
    }

    #[inline(always)]
    fn now_ns(&self) -> u64 {
        self.epoch.elapsed().as_nanos() as u64
    }

    pub fn sample_location(rng: &mut SmallRng, hotspot_pct: u32) -> GeoPoint {
        let (mut x, mut y) = if rng.gen_range(0u32..100) < hotspot_pct {
            let hs = HOTSPOTS[rng.gen_range(0..HOTSPOTS.len())];
            let u1 = rng.gen::<f64>().max(1e-12);
            let u2 = rng.gen::<f64>();
            let mag = hs.2 as f64 * (-2.0 * u1.ln()).sqrt();
            let angle = TAU * u2;
            (
                hs.0 + (mag * angle.cos()) as f32,
                hs.1 + (mag * angle.sin()) as f32,
            )
        } else {
            (
                100.0 + rng.gen::<f32>() * (MAP_SIZE - 200.0),
                100.0 + rng.gen::<f32>() * (MAP_SIZE - 200.0),
            )
        };
        x = x.clamp(5.0, MAP_SIZE - 5.0);
        y = y.clamp(5.0, MAP_SIZE - 5.0);
        GeoPoint { x, y }
    }

    #[inline(always)]
    pub fn sample_tier(rng: &mut SmallRng) -> u8 {
        let r = rng.gen_range(0u32..100);
        if r < 70 {
            0
        } else if r < 85 {
            1
        } else if r < 95 {
            2
        } else {
            3
        }
    }

    fn create_driver(&self, driver_id: u64, rng: &mut SmallRng, now_ns: u64) -> DriverState {
        let loc = Self::sample_location(rng, 60);
        let road_node = self.graph.nearest_node(loc.x, loc.y);
        let snapped = self.graph.node_point(road_node);
        let cell_id = SpatialGrid::cell_id(snapped.x, snapped.y);
        let tier = Self::sample_tier(rng);
        let rating_bps = (4600 + rng.gen_range(0i16..401)) as i16;

        let init_crumb = Breadcrumb {
            x: snapped.x,
            y: snapped.y,
            heading_deci_deg: rng.gen_range(0i16..3600),
            speed_cm_s: 0,
        };
        let trail = [init_crumb; TRAIL_LEN];

        let mut plate_buf = [0u8; 10];
        plate_buf[0] = b'P';
        plate_buf[1] = b'L';
        plate_buf[2] = b'T';
        plate_buf[3] = b'-';
        let mut v = splitmix64(driver_id);
        for slot in &mut plate_buf[4..10] {
            *slot = ALNUM[(v % ALNUM.len() as u64) as usize];
            v >>= 5;
        }
        let plate_str = std::str::from_utf8(&plate_buf).unwrap();
        let vehicle_plate: Arc<str> = Arc::from(plate_str);
        let driver_region: Arc<str> = Arc::from(REGIONS[(driver_id & 3) as usize]);

        DriverState {
            driver_id,
            location: snapped,
            road_node,
            cell_id,
            status: STATUS_AVAILABLE,
            vehicle_tier: tier,
            rating_bps,
            last_updated_ns: now_ns,
            trail,
            vehicle_plate,
            driver_region,
        }
    }

    pub fn init_fleet(&self, rng: &mut SmallRng) {
        let now_ns = self.now_ns();
        let guard = self.drivers.guard();
        for i in 0..self.num_drivers {
            let id = i as u64 + 1;
            let st = self.create_driver(id, rng, now_ns);
            let cid = st.cell_id;
            self.active_ids[i].store(id, Ordering::Relaxed);
            self.drivers.insert(id, st, &guard);
            self.grid.add_driver(cid, id, &guard);
        }
    }

    pub fn gps_update(&self, rng: &mut SmallRng, wc: &mut WorkerCounters, measure: bool) {
        let slot = rng.gen_range(0..self.num_drivers);
        let driver_id = self.active_ids[slot].load(Ordering::Relaxed);
        let now_ns = self.now_ns();
        let guard = self.drivers.guard();

        let Some(cur) = self.drivers.get(&driver_id, &guard) else {
            let fresh = self.create_driver(driver_id, rng, now_ns);
            let cid = fresh.cell_id;
            if self.drivers.try_insert(driver_id, fresh, &guard).is_ok() {
                self.grid.add_driver(cid, driver_id, &guard);
            }
            wc.blackhole ^= driver_id;
            return;
        };

        let cur_node = cur.road_node;
        let deg = self.graph.out_degree(cur_node);
        let edge_idx = self.graph.edge_index(cur_node, rng.gen_range(0..deg));
        let next_node = self.graph.target[edge_idx];

        wc.seq = wc.seq.wrapping_add(1);
        if (wc.seq & 63) == 0 {
            let permille = 1000 + rng.gen_range(0u32..801);
            self.graph.set_traffic_permille(edge_idx, permille);
        }

        let next_loc = self.graph.node_point(next_node);
        let new_cell = SpatialGrid::cell_id(next_loc.x, next_loc.y);
        let old_cell = cur.cell_id;
        let heading = rng.gen_range(0i16..3600);
        let speed_cm_s = rng.gen_range(600i16..2200);
        let crumb = Breadcrumb {
            x: next_loc.x,
            y: next_loc.y,
            heading_deci_deg: heading,
            speed_cm_s,
        };
        let finish_trip = cur.status == STATUS_EN_ROUTE && rng.gen_range(0u32..4) != 0;

        if new_cell != old_cell {
            self.grid.add_driver(new_cell, driver_id, &guard);
            let res = self.drivers.compute(
                driver_id,
                |entry| match entry {
                    Some((_, existing)) => {
                        let next_status = if existing.status == STATUS_EN_ROUTE && finish_trip {
                            STATUS_AVAILABLE
                        } else {
                            existing.status
                        };
                        Operation::Insert(existing.with_moved(
                            next_loc,
                            next_node,
                            new_cell,
                            next_status,
                            now_ns,
                            crumb,
                        ))
                    }
                    None => Operation::Abort(()),
                },
                &guard,
            );
            self.grid.remove_driver(old_cell, driver_id, &guard);
            if measure {
                wc.cell_crossings += 1;
            }
            if let papaya::Compute::Updated { new, .. } = res {
                wc.blackhole ^= (new.1.cell_id as u64)
                    ^ (new.1.trail[TRAIL_LEN - 1].speed_cm_s as u64);
            }
        } else {
            let res = self.drivers.compute(
                driver_id,
                |entry| match entry {
                    Some((_, existing)) => {
                        let next_status = if existing.status == STATUS_EN_ROUTE && finish_trip {
                            STATUS_AVAILABLE
                        } else {
                            existing.status
                        };
                        Operation::Insert(existing.with_moved(
                            next_loc,
                            next_node,
                            new_cell,
                            next_status,
                            now_ns,
                            crumb,
                        ))
                    }
                    None => Operation::Abort(()),
                },
                &guard,
            );
            if let papaya::Compute::Updated { new, .. } = res {
                wc.blackhole ^= (new.1.road_node as u64)
                    ^ (new.1.trail[TRAIL_LEN - 1].speed_cm_s as u64);
            }
        }
    }

    fn collect_candidates(
        &self,
        rider_loc: GeoPoint,
        tier: u8,
        now_ns: u64,
        stop_threshold: usize,
        buf: &mut Vec<Candidate>,
    ) {
        buf.clear();
        let center_cell = SpatialGrid::cell_id(rider_loc.x, rider_loc.y);
        let cr = SpatialGrid::cell_row(center_cell) as isize;
        let cc = SpatialGrid::cell_col(center_cell) as isize;
        let max_dim = (GRID_DIM - 1) as isize;
        let guard = self.drivers.guard();

        for r in 0..=MAX_SCAN_RADIUS {
            let min_r = (cr - r).max(0);
            let max_r = (cr + r).min(max_dim);
            let min_c = (cc - r).max(0);
            let max_c = (cc + r).min(max_dim);

            for row in min_r..=max_r {
                for col in min_c..=max_c {
                    if r > 0 && row > cr - r && row < cr + r && col > cc - r && col < cc + r {
                        continue;
                    }
                    let cid = ((row as u32) << 7) | (col as u32);
                    let ids = self.grid.snapshot(cid, &guard);
                    for &id in ids.iter() {
                        let Some(st) = self.drivers.get(&id, &guard) else {
                            continue;
                        };
                        if st.cell_id != cid || st.status != STATUS_AVAILABLE || st.vehicle_tier != tier {
                            continue;
                        }
                        if now_ns.saturating_sub(st.last_updated_ns) > self.ttl_ns {
                            continue;
                        }
                        let dx = st.location.x - rider_loc.x;
                        let dy = st.location.y - rider_loc.y;
                        let dist_m = ((dx as f64) * (dx as f64) + (dy as f64) * (dy as f64)).sqrt() as f32;
                        buf.push(Candidate {
                            driver_id: id,
                            dist_meters: dist_m,
                            road_node: st.road_node,
                        });
                        if buf.len() >= 64 {
                            return;
                        }
                    }
                }
            }
            if buf.len() >= stop_threshold {
                break;
            }
        }
    }

    #[inline(always)]
    fn sort_candidates_by_dist(buf: &mut [Candidate]) {
        for i in 1..buf.len() {
            let key = buf[i];
            let d = key.dist_meters;
            let mut j = i;
            while j > 0 && buf[j - 1].dist_meters > d {
                buf[j] = buf[j - 1];
                j -= 1;
            }
            buf[j] = key;
        }
    }

    pub fn nearby_query(&self, rider_loc: GeoPoint, tier: u8, wc: &mut WorkerCounters) {
        let now_ns = self.now_ns();
        self.collect_candidates(rider_loc, tier, now_ns, 20, &mut wc.cand_buf);
        if wc.cand_buf.len() > 1 {
            Self::sort_candidates_by_dist(&mut wc.cand_buf);
        }
        let limit = wc.cand_buf.len().min(10);
        let mut acc = wc.cand_buf.len() as u64;
        for c in &wc.cand_buf[..limit] {
            acc ^= c.driver_id ^ (c.road_node as u64) ^ (c.dist_meters.to_bits() as u64);
        }
        wc.blackhole ^= acc;
    }

    pub fn match_and_route(
        &self,
        rider_loc: GeoPoint,
        tier: u8,
        wc: &mut WorkerCounters,
        measure: bool,
    ) {
        let now_ns = self.now_ns();
        self.collect_candidates(rider_loc, tier, now_ns, 10, &mut wc.cand_buf);
        if wc.cand_buf.is_empty() {
            wc.blackhole ^= 0x9e3779b9;
            return;
        }
        if wc.cand_buf.len() > 1 {
            Self::sort_candidates_by_dist(&mut wc.cand_buf);
        }

        let rider_node = self.graph.nearest_node(rider_loc.x, rider_loc.y);
        let top_n = wc.cand_buf.len().min(5);
        let mut valid_routes = 0usize;

        for i in 0..top_n {
            let cand = wc.cand_buf[i];
            let rr = self.graph.route(cand.road_node, rider_node, &mut wc.astar);
            if measure {
                wc.astar_routes += 1;
                wc.astar_nodes_expanded += rr.nodes_expanded as u64;
            }
            if rr.eta_deci_sec >= 0 {
                wc.top5[valid_routes] = cand;
                wc.top5_eta[valid_routes] = rr.eta_deci_sec;
                valid_routes += 1;
            }
        }

        for i in 1..valid_routes {
            let kc = wc.top5[i];
            let ke = wc.top5_eta[i];
            let mut j = i;
            while j > 0 && wc.top5_eta[j - 1] > ke {
                wc.top5[j] = wc.top5[j - 1];
                wc.top5_eta[j] = wc.top5_eta[j - 1];
                j -= 1;
            }
            wc.top5[j] = kc;
            wc.top5_eta[j] = ke;
        }

        let map = self.drivers.pin();
        let mut claim_check = 0u64;
        for i in 0..valid_routes {
            let cand_id = wc.top5[i].driver_id;
            let res = map.compute(cand_id, |entry| match entry {
                Some((_, existing))
                    if existing.status == STATUS_AVAILABLE
                        && now_ns.saturating_sub(existing.last_updated_ns) <= self.ttl_ns =>
                {
                    Operation::Insert(existing.with_status(STATUS_EN_ROUTE, now_ns))
                }
                _ => Operation::Abort(()),
            });
            if matches!(res, papaya::Compute::Updated { .. }) {
                let cursor = self.en_route_write_cursor.fetch_add(1, Ordering::Relaxed);
                self.en_route_ring[cursor as usize & EN_ROUTE_RING_MASK]
                    .store(cand_id, Ordering::Relaxed);
                if measure {
                    wc.match_success += 1;
                }
                claim_check = cand_id ^ (wc.top5_eta[i] as u64);
                break;
            } else if measure {
                wc.match_cas_retries += 1;
            }
        }
        wc.blackhole ^= claim_check;
    }

    pub fn pool_churn(&self, rng: &mut SmallRng, wc: &mut WorkerCounters) {
        let now_ns = self.now_ns();
        let guard = self.drivers.guard();
        if rng.gen_bool(0.5) {
            let r_cur = self.en_route_read_cursor.fetch_add(1, Ordering::Relaxed);
            let mut target_id =
                self.en_route_ring[r_cur as usize & EN_ROUTE_RING_MASK].load(Ordering::Relaxed);
            if target_id == 0 {
                let slot = rng.gen_range(0..self.num_drivers);
                target_id = self.active_ids[slot].load(Ordering::Relaxed);
            }
            let res = self.drivers.compute(
                target_id,
                |entry| match entry {
                    Some((_, existing)) if existing.status == STATUS_EN_ROUTE => {
                        Operation::Insert(existing.with_status(STATUS_AVAILABLE, now_ns))
                    }
                    _ => Operation::Abort(()),
                },
                &guard,
            );
            if matches!(res, papaya::Compute::Updated { .. }) {
                wc.blackhole ^= target_id;
            }
        } else {
            let slot = rng.gen_range(0..self.num_drivers);
            let old_id = self.active_ids[slot].load(Ordering::Relaxed);
            let new_id = self.next_driver_id.fetch_add(1, Ordering::Relaxed);
            if self.active_ids[slot]
                .compare_exchange(old_id, new_id, Ordering::AcqRel, Ordering::Relaxed)
                .is_err()
            {
                return;
            }
            if let Some(removed) = self.drivers.remove(&old_id, &guard) {
                self.grid.remove_driver(removed.cell_id, old_id, &guard);
            }
            let fresh = self.create_driver(new_id, rng, now_ns);
            let cid = fresh.cell_id;
            self.drivers.insert(new_id, fresh, &guard);
            self.grid.add_driver(cid, new_id, &guard);
            wc.blackhole ^= new_id;
        }
    }

    pub fn sweep_cells(&self, start_cell: usize, count: usize) -> usize {
        let now_ns = self.now_ns();
        let guard = self.drivers.guard();
        let mut evicted = 0usize;
        for i in 0..count {
            let cid = ((start_cell + i) & (NUM_CELLS - 1)) as u32;
            let ids = self.grid.snapshot(cid, &guard);
            for &id in ids.iter() {
                match self.drivers.get(&id, &guard) {
                    None => {
                        self.grid.remove_driver(cid, id, &guard);
                    }
                    Some(st)
                        if st.cell_id == cid
                            && now_ns.saturating_sub(st.last_updated_ns) > self.ttl_ns =>
                    {
                        let res = self.drivers.compute(
                            id,
                            |entry| match entry {
                                Some((_, cur))
                                    if cur.cell_id == cid
                                        && now_ns.saturating_sub(cur.last_updated_ns) > self.ttl_ns =>
                                {
                                    Operation::Remove
                                }
                                _ => Operation::Abort(()),
                            },
                            &guard,
                        );
                        if matches!(res, papaya::Compute::Removed(..)) {
                            self.grid.remove_driver(cid, id, &guard);
                            evicted += 1;
                        }
                    }
                    Some(_) => {}
                }
            }
        }
        evicted
    }
}
