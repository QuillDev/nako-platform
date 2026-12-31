package moe.quill.nativeui;

import android.graphics.Insets;
import android.os.Build;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowInsetsAnimation;

import java.util.List;

/**
 * Keeps a view clear of the status bar and the notch, and says how much of its bottom the gesture bar and the keyboard cover.
 * The view runs behind the gesture bar, so a sheet can reach the edge of the screen.
 * Padding it for the keyboard too would resize the window inside, and Android stretches the last frame until the next one is drawn.
 * For an edge-to-edge activity with `adjustResize`.
 */
public final class KeyboardRoom {
    /** Takes both in points, on each frame while the keyboard slides. `keyboard` is what it covers above `bar`. */
    public interface Covered { void points(float keyboard, float bar); }

    private final View root;
    private final Covered covered;
    private boolean sliding;

    private KeyboardRoom(View root, Covered covered) {
        this.root = root;
        this.covered = covered;
    }

    public static void follow(View root, Covered covered) {
        KeyboardRoom own = new KeyboardRoom(root, covered);
        root.setOnApplyWindowInsetsListener((view, all) -> own.apply(all));
        if (Build.VERSION.SDK_INT >= 30) Slide.follow(own);
    }

    @SuppressWarnings("deprecation")
    private WindowInsets apply(WindowInsets all) {
        if (Build.VERSION.SDK_INT >= 30) {
            Insets edge = bars(all);
            root.setPadding(edge.left, edge.top, edge.right, 0);
            if (!sliding) tell(all);
            return WindowInsets.CONSUMED;
        }
        int foot = all.getStableInsetBottom();
        root.setPadding(all.getSystemWindowInsetLeft(), all.getSystemWindowInsetTop(), all.getSystemWindowInsetRight(), 0);
        say(all.getSystemWindowInsetBottom() - foot, foot);
        return all.consumeSystemWindowInsets();
    }

    private static Insets bars(WindowInsets all) { return all.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()); }
    private void tell(WindowInsets all) {
        int bar = bars(all).bottom;
        say(all.getInsets(WindowInsets.Type.ime()).bottom - bar, bar);
    }
    private void say(int keyboard, int bar) {
        float scale = root.getResources().getDisplayMetrics().density;
        covered.points(Math.max(0, keyboard) / scale, bar / scale);
    }

    /** Apart, since Android 10 has no such callback. */
    private static final class Slide extends WindowInsetsAnimation.Callback {
        private final KeyboardRoom own;

        private Slide(KeyboardRoom own) {
            super(DISPATCH_MODE_STOP);
            this.own = own;
        }
        static void follow(KeyboardRoom own) { own.root.setWindowInsetsAnimationCallback(new Slide(own)); }

        private static boolean isKeyboard(WindowInsetsAnimation one) { return (one.getTypeMask() & WindowInsets.Type.ime()) != 0; }
        @Override public void onPrepare(WindowInsetsAnimation one) { if (isKeyboard(one)) own.sliding = true; }
        @Override public WindowInsets onProgress(WindowInsets all, List<WindowInsetsAnimation> running) {
            if (own.sliding) own.tell(all);
            return all;
        }
        @Override public void onEnd(WindowInsetsAnimation one) {
            if (!isKeyboard(one)) return;
            own.sliding = false;
            WindowInsets now = own.root.getRootWindowInsets();
            if (now != null) own.tell(now);
        }
    }
}
