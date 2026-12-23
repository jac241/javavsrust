package main

import (
	"slices"
	"sync/atomic"
)

const (
	GridDim  = 128
	NumCells = GridDim * GridDim
	CellSize = float32(312.5)
)

// SpatialGrid is a 128x128 lock-free spatial index backed by per-cell atomic slice pointers,
// directly matching Java's AtomicReferenceArray<long[]> copy-on-write snapshot pattern.
type SpatialGrid struct {
	cells [NumCells]atomic.Pointer[[]uint64]
}

func NewSpatialGrid() *SpatialGrid {
	return &SpatialGrid{}
}

func CellID(x, y float32) uint32 {
	col := int(x / CellSize)
	if col < 0 {
		col = 0
	} else if col >= GridDim {
		col = GridDim - 1
	}
	row := int(y / CellSize)
	if row < 0 {
		row = 0
	} else if row >= GridDim {
		row = GridDim - 1
	}
	return uint32((row << 7) | col)
}

func CellRow(cellID uint32) int {
	return int(cellID >> 7)
}

func CellCol(cellID uint32) int {
	return int(cellID & 127)
}

func (g *SpatialGrid) Snapshot(cellID uint32) []uint64 {
	ptr := g.cells[cellID].Load()
	if ptr == nil {
		return nil
	}
	return *ptr
}

func (g *SpatialGrid) AddDriver(cellID uint32, driverID uint64) {
	cell := &g.cells[cellID]
	for {
		curPtr := cell.Load()
		var cur []uint64
		if curPtr != nil {
			cur = *curPtr
			if slices.Contains(cur, driverID) {
				return
			}
		}
		next := make([]uint64, len(cur)+1)
		copy(next, cur)
		next[len(cur)] = driverID
		if cell.CompareAndSwap(curPtr, &next) {
			return
		}
	}
}

func (g *SpatialGrid) RemoveDriver(cellID uint32, driverID uint64) {
	cell := &g.cells[cellID]
	for {
		curPtr := cell.Load()
		if curPtr == nil {
			return
		}
		cur := *curPtr
		pos := slices.Index(cur, driverID)
		if pos < 0 {
			return
		}
		var nextPtr *[]uint64
		if len(cur) > 1 {
			next := make([]uint64, len(cur)-1)
			copy(next[:pos], cur[:pos])
			copy(next[pos:], cur[pos+1:])
			nextPtr = &next
		}
		if cell.CompareAndSwap(curPtr, nextPtr) {
			return
		}
	}
}
