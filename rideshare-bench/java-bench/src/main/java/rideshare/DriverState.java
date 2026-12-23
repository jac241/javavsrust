package rideshare;

import rideshare.model.Breadcrumb;
import rideshare.model.GeoPoint;

public final class DriverState {
    public static final byte STATUS_AVAILABLE = 0;
    public static final byte STATUS_EN_ROUTE = 1;

    public static final int TRAIL_LEN = 8;

    public final long driverId;
    public final GeoPoint location;
    public final int roadNode;
    public final int cellId;
    public final byte status;
    public final byte vehicleTier;
    public final short ratingBps;
    public final long lastUpdatedNs;
    public final Breadcrumb[] trail;
    public final String vehiclePlate;
    public final String driverRegion;

    public DriverState(
        long driverId,
        GeoPoint location,
        int roadNode,
        int cellId,
        byte status,
        byte vehicleTier,
        short ratingBps,
        long lastUpdatedNs,
        Breadcrumb[] trail,
        String vehiclePlate,
        String driverRegion
    ) {
        this.driverId = driverId;
        this.location = location;
        this.roadNode = roadNode;
        this.cellId = cellId;
        this.status = status;
        this.vehicleTier = vehicleTier;
        this.ratingBps = ratingBps;
        this.lastUpdatedNs = lastUpdatedNs;
        this.trail = trail;
        this.vehiclePlate = vehiclePlate;
        this.driverRegion = driverRegion;
    }

    public DriverState withMoved(
        GeoPoint newLoc,
        int newRoadNode,
        int newCellId,
        byte newStatus,
        long nowNs,
        Breadcrumb newCrumb
    ) {
        Breadcrumb[] nextTrail = new Breadcrumb[TRAIL_LEN];
        System.arraycopy(this.trail, 1, nextTrail, 0, TRAIL_LEN - 1);
        nextTrail[TRAIL_LEN - 1] = newCrumb;
        return new DriverState(
            this.driverId,
            newLoc,
            newRoadNode,
            newCellId,
            newStatus,
            this.vehicleTier,
            this.ratingBps,
            nowNs,
            nextTrail,
            this.vehiclePlate,
            this.driverRegion
        );
    }

    public DriverState withStatus(byte newStatus, long nowNs) {
        return new DriverState(
            this.driverId,
            this.location,
            this.roadNode,
            this.cellId,
            newStatus,
            this.vehicleTier,
            this.ratingBps,
            nowNs,
            this.trail,
            this.vehiclePlate,
            this.driverRegion
        );
    }
}
