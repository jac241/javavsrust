package rideshare;

import org.eclipse.collections.impl.list.mutable.primitive.IntArrayList;
import rideshare.model.GeoPoint;
import rideshare.model.RouteResult;

import java.util.Arrays;
import java.util.concurrent.atomic.AtomicIntegerArray;

/**
 * Deterministic 320x320 CSR city road graph with lock-free live traffic weights and A* routing.
 */
public final class RoadGraph {
    public static final int GRID_W = 320;
    public static final int GRID_H = 320;
    public static final int NUM_NODES = GRID_W * GRID_H;
    public static final float NODE_STEP = 125.0f;
    public static final float MAP_SIZE = 40_000.0f;
    public static final int MAX_EXPANSIONS = 8192;
    private static final double MAX_SPEED_MPS = 22.0;

    public final int[] head;
    public final int[] target;
    public final int[] baseWeight;
    public final int[] edgeDistM;
    public final float[] nodeX;
    public final float[] nodeY;
    public final AtomicIntegerArray trafficPermille;

    public static final class AStarWorkspace {
        final int[] dist = new int[NUM_NODES];
        final int[] pathDistM = new int[NUM_NODES];
        final int[] visitedGen = new int[NUM_NODES];
        final PrimitiveMinHeap heap = new PrimitiveMinHeap(1024);
        int currentGen = 0;
    }

    private RoadGraph(
        int[] head,
        int[] target,
        int[] baseWeight,
        int[] edgeDistM,
        float[] nodeX,
        float[] nodeY
    ) {
        this.head = head;
        this.target = target;
        this.baseWeight = baseWeight;
        this.edgeDistM = edgeDistM;
        this.nodeX = nodeX;
        this.nodeY = nodeY;
        this.trafficPermille = new AtomicIntegerArray(target.length);
        for (int i = 0; i < target.length; i++) {
            this.trafficPermille.setOpaque(i, 1000);
        }
    }

    public static long splitmix64(long x) {
        long z = x + 0x9e3779b97f4a7c15L;
        z = (z ^ (z >>> 30)) * 0xbf58476d1ce4e5b9L;
        z = (z ^ (z >>> 27)) * 0x94d049bb133111ebL;
        return z ^ (z >>> 31);
    }

    private static float clampF(float v, float min, float max) {
        return Math.max(min, Math.min(max, v));
    }

    public static RoadGraph build(long seed) {
        float[] nx = new float[NUM_NODES];
        float[] ny = new float[NUM_NODES];

        for (int r = 0; r < GRID_H; r++) {
            for (int c = 0; c < GRID_W; c++) {
                int u = r * GRID_W + c;
                long h = splitmix64(seed ^ (u + 1L));
                float jx = (((float) (h & 0xFFFFL)) / 65535.0f - 0.5f) * 20.0f;
                float jy = (((float) ((h >>> 16) & 0xFFFFL)) / 65535.0f - 0.5f) * 20.0f;
                nx[u] = clampF(c * NODE_STEP + 62.5f + jx, 1.0f, MAP_SIZE - 1.0f);
                ny[u] = clampF(r * NODE_STEP + 62.5f + jy, 1.0f, MAP_SIZE - 1.0f);
            }
        }

        int[] head = new int[NUM_NODES + 1];
        IntArrayList targetList = new IntArrayList(NUM_NODES * 4);
        IntArrayList weightList = new IntArrayList(NUM_NODES * 4);
        IntArrayList distList = new IntArrayList(NUM_NODES * 4);

        final int[] diagDr = {-1, -1, 1, 1};
        final int[] diagDc = {-1, 1, -1, 1};

        for (int r = 0; r < GRID_H; r++) {
            for (int c = 0; c < GRID_W; c++) {
                int u = r * GRID_W + c;
                head[u] = targetList.size();

                if (r > 0) {
                    addEdge(u, (r - 1) * GRID_W + c, (c % 16 == 0) ? 22.0 : 10.0, nx, ny, targetList, weightList, distList);
                }
                if (r + 1 < GRID_H) {
                    addEdge(u, (r + 1) * GRID_W + c, (c % 16 == 0) ? 22.0 : 10.0, nx, ny, targetList, weightList, distList);
                }
                if (c > 0) {
                    addEdge(u, r * GRID_W + (c - 1), (r % 16 == 0) ? 22.0 : 10.0, nx, ny, targetList, weightList, distList);
                }
                if (c + 1 < GRID_W) {
                    addEdge(u, r * GRID_W + (c + 1), (r % 16 == 0) ? 22.0 : 10.0, nx, ny, targetList, weightList, distList);
                }

                if ((r & 7) == 0 && (c & 7) == 0) {
                    for (int d = 0; d < 4; d++) {
                        int nr = r + diagDr[d];
                        int nc = c + diagDc[d];
                        if (nr >= 0 && nr < GRID_H && nc >= 0 && nc < GRID_W) {
                            addEdge(u, nr * GRID_W + nc, 15.0, nx, ny, targetList, weightList, distList);
                        }
                    }
                }
            }
        }
        head[NUM_NODES] = targetList.size();

        return new RoadGraph(
            head,
            targetList.toArray(),
            weightList.toArray(),
            distList.toArray(),
            nx,
            ny
        );
    }

    private static void addEdge(
        int u,
        int v,
        double speedMps,
        float[] nx,
        float[] ny,
        IntArrayList targetList,
        IntArrayList weightList,
        IntArrayList distList
    ) {
        double dx = (double) nx[v] - (double) nx[u];
        double dy = (double) ny[v] - (double) ny[u];
        double distM = Math.sqrt(dx * dx + dy * dy);
        int distInt = Math.max(1, (int) Math.round(distM));
        int weightDs = Math.max(1, (int) Math.round((distM / speedMps) * 10.0));
        targetList.add(v);
        weightList.add(weightDs);
        distList.add(distInt);
    }

    public int nearestNode(float x, float y) {
        int c = Math.max(0, Math.min(GRID_W - 1, (int) (x / NODE_STEP)));
        int r = Math.max(0, Math.min(GRID_H - 1, (int) (y / NODE_STEP)));
        return r * GRID_W + c;
    }

    public GeoPoint nodePoint(int node) {
        return new GeoPoint(nodeX[node], nodeY[node]);
    }

    public int outDegree(int node) {
        return head[node + 1] - head[node];
    }

    public int edgeIndex(int node, int slot) {
        return head[node] + slot;
    }

    public void setTrafficPermille(int edgeIdx, int permille) {
        trafficPermille.setOpaque(edgeIdx, permille);
    }

    private int heuristic(int u, int goal) {
        double dx = (double) nodeX[goal] - (double) nodeX[u];
        double dy = (double) nodeY[goal] - (double) nodeY[u];
        return (int) ((Math.sqrt(dx * dx + dy * dy) / MAX_SPEED_MPS) * 10.0);
    }

    public RouteResult route(int src, int dst, AStarWorkspace ws) {
        if (src == dst) {
            return new RouteResult(0, 0, 1);
        }

        int gen = ws.currentGen + 1;
        if (gen == 0) {
            Arrays.fill(ws.visitedGen, 0);
            gen = 1;
        }
        ws.currentGen = gen;

        ws.visitedGen[src] = gen;
        ws.dist[src] = 0;
        ws.pathDistM[src] = 0;
        ws.heap.clear();
        ws.heap.push(src, heuristic(src, dst));

        int expanded = 0;
        while (!ws.heap.isEmpty()) {
            int u = ws.heap.popNode();
            int f = ws.heap.lastPoppedF();
            int g = f - heuristic(u, dst);
            if (g > ws.dist[u]) {
                continue;
            }
            expanded++;
            if (u == dst) {
                return new RouteResult(ws.dist[u], ws.pathDistM[u], expanded);
            }
            if (expanded >= MAX_EXPANSIONS) {
                break;
            }

            int startE = head[u];
            int endE = head[u + 1];
            int baseG = ws.dist[u];
            int baseD = ws.pathDistM[u];
            for (int e = startE; e < endE; e++) {
                int v = target[e];
                int factor = trafficPermille.getOpaque(e);
                int w = Math.max(1, (int) (((long) baseWeight[e] * (long) factor) / 1000L));
                int ng = baseG + w;
                if (ws.visitedGen[v] != gen || ng < ws.dist[v]) {
                    ws.visitedGen[v] = gen;
                    ws.dist[v] = ng;
                    ws.pathDistM[v] = baseD + edgeDistM[e];
                    ws.heap.push(v, ng + heuristic(v, dst));
                }
            }
        }
        return new RouteResult(-1, 0, expanded);
    }

    public long selfCheck(long seed) {
        AStarWorkspace ws = new AStarWorkspace();
        long checksum = 0L;
        for (int i = 0; i < 20; i++) {
            long h = splitmix64(seed + 99991L + i);
            int sr = (int) ((h & 0xFFFFL) % (GRID_H - 80)) + 40;
            int sc = (int) (((h >>> 16) & 0xFFFFL) % (GRID_W - 80)) + 40;
            int dr = (int) (((h >>> 32) & 0xFFFFL) % 41) - 20;
            int dc = (int) (((h >>> 48) & 0xFFFFL) % 41) - 20;
            int src = sr * GRID_W + sc;
            int dst = (sr + dr) * GRID_W + (sc + dc);
            RouteResult rr = route(src, dst, ws);
            if (rr.etaDeciSec() < 0) {
                throw new IllegalStateException("Self-check route unreachable for pair " + i);
            }
            checksum += (long) rr.etaDeciSec() * 131L + (long) rr.distMeters();
        }
        return checksum;
    }
}
