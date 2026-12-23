package main

import (
	"math"
	"math/rand/v2"
	"sync/atomic"
	"time"

	"github.com/puzpuzpuz/xsync/v4"
)

const (
	enRouteRingSize = 65536
	enRouteRingMask = enRouteRingSize - 1
	maxScanRadius   = 8
	alnum           = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ"
)

var hotspots = [5][3]float32{
	{20000.0, 20000.0, 3200.0},
	{8500.0, 11000.0, 2600.0},
	{29000.0, 15000.0, 2800.0},
	{16000.0, 31000.0, 2800.0},
	{31000.0, 29500.0, 2500.0},
}

var regions = [4]string{
	"metro-core",
	"metro-north",
	"metro-east",
	"metro-west",
}

type WorkerCounters struct {
	GpsTotal           uint64
	CellCrossings      uint64
	NearbyTotal        uint64
	MatchTotal         uint64
	MatchSuccess       uint64
	MatchCasRetries    uint64
	AstarNodesExpanded uint64
	AstarRoutes        uint64
	ChurnTotal         uint64
	Blackhole          uint64

	candBuf []Candidate
	top5    [5]Candidate
	top5Eta [5]int32
	astar   *AStarWorkspace
	seq     uint64
}

func NewWorkerCounters() *WorkerCounters {
	return &WorkerCounters{
		candBuf: make([]Candidate, 0, 64),
		astar:   NewAStarWorkspace(),
	}
}

type DriverPool struct {
	graph             *RoadGraph
	grid              *SpatialGrid
	drivers           *xsync.Map[uint64, *DriverState]
	activeIds         []atomic.Uint64
	nextDriverID      atomic.Uint64
	enRouteRing       []atomic.Uint64
	enRouteWriteCur   atomic.Uint64
	enRouteReadCur    atomic.Uint64
	numDrivers        int
	ttlNs             int64
	epoch             time.Time
}

func NewDriverPool(graph *RoadGraph, numDrivers int, ttlSec uint64, epoch time.Time) *DriverPool {
	p := &DriverPool{
		graph:       graph,
		grid:        NewSpatialGrid(),
		drivers:     xsync.NewMap[uint64, *DriverState](xsync.WithPresize(numDrivers * 2)),
		activeIds:   make([]atomic.Uint64, numDrivers),
		enRouteRing: make([]atomic.Uint64, enRouteRingSize),
		numDrivers:  numDrivers,
		ttlNs:       int64(ttlSec) * 1_000_000_000,
		epoch:       epoch,
	}
	p.nextDriverID.Store(uint64(numDrivers) + 1)
	return p
}

func (p *DriverPool) nowNs() int64 {
	return int64(time.Since(p.epoch))
}

func SampleLocation(rng *rand.Rand, hotspotPct int) GeoPoint {
	var x, y float32
	if rng.IntN(100) < hotspotPct {
		hs := hotspots[rng.IntN(len(hotspots))]
		u1 := rng.Float64()
		if u1 < 1e-12 {
			u1 = 1e-12
		}
		u2 := rng.Float64()
		mag := float64(hs[2]) * math.Sqrt(-2.0*math.Log(u1))
		sinA, cosA := math.Sincos(2.0 * math.Pi * u2)
		x = hs[0] + float32(mag*cosA)
		y = hs[1] + float32(mag*sinA)
	} else {
		x = 100.0 + rng.Float32()*(MapSize-200.0)
		y = 100.0 + rng.Float32()*(MapSize-200.0)
	}
	x = clampF(x, 5.0, MapSize-5.0)
	y = clampF(y, 5.0, MapSize-5.0)
	return GeoPoint{X: x, Y: y}
}

func SampleTier(rng *rand.Rand) byte {
	r := rng.IntN(100)
	if r < 70 {
		return 0
	}
	if r < 85 {
		return 1
	}
	if r < 95 {
		return 2
	}
	return 3
}

func (p *DriverPool) createDriver(driverID uint64, rng *rand.Rand, nowNs int64) *DriverState {
	loc := SampleLocation(rng, 60)
	roadNode := p.graph.NearestNode(loc.X, loc.Y)
	snapped := p.graph.NodePoint(roadNode)
	cellID := CellID(snapped.X, snapped.Y)
	tier := SampleTier(rng)
	ratingBps := int16(4600 + rng.IntN(401))

	initCrumb := Breadcrumb{
		X:              snapped.X,
		Y:              snapped.Y,
		HeadingDeciDeg: int16(rng.IntN(3600)),
		SpeedCmS:       0,
	}
	var trail [TrailLen]Breadcrumb
	for i := range trail {
		trail[i] = initCrumb
	}

	var plateBuf [10]byte
	plateBuf[0] = 'P'
	plateBuf[1] = 'L'
	plateBuf[2] = 'T'
	plateBuf[3] = '-'
	v := SplitMix64(driverID)
	for i := 4; i < 10; i++ {
		plateBuf[i] = alnum[v%uint64(len(alnum))]
		v >>= 5
	}

	return &DriverState{
		DriverID:      driverID,
		Location:      snapped,
		RoadNode:      roadNode,
		CellID:        cellID,
		Status:        StatusAvailable,
		VehicleTier:   tier,
		RatingBps:     ratingBps,
		LastUpdatedNs: nowNs,
		Trail:         trail,
		VehiclePlate:  string(plateBuf[:]),
		DriverRegion:  regions[driverID&3],
	}
}

func (p *DriverPool) InitFleet(rng *rand.Rand) {
	nowNs := p.nowNs()
	for i := 0; i < p.numDrivers; i++ {
		id := uint64(i + 1)
		st := p.createDriver(id, rng, nowNs)
		p.activeIds[i].Store(id)
		p.drivers.Store(id, st)
		p.grid.AddDriver(st.CellID, id)
	}
}

func (p *DriverPool) GpsUpdate(rng *rand.Rand, wc *WorkerCounters, measure bool) {
	slot := rng.IntN(p.numDrivers)
	driverID := p.activeIds[slot].Load()
	nowNs := p.nowNs()

	cur, ok := p.drivers.Load(driverID)
	if !ok {
		fresh := p.createDriver(driverID, rng, nowNs)
		if _, loaded := p.drivers.LoadOrStore(driverID, fresh); !loaded {
			p.grid.AddDriver(fresh.CellID, driverID)
		}
		wc.Blackhole ^= driverID
		return
	}

	curNode := cur.RoadNode
	deg := p.graph.OutDegree(curNode)
	edgeIdx := p.graph.EdgeIndex(curNode, int32(rng.IntN(int(deg))))
	nextNode := p.graph.target[edgeIdx]

	wc.seq++
	if (wc.seq & 63) == 0 {
		permille := uint32(1000 + rng.IntN(801))
		p.graph.SetTrafficPermille(edgeIdx, permille)
	}

	nextLoc := p.graph.NodePoint(nextNode)
	newCell := CellID(nextLoc.X, nextLoc.Y)
	oldCell := cur.CellID
	heading := int16(rng.IntN(3600))
	speedCmS := int16(600 + rng.IntN(1600))
	crumb := Breadcrumb{
		X:              nextLoc.X,
		Y:              nextLoc.Y,
		HeadingDeciDeg: heading,
		SpeedCmS:       speedCmS,
	}
	finishTrip := cur.Status == StatusEnRoute && rng.IntN(4) != 0

	if newCell != oldCell {
		p.grid.AddDriver(newCell, driverID)
		updated, present := p.drivers.Compute(driverID, func(existing *DriverState, loaded bool) (*DriverState, xsync.ComputeOp) {
			if !loaded || existing == nil {
				return nil, xsync.CancelOp
			}
			nextStatus := existing.Status
			if existing.Status == StatusEnRoute && finishTrip {
				nextStatus = StatusAvailable
			}
			return existing.WithMoved(nextLoc, nextNode, newCell, nextStatus, nowNs, crumb), xsync.UpdateOp
		})
		p.grid.RemoveDriver(oldCell, driverID)
		if measure {
			wc.CellCrossings++
		}
		if present && updated != nil {
			wc.Blackhole ^= uint64(updated.CellID) ^ uint64(updated.Trail[TrailLen-1].SpeedCmS)
		}
	} else {
		updated, present := p.drivers.Compute(driverID, func(existing *DriverState, loaded bool) (*DriverState, xsync.ComputeOp) {
			if !loaded || existing == nil {
				return nil, xsync.CancelOp
			}
			nextStatus := existing.Status
			if existing.Status == StatusEnRoute && finishTrip {
				nextStatus = StatusAvailable
			}
			return existing.WithMoved(nextLoc, nextNode, newCell, nextStatus, nowNs, crumb), xsync.UpdateOp
		})
		if present && updated != nil {
			wc.Blackhole ^= uint64(updated.RoadNode) ^ uint64(updated.Trail[TrailLen-1].SpeedCmS)
		}
	}
}

func (p *DriverPool) collectCandidates(
	riderLoc GeoPoint,
	tier byte,
	nowNs int64,
	stopThreshold int,
	buf []Candidate,
) []Candidate {
	buf = buf[:0]
	centerCell := CellID(riderLoc.X, riderLoc.Y)
	cr := CellRow(centerCell)
	cc := CellCol(centerCell)

	for r := 0; r <= maxScanRadius; r++ {
		minR := cr - r
		if minR < 0 {
			minR = 0
		}
		maxR := cr + r
		if maxR >= GridDim {
			maxR = GridDim - 1
		}
		minC := cc - r
		if minC < 0 {
			minC = 0
		}
		maxC := cc + r
		if maxC >= GridDim {
			maxC = GridDim - 1
		}

		for row := minR; row <= maxR; row++ {
			for col := minC; col <= maxC; col++ {
				if r > 0 && row > cr-r && row < cr+r && col > cc-r && col < cc+r {
					continue
				}
				cid := uint32((row << 7) | col)
				ids := p.grid.Snapshot(cid)
				for _, id := range ids {
					st, ok := p.drivers.Load(id)
					if !ok || st == nil || st.CellID != cid || st.Status != StatusAvailable {
						continue
					}
					if st.VehicleTier != tier || (nowNs-st.LastUpdatedNs) > p.ttlNs {
						continue
					}
					dx := float64(st.Location.X) - float64(riderLoc.X)
					dy := float64(st.Location.Y) - float64(riderLoc.Y)
					distM := float32(math.Sqrt(dx*dx + dy*dy))
					buf = append(buf, Candidate{
						DriverID:   id,
						DistMeters: distM,
						RoadNode:   st.RoadNode,
					})
					if len(buf) >= 64 {
						return buf
					}
				}
			}
		}
		if len(buf) >= stopThreshold {
			break
		}
	}
	return buf
}

func sortCandidatesByDist(buf []Candidate) {
	for i := 1; i < len(buf); i++ {
		key := buf[i]
		d := key.DistMeters
		j := i - 1
		for j >= 0 && buf[j].DistMeters > d {
			buf[j+1] = buf[j]
			j--
		}
		buf[j+1] = key
	}
}

func (p *DriverPool) NearbyQuery(riderLoc GeoPoint, tier byte, wc *WorkerCounters) {
	nowNs := p.nowNs()
	wc.candBuf = p.collectCandidates(riderLoc, tier, nowNs, 20, wc.candBuf)
	if len(wc.candBuf) > 1 {
		sortCandidatesByDist(wc.candBuf)
	}
	limit := len(wc.candBuf)
	if limit > 10 {
		limit = 10
	}
	acc := uint64(len(wc.candBuf))
	for i := 0; i < limit; i++ {
		c := wc.candBuf[i]
		acc ^= c.DriverID ^ uint64(c.RoadNode) ^ uint64(math.Float32bits(c.DistMeters))
	}
	wc.Blackhole ^= acc
}

func (p *DriverPool) MatchAndRoute(riderLoc GeoPoint, tier byte, wc *WorkerCounters, measure bool) {
	nowNs := p.nowNs()
	wc.candBuf = p.collectCandidates(riderLoc, tier, nowNs, 10, wc.candBuf)
	if len(wc.candBuf) == 0 {
		wc.Blackhole ^= 0x9e3779b9
		return
	}
	if len(wc.candBuf) > 1 {
		sortCandidatesByDist(wc.candBuf)
	}

	riderNode := p.graph.NearestNode(riderLoc.X, riderLoc.Y)
	topN := len(wc.candBuf)
	if topN > 5 {
		topN = 5
	}
	validRoutes := 0

	for i := 0; i < topN; i++ {
		cand := wc.candBuf[i]
		rr := p.graph.Route(cand.RoadNode, riderNode, wc.astar)
		if measure {
			wc.AstarRoutes++
			wc.AstarNodesExpanded += uint64(rr.NodesExpanded)
		}
		if rr.EtaDeciSec >= 0 {
			wc.top5[validRoutes] = cand
			wc.top5Eta[validRoutes] = rr.EtaDeciSec
			validRoutes++
		}
	}

	for i := 1; i < validRoutes; i++ {
		kc := wc.top5[i]
		ke := wc.top5Eta[i]
		j := i - 1
		for j >= 0 && wc.top5Eta[j] > ke {
			wc.top5[j+1] = wc.top5[j]
			wc.top5Eta[j+1] = wc.top5Eta[j]
			j--
		}
		wc.top5[j+1] = kc
		wc.top5Eta[j+1] = ke
	}

	var claimCheck uint64
	for i := 0; i < validRoutes; i++ {
		candID := wc.top5[i].DriverID
		claimed := false
		p.drivers.Compute(candID, func(existing *DriverState, loaded bool) (*DriverState, xsync.ComputeOp) {
			if loaded && existing != nil && existing.Status == StatusAvailable && (nowNs-existing.LastUpdatedNs) <= p.ttlNs {
				claimed = true
				return existing.WithStatus(StatusEnRoute, nowNs), xsync.UpdateOp
			}
			return existing, xsync.CancelOp
		})
		if claimed {
			cursor := p.enRouteWriteCur.Add(1) - 1
			p.enRouteRing[cursor&enRouteRingMask].Store(candID)
			if measure {
				wc.MatchSuccess++
			}
			claimCheck = candID ^ uint64(wc.top5Eta[i])
			break
		} else if measure {
			wc.MatchCasRetries++
		}
	}
	wc.Blackhole ^= claimCheck
}

func (p *DriverPool) PoolChurn(rng *rand.Rand, wc *WorkerCounters) {
	nowNs := p.nowNs()
	if rng.IntN(2) == 0 {
		rCur := p.enRouteReadCur.Add(1) - 1
		targetID := p.enRouteRing[rCur&enRouteRingMask].Load()
		if targetID == 0 {
			targetID = p.activeIds[rng.IntN(p.numDrivers)].Load()
		}
		updated, ok := p.drivers.Compute(targetID, func(existing *DriverState, loaded bool) (*DriverState, xsync.ComputeOp) {
			if loaded && existing != nil && existing.Status == StatusEnRoute {
				return existing.WithStatus(StatusAvailable, nowNs), xsync.UpdateOp
			}
			return existing, xsync.CancelOp
		})
		if ok && updated != nil {
			wc.Blackhole ^= updated.DriverID
		}
	} else {
		slot := rng.IntN(p.numDrivers)
		oldID := p.activeIds[slot].Load()
		newID := p.nextDriverID.Add(1) - 1
		if !p.activeIds[slot].CompareAndSwap(oldID, newID) {
			return
		}
		if removed, ok := p.drivers.LoadAndDelete(oldID); ok && removed != nil {
			p.grid.RemoveDriver(removed.CellID, oldID)
		}
		fresh := p.createDriver(newID, rng, nowNs)
		p.drivers.Store(newID, fresh)
		p.grid.AddDriver(fresh.CellID, newID)
		wc.Blackhole ^= newID
	}
}

func (p *DriverPool) SweepCells(startCell, count int) int {
	nowNs := p.nowNs()
	evicted := 0
	for i := 0; i < count; i++ {
		cid := uint32((startCell + i) & (NumCells - 1))
		ids := p.grid.Snapshot(cid)
		for _, id := range ids {
			st, ok := p.drivers.Load(id)
			if !ok || st == nil {
				p.grid.RemoveDriver(cid, id)
			} else if st.CellID == cid && (nowNs-st.LastUpdatedNs) > p.ttlNs {
				deleted := false
				p.drivers.Compute(id, func(cur *DriverState, loaded bool) (*DriverState, xsync.ComputeOp) {
					if loaded && cur != nil && cur.CellID == cid && (nowNs-cur.LastUpdatedNs) > p.ttlNs {
						deleted = true
						return nil, xsync.DeleteOp
					}
					return cur, xsync.CancelOp
				})
				if deleted {
					p.grid.RemoveDriver(cid, id)
					evicted++
				}
			}
		}
	}
	return evicted
}
