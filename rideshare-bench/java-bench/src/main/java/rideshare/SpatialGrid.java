package rideshare;

import java.util.Arrays;
import java.util.concurrent.atomic.AtomicReference;

/**
 * 128x128 lock-free spatial grid backed by per-cell AtomicReference<long[]> snapshots.
 */
public final class SpatialGrid {
    public static final int GRID_DIM = 128;
    public static final int NUM_CELLS = GRID_DIM * GRID_DIM;
    public static final float CELL_SIZE = 312.5f;
    private static final long[] EMPTY = new long[0];

    private final AtomicReference<long[]>[] cells;

    @SuppressWarnings("unchecked")
    public SpatialGrid() {
        this.cells = new AtomicReference[NUM_CELLS];
        for (int i = 0; i < NUM_CELLS; i++) {
            this.cells[i] = new AtomicReference<>(EMPTY);
        }
    }

    public static int cellId(float x, float y) {
        int col = Math.max(0, Math.min(GRID_DIM - 1, (int) (x / CELL_SIZE)));
        int row = Math.max(0, Math.min(GRID_DIM - 1, (int) (y / CELL_SIZE)));
        return (row << 7) | col;
    }

    public static int cellRow(int cellId) {
        return cellId >>> 7;
    }

    public static int cellCol(int cellId) {
        return cellId & 127;
    }

    public long[] snapshot(int cellId) {
        return cells[cellId].get();
    }

    public void addDriver(int cellId, long driverId) {
        AtomicReference<long[]> ref = cells[cellId];
        while (true) {
            long[] cur = ref.get();
            for (long id : cur) {
                if (id == driverId) {
                    return;
                }
            }
            long[] next = Arrays.copyOf(cur, cur.length + 1);
            next[cur.length] = driverId;
            if (ref.compareAndSet(cur, next)) {
                return;
            }
        }
    }

    public void removeDriver(int cellId, long driverId) {
        AtomicReference<long[]> ref = cells[cellId];
        while (true) {
            long[] cur = ref.get();
            int found = -1;
            for (int i = 0; i < cur.length; i++) {
                if (cur[i] == driverId) {
                    found = i;
                    break;
                }
            }
            if (found < 0) {
                return;
            }
            long[] next;
            if (cur.length == 1) {
                next = EMPTY;
            } else {
                next = new long[cur.length - 1];
                if (found > 0) {
                    System.arraycopy(cur, 0, next, 0, found);
                }
                if (found + 1 < cur.length) {
                    System.arraycopy(cur, found + 1, next, found, cur.length - 1 - found);
                }
            }
            if (ref.compareAndSet(cur, next)) {
                return;
            }
        }
    }
}
