package moe.quill.nativeui;

import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.VelocityTracker;
import android.view.View;
import android.view.ViewConfiguration;
import android.widget.OverScroller;

/** Turns fingers on a view into the pointer, wheel and menu events the kit knows. Only for the UI thread. */
public final class Fingers {
    /** What the app decides for itself. */
    public interface Host {
        /** Pixels a point. */
        float scale();
        /** A tap ended. The caret may have moved. */
        void tapped();
        /** Presses once the finger lifts, so scrolling never presses what it started on. Otherwise at once, which dragged controls need. */
        default boolean pressesOnLift() { return false; }
        /** Sends one or two fingers straight to the app, for a picture to pan and pinch. */
        default boolean direct() { return false; }
        /** A sideways swipe. `phase` is 0 while it goes on, 1 once lifted, 2 when Android took it. */
        default void swiped(int serial, int phase, int dx, int at) {}
    }

    private static final int MOVE = 3, DOWN = 4, UP = 5, SCROLL = 6, CANCEL = 12;
    private static final int CTRL = 1, RIGHT = 1 << 16, PRECISE = 1 << 22, TOUCH = 1 << 23;

    private final View view;
    private final FieldMenu menu;
    private final FieldMenu.Events events;
    private final Host host;
    private final int slop, slowest, fastest;
    private final OverScroller scroller;
    private final Runnable longPress = this::held, glide = this::glide;
    private VelocityTracker speed;
    private float fromX, fromY, lastX, lastY, span;
    private int flungX, flungY, swipes;
    private boolean caught, moved, sideways, held, direct;

    public Fingers(View view, FieldMenu menu, FieldMenu.Events events, Host host) {
        this.view = view;
        this.menu = menu;
        this.events = events;
        this.host = host;
        ViewConfiguration own = ViewConfiguration.get(view.getContext());
        slop = own.getScaledTouchSlop();
        slowest = own.getScaledMinimumFlingVelocity();
        fastest = own.getScaledMaximumFlingVelocity();
        scroller = new OverScroller(view.getContext());
    }

    private int wire(float pixels) { return Math.round(pixels * 16 / host.scale()); }
    private void point(int kind, int mods, float x, float y) { events.send(kind, mods, wire(x), wire(y)); }
    private void click(int button) { point(DOWN, button, fromX, fromY); point(UP, button, fromX, fromY); }
    /** Made by a finger. The kit lets a control being dragged keep it. */
    private void scroll(float dx, float dy) { events.send(SCROLL, PRECISE | TOUCH, sideways ? wire(dx) : 0, sideways ? 0 : wire(dy)); }
    private void swipe(int phase, MotionEvent e) { if (sideways) host.swiped(swipes, phase, wire(e.getX() - fromX), (int) (e.getEventTime() & 0x3fffffff)); }
    /** No finger is over anything any more. */
    private void leave() { if (!host.pressesOnLift()) events.send(MOVE, 0, -16, -16); }

    public boolean touch(MotionEvent e) {
        int action = e.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) direct = host.direct();
        if (direct) { manipulate(e); return true; }
        if (speed != null) speed.addMovement(e);
        float x = e.getX(), y = e.getY();
        switch (action) {
            case MotionEvent.ACTION_DOWN:
                // A finger that catches a gliding page drags it at once, and doesn't press what is under it.
                caught = !scroller.isFinished();
                scroller.forceFinished(true);
                release();
                speed = VelocityTracker.obtain();
                speed.addMovement(e);
                moved = sideways = held = false;
                fromX = lastX = x;
                fromY = lastY = y;
                menu.press(x, y, host.scale());
                point(MOVE, 0, x, y);
                if (caught) break;
                if (!host.pressesOnLift()) point(DOWN, 0, x, y);
                view.postDelayed(longPress, ViewConfiguration.getLongPressTimeout());
                break;
            case MotionEvent.ACTION_MOVE:
                if (held) break;
                if (!moved && Math.max(Math.abs(x - fromX), Math.abs(y - fromY)) > slop) {
                    moved = true;
                    view.removeCallbacks(longPress);
                    sideways = Math.abs(x - fromX) > Math.abs(y - fromY);
                    if (sideways) swipes++;
                    // What it took to tell a swipe from a tap doesn't count, or the page would jump.
                    if (!caught) {
                        lastX += Math.max(-slop, Math.min(slop, x - fromX));
                        lastY += Math.max(-slop, Math.min(slop, y - fromY));
                    }
                }
                if (!moved && !caught) break;
                swipe(0, e);
                scroll(x - lastX, y - lastY);
                if (!host.pressesOnLift()) point(MOVE, 0, x, y);
                lastX = x;
                lastY = y;
                break;
            case MotionEvent.ACTION_UP:
                view.removeCallbacks(longPress);
                if (!held) {
                    if (!host.pressesOnLift()) point(UP, 0, x, y);
                    if (moved || caught) {
                        swipe(1, e);
                        fling();
                    } else {
                        if (host.pressesOnLift()) click(0);
                        view.performClick();
                        host.tapped();
                    }
                }
                release();
                if (scroller.isFinished()) leave();
                break;
            case MotionEvent.ACTION_CANCEL:
                view.removeCallbacks(longPress);
                swipe(2, e);
                if (!host.pressesOnLift()) events.send(CANCEL, 0, 0, 0);
                release();
                break;
            default:
        }
        return true;
    }

    private void release() { if (speed != null) speed.recycle(); speed = null; }

    private void held() {
        if (menu.hold(fromX, fromY, host.scale())) { held = true; return; }
        if (host.pressesOnLift()) {
            held = true;
            view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
        } else {
            // Ends the press, so lifting the finger doesn't click as well. A control being dragged keeps it.
            scroll(0, 0);
        }
        click(RIGHT);
    }

    private void fling() {
        speed.computeCurrentVelocity(1000, fastest);
        float vx = speed.getXVelocity(), vy = speed.getYVelocity();
        if (Math.max(Math.abs(vx), Math.abs(vy)) < slowest) return;
        flungX = flungY = 0;
        scroller.fling(0, 0, (int) vx, (int) vy, Integer.MIN_VALUE, Integer.MAX_VALUE, Integer.MIN_VALUE, Integer.MAX_VALUE);
        view.postOnAnimation(glide);
    }

    private void glide() {
        // A finger that came down stopped it, and may be scrolling already.
        if (scroller.isFinished()) return;
        scroller.computeScrollOffset();
        int x = scroller.getCurrX(), y = scroller.getCurrY();
        scroll(x - flungX, y - flungY);
        flungX = x;
        flungY = y;
        if (scroller.isFinished()) leave();
        else view.postOnAnimation(glide);
    }

    /** Follows one finger or the center of two. Changing fingers cancels the tap, not the drag. */
    private void manipulate(MotionEvent e) {
        int action = e.getActionMasked();
        switch (action) {
            case MotionEvent.ACTION_DOWN:
                scroller.forceFinished(true);
                point(MOVE, 0, e.getX(), e.getY());
                point(DOWN, 0, e.getX(), e.getY());
                return;
            case MotionEvent.ACTION_CANCEL:
                events.send(CANCEL, 0, 0, 0);
                direct = false;
                return;
            case MotionEvent.ACTION_UP:
                point(UP, 0, e.getX(), e.getY());
                direct = false;
                return;
            default:
        }
        int skip = action == MotionEvent.ACTION_POINTER_UP ? e.getActionIndex() : -1;
        int count = e.getPointerCount() - (skip >= 0 ? 1 : 0);
        if (count > 2) return;
        int a = skip == 0 ? 1 : 0;
        int b = count == 1 ? a : skip == 0 || skip == 1 ? 2 : 1;
        float x = (e.getX(a) + e.getX(b)) / 2, y = (e.getY(a) + e.getY(b)) / 2;
        float distance = Math.max(1f, (float) Math.hypot(e.getX(a) - e.getX(b), e.getY(a) - e.getY(b)));
        if (action == MotionEvent.ACTION_MOVE) {
            point(MOVE, 0, x, y);
            if (count == 2) events.send(SCROLL, PRECISE | CTRL, 0, (int) Math.round(1600 * Math.log(distance / span)));
        } else {
            events.send(CANCEL, 0, 0, 0);
            point(DOWN, CTRL, x, y);
        }
        span = distance;
    }
}
