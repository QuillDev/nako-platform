package moe.quill.nativeui;

import android.content.ClipboardManager;
import android.graphics.Rect;
import android.view.ActionMode;
import android.view.HapticFeedbackConstants;
import android.view.Menu;
import android.view.MenuItem;
import android.view.View;

/** Android's own Cut, Copy, Paste and Select all for a text field the app draws. Only for the UI thread. */
public final class FieldMenu {
    /** Takes the host's events. */
    public interface Events { void send(int kind, int mods, int a, int b); }

    private final View view;
    private final Fields fields;
    private final Events events;
    /** Runs after the text or the selection changed without the keyboard. */
    private final Runnable edited;
    private ActionMode menu;
    /** The field under the finger when it went down. The page can move once the keyboard opens. */
    private Fields.Node pressed;

    public FieldMenu(View view, Fields fields, Events events, Runnable edited) {
        this.view = view;
        this.fields = fields;
        this.events = events;
        this.edited = edited;
    }

    /** A finger went down. `scale` is pixels a point. */
    public void press(float x, float y, float scale) {
        pressed = fields.at(x / scale, y / scale);
        close();
    }

    /** The finger stayed there. Selects the word under it and opens the menu, or returns false when it isn't on a field. */
    public boolean hold(float x, float y, float scale) {
        Fields.Node field = pressed == null ? null : fields.find(pressed.id);
        if (field == null) return false;
        int a = Math.round(x * 16 / scale), b = Math.round(y * 16 / scale);
        // Drops the press so far, so exactly two are counted.
        events.send(12, 0, 0, 0);
        for (int i = 0; i < 2; i++) {
            events.send(4, 0, a, b);
            events.send(5, 0, a, b);
        }
        view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
        edited.run();
        open(field, scale);
        return true;
    }

    public void close() { if (menu != null) menu.finish(); }
    /** The fields may have moved. */
    public void moved() { if (menu != null) menu.invalidateContentRect(); }

    /** Presses a key with Ctrl, which edits the focused field. */
    private void shortcut(char key) { events.send(7, 1, key, 0); }

    private void open(Fields.Node field, float scale) {
        menu = view.startActionMode(new ActionMode.Callback2() {
            private boolean all;
            @Override public boolean onCreateActionMode(ActionMode mode, Menu items) { return true; }
            @Override public boolean onPrepareActionMode(ActionMode mode, Menu items) {
                items.clear();
                boolean empty = field.value.isEmpty();
                if (!empty && !field.secret()) {
                    items.add(0, android.R.id.cut, 0, android.R.string.cut);
                    items.add(0, android.R.id.copy, 1, android.R.string.copy);
                }
                if (view.getContext().getSystemService(ClipboardManager.class).hasPrimaryClip())
                    items.add(0, android.R.id.paste, 2, android.R.string.paste);
                if (!empty && !all) items.add(0, android.R.id.selectAll, 3, android.R.string.selectAll);
                return true;
            }
            @Override public boolean onActionItemClicked(ActionMode mode, MenuItem item) {
                int id = item.getItemId();
                if (id == android.R.id.selectAll) {
                    shortcut('a');
                    all = true;
                    mode.invalidate();
                } else {
                    shortcut(id == android.R.id.paste ? 'v' : id == android.R.id.cut ? 'x' : 'c');
                    mode.finish();
                }
                edited.run();
                return true;
            }
            @Override public void onDestroyActionMode(ActionMode mode) { menu = null; }
            @Override public void onGetContentRect(ActionMode mode, View on, Rect out) {
                Fields.Node now = fields.find(field.id);
                out.set(fields.pixels(now == null ? field : now, scale));
            }
        }, ActionMode.TYPE_FLOATING);
    }
}
