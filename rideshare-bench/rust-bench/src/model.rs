use std::sync::Arc;

pub const STATUS_AVAILABLE: u8 = 0;
pub const STATUS_EN_ROUTE: u8 = 1;
pub const TRAIL_LEN: usize = 8;

#[derive(Copy, Clone, Debug)]
pub struct GeoPoint {
    pub x: f32,
    pub y: f32,
}

#[allow(dead_code)]
#[derive(Copy, Clone, Debug)]
pub struct Breadcrumb {
    pub x: f32,
    pub y: f32,
    pub heading_deci_deg: i16,
    pub speed_cm_s: i16,
}

#[derive(Copy, Clone, Debug)]
pub struct Candidate {
    pub driver_id: u64,
    pub dist_meters: f32,
    pub road_node: u32,
}

#[derive(Copy, Clone, Debug)]
pub struct RouteResult {
    pub eta_deci_sec: i32,
    pub dist_meters: i32,
    pub nodes_expanded: i32,
}

#[derive(Clone)]
pub struct DriverState {
    pub driver_id: u64,
    pub location: GeoPoint,
    pub road_node: u32,
    pub cell_id: u32,
    pub status: u8,
    pub vehicle_tier: u8,
    pub rating_bps: i16,
    pub last_updated_ns: u64,
    pub trail: [Breadcrumb; TRAIL_LEN],
    pub vehicle_plate: Arc<str>,
    pub driver_region: Arc<str>,
}

impl DriverState {
    pub fn with_moved(
        &self,
        new_loc: GeoPoint,
        new_road_node: u32,
        new_cell_id: u32,
        new_status: u8,
        now_ns: u64,
        new_crumb: Breadcrumb,
    ) -> Self {
        let mut next_trail = self.trail;
        next_trail.copy_within(1..TRAIL_LEN, 0);
        next_trail[TRAIL_LEN - 1] = new_crumb;
        Self {
            driver_id: self.driver_id,
            location: new_loc,
            road_node: new_road_node,
            cell_id: new_cell_id,
            status: new_status,
            vehicle_tier: self.vehicle_tier,
            rating_bps: self.rating_bps,
            last_updated_ns: now_ns,
            trail: next_trail,
            vehicle_plate: Arc::clone(&self.vehicle_plate),
            driver_region: Arc::clone(&self.driver_region),
        }
    }

    pub fn with_status(&self, new_status: u8, now_ns: u64) -> Self {
        Self {
            driver_id: self.driver_id,
            location: self.location,
            road_node: self.road_node,
            cell_id: self.cell_id,
            status: new_status,
            vehicle_tier: self.vehicle_tier,
            rating_bps: self.rating_bps,
            last_updated_ns: now_ns,
            trail: self.trail,
            vehicle_plate: Arc::clone(&self.vehicle_plate),
            driver_region: Arc::clone(&self.driver_region),
        }
    }
}
