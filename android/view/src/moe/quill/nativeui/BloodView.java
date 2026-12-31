package moe.quill.nativeui;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.util.SparseArray;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.ViewStructure;
import android.view.autofill.AutofillManager;
import android.view.autofill.AutofillValue;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.function.Consumer;

/** One native window per process. The activity can replace the view without restarting the app. */
public class BloodView extends SurfaceView implements SurfaceHolder.Callback {
    static { System.loadLibrary("nako_host"); }
    private static volatile BloodView current;
    private static Thread app;
    /** Outlives the view, like the app that sends its changes. Only for the UI thread. */
    private static final Fields fields = new Fields();
    private static native void runApp();
    private static native void window(Surface surface, int width, int height, float scale);
    public static native void event(int kind, int mods, int a, int b);

    private final ConcurrentLinkedQueue<byte[]> inbox = new ConcurrentLinkedQueue<>();
    private final Consumer<byte[]> listener;
    private final boolean transparent;
    private final FieldMenu menu = new FieldMenu(this, fields, BloodView::event, () -> { if (this.typing) showKeyboard(); });
    private final Fingers fingers = new Fingers(this, menu, BloodView::event, new Fingers.Host() {
        @Override public float scale() { return BloodView.this.scale(); }
        @Override public void tapped() { if (typing) showKeyboard(); }
        @Override public void swiped(int serial, int phase, int dx, int at) { BloodView.this.swiped(serial, phase, dx, at); }
    });
    private Fields.Node filling;
    private boolean signingIn;
    private boolean typing;
    private boolean secret;
    private int inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS;

    public BloodView(Context context, Consumer<byte[]> listener, boolean transparent) {
        super(context);
        this.listener = listener;
        this.transparent = transparent;
        if (transparent) {
            setZOrderMediaOverlay(true);
            getHolder().setFormat(PixelFormat.TRANSLUCENT);
        }
        getHolder().addCallback(this);
        setFocusableInTouchMode(true);
        setDefaultFocusHighlightEnabled(false);
        setImportantForAutofill(IMPORTANT_FOR_AUTOFILL_YES);
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        current = this;
        if (app == null) {
            app = new Thread(null, BloodView::runApp, "Blood", 16 << 20);
            app.start();
        }
    }
    @Override protected void onDetachedFromWindow() {
        super.onDetachedFromWindow();
        if (current == this) current = null;
    }

    /** Hand off one message, including when the app is waiting for input. */
    public void send(byte[] bytes) {
        inbox.add(bytes.clone());
        if (current == this) event(1, 0, 0, 0);
    }
    private static boolean seeThrough() {
        BloodView view = current;
        return view != null && view.transparent;
    }
    private static byte[] next() {
        BloodView view = current;
        return view == null ? null : view.inbox.poll();
    }
    private static boolean dispatch(Consumer<BloodView> action) {
        BloodView view = current;
        return view != null && view.post(() -> { if (current == view) action.accept(view); });
    }
    private static boolean postBytes(byte[] bytes) {
        return dispatch(view -> view.listener.accept(bytes));
    }
    private static void renew(boolean unused) {
        dispatch(view -> {
            view.setVisibility(INVISIBLE);
            view.post(() -> view.setVisibility(VISIBLE));
        });
    }
    private static void onTheme(boolean light) { dispatch(view -> view.themeChanged(light)); }
    protected void themeChanged(boolean light) {}
    private static byte[] pasted() {
        BloodView view = current;
        if (view == null) return null;
        ClipData data = view.getContext().getSystemService(ClipboardManager.class).getPrimaryClip();
        if (data == null || data.getItemCount() == 0) return null;
        CharSequence text = data.getItemAt(0).getText();
        return text == null ? null : text.toString().getBytes(StandardCharsets.UTF_8);
    }
    private static boolean copy(byte[] text) {
        return dispatch(view -> view.getContext().getSystemService(ClipboardManager.class)
                .setPrimaryClip(ClipData.newPlainText("", new String(text, StandardCharsets.UTF_8))));
    }

    /** A sideways swipe, as {@link Fingers.Host#swiped} tells it. */
    protected void swiped(int serial, int phase, int dx, int at) {}
    protected float scale() { return getResources().getDisplayMetrics().density; }
    @Override public void surfaceCreated(SurfaceHolder holder) {}
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        if (current == this) window(holder.getSurface(), width, height, scale());
    }
    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        if (current == this) window(null, 0, 0, 1f);
    }

    @Override public boolean onTouchEvent(MotionEvent e) { return fingers.touch(e); }
    @Override public boolean performClick() { super.performClick(); return true; }

    private Rect pixels(Fields.Node field) { return fields.pixels(field, scale()); }
    /** Presses a key with Ctrl, which edits the focused field. */
    private static void shortcut(char key) { event(7, 1, key, 0); }

    private static boolean onTree(byte[] change) {
        return new Handler(Looper.getMainLooper()).post(() -> {
            fields.apply(change);
            if (current != null) current.fieldsChanged();
        });
    }
    /** Tells the password manager which field is being filled in. */
    private void fieldsChanged() {
        menu.moved();
        AutofillManager autofill = getContext().getSystemService(AutofillManager.class);
        if (autofill == null) return;
        List<Fields.Node> all = fields.editable();
        boolean login = Fields.username(all) != null;
        // A login that has left the screen was sent or given up.
        if (signingIn && !login) autofill.cancel();
        signingIn = login;
        Fields.Node now = login ? fields.focused() : null;
        Fields.Node was = filling;
        filling = now;
        if (was != null && (now == null || now.id != was.id)) autofill.notifyViewExited(this, was.key());
        if (now == null) return;
        if (was == null || now.id != was.id) {
            Rect at = pixels(now);
            int[] corner = new int[2];
            getLocationOnScreen(corner);
            at.offset(corner[0], corner[1]);
            autofill.notifyViewEntered(this, now.key(), at);
        } else if (!now.value.equals(was.value)) {
            autofill.notifyValueChanged(this, now.key(), AutofillValue.forText(now.value));
        }
    }
    @Override public void onProvideAutofillVirtualStructure(ViewStructure structure, int flags) {
        List<Fields.Node> all = fields.editable();
        Fields.Node username = Fields.username(all), focused = fields.focused();
        structure.setChildCount(all.size());
        for (int i = 0; i < all.size(); i++) {
            Fields.Node field = all.get(i);
            Rect at = pixels(field);
            ViewStructure out = structure.newChild(i);
            out.setAutofillId(structure.getAutofillId(), field.key());
            out.setAutofillType(AUTOFILL_TYPE_TEXT);
            out.setClassName("android.widget.EditText");
            out.setDimens(at.left, at.top, 0, 0, at.width(), at.height());
            out.setVisibility(VISIBLE);
            out.setEnabled(true);
            out.setFocusable(true);
            out.setFocused(field == focused);
            out.setHint(field.label);
            out.setInputType(field.secret() ? InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD : InputType.TYPE_CLASS_TEXT);
            // The app only shares a password as dots, which must not be saved as one.
            if (field.secret()) out.setAutofillHints(new String[] {AUTOFILL_HINT_PASSWORD});
            else {
                if (field == username) out.setAutofillHints(new String[] {AUTOFILL_HINT_USERNAME});
                out.setAutofillValue(AutofillValue.forText(field.value));
            }
        }
    }
    @Override public void autofill(SparseArray<AutofillValue> values) {
        for (Fields.Node field : fields.editable()) {
            AutofillValue value = values.get(field.key());
            if (value == null || !value.isText()) continue;
            event(17, 2, (int) field.id, (int) (field.id >>> 32));
            shortcut('a');
            value.getTextValue().toString().codePoints().forEach(c -> event(8, 0, 0, c));
        }
    }

    private InputMethodManager ime() { return getContext().getSystemService(InputMethodManager.class); }
    private static void onField(boolean active) {
        dispatch(view -> {
            if (view.typing == active) return;
            view.typing = active;
            if (active) view.showKeyboard();
            else view.ime().hideSoftInputFromWindow(view.getWindowToken(), 0);
        });
    }
    private static void onSecret(boolean on) {
        dispatch(view -> {
            if (view.secret == on) return;
            view.secret = on;
            if (view.typing) view.ime().restartInput(view);
        });
    }
    /** For ordinary fields. Password fields always get the password keyboard. */
    public void setInputType(int type) {
        inputType = type;
        if (typing) ime().restartInput(this);
    }
    private void showKeyboard() {
        requestFocus();
        ime().restartInput(this);
        ime().showSoftInput(this, 0);
    }
    @Override public boolean onCheckIsTextEditor() { return typing; }
    @Override public InputConnection onCreateInputConnection(EditorInfo info) {
        // Otherwise Android can open the keyboard with no field to type in.
        if (!typing) return null;
        info.inputType = secret ? InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD : inputType;
        info.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN | EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_ACTION_DONE;
        return new BaseInputConnection(this, false) {
            @Override public boolean commitText(CharSequence text, int at) {
                text.toString().codePoints().forEach(c -> event(8, 0, 0, c));
                return true;
            }
            @Override public boolean deleteSurroundingText(int before, int after) {
                for (int i = 0; i < before; i++) event(7, 0, 127, 0);
                for (int i = 0; i < after; i++) event(7, 0, 0xf728, 0);
                return true;
            }
            @Override public boolean performEditorAction(int action) {
                event(7, 0, 13, 0);
                return true;
            }
        };
    }
    private static int mods(KeyEvent e) {
        return (e.isCtrlPressed() ? 1 : 0) | (e.isShiftPressed() ? 2 : 0) | (e.isAltPressed() ? 4 : 0);
    }
    /** The kit's code for a key that types nothing, or 0. */
    private static int named(int key) {
        switch (key) {
            case KeyEvent.KEYCODE_ENTER: case KeyEvent.KEYCODE_NUMPAD_ENTER: case KeyEvent.KEYCODE_DPAD_CENTER: return 13;
            case KeyEvent.KEYCODE_TAB: return 9;
            case KeyEvent.KEYCODE_DEL: return 127;
            case KeyEvent.KEYCODE_FORWARD_DEL: return 0xf728;
            case KeyEvent.KEYCODE_ESCAPE: return 27;
            case KeyEvent.KEYCODE_DPAD_UP: return 0xf700;
            case KeyEvent.KEYCODE_DPAD_DOWN: return 0xf701;
            case KeyEvent.KEYCODE_DPAD_LEFT: return 0xf702;
            case KeyEvent.KEYCODE_DPAD_RIGHT: return 0xf703;
            default: return 0;
        }
    }
    @Override public boolean onKeyDown(int key, KeyEvent e) {
        int mods = mods(e) | (e.getRepeatCount() > 0 ? 16 : 0);
        int code = named(key);
        if (code == 0) {
            code = e.isCtrlPressed() ? e.getUnicodeChar(0) : e.getUnicodeChar();
            if (code < 32) return super.onKeyDown(key, e);
            if (!e.isCtrlPressed()) { event(8, mods, 0, code); return true; }
        }
        event(7, mods, code, 0);
        return true;
    }
    @Override public boolean onKeyUp(int key, KeyEvent e) {
        int code = named(key);
        if (code == 0) return super.onKeyUp(key, e);
        event(18, mods(e), code, key);
        return true;
    }
}
