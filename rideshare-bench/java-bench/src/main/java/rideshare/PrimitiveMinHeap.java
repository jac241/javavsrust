package rideshare;

import org.eclipse.collections.impl.list.mutable.primitive.IntArrayList;

/**
 * Reusable unboxed binary min-heap backed by Eclipse Collections primitive IntArrayList.
 */
public final class PrimitiveMinHeap {
    private final IntArrayList nodes;
    private final IntArrayList fScores;
    private int lastPoppedF;

    public PrimitiveMinHeap(int initialCapacity) {
        this.nodes = new IntArrayList(initialCapacity);
        this.fScores = new IntArrayList(initialCapacity);
    }

    public void clear() {
        nodes.clear();
        fScores.clear();
    }

    public boolean isEmpty() {
        return nodes.isEmpty();
    }

    public int lastPoppedF() {
        return lastPoppedF;
    }

    public void push(int node, int fScore) {
        int idx = nodes.size();
        nodes.add(node);
        fScores.add(fScore);
        while (idx > 0) {
            int parent = (idx - 1) >>> 1;
            int parentF = fScores.get(parent);
            if (fScore >= parentF) {
                break;
            }
            nodes.set(idx, nodes.get(parent));
            fScores.set(idx, parentF);
            idx = parent;
        }
        nodes.set(idx, node);
        fScores.set(idx, fScore);
    }

    public int popNode() {
        int size = nodes.size();
        int topNode = nodes.get(0);
        this.lastPoppedF = fScores.get(0);

        int lastIdx = size - 1;
        int moveNode = nodes.removeAtIndex(lastIdx);
        int moveF = fScores.removeAtIndex(lastIdx);
        if (lastIdx > 0) {
            int idx = 0;
            int half = lastIdx >>> 1;
            while (idx < half) {
                int child = (idx << 1) + 1;
                int childF = fScores.get(child);
                int right = child + 1;
                if (right < lastIdx && fScores.get(right) < childF) {
                    child = right;
                    childF = fScores.get(right);
                }
                if (moveF <= childF) {
                    break;
                }
                nodes.set(idx, nodes.get(child));
                fScores.set(idx, childF);
                idx = child;
            }
            nodes.set(idx, moveNode);
            fScores.set(idx, moveF);
        }
        return topNode;
    }
}
