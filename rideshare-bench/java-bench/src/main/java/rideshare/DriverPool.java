package rideshare;

import rideshare.model.Breadcrumb;
import rideshare.model.Candidate;
import rideshare.model.GeoPoint;
import rideshare.model.RouteResult;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicLongArray;
import java.util.random.RandomGenerator;

public final class DriverPool {
    private static final double TWO_PI = Math.PI * 2.0;
    private static final float[][] HOTSPOTS = {
        {20000.0f, 20000.0f, 3200.0f},
        {8500.0f, 11000.0f, 2600.0f},
        {29000.0f, 15000.0f, 2800.0f},
        {16000.0f, 31000.0f, 2800.0f},
        {31000.0f, 29500.0f, 2500.0f}
    };
    private static final byte[] ALNUM = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ".getBytes(StandardCharsets.US_ASCII);
    private static final byte[][] REGIONS = {
        "metro-core".getBytes(StandardCharsets.UTF_8),
        "metro-north".getBytes(StandardCharsets.UTF_8),
        "metro-east".getBytes(StandardCharsets.UTF_8),
        "metro-west".getBytes(StandardCharsets.UTF_8)
    };
    private static final int EN_ROUTE_RING_SIZE = 65536;
    private static final int EN_ROUTE_RING_MASK = EN_ROUTE_RING_SIZE - 1;
    private static final int MAX_SCAN_RADIUS = 8;

    public final RoadGraph graph;
    public final SpatialGrid grid;
    public final ConcurrentHashMap<Long, DriverState> drivers;
    public final AtomicLongArray activeIds;
    public final AtomicLong nextDriverId;
    public final AtomicLongArray enRouteRing;
    public final AtomicLong enRouteWriteCursor = new AtomicLong(0L);
    public final AtomicLong enRouteReadCursor = new AtomicLong(0L);
    public final int numDrivers;
    public final long ttlNs;

    public static final class WorkerCounters {
        public long gpsTotal;
        public long cellCrossings;
        public long nearbyTotal;
        public long matchTotal;
        public long matchSuccess;
        public long matchCasRetries;
        public long astarNodesExpanded;
        public long astarRoutes;
        public long churnTotal;
        public long blackhole;

        final Candidate[] candBuf = new Candidate[64];
        final Candidate[] top5 = new Candidate[5];
        final int[] top5Eta = new int[5];
        final RoadGraph.AStarWorkspace astar = new RoadGraph.AStarWorkspace();
        long seq;

        public void resetCounters() {
            gpsTotal = 0L;
            cellCrossings = 0L;
            nearbyTotal = 0L;
            matchTotal = 0L;
            matchSuccess = 0L;
            matchCasRetries = 0L;
            astarNodesExpanded = 0L;
            astarRoutes = 0L;
            churnTotal = 0L;
            blackhole = 0L;
        }
    }

    public DriverPool(RoadGraph graph, int numDrivers, long ttlSec) {
        this.graph = graph;
        this.grid = new SpatialGrid();
        this.numDrivers = numDrivers;
        this.ttlNs = ttlSec * 1_000_000_000L;
        this.drivers = new ConcurrentHashMap<>(numDrivers * 2, 0.75f, 64);
        this.activeIds = new AtomicLongArray(numDrivers);
        this.nextDriverId = new AtomicLong(numDrivers + 1L);
        this.enRouteRing = new AtomicLongArray(EN_ROUTE_RING_SIZE);
    }

    public static GeoPoint sampleLocation(RandomGenerator rng, int hotspotPct) {
        float x;
        float y;
        if (rng.nextInt(100) < hotspotPct) {
            float[] hs = HOTSPOTS[rng.nextInt(HOTSPOTS.length)];
            double u1 = Math.max(1e-12, rng.nextDouble());
            double u2 = rng.nextDouble();
            double mag = hs[2] * Math.sqrt(-2.0 * Math.log(u1));
            double angle = TWO_PI * u2;
            x = hs[0] + (float) (mag * Math.cos(angle));
            y = hs[1] + (float) (mag * Math.sin(angle));
        } else {
            x = 100.0f + rng.nextFloat() * (RoadGraph.MAP_SIZE - 200.0f);
            y = 100.0f + rng.nextFloat() * (RoadGraph.MAP_SIZE - 200.0f);
        }
        x = Math.max(5.0f, Math.min(RoadGraph.MAP_SIZE - 5.0f, x));
        y = Math.max(5.0f, Math.min(RoadGraph.MAP_SIZE - 5.0f, y));
        return new GeoPoint(x, y);
    }

    public static byte sampleTier(RandomGenerator rng) {
        int r = rng.nextInt(100);
        if (r < 70) return 0;
        if (r < 85) return 1;
        if (r < 95) return 2;
        return 3;
    }

    private DriverState createDriver(long driverId, RandomGenerator rng, long nowNs) {
        GeoPoint loc = sampleLocation(rng, 60);
        int roadNode = graph.nearestNode(loc.x(), loc.y());
        GeoPoint snapped = graph.nodePoint(roadNode);
        int cellId = SpatialGrid.cellId(snapped.x(), snapped.y());
        byte tier = sampleTier(rng);
        short ratingBps = (short) (4600 + rng.nextInt(401));

        Breadcrumb[] trail = new Breadcrumb[DriverState.TRAIL_LEN];
        Breadcrumb initCrumb = new Breadcrumb(snapped.x(), snapped.y(), (short) rng.nextInt(3600), (short) 0);
        for (int i = 0; i < DriverState.TRAIL_LEN; i++) {
            trail[i] = initCrumb;
        }

        byte[] plateBytes = new byte[10];
        plateBytes[0] = 'P';
        plateBytes[1] = 'L';
        plateBytes[2] = 'T';
        plateBytes[3] = '-';
        long v = RoadGraph.splitmix64(driverId);
        for (int i = 4; i < 10; i++) {
            plateBytes[i] = ALNUM[(int) (Math.floorMod(v, ALNUM.length))];
            v >>>= 5;
        }
        String plate = new String(plateBytes, StandardCharsets.UTF_8);
        String region = new String(REGIONS[(int) (driverId & 3L)], StandardCharsets.UTF_8);

        return new DriverState(
            driverId,
            snapped,
            roadNode,
            cellId,
            DriverState.STATUS_AVAILABLE,
            tier,
            ratingBps,
            nowNs,
            trail,
            plate,
            region
        );
    }

    public void initFleet(RandomGenerator rng) {
        long nowNs = System.nanoTime();
        for (int i = 0; i < numDrivers; i++) {
            long id = i + 1L;
            DriverState st = createDriver(id, rng, nowNs);
            activeIds.set(i, id);
            drivers.put(id, st);
            grid.addDriver(st.cellId, id);
        }
    }

    public void gpsUpdate(RandomGenerator rng, WorkerCounters wc, boolean measure) {
        int slot = rng.nextInt(numDrivers);
        long driverId = activeIds.getOpaque(slot);
        long nowNs = System.nanoTime();

        DriverState cur = drivers.get(driverId);
        if (cur == null) {
            DriverState fresh = createDriver(driverId, rng, nowNs);
            if (drivers.putIfAbsent(driverId, fresh) == null) {
                grid.addDriver(fresh.cellId, driverId);
            }
            wc.blackhole ^= driverId;
            return;
        }

        int curNode = cur.roadNode;
        int deg = graph.outDegree(curNode);
        int edgeIdx = graph.edgeIndex(curNode, rng.nextInt(deg));
        int nextNode = graph.target[edgeIdx];

        if ((++wc.seq & 63L) == 0L) {
            int permille = 1000 + rng.nextInt(801);
            graph.setTrafficPermille(edgeIdx, permille);
        }

        GeoPoint nextLoc = graph.nodePoint(nextNode);
        int newCell = SpatialGrid.cellId(nextLoc.x(), nextLoc.y());
        int oldCell = cur.cellId;
        short heading = (short) rng.nextInt(3600);
        short speedCmS = (short) (600 + rng.nextInt(1600));
        Breadcrumb crumb = new Breadcrumb(nextLoc.x(), nextLoc.y(), heading, speedCmS);
        boolean finishTrip = (cur.status == DriverState.STATUS_EN_ROUTE) && (rng.nextInt(4) != 0);

        if (newCell != oldCell) {
            grid.addDriver(newCell, driverId);
            DriverState updated = drivers.computeIfPresent(driverId, (k, existing) -> {
                byte nextStatus = (existing.status == DriverState.STATUS_EN_ROUTE && finishTrip)
                    ? DriverState.STATUS_AVAILABLE
                    : existing.status;
                return existing.withMoved(nextLoc, nextNode, newCell, nextStatus, nowNs, crumb);
            });
            grid.removeDriver(oldCell, driverId);
            if (measure) {
                wc.cellCrossings++;
            }
            if (updated != null) {
                wc.blackhole ^= updated.cellId ^ updated.trail[DriverState.TRAIL_LEN - 1].speedCmS();
            }
        } else {
            DriverState updated = drivers.computeIfPresent(driverId, (k, existing) -> {
                byte nextStatus = (existing.status == DriverState.STATUS_EN_ROUTE && finishTrip)
                    ? DriverState.STATUS_AVAILABLE
                    : existing.status;
                return existing.withMoved(nextLoc, nextNode, newCell, nextStatus, nowNs, crumb);
            });
            if (updated != null) {
                wc.blackhole ^= updated.roadNode ^ updated.trail[DriverState.TRAIL_LEN - 1].speedCmS();
            }
        }
    }

    private int collectCandidates(
        GeoPoint riderLoc,
        byte tier,
        long nowNs,
        int stopThreshold,
        Candidate[] buf
    ) {
        int centerCell = SpatialGrid.cellId(riderLoc.x(), riderLoc.y());
        int cr = SpatialGrid.cellRow(centerCell);
        int cc = SpatialGrid.cellCol(centerCell);
        int count = 0;

        for (int r = 0; r <= MAX_SCAN_RADIUS; r++) {
            int minR = Math.max(0, cr - r);
            int maxR = Math.min(SpatialGrid.GRID_DIM - 1, cr + r);
            int minC = Math.max(0, cc - r);
            int maxC = Math.min(SpatialGrid.GRID_DIM - 1, cc + r);

            for (int row = minR; row <= maxR; row++) {
                for (int col = minC; col <= maxC; col++) {
                    if (r > 0 && row > cr - r && row < cr + r && col > cc - r && col < cc + r) {
                        continue;
                    }
                    int cid = (row << 7) | col;
                    long[] ids = grid.snapshot(cid);
                    for (long id : ids) {
                        DriverState st = drivers.get(id);
                        if (st == null || st.cellId != cid || st.status != DriverState.STATUS_AVAILABLE) {
                            continue;
                        }
                        if (st.vehicleTier != tier || (nowNs - st.lastUpdatedNs) > ttlNs) {
                            continue;
                        }
                        float dx = st.location.x() - riderLoc.x();
                        float dy = st.location.y() - riderLoc.y();
                        float distM = (float) Math.sqrt((double) dx * dx + (double) dy * dy);
                        buf[count++] = new Candidate(id, distM, st.roadNode);
                        if (count >= buf.length) {
                            return count;
                        }
                    }
                }
            }
            if (count >= stopThreshold) {
                break;
            }
        }
        return count;
    }

    private static void sortCandidatesByDist(Candidate[] buf, int count) {
        for (int i = 1; i < count; i++) {
            Candidate key = buf[i];
            float d = key.distMeters();
            int j = i - 1;
            while (j >= 0 && buf[j].distMeters() > d) {
                buf[j + 1] = buf[j];
                j--;
            }
            buf[j + 1] = key;
        }
    }

    public void nearbyQuery(GeoPoint riderLoc, byte tier, WorkerCounters wc) {
        long nowNs = System.nanoTime();
        int count = collectCandidates(riderLoc, tier, nowNs, 20, wc.candBuf);
        if (count > 1) {
            sortCandidatesByDist(wc.candBuf, count);
        }
        int limit = Math.min(10, count);
        long acc = count;
        for (int i = 0; i < limit; i++) {
            Candidate c = wc.candBuf[i];
            acc ^= c.driverId() ^ c.roadNode() ^ Float.floatToRawIntBits(c.distMeters());
        }
        wc.blackhole ^= acc;
    }

    public void matchAndRoute(GeoPoint riderLoc, byte tier, WorkerCounters wc, boolean measure) {
        long nowNs = System.nanoTime();
        int count = collectCandidates(riderLoc, tier, nowNs, 10, wc.candBuf);
        if (count == 0) {
            wc.blackhole ^= 0x9e3779b9L;
            return;
        }
        if (count > 1) {
            sortCandidatesByDist(wc.candBuf, count);
        }

        int riderNode = graph.nearestNode(riderLoc.x(), riderLoc.y());
        int topN = Math.min(5, count);
        int validRoutes = 0;

        for (int i = 0; i < topN; i++) {
            Candidate cand = wc.candBuf[i];
            RouteResult rr = graph.route(cand.roadNode(), riderNode, wc.astar);
            if (measure) {
                wc.astarRoutes++;
                wc.astarNodesExpanded += rr.nodesExpanded();
            }
            if (rr.etaDeciSec() >= 0) {
                wc.top5[validRoutes] = cand;
                wc.top5Eta[validRoutes] = rr.etaDeciSec();
                validRoutes++;
            }
        }

        for (int i = 1; i < validRoutes; i++) {
            Candidate kc = wc.top5[i];
            int ke = wc.top5Eta[i];
            int j = i - 1;
            while (j >= 0 && wc.top5Eta[j] > ke) {
                wc.top5[j + 1] = wc.top5[j];
                wc.top5Eta[j + 1] = wc.top5Eta[j];
                j--;
            }
            wc.top5[j + 1] = kc;
            wc.top5Eta[j + 1] = ke;
        }

        long claimCheck = 0L;
        for (int i = 0; i < validRoutes; i++) {
            long candId = wc.top5[i].driverId();
            final boolean[] claimed = {false};
            drivers.computeIfPresent(candId, (k, existing) -> {
                if (existing.status == DriverState.STATUS_AVAILABLE && (nowNs - existing.lastUpdatedNs) <= ttlNs) {
                    claimed[0] = true;
                    return existing.withStatus(DriverState.STATUS_EN_ROUTE, nowNs);
                }
                return existing;
            });
            if (claimed[0]) {
                long cursor = enRouteWriteCursor.getAndIncrement();
                enRouteRing.setOpaque((int) (cursor & EN_ROUTE_RING_MASK), candId);
                if (measure) {
                    wc.matchSuccess++;
                }
                claimCheck = candId ^ wc.top5Eta[i];
                break;
            } else if (measure) {
                wc.matchCasRetries++;
            }
        }
        wc.blackhole ^= claimCheck;
    }

    public void poolChurn(RandomGenerator rng, WorkerCounters wc) {
        long nowNs = System.nanoTime();
        if (rng.nextBoolean()) {
            long rCur = enRouteReadCursor.getAndIncrement();
            long targetId = enRouteRing.getOpaque((int) (rCur & EN_ROUTE_RING_MASK));
            if (targetId <= 0L) {
                targetId = activeIds.getOpaque(rng.nextInt(numDrivers));
            }
            DriverState updated = drivers.computeIfPresent(targetId, (k, existing) -> {
                if (existing.status == DriverState.STATUS_EN_ROUTE) {
                    return existing.withStatus(DriverState.STATUS_AVAILABLE, nowNs);
                }
                return existing;
            });
            if (updated != null) {
                wc.blackhole ^= updated.driverId;
            }
        } else {
            int slot = rng.nextInt(numDrivers);
            long oldId = activeIds.getOpaque(slot);
            long newId = nextDriverId.getAndIncrement();
            if (!activeIds.compareAndSet(slot, oldId, newId)) {
                return;
            }
            DriverState removed = drivers.remove(oldId);
            if (removed != null) {
                grid.removeDriver(removed.cellId, oldId);
            }
            DriverState fresh = createDriver(newId, rng, nowNs);
            drivers.put(newId, fresh);
            grid.addDriver(fresh.cellId, newId);
            wc.blackhole ^= newId;
        }
    }

    public int sweepCells(int startCell, int count) {
        long nowNs = System.nanoTime();
        int evicted = 0;
        for (int i = 0; i < count; i++) {
            int cid = (startCell + i) & (SpatialGrid.NUM_CELLS - 1);
            long[] ids = grid.snapshot(cid);
            for (long id : ids) {
                DriverState st = drivers.get(id);
                if (st == null) {
                    grid.removeDriver(cid, id);
                } else if (st.cellId == cid && (nowNs - st.lastUpdatedNs) > ttlNs) {
                    if (drivers.remove(id, st)) {
                        grid.removeDriver(cid, id);
                        evicted++;
                    }
                }
            }
        }
        return evicted;
    }
}
