package moe.quill.nativeui;

import android.graphics.Rect;
import android.graphics.RectF;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** The text fields the app has on screen. Android can't see them, because the app draws them itself. */
public final class Fields {
    private static final int TEXT_FIELD = 8, DISABLED = 8, READ_ONLY = 32, SECRET = 64;

    static final class Node {
        long id, parent;
        float x, y, w, h;
        int role, flags;
        String label, value;

        /** Android names a field inside a view with an int. */
        int key() { return Long.hashCode(id) & Integer.MAX_VALUE; }
        boolean secret() { return (flags & SECRET) != 0; }
        boolean editable() { return role == TEXT_FIELD && (flags & (DISABLED | READ_ONLY)) == 0; }
    }

    private final Map<Long, Node> nodes = new HashMap<>();
    private long focus;

    /** Reads what `blood_ui_a11y_update` in android-host writes. */
    public void apply(byte[] change) {
        ByteBuffer in = ByteBuffer.wrap(change).order(ByteOrder.LITTLE_ENDIAN);
        int changed = in.getInt(), removed = in.getInt();
        boolean moved = in.getInt() != 0;
        long to = in.getLong();
        if (moved) focus = to;
        int text = 20 + changed * 50 + removed * 8;
        List<Node> fresh = new ArrayList<>();
        for (int i = 0; i < changed; i++) {
            Node n = new Node();
            n.id = in.getLong();
            n.parent = in.getLong();
            n.x = in.getFloat();
            n.y = in.getFloat();
            n.w = in.getFloat();
            n.h = in.getFloat();
            int label = in.getInt(), labelSize = in.getInt(), value = in.getInt(), valueSize = in.getInt();
            n.role = in.get();
            n.flags = in.get();
            if (n.role == TEXT_FIELD) {
                n.label = new String(change, text + label, labelSize, StandardCharsets.UTF_8);
                n.value = new String(change, text + value, valueSize, StandardCharsets.UTF_8);
            }
            fresh.add(n);
        }
        for (int i = 0; i < removed; i++) nodes.remove(in.getLong());
        for (Node n : fresh) nodes.put(n.id, n);
    }

    /** Fields that can be typed in, from the top down. */
    List<Node> editable() {
        List<Node> found = new ArrayList<>();
        for (Node n : nodes.values()) if (n.editable()) found.add(n);
        found.sort((a, b) -> Float.compare(bounds(a).top, bounds(b).top));
        return found;
    }
    Node focused() { return find(focus); }
    Node find(long id) {
        Node n = nodes.get(id);
        return n != null && n.editable() ? n : null;
    }
    Node at(float x, float y) {
        for (Node n : editable()) if (bounds(n).contains(x, y)) return n;
        return null;
    }
    /** The field above the first password, or null without a password. */
    static Node username(List<Node> fields) {
        Node above = null;
        for (Node n : fields) {
            if (n.secret()) return above;
            above = n;
        }
        return null;
    }
    /** In points from the window's corner. Each node only knows where it is in its parent. */
    RectF bounds(Node n) {
        float x = n.x, y = n.y;
        for (Node p = nodes.get(n.parent); p != null; p = nodes.get(p.parent)) {
            x += p.x;
            y += p.y;
        }
        return new RectF(x, y, x + n.w, y + n.h);
    }
    Rect pixels(Node n, float scale) {
        RectF at = bounds(n);
        return new Rect(Math.round(at.left * scale), Math.round(at.top * scale), Math.round(at.right * scale), Math.round(at.bottom * scale));
    }
}
