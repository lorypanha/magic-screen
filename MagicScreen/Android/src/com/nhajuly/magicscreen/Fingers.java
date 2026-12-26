package com.nhajuly.magicscreen;

import android.view.*;

/**
 * Reads fingers and a pen, the same way as iPad/Fingers.swift: swipe to scroll, tap to click, hold for a right-click, hold and move to drag.
 * A pen drags at once. Two fingers always scroll, and tapping with three brings up the Disconnect button.
 */
final class Fingers {
    static final int DOWN = 1, DRAG = 2, UP = 3, RIGHT = 4, SCROLL = 5, TAP = 6, SWIPE = 7, MOVE = 8, LIFT = 9, GLIDE = 10;
    interface Out { void touch(int act, float x, float y, float dx, float dy); void three(); void ring(boolean show, float x, float y); }
    private enum Mode { NONE, WAITING, READY, DRAGGING, SWIPING, SCROLLING, THREE, DONE }

    private final View view; private final Out out; private float dp;
    private Mode mode = Mode.NONE; private boolean on = true, pen, swallow, gliding;
    private float startX, startY, lastX, lastY, moved, lockX = 1, lockY = 1, speedX, speedY; private long lastTime, glideTime;

    Fingers(View v, Out o) { view = v; out = o; dp = v.getResources().getDisplayMetrics().density; }
    void setDensity(float dp) { if (dp > 0) this.dp = dp; }
    void setOn(boolean b) { if (!b) cancel(); on = b; }

    private void tell(int act, float x, float y, float dx, float dy) {
        float w = view.getWidth(), h = view.getHeight();
        if (!on || w <= 0 || h <= 0) return;
        // Scrolling is told in the Mac's points, so the page stays under the finger. Must match Sharing.show on the Mac.
        float side = Math.max(w, h), k = Math.max(side / 2, 1120) / side;
        out.touch(act, x / w, y / h, dx * k, dy * k);
    }
    private void tell(int act, float x, float y) { tell(act, x, y, 0, 0); }

    private final Runnable hold = this::held;
    private void held() { if (mode == Mode.WAITING) { mode = Mode.READY; if (on) out.ring(true, startX, startY); } }

    boolean event(MotionEvent e) {
        int a = e.getActionMasked(), n = e.getPointerCount(), gone = a == MotionEvent.ACTION_POINTER_UP || a == MotionEvent.ACTION_UP ? e.getActionIndex() : -1;
        float x = 0, y = 0; int live = 0;
        for (int i = 0; i < n; i++) if (i != gone) { x += e.getX(i); y += e.getY(i); live++; }
        if (live > 0) { x /= live; y /= live; }
        switch (a) {
            case MotionEvent.ACTION_DOWN: view.requestUnbufferedDispatch(e);
            case MotionEvent.ACTION_POINTER_DOWN: began(e, live, x, y); break;
            case MotionEvent.ACTION_MOVE: moved(e, live, x, y); break;
            case MotionEvent.ACTION_POINTER_UP: case MotionEvent.ACTION_UP: ended(e, live, e.getX(gone), e.getY(gone)); break;
            case MotionEvent.ACTION_CANCEL: cancel(); break;
        }
        return true;
    }

    private void start(float x, float y) { startX = lastX = x; startY = lastY = y; moved = 0; }

    private void began(MotionEvent e, int live, float x, float y) {
        if (live == 1) {
            swallow = gliding; stopGlide();          // touching a page that is still gliding only stops it
            mode = Mode.WAITING; start(x, y); pen = e.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS;
            view.postDelayed(hold, 400);
        } else if (live == 2 && (mode == Mode.WAITING || mode == Mode.NONE)) {
            view.removeCallbacks(hold); stopGlide();
            mode = Mode.SCROLLING; start(x, y); speedX = speedY = 0; lockX = lockY = 1; lastTime = e.getEventTime();
        } else if (live == 3 && (mode == Mode.WAITING || mode == Mode.NONE || (mode == Mode.SCROLLING && moved < 12 * dp))) { view.removeCallbacks(hold); mode = Mode.THREE; }
    }

    private void moved(MotionEvent e, int live, float x, float y) {
        double far = Math.hypot(x - startX, y - startY);
        if (mode == Mode.WAITING && far > (pen ? 3 : 9) * dp) {
            view.removeCallbacks(hold);
            if (pen) { mode = Mode.DRAGGING; tell(DOWN, startX, startY); tell(DRAG, x, y); return; }
            mode = Mode.SWIPING; tell(SWIPE, startX, startY);
            float w = Math.abs(x - startX), h = Math.abs(y - startY);
            lockX = h > w * 1.6f ? 0 : 1; lockY = w > h * 1.6f ? 0 : 1;          // a mostly straight swipe stays straight
            lastX = x; lastY = y; speedX = speedY = 0; lastTime = e.getEventTime();
            tell(MOVE, x, y);
        } else if (mode == Mode.READY && far > 6 * dp) {
            out.ring(false, 0, 0); mode = Mode.DRAGGING; tell(DOWN, startX, startY); tell(DRAG, x, y);
        } else if (mode == Mode.DRAGGING) tell(DRAG, e.getX(0), e.getY(0));
        else if (mode == Mode.SWIPING) follow(e, e.getX(0), e.getY(0), MOVE);
        else if (mode == Mode.SCROLLING && live == 2) {
            moved += Math.hypot(x - lastX, y - lastY);
            if (moved > 5 * dp) follow(e, x, y, SCROLL); else { lastX = x; lastY = y; }
        }
    }

    private void follow(MotionEvent e, float x, float y, int act) {
        float dx = (x - lastX) * lockX, dy = (y - lastY) * lockY, dt = Math.max(e.getEventTime() - lastTime, 4) / 1000f;
        lastX = x; lastY = y; lastTime = e.getEventTime();
        speedX = speedX * 0.5f + dx / dt * 0.5f; speedY = speedY * 0.5f + dy / dt * 0.5f;
        if (act == SCROLL) tell(act, startX, startY, dx, dy); else tell(act, x, y, dx, dy);
    }

    private void letGo(MotionEvent e, float x, float y) {
        boolean flick = e.getEventTime() - lastTime < 60 && Math.hypot(speedX, speedY) > 120 * dp;
        tell(LIFT, x, y, flick ? 9999 : 0, 0);
        if (flick) { gliding = true; glideTime = 0; Choreographer.getInstance().postFrameCallback(step); }
    }

    private void ended(MotionEvent e, int left, float x, float y) {
        if (mode == Mode.SCROLLING && left < 2) { if (moved <= 5 * dp) tell(RIGHT, startX, startY); else letGo(e, startX, startY); mode = Mode.DONE; }
        if (left > 0) return;
        view.removeCallbacks(hold); out.ring(false, 0, 0);
        Mode m = mode; mode = Mode.NONE;
        if (m == Mode.WAITING) { if (!swallow) tell(TAP, startX, startY); } else if (m == Mode.READY) tell(RIGHT, startX, startY);
        else if (m == Mode.DRAGGING) tell(UP, x, y); else if (m == Mode.SWIPING) letGo(e, x, y); else if (m == Mode.THREE) out.three();
    }

    void cancel() {
        view.removeCallbacks(hold); stopGlide(); out.ring(false, 0, 0);
        if (mode == Mode.DRAGGING) tell(UP, lastX, lastY); else if (mode == Mode.SWIPING || mode == Mode.SCROLLING) tell(LIFT, lastX, lastY);
        mode = Mode.NONE;
    }

    private void stopGlide() { if (!gliding) return; gliding = false; Choreographer.getInstance().removeFrameCallback(step); tell(GLIDE, startX, startY); }
    private final Choreographer.FrameCallback step = new Choreographer.FrameCallback() { public void doFrame(long t) {
        if (!gliding) return;
        float dt = glideTime == 0 ? 0.0167f : Math.min(Math.max((t - glideTime) / 1e9f, 0.004f), 0.05f); glideTime = t;
        tell(GLIDE, startX, startY, speedX * dt, speedY * dt);
        float k = (float) Math.pow(0.135, dt); speedX *= k; speedY *= k;
        if (Math.hypot(speedX, speedY) < 20 * dp) stopGlide(); else Choreographer.getInstance().postFrameCallback(this);
    } };
}
