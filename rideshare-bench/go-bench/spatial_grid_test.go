package main

import (
	"math/rand/v2"
	"slices"
	"sync"
	"testing"
	"time"
)

func TestRoadGraphSelfCheckParity(t *testing.T) {
	graph := BuildRoadGraph(42)
	got := graph.SelfCheck(42)
	const want int64 = 4135016
	if got != want {
		t.Fatalf("SelfCheck(42) = %d, want %d", got, want)
	}
}

func TestSpatialGridSingleThread(t *testing.T) {
	grid := NewSpatialGrid()
	const cid uint32 = 42

	if snap := grid.Snapshot(cid); len(snap) != 0 {
		t.Fatalf("expected empty snapshot, got %v", snap)
	}

	grid.RemoveDriver(cid, 999)
	grid.AddDriver(cid, 10)
	grid.AddDriver(cid, 10) // duplicate no-op
	if got := grid.Snapshot(cid); !slices.Equal(got, []uint64{10}) {
		t.Fatalf("got %v, want [10]", got)
	}

	grid.AddDriver(cid, 20)
	grid.AddDriver(cid, 30)
	if got := grid.Snapshot(cid); !slices.Equal(got, []uint64{10, 20, 30}) {
		t.Fatalf("got %v, want [10 20 30]", got)
	}

	grid.RemoveDriver(cid, 99) // missing no-op
	grid.RemoveDriver(cid, 20)
	if got := grid.Snapshot(cid); !slices.Equal(got, []uint64{10, 30}) {
		t.Fatalf("got %v, want [10 30]", got)
	}

	grid.RemoveDriver(cid, 10)
	if got := grid.Snapshot(cid); !slices.Equal(got, []uint64{30}) {
		t.Fatalf("got %v, want [30]", got)
	}

	grid.RemoveDriver(cid, 30)
	if got := grid.Snapshot(cid); len(got) != 0 {
		t.Fatalf("expected empty after removing last element, got %v", got)
	}
}

func TestSpatialGridAndPoolConcurrentRace(t *testing.T) {
	grid := NewSpatialGrid()
	const hotCells = 4
	var wg sync.WaitGroup
	for gid := 0; gid < 8; gid++ {
		wg.Add(1)
		go func(tid uint64) {
			defer wg.Done()
			var acc uint64
			for iter := uint64(0); iter < 4000; iter++ {
				cid := uint32((iter + tid) % hotCells)
				did := tid*16 + (iter % 16) + 1
				switch iter % 4 {
				case 0:
					grid.AddDriver(cid, did)
				case 1:
					snap := grid.Snapshot(cid)
					for _, id := range snap {
						acc += id
						if (id & 3) == 0 {
							grid.RemoveDriver(cid, id)
						}
					}
				case 2:
					grid.RemoveDriver(cid, did)
				default:
					acc ^= uint64(len(grid.Snapshot(cid)))
				}
			}
			if acc == ^uint64(0) {
				t.Log(acc)
			}
		}(uint64(gid))
	}
	wg.Wait()

	graph := BuildRoadGraph(42)
	pool := NewDriverPool(graph, 512, 10, time.Now())
	initRng := rand.New(rand.NewPCG(1, 2))
	pool.InitFleet(initRng)

	var pwg sync.WaitGroup
	for gid := 0; gid < 8; gid++ {
		pwg.Add(1)
		go func(id uint64) {
			defer pwg.Done()
			rng := rand.New(rand.NewPCG(id+1, id+100))
			wc := NewWorkerCounters()
			for i := 0; i < 500; i++ {
				switch i % 4 {
				case 0:
					pool.GpsUpdate(rng, wc, true)
				case 1:
					pool.NearbyQuery(SampleLocation(rng, 70), SampleTier(rng), wc)
				case 2:
					pool.MatchAndRoute(SampleLocation(rng, 70), SampleTier(rng), wc, true)
				case 3:
					pool.PoolChurn(rng, wc)
				}
			}
		}(uint64(gid))
	}
	pwg.Wait()
}
