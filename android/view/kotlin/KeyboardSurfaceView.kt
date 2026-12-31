package nako.android

import android.content.Context
import android.icu.text.BreakIterator
import android.text.InputType
import android.view.KeyEvent
import android.view.SurfaceView
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager

/** A native window that forwards Android text and hardware keys to the host event queue. */
open class KeyboardSurfaceView(
    context: Context,
    private val event: (kind: Int, mods: Int, a: Int, b: Int) -> Unit,
    private val shiftForNewline: Boolean = false,
) : SurfaceView(context) {
    /** Set password mode before field focus. */
    var secret = false
    var field = false
        set(value) { field = value; syncKeyboard() }
    var multiline = false
        set(value) { field = value; syncKeyboard() }

    init {
        isFocusable = true
        isFocusableInTouchMode = true
    }

    private val keyboard get() = context.getSystemService(InputMethodManager::class.java)
    private var shown = false
    private val inputType get() = InputType.TYPE_CLASS_TEXT or when {
        secret -> InputType.TYPE_TEXT_VARIATION_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        multiline -> InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES or InputType.TYPE_TEXT_FLAG_AUTO_CORRECT
        else -> InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
    }
    private var activeType = 0

    /** Follows what the app has focused. Moving between two fields lands here twice, so it waits a moment. */
    private fun syncKeyboard() { removeCallbacks(sync); postDelayed(sync, 40) }

    private val sync = Runnable {
        val want = field || multiline
        if (want && (!shown || activeType != inputType)) { activeType = inputType; keyboard.restartInput(this) }
        if (want && !shown) { requestFocus(); keyboard.showSoftInput(this, 0) }
        if (!want && shown) keyboard.hideSoftInputFromWindow(windowToken, 0)
        shown = want
    }

    /** The caret or the text may have changed under the keyboard, and it may have been put away with Back. */
    protected fun tapped() = postDelayed({ if (shown) { keyboard.restartInput(this); keyboard.showSoftInput(this, 0) } }, 120)

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(info: EditorInfo): InputConnection {
        info.inputType = inputType
        info.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI or when {
            secret -> EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_ACTION_DONE
            multiline -> EditorInfo.IME_ACTION_NONE
            else -> EditorInfo.IME_ACTION_DONE
        }
        info.initialSelStart = 0
        info.initialSelEnd = 0
        return Typed()
    }

    private fun key(code: Int, mods: Int = 0) = event(KEY, mods, code, 0)

    private fun type(text: String) = text.codePoints().forEach {
        if (it == 10) key(ENTER, if (multiline && shiftForNewline) SHIFT else 0) else if (it >= 32) event(TEXT, 0, 0, it)
    }

    /**
     * Keeps a copy of what was typed since the last tap, lets Android edit that, and types the difference into the app.
     * That is what lets the keyboard correct a word it already typed.
     */
    private inner class Typed : BaseInputConnection(this, true) {
        private var was = ""
        private var caret = 0

        private inline fun edit(change: () -> Boolean): Boolean {
            val ok = change()
            val now = editable.toString()
            var head = was.commonPrefixWith(now).length
            var tail = was.substring(head).commonSuffixWith(now.substring(head)).length
            if (head > 0 && was[head - 1].isHighSurrogate()) head--
            if (tail > 0 && was[was.length - tail].isLowSurrogate()) tail--
            if (was != now) {
                walk(caret, was.length - tail)
                repeat(letters(was.substring(head, was.length - tail))) { key(BACKSPACE) }
                type(now.substring(head, now.length - tail))
                caret = now.length - tail
                was = now
            }
            val to = android.text.Selection.getSelectionEnd(editable)
            if (to >= 0) { walk(caret, to); caret = to }
            return ok
        }

        private fun walk(from: Int, to: Int) {
            val steps = letters(was.substring(minOf(from, to), maxOf(from, to)))
            repeat(steps) { key(if (to < from) LEFT_KEY else RIGHT_KEY) }
        }

        private fun letters(text: String): Int {
            if (text.isEmpty()) return 0
            val at = BreakIterator.getCharacterInstance().apply { setText(text) }
            var n = 0
            while (at.next() != BreakIterator.DONE) n++
            return n
        }

        private fun tell() = keyboard.updateSelection(this@KeyboardSurfaceView, caret, caret, getComposingSpanStart(editable!!), getComposingSpanEnd(editable!!))

        override fun commitText(text: CharSequence, at: Int) = edit { super.commitText(text, at) }.also { tell() }
        override fun setComposingText(text: CharSequence, at: Int) = edit { super.setComposingText(text, at) }.also { tell() }
        override fun setComposingRegion(from: Int, to: Int) = super.setComposingRegion(from, to).also { tell() }
        override fun finishComposingText() = super.finishComposingText().also { tell() }
        override fun setSelection(from: Int, to: Int) = edit { super.setSelection(to, to) }.also { tell() }

        override fun deleteSurroundingTextInCodePoints(before: Int, after: Int): Boolean {
            if (before < 0 || after < 0) return false
            val left = minOf(before, was.codePointCount(0, caret))
            val right = minOf(after, was.codePointCount(caret, was.length))
            val start = was.offsetByCodePoints(caret, -left)
            val end = was.offsetByCodePoints(caret, right)
            return erase(start, end, before - left)
        }

        override fun deleteSurroundingText(before: Int, after: Int): Boolean {
            if (before < 0 || after < 0) return false
            return erase(caret - minOf(before, caret), caret + minOf(after, was.length - caret), maxOf(0, before - caret))
        }

        private fun erase(start: Int, end: Int, earlier: Int): Boolean {
            // Android otherwise deletes around the composing word, skipping the letters at the caret.
            super.finishComposingText()
            val chars = BreakIterator.getCharacterInstance().apply { setText(was) }
            val from = if (chars.isBoundary(start)) start else chars.preceding(start)
            val to = if (chars.isBoundary(end)) end else chars.following(end)
            val ok = edit { super.deleteSurroundingText(caret - from, to - caret) }
            // Text from before the last tap is in the app only.
            repeat(earlier) { key(BACKSPACE) }
            tell()
            return ok
        }

        override fun performEditorAction(action: Int): Boolean { key(ENTER); return true }

        override fun sendKeyEvent(e: KeyEvent): Boolean {
            if (e.action == KeyEvent.ACTION_DOWN && e.keyCode == KeyEvent.KEYCODE_DEL) return deleteSurroundingText(1, 0)
            if (e.keyCode == KeyEvent.KEYCODE_ENTER) { if (e.action == KeyEvent.ACTION_DOWN) commitText("\n", 1); return true }
            return super.sendKeyEvent(e)
        }
    }

    /** A real keyboard. */
    override fun onKeyDown(code: Int, e: KeyEvent): Boolean {
        val mods = (if (e.isCtrlPressed) 1 else 0) or (if (e.isShiftPressed) SHIFT else 0) or (if (e.isAltPressed) 4 else 0) or (if (e.repeatCount > 0) 16 else 0)
        val named = NAMED[code]
        if (named != null) { key(named, mods); return true }
        if (e.isCtrlPressed) { val c = e.getUnicodeChar(0); if (c >= 32) { key(c, mods); return true } }
        val c = e.unicodeChar
        if (c >= 32) { event(TEXT, mods, 0, c); return true }
        return super.onKeyDown(code, e)
    }

    private companion object {
        const val KEY = 7
        const val TEXT = 8
        const val SHIFT = 2
        const val ENTER = 13
        const val BACKSPACE = 127
        const val LEFT_KEY = 0xF702
        const val RIGHT_KEY = 0xF703
        val NAMED = mapOf(
            KeyEvent.KEYCODE_TAB to 9, KeyEvent.KEYCODE_ENTER to ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER to ENTER, KeyEvent.KEYCODE_ESCAPE to 27, KeyEvent.KEYCODE_SPACE to 32,
            KeyEvent.KEYCODE_DEL to BACKSPACE, KeyEvent.KEYCODE_FORWARD_DEL to 0xF728, KeyEvent.KEYCODE_DPAD_UP to 0xF700, KeyEvent.KEYCODE_DPAD_DOWN to 0xF701,
            KeyEvent.KEYCODE_DPAD_LEFT to LEFT_KEY, KeyEvent.KEYCODE_DPAD_RIGHT to RIGHT_KEY, KeyEvent.KEYCODE_MOVE_HOME to 0xF729, KeyEvent.KEYCODE_MOVE_END to 0xF72B,
            KeyEvent.KEYCODE_PAGE_UP to 0xF72C, KeyEvent.KEYCODE_PAGE_DOWN to 0xF72D,
        )
    }
}
