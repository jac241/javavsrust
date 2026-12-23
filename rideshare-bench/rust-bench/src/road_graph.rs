use crate::model::{GeoPoint, RouteResult};
use std::sync::atomic::{AtomicU32, Ordering};

pub const GRID_W: usize = 320;
pub const GRID_H: usize = 320;
pub const NUM_NODES: usize = GRID_W * GRID_H;
pub const NODE_STEP: f32 = 125.0;
pub const MAP_SIZE: f32 = 40_000.0;
pub const MAX_EXPANSIONS: i32 = 8192;
const MAX_SPEED_MPS: f64 = 22.0;

#[inline(always)]
pub fn splitmix64(x: u64) -> u64 {
    let mut z = x.wrapping_add(0x9e3779b97f4a7c15);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
    z ^ (z >> 31)
}

struct PrimitiveMinHeap {
    nodes: Vec<u32>,
    f_scores: Vec<i32>,
    last_popped_f: i32,
}

impl PrimitiveMinHeap {
    fn with_capacity(cap: usize) -> Self {
        Self {
            nodes: Vec::with_capacity(cap),
            f_scores: Vec::with_capacity(cap),
            last_popped_f: 0,
        }
    }

    #[inline(always)]
    fn clear(&mut self) {
        self.nodes.clear();
        self.f_scores.clear();
    }

    #[inline(always)]
    fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    #[inline(always)]
    fn push(&mut self, node: u32, f_score: i32) {
        let mut idx = self.nodes.len();
        self.nodes.push(node);
        self.f_scores.push(f_score);
        while idx > 0 {
            let parent = (idx - 1) >> 1;
            let parent_f = self.f_scores[parent];
            if f_score >= parent_f {
                break;
            }
            self.nodes[idx] = self.nodes[parent];
            self.f_scores[idx] = parent_f;
            idx = parent;
        }
        self.nodes[idx] = node;
        self.f_scores[idx] = f_score;
    }

    #[inline(always)]
    fn pop_node(&mut self) -> u32 {
        let top_node = self.nodes[0];
        self.last_popped_f = self.f_scores[0];
        let move_node = self.nodes.pop().unwrap();
        let move_f = self.f_scores.pop().unwrap();
        let len = self.nodes.len();
        if len > 0 {
            let mut idx = 0;
            let half = len >> 1;
            while idx < half {
                let mut child = (idx << 1) + 1;
                let mut child_f = self.f_scores[child];
                let right = child + 1;
                if right < len && self.f_scores[right] < child_f {
                    child = right;
                    child_f = self.f_scores[right];
                }
                if move_f <= child_f {
                    break;
                }
                self.nodes[idx] = self.nodes[child];
                self.f_scores[idx] = child_f;
                idx = child;
            }
            self.nodes[idx] = move_node;
            self.f_scores[idx] = move_f;
        }
        top_node
    }
}

pub struct AStarWorkspace {
    dist: Vec<i32>,
    path_dist_m: Vec<i32>,
    visited_gen: Vec<u32>,
    heap: PrimitiveMinHeap,
    current_gen: u32,
}

impl AStarWorkspace {
    pub fn new() -> Self {
        Self {
            dist: vec![0; NUM_NODES],
            path_dist_m: vec![0; NUM_NODES],
            visited_gen: vec![0; NUM_NODES],
            heap: PrimitiveMinHeap::with_capacity(1024),
            current_gen: 0,
        }
    }
}

pub struct RoadGraph {
    pub head: Vec<usize>,
    pub target: Vec<u32>,
    pub base_weight: Vec<i32>,
    pub edge_dist_m: Vec<i32>,
    pub node_x: Vec<f32>,
    pub node_y: Vec<f32>,
    pub traffic_permille: Vec<AtomicU32>,
}

impl RoadGraph {
    pub fn build(seed: u64) -> Self {
        let mut node_x = vec![0.0f32; NUM_NODES];
        let mut node_y = vec![0.0f32; NUM_NODES];

        for r in 0..GRID_H {
            for c in 0..GRID_W {
                let u = r * GRID_W + c;
                let h = splitmix64(seed ^ (u as u64 + 1));
                let jx = (((h & 0xFFFF) as f32) / 65535.0 - 0.5) * 20.0;
                let jy = ((((h >> 16) & 0xFFFF) as f32) / 65535.0 - 0.5) * 20.0;
                node_x[u] = (c as f32 * NODE_STEP + 62.5 + jx).clamp(1.0, MAP_SIZE - 1.0);
                node_y[u] = (r as f32 * NODE_STEP + 62.5 + jy).clamp(1.0, MAP_SIZE - 1.0);
            }
        }

        let mut head = vec![0usize; NUM_NODES + 1];
        let mut target = Vec::with_capacity(NUM_NODES * 4);
        let mut base_weight = Vec::with_capacity(NUM_NODES * 4);
        let mut edge_dist_m = Vec::with_capacity(NUM_NODES * 4);

        const DIAG_DR: [isize; 4] = [-1, -1, 1, 1];
        const DIAG_DC: [isize; 4] = [-1, 1, -1, 1];

        for r in 0..GRID_H {
            for c in 0..GRID_W {
                let u = r * GRID_W + c;
                head[u] = target.len();

                if r > 0 {
                    let v = (r - 1) * GRID_W + c;
                    let spd = if c % 16 == 0 { 22.0 } else { 10.0 };
                    Self::add_edge(u, v, spd, &node_x, &node_y, &mut target, &mut base_weight, &mut edge_dist_m);
                }
                if r + 1 < GRID_H {
                    let v = (r + 1) * GRID_W + c;
                    let spd = if c % 16 == 0 { 22.0 } else { 10.0 };
                    Self::add_edge(u, v, spd, &node_x, &node_y, &mut target, &mut base_weight, &mut edge_dist_m);
                }
                if c > 0 {
                    let v = r * GRID_W + (c - 1);
                    let spd = if r % 16 == 0 { 22.0 } else { 10.0 };
                    Self::add_edge(u, v, spd, &node_x, &node_y, &mut target, &mut base_weight, &mut edge_dist_m);
                }
                if c + 1 < GRID_W {
                    let v = r * GRID_W + (c + 1);
                    let spd = if r % 16 == 0 { 22.0 } else { 10.0 };
                    Self::add_edge(u, v, spd, &node_x, &node_y, &mut target, &mut base_weight, &mut edge_dist_m);
                }

                if (r & 7) == 0 && (c & 7) == 0 {
                    for d in 0..4 {
                        let nr = r as isize + DIAG_DR[d];
                        let nc = c as isize + DIAG_DC[d];
                        if nr >= 0 && nr < GRID_H as isize && nc >= 0 && nc < GRID_W as isize {
                            let v = (nr as usize) * GRID_W + (nc as usize);
                            Self::add_edge(u, v, 15.0, &node_x, &node_y, &mut target, &mut base_weight, &mut edge_dist_m);
                        }
                    }
                }
            }
        }
        head[NUM_NODES] = target.len();

        let traffic_permille = (0..target.len()).map(|_| AtomicU32::new(1000)).collect();

        Self {
            head,
            target,
            base_weight,
            edge_dist_m,
            node_x,
            node_y,
            traffic_permille,
        }
    }

    fn add_edge(
        u: usize,
        v: usize,
        speed_mps: f64,
        nx: &[f32],
        ny: &[f32],
        target: &mut Vec<u32>,
        base_weight: &mut Vec<i32>,
        edge_dist_m: &mut Vec<i32>,
    ) {
        let dx = nx[v] as f64 - nx[u] as f64;
        let dy = ny[v] as f64 - ny[u] as f64;
        let dist_m = (dx * dx + dy * dy).sqrt();
        let dist_int = (dist_m.round() as i32).max(1);
        let weight_ds = (((dist_m / speed_mps) * 10.0).round() as i32).max(1);
        target.push(v as u32);
        base_weight.push(weight_ds);
        edge_dist_m.push(dist_int);
    }

    #[inline(always)]
    pub fn nearest_node(&self, x: f32, y: f32) -> u32 {
        let c = ((x / NODE_STEP) as isize).clamp(0, (GRID_W - 1) as isize) as usize;
        let r = ((y / NODE_STEP) as isize).clamp(0, (GRID_H - 1) as isize) as usize;
        (r * GRID_W + c) as u32
    }

    #[inline(always)]
    pub fn node_point(&self, node: u32) -> GeoPoint {
        let idx = node as usize;
        GeoPoint {
            x: self.node_x[idx],
            y: self.node_y[idx],
        }
    }

    #[inline(always)]
    pub fn out_degree(&self, node: u32) -> usize {
        let idx = node as usize;
        self.head[idx + 1] - self.head[idx]
    }

    #[inline(always)]
    pub fn edge_index(&self, node: u32, slot: usize) -> usize {
        self.head[node as usize] + slot
    }

    #[inline(always)]
    pub fn set_traffic_permille(&self, edge_idx: usize, permille: u32) {
        self.traffic_permille[edge_idx].store(permille, Ordering::Relaxed);
    }

    #[inline(always)]
    fn heuristic(&self, u: usize, goal: usize) -> i32 {
        let dx = self.node_x[goal] as f64 - self.node_x[u] as f64;
        let dy = self.node_y[goal] as f64 - self.node_y[u] as f64;
        (((dx * dx + dy * dy).sqrt() / MAX_SPEED_MPS) * 10.0) as i32
    }

    pub fn route(&self, src: u32, dst: u32, ws: &mut AStarWorkspace) -> RouteResult {
        if src == dst {
            return RouteResult {
                eta_deci_sec: 0,
                dist_meters: 0,
                nodes_expanded: 1,
            };
        }

        let mut gen = ws.current_gen.wrapping_add(1);
        if gen == 0 {
            ws.visited_gen.fill(0);
            gen = 1;
        }
        ws.current_gen = gen;

        let src_idx = src as usize;
        let dst_idx = dst as usize;

        ws.visited_gen[src_idx] = gen;
        ws.dist[src_idx] = 0;
        ws.path_dist_m[src_idx] = 0;
        ws.heap.clear();
        ws.heap.push(src, self.heuristic(src_idx, dst_idx));

        let mut expanded = 0i32;
        while !ws.heap.is_empty() {
            let u = ws.heap.pop_node() as usize;
            let f = ws.heap.last_popped_f;
            let g = f - self.heuristic(u, dst_idx);
            if g > ws.dist[u] {
                continue;
            }
            expanded += 1;
            if u == dst_idx {
                return RouteResult {
                    eta_deci_sec: ws.dist[dst_idx],
                    dist_meters: ws.path_dist_m[dst_idx],
                    nodes_expanded: expanded,
                };
            }
            if expanded >= MAX_EXPANSIONS {
                break;
            }

            let start_e = self.head[u];
            let end_e = self.head[u + 1];
            let base_g = ws.dist[u];
            let base_d = ws.path_dist_m[u];

            for e in start_e..end_e {
                let v = self.target[e] as usize;
                let factor = self.traffic_permille[e].load(Ordering::Relaxed) as i64;
                let w = ((self.base_weight[e] as i64 * factor) / 1000) as i32;
                let w = w.max(1);
                let ng = base_g + w;
                if ws.visited_gen[v] != gen || ng < ws.dist[v] {
                    ws.visited_gen[v] = gen;
                    ws.dist[v] = ng;
                    ws.path_dist_m[v] = base_d + self.edge_dist_m[e];
                    ws.heap.push(v as u32, ng + self.heuristic(v, dst_idx));
                }
            }
        }

        RouteResult {
            eta_deci_sec: -1,
            dist_meters: 0,
            nodes_expanded: expanded,
        }
    }

    pub fn self_check(&self, seed: u64) -> i64 {
        let mut ws = AStarWorkspace::new();
        let mut checksum = 0i64;
        for i in 0..20u64 {
            let h = splitmix64(seed.wrapping_add(99991).wrapping_add(i));
            let sr = ((h & 0xFFFF) % (GRID_H as u64 - 80)) as isize + 40;
            let sc = (((h >> 16) & 0xFFFF) % (GRID_W as u64 - 80)) as isize + 40;
            let dr = (((h >> 32) & 0xFFFF) % 41) as isize - 20;
            let dc = (((h >> 48) & 0xFFFF) % 41) as isize - 20;
            let src = (sr as usize * GRID_W + sc as usize) as u32;
            let dst = ((sr + dr) as usize * GRID_W + (sc + dc) as usize) as u32;
            let rr = self.route(src, dst, &mut ws);
            assert!(rr.eta_deci_sec >= 0, "Self-check route unreachable for pair {i}");
            checksum += rr.eta_deci_sec as i64 * 131 + rr.dist_meters as i64;
        }
        checksum
    }
}
