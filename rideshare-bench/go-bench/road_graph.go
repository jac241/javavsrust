package main

import (
	"fmt"
	"math"
	"sync/atomic"
)

const (
	GridW         = 320
	GridH         = 320
	NumNodes      = GridW * GridH
	NodeStep      = float32(125.0)
	MapSize       = float32(40000.0)
	MaxExpansions = int32(8192)
	maxSpeedMps   = 22.0
)

func SplitMix64(x uint64) uint64 {
	z := x + 0x9e3779b97f4a7c15
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return z ^ (z >> 31)
}

func clampF(v, minV, maxV float32) float32 {
	if v < minV {
		return minV
	}
	if v > maxV {
		return maxV
	}
	return v
}

type PrimitiveMinHeap struct {
	nodes       []int32
	fScores     []int32
	lastPoppedF int32
}

func NewPrimitiveMinHeap(capacity int) *PrimitiveMinHeap {
	return &PrimitiveMinHeap{
		nodes:   make([]int32, 0, capacity),
		fScores: make([]int32, 0, capacity),
	}
}

func (h *PrimitiveMinHeap) Clear() {
	h.nodes = h.nodes[:0]
	h.fScores = h.fScores[:0]
}

func (h *PrimitiveMinHeap) IsEmpty() bool {
	return len(h.nodes) == 0
}

func (h *PrimitiveMinHeap) Push(node, fScore int32) {
	idx := len(h.nodes)
	h.nodes = append(h.nodes, node)
	h.fScores = append(h.fScores, fScore)
	for idx > 0 {
		parent := (idx - 1) >> 1
		parentF := h.fScores[parent]
		if fScore >= parentF {
			break
		}
		h.nodes[idx] = h.nodes[parent]
		h.fScores[idx] = parentF
		idx = parent
	}
	h.nodes[idx] = node
	h.fScores[idx] = fScore
}

func (h *PrimitiveMinHeap) PopNode() int32 {
	lastIdx := len(h.nodes) - 1
	topNode := h.nodes[0]
	h.lastPoppedF = h.fScores[0]

	moveNode := h.nodes[lastIdx]
	moveF := h.fScores[lastIdx]
	h.nodes = h.nodes[:lastIdx]
	h.fScores = h.fScores[:lastIdx]

	if lastIdx > 0 {
		idx := 0
		half := lastIdx >> 1
		for idx < half {
			child := (idx << 1) + 1
			childF := h.fScores[child]
			right := child + 1
			if right < lastIdx && h.fScores[right] < childF {
				child = right
				childF = h.fScores[right]
			}
			if moveF <= childF {
				break
			}
			h.nodes[idx] = h.nodes[child]
			h.fScores[idx] = childF
			idx = child
		}
		h.nodes[idx] = moveNode
		h.fScores[idx] = moveF
	}
	return topNode
}

type AStarWorkspace struct {
	dist       []int32
	pathDistM  []int32
	visitedGen []uint32
	heap       *PrimitiveMinHeap
	currentGen uint32
}

func NewAStarWorkspace() *AStarWorkspace {
	return &AStarWorkspace{
		dist:       make([]int32, NumNodes),
		pathDistM:  make([]int32, NumNodes),
		visitedGen: make([]uint32, NumNodes),
		heap:       NewPrimitiveMinHeap(1024),
	}
}

type RoadGraph struct {
	head           []int32
	target         []int32
	baseWeight     []int32
	edgeDistM      []int32
	nodeX          []float32
	nodeY          []float32
	trafficPermille []atomic.Uint32
}

func BuildRoadGraph(seed uint64) *RoadGraph {
	nodeX := make([]float32, NumNodes)
	nodeY := make([]float32, NumNodes)

	for r := 0; r < GridH; r++ {
		for c := 0; c < GridW; c++ {
			u := r*GridW + c
			h := SplitMix64(seed ^ (uint64(u) + 1))
			jx := (float32(h&0xFFFF)/65535.0 - 0.5) * 20.0
			jy := (float32((h>>16)&0xFFFF)/65535.0 - 0.5) * 20.0
			nodeX[u] = clampF(float32(c)*NodeStep+62.5+jx, 1.0, MapSize-1.0)
			nodeY[u] = clampF(float32(r)*NodeStep+62.5+jy, 1.0, MapSize-1.0)
		}
	}

	head := make([]int32, NumNodes+1)
	target := make([]int32, 0, NumNodes*4)
	baseWeight := make([]int32, 0, NumNodes*4)
	edgeDistM := make([]int32, 0, NumNodes*4)

	diagDr := [4]int{-1, -1, 1, 1}
	diagDc := [4]int{-1, 1, -1, 1}

	addEdge := func(u, v int, speedMps float64) {
		dx := float64(nodeX[v]) - float64(nodeX[u])
		dy := float64(nodeY[v]) - float64(nodeY[u])
		distM := math.Sqrt(dx*dx + dy*dy)
		distInt := int32(math.Round(distM))
		if distInt < 1 {
			distInt = 1
		}
		weightDs := int32(math.Round((distM / speedMps) * 10.0))
		if weightDs < 1 {
			weightDs = 1
		}
		target = append(target, int32(v))
		baseWeight = append(baseWeight, weightDs)
		edgeDistM = append(edgeDistM, distInt)
	}

	for r := 0; r < GridH; r++ {
		for c := 0; c < GridW; c++ {
			u := r*GridW + c
			head[u] = int32(len(target))

			rSpeed := 10.0
			if c%16 == 0 {
				rSpeed = 22.0
			}
			cSpeed := 10.0
			if r%16 == 0 {
				cSpeed = 22.0
			}

			if r > 0 {
				addEdge(u, (r-1)*GridW+c, rSpeed)
			}
			if r+1 < GridH {
				addEdge(u, (r+1)*GridW+c, rSpeed)
			}
			if c > 0 {
				addEdge(u, r*GridW+(c-1), cSpeed)
			}
			if c+1 < GridW {
				addEdge(u, r*GridW+(c+1), cSpeed)
			}

			if (r&7) == 0 && (c&7) == 0 {
				for d := 0; d < 4; d++ {
					nr := r + diagDr[d]
					nc := c + diagDc[d]
					if nr >= 0 && nr < GridH && nc >= 0 && nc < GridW {
						addEdge(u, nr*GridW+nc, 15.0)
					}
				}
			}
		}
	}
	head[NumNodes] = int32(len(target))

	trafficPermille := make([]atomic.Uint32, len(target))
	for i := range trafficPermille {
		trafficPermille[i].Store(1000)
	}

	return &RoadGraph{
		head:            head,
		target:          target,
		baseWeight:      baseWeight,
		edgeDistM:       edgeDistM,
		nodeX:           nodeX,
		nodeY:           nodeY,
		trafficPermille: trafficPermille,
	}
}

func (g *RoadGraph) NearestNode(x, y float32) int32 {
	c := int(x / NodeStep)
	if c < 0 {
		c = 0
	} else if c >= GridW {
		c = GridW - 1
	}
	r := int(y / NodeStep)
	if r < 0 {
		r = 0
	} else if r >= GridH {
		r = GridH - 1
	}
	return int32(r*GridW + c)
}

func (g *RoadGraph) NodePoint(node int32) GeoPoint {
	return GeoPoint{X: g.nodeX[node], Y: g.nodeY[node]}
}

func (g *RoadGraph) OutDegree(node int32) int32 {
	return g.head[node+1] - g.head[node]
}

func (g *RoadGraph) EdgeIndex(node, slot int32) int32 {
	return g.head[node] + slot
}

func (g *RoadGraph) SetTrafficPermille(edgeIdx int32, permille uint32) {
	g.trafficPermille[edgeIdx].Store(permille)
}

func (g *RoadGraph) heuristic(u, goal int32) int32 {
	dx := float64(g.nodeX[goal]) - float64(g.nodeX[u])
	dy := float64(g.nodeY[goal]) - float64(g.nodeY[u])
	return int32((math.Sqrt(dx*dx+dy*dy) / maxSpeedMps) * 10.0)
}

func (g *RoadGraph) Route(src, dst int32, ws *AStarWorkspace) RouteResult {
	if src == dst {
		return RouteResult{EtaDeciSec: 0, DistMeters: 0, NodesExpanded: 1}
	}

	gen := ws.currentGen + 1
	if gen == 0 {
		clear(ws.visitedGen)
		gen = 1
	}
	ws.currentGen = gen

	ws.visitedGen[src] = gen
	ws.dist[src] = 0
	ws.pathDistM[src] = 0
	ws.heap.Clear()
	ws.heap.Push(src, g.heuristic(src, dst))

	expanded := int32(0)
	for !ws.heap.IsEmpty() {
		u := ws.heap.PopNode()
		f := ws.heap.lastPoppedF
		curG := f - g.heuristic(u, dst)
		if curG > ws.dist[u] {
			continue
		}
		expanded++
		if u == dst {
			return RouteResult{
				EtaDeciSec:    ws.dist[dst],
				DistMeters:    ws.pathDistM[dst],
				NodesExpanded: expanded,
			}
		}
		if expanded >= MaxExpansions {
			break
		}

		startE := g.head[u]
		endE := g.head[u+1]
		baseG := ws.dist[u]
		baseD := ws.pathDistM[u]

		for e := startE; e < endE; e++ {
			v := g.target[e]
			factor := int64(g.trafficPermille[e].Load())
			w := int32((int64(g.baseWeight[e]) * factor) / 1000)
			if w < 1 {
				w = 1
			}
			ng := baseG + w
			if ws.visitedGen[v] != gen || ng < ws.dist[v] {
				ws.visitedGen[v] = gen
				ws.dist[v] = ng
				ws.pathDistM[v] = baseD + g.edgeDistM[e]
				ws.heap.Push(v, ng+g.heuristic(v, dst))
			}
		}
	}

	return RouteResult{EtaDeciSec: -1, DistMeters: 0, NodesExpanded: expanded}
}

func (g *RoadGraph) SelfCheck(seed uint64) int64 {
	ws := NewAStarWorkspace()
	var checksum int64
	for i := uint64(0); i < 20; i++ {
		h := SplitMix64(seed + 99991 + i)
		sr := int64((h&0xFFFF)%uint64(GridH-80)) + 40
		sc := int64(((h>>16)&0xFFFF)%uint64(GridW-80)) + 40
		dr := int64(((h>>32)&0xFFFF)%41) - 20
		dc := int64(((h>>48)&0xFFFF)%41) - 20
		src := int32(sr*GridW + sc)
		dst := int32((sr+dr)*GridW + (sc + dc))
		rr := g.Route(src, dst, ws)
		if rr.EtaDeciSec < 0 {
			panic(fmt.Sprintf("Self-check route unreachable for pair %d", i))
		}
		checksum += int64(rr.EtaDeciSec)*131 + int64(rr.DistMeters)
	}
	return checksum
}
