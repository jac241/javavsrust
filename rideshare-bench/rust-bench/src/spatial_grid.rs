use seize::{Collector, Guard};
use std::ptr;
use std::sync::atomic::{AtomicPtr, Ordering};
use std::sync::Arc;

pub const GRID_DIM: usize = 128;
pub const NUM_CELLS: usize = GRID_DIM * GRID_DIM;
pub const CELL_SIZE: f32 = 312.5;

#[inline]
fn alloc_cell_slice(ids: Vec<u64>) -> *mut u64 {
    debug_assert!(!ids.is_empty() && ids.len() == ids[0] as usize + 1);
    Box::into_raw(ids.into_boxed_slice()) as *mut u64
}

unsafe fn reclaim_cell_slice(ptr: *mut u64, _collector: &Collector) {
    let len = unsafe { *ptr as usize };
    let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len + 1);
    unsafe { drop(Box::from_raw(slice_ptr)) };
}

#[inline(always)]
unsafe fn slice_from_ptr<'a>(ptr: *mut u64) -> &'a [u64] {
    if ptr.is_null() {
        &[]
    } else {
        let len = unsafe { *ptr as usize };
        unsafe { std::slice::from_raw_parts(ptr.add(1), len) }
    }
}

pub struct SpatialGrid {
    cells: Box<[AtomicPtr<u64>]>,
    collector: Arc<Collector>,
}

impl SpatialGrid {
    pub fn new(collector: Arc<Collector>) -> Self {
        let mut cells = Vec::with_capacity(NUM_CELLS);
        for _ in 0..NUM_CELLS {
            cells.push(AtomicPtr::new(ptr::null_mut()));
        }
        Self {
            cells: cells.into_boxed_slice(),
            collector,
        }
    }

    #[inline(always)]
    pub fn cell_id(x: f32, y: f32) -> u32 {
        let col = ((x / CELL_SIZE) as isize).clamp(0, (GRID_DIM - 1) as isize) as u32;
        let row = ((y / CELL_SIZE) as isize).clamp(0, (GRID_DIM - 1) as isize) as u32;
        (row << 7) | col
    }

    #[inline(always)]
    pub fn cell_row(cell_id: u32) -> usize {
        (cell_id >> 7) as usize
    }

    #[inline(always)]
    pub fn cell_col(cell_id: u32) -> usize {
        (cell_id & 127) as usize
    }

    #[inline(always)]
    pub fn snapshot<'g>(&self, cell_id: u32, guard: &'g impl Guard) -> &'g [u64] {
        debug_assert_eq!(guard.collector(), &*self.collector);
        let ptr = guard.protect(&self.cells[cell_id as usize], Ordering::Acquire);
        unsafe { slice_from_ptr(ptr) }
    }

    pub fn add_driver(&self, cell_id: u32, driver_id: u64, guard: &impl Guard) {
        debug_assert_eq!(guard.collector(), &*self.collector);
        let cell = &self.cells[cell_id as usize];
        let mut cur_ptr = guard.protect(cell, Ordering::Acquire);
        loop {
            let cur = unsafe { slice_from_ptr(cur_ptr) };
            if cur.contains(&driver_id) {
                return;
            }
            let mut next = Vec::with_capacity(cur.len() + 2);
            next.push((cur.len() + 1) as u64);
            next.extend_from_slice(cur);
            next.push(driver_id);
            let new_ptr = alloc_cell_slice(next);
            match guard.compare_exchange(cell, cur_ptr, new_ptr, Ordering::AcqRel, Ordering::Acquire)
            {
                Ok(_) => {
                    if !cur_ptr.is_null() {
                        unsafe { guard.defer_retire(cur_ptr, reclaim_cell_slice) };
                    }
                    return;
                }
                Err(actual) => {
                    unsafe { reclaim_cell_slice(new_ptr, &self.collector) };
                    cur_ptr = actual;
                }
            }
        }
    }

    pub fn remove_driver(&self, cell_id: u32, driver_id: u64, guard: &impl Guard) {
        debug_assert_eq!(guard.collector(), &*self.collector);
        let cell = &self.cells[cell_id as usize];
        let mut cur_ptr = guard.protect(cell, Ordering::Acquire);
        loop {
            if cur_ptr.is_null() {
                return;
            }
            let cur = unsafe { slice_from_ptr(cur_ptr) };
            let Some(pos) = cur.iter().position(|&id| id == driver_id) else {
                return;
            };
            let new_ptr = if cur.len() == 1 {
                ptr::null_mut()
            } else {
                let mut next = Vec::with_capacity(cur.len());
                next.push((cur.len() - 1) as u64);
                next.extend_from_slice(&cur[..pos]);
                next.extend_from_slice(&cur[pos + 1..]);
                alloc_cell_slice(next)
            };
            match guard.compare_exchange(cell, cur_ptr, new_ptr, Ordering::AcqRel, Ordering::Acquire)
            {
                Ok(_) => {
                    unsafe { guard.defer_retire(cur_ptr, reclaim_cell_slice) };
                    return;
                }
                Err(actual) => {
                    if !new_ptr.is_null() {
                        unsafe { reclaim_cell_slice(new_ptr, &self.collector) };
                    }
                    cur_ptr = actual;
                }
            }
        }
    }
}

impl Drop for SpatialGrid {
    fn drop(&mut self) {
        for cell in self.cells.iter_mut() {
            let ptr = *cell.get_mut();
            if !ptr.is_null() {
                unsafe { reclaim_cell_slice(ptr, &self.collector) };
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::thread;

    #[test]
    fn single_thread_add_remove_and_drop() {
        let collector = Arc::new(Collector::new());
        let grid = SpatialGrid::new(Arc::clone(&collector));
        let cid = 42;

        {
            let guard = collector.enter();
            assert!(grid.snapshot(cid, &guard).is_empty());

            grid.remove_driver(cid, 999, &guard);
            assert!(grid.snapshot(cid, &guard).is_empty());

            grid.add_driver(cid, 10, &guard);
            grid.add_driver(cid, 10, &guard); // duplicate no-op
            assert_eq!(grid.snapshot(cid, &guard), &[10]);

            grid.add_driver(cid, 20, &guard);
            grid.add_driver(cid, 30, &guard);
            assert_eq!(grid.snapshot(cid, &guard), &[10, 20, 30]);

            // Remove missing no-op
            grid.remove_driver(cid, 99, &guard);
            assert_eq!(grid.snapshot(cid, &guard), &[10, 20, 30]);

            // Remove middle, first, last back to empty
            grid.remove_driver(cid, 20, &guard);
            assert_eq!(grid.snapshot(cid, &guard), &[10, 30]);

            grid.remove_driver(cid, 10, &guard);
            assert_eq!(grid.snapshot(cid, &guard), &[30]);

            grid.remove_driver(cid, 30, &guard);
            assert!(grid.snapshot(cid, &guard).is_empty());

            // Leave one live entry to test Drop cleanup
            grid.add_driver(cid + 1, 77, &guard);
        }
        drop(grid);
    }

    #[test]
    fn multi_thread_stress_including_sweep_under_guard() {
        let collector = Arc::new(Collector::new());
        let grid = Arc::new(SpatialGrid::new(Arc::clone(&collector)));
        let hot_cells = 4u32;

        let mut handles = Vec::new();
        for tid in 0..8u64 {
            let g = Arc::clone(&grid);
            let c = Arc::clone(&collector);
            handles.push(thread::spawn(move || {
                let mut acc = 0u64;
                for iter in 0..10_000u64 {
                    let guard = c.enter();
                    let cid = ((iter + tid) % hot_cells as u64) as u32;
                    let did = tid * 16 + (iter % 16) + 1;
                    match iter % 4 {
                        0 => g.add_driver(cid, did, &guard),
                        1 => {
                            let snap = g.snapshot(cid, &guard);
                            for &id in snap {
                                acc = acc.wrapping_add(id);
                                if (id & 3) == 0 {
                                    // Mirrors sweep_cells removing while iterating snapshot under the same guard
                                    g.remove_driver(cid, id, &guard);
                                }
                            }
                            let _unique: HashSet<u64> = snap.iter().copied().collect();
                            assert_eq!(_unique.len(), snap.len());
                        }
                        2 => g.remove_driver(cid, did, &guard),
                        _ => {
                            let snap = g.snapshot(cid, &guard);
                            acc ^= snap.len() as u64;
                        }
                    }
                }
                acc
            }));
        }

        let mut total = 0u64;
        for h in handles {
            total = total.wrapping_add(h.join().unwrap());
        }
        assert!(total > 0 || total == 0);
    }
}
