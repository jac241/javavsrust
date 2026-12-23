package main

const (
	StatusAvailable byte = 0
	StatusEnRoute   byte = 1
	TrailLen             = 8
)

type GeoPoint struct {
	X float32
	Y float32
}

type Breadcrumb struct {
	X              float32
	Y              float32
	HeadingDeciDeg int16
	SpeedCmS       int16
}

type Candidate struct {
	DriverID   uint64
	DistMeters float32
	RoadNode   int32
}

type RouteResult struct {
	EtaDeciSec    int32
	DistMeters    int32
	NodesExpanded int32
}

// DriverState is treated as immutable after publication to xsync.Map so lock-free readers
// observe consistent snapshots until Go's GC reclaims superseded versions.
type DriverState struct {
	DriverID      uint64
	Location      GeoPoint
	RoadNode      int32
	CellID        uint32
	Status        byte
	VehicleTier   byte
	RatingBps     int16
	LastUpdatedNs int64
	Trail         [TrailLen]Breadcrumb
	VehiclePlate  string
	DriverRegion  string
}

func (d *DriverState) WithMoved(
	newLoc GeoPoint,
	newRoadNode int32,
	newCellID uint32,
	newStatus byte,
	nowNs int64,
	newCrumb Breadcrumb,
) *DriverState {
	next := *d
	copy(next.Trail[:TrailLen-1], d.Trail[1:])
	next.Trail[TrailLen-1] = newCrumb
	next.Location = newLoc
	next.RoadNode = newRoadNode
	next.CellID = newCellID
	next.Status = newStatus
	next.LastUpdatedNs = nowNs
	return &next
}

func (d *DriverState) WithStatus(newStatus byte, nowNs int64) *DriverState {
	next := *d
	next.Status = newStatus
	next.LastUpdatedNs = nowNs
	return &next
}
