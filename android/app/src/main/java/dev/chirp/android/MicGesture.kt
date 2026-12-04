package dev.chirp.android

/** Start on press for immediate feedback; short release toggles, long release stops. */
class MicGesture {
    enum class Action { START, STOP, CANCEL, NONE }
    private var pressedAt: Long? = null
    private var wasActive = false
    private var downY = 0f
    private var rewritten = false
    fun down(now: Long, active: Boolean, y: Float = 0f): Action {
        pressedAt = now; downY = y; rewritten = false
        wasActive = active
        return if (active) Action.NONE else Action.START
    }
    /** One upward slide selects Rewrite without ending capture. */
    fun move(y: Float, threshold: Float): Boolean {
        if (pressedAt == null || rewritten || downY - y < threshold) return false
        rewritten = true; return true
    }
    fun up(now: Long): Action {
        val down = pressedAt ?: return Action.NONE
        pressedAt = null
        return if (wasActive || rewritten || now - down >= 300) Action.STOP else Action.NONE
    }
    fun cancel(): Action {
        val hadPress = pressedAt != null
        pressedAt = null
        return if (hadPress) Action.CANCEL else Action.NONE
    }
}
