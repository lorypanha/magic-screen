package com.nhajuly.magicscreen;

import android.media.*;
import android.os.*;
import android.view.Surface;
import java.nio.ByteBuffer;
import java.util.*;

/** Shows the pictures. The tablet's video chip decodes them straight onto the screen. */
final class Player {
    interface Shown { void shown(int number); }
    private static final long STEP = 16_667;          // each picture's time stamp carries its number

    private Surface surface; private volatile MediaCodec codec; private byte[] settings; private int last;
    private String mime = MediaFormat.MIMETYPE_VIDEO_HEVC;
    private float refreshRate = 60f;
    private int queuedSinceStart; private volatile boolean gotOutput; private boolean skipLowLatency;
    private volatile Shown shown;
    private final ArrayDeque<long[]> waiting = new ArrayDeque<>();          // picture numbers the chip still has, and since when
    int width, height;

    synchronized void setCodec(String m) {
        String next = m != null ? m : MediaFormat.MIMETYPE_VIDEO_HEVC;
        skipLowLatency = false;
        if (next.equals(mime)) return;
        mime = next; stop();
    }
    synchronized void setRefreshRate(float r) { if (r >= 30f && r <= 240f) refreshRate = r; }

    synchronized void setSurface(Surface s) {
        if (s == surface) return;
        surface = s; stop();
    }
    synchronized boolean hasSurface() { return surface != null; }

    /** False when a whole picture is needed to carry on. */
    synchronized boolean show(byte[] b, int at, int end, Shown tell) {
        shown = tell;
        try {
            ByteBuffer d = ByteBuffer.wrap(b, at, end - at);
            int number = d.getInt(), sets = d.get();
            if (sets < 0 || sets > 8) return false;
            byte[] csd = null;
            if (sets > 0) {
                int total = 0, start = d.position();
                for (int i = 0; i < sets; i++) { int n = d.getInt(); if (n <= 0 || n > d.remaining()) return false; total += n + 4; d.position(d.position() + n); }
                byte[] s = new byte[total]; System.arraycopy(b, start, s, 0, total); marks(s, 0, total);
                csd = s;
                if (codec == null || !Arrays.equals(s, settings) || number - last <= 0) begin(s);
            }
            if (codec == null) return false;
            int from = d.position(), n = end - from;
            if (!marks(b, from, end)) return false;
            if (!gotOutput && queuedSinceStart >= 30) {
                android.util.Log.w("MagicScreen", "decoder produced no output after " + queuedSinceStart + " frames; restarting");
                skipLowLatency = true;
                stop(); return false;
            }
            int i = codec.dequeueInputBuffer(60_000);
            if (i < 0) { stop(); return false; }
            ByteBuffer in = codec.getInputBuffer(i);
            int total = n + (csd != null ? csd.length : 0);
            if (in.capacity() < total) { stop(); return false; }
            in.clear();
            if (csd != null) in.put(csd);
            in.put(b, from, n);
            synchronized (waiting) { waiting.add(new long[] { number, SystemClock.elapsedRealtime() }); }
            codec.queueInputBuffer(i, 0, total, (number & 0xffffffffL) * STEP, sets > 0 ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
            queuedSinceStart++;
            last = number;
            return true;
        } catch (RuntimeException | java.io.IOException e) { android.util.Log.w("MagicScreen", "decoder", e); stop(); return false; }
    }

    /** The Mac writes each part's length in front of it; Android wants a start mark there instead. Same size, so it is done in place. */
    private static boolean marks(byte[] b, int at, int end) {
        while (at < end) {
            if (end - at < 5) return false;
            int n = (b[at] & 255) << 24 | (b[at + 1] & 255) << 16 | (b[at + 2] & 255) << 8 | b[at + 3] & 255;
            if (n <= 0 || n > end - at - 4) return false;
            b[at] = 0; b[at + 1] = 0; b[at + 2] = 0; b[at + 3] = 1;
            at += 4 + n;
        }
        return true;
    }

    private void begin(byte[] s) throws java.io.IOException {
        stop();
        if (surface == null || !surface.isValid()) return;
        boolean avc = MediaFormat.MIMETYPE_VIDEO_AVC.equals(mime);
        int[] size = avc ? AvcSps.size(s) : Sps.size(s);
        width = size[0]; height = size[1];
        int maxIn = Math.max(2_000_000, width * height);
        MediaFormat probe = baseFormat(s, maxIn);
        MediaCodec c = null;
        String mode = "minimal";

        // Attempt 1: hardware low-latency decoder with operating rate.
        String quick = skipLowLatency ? null : Capabilities.bestDecoder(mime, probe, true);
        if (quick != null) {
            MediaFormat q = baseFormat(s, maxIn);
            q.setInteger(MediaFormat.KEY_PRIORITY, 0);
            q.setInteger("low-latency", 1);
            q.setInteger(MediaFormat.KEY_OPERATING_RATE, Math.max(60, Math.round(refreshRate)));
            c = tryConfigure(quick, q);
            if (c != null) mode = "low latency";
        }
        // Attempt 2: usable hardware decoder without low-latency flag.
        if (c == null) {
            String hw = Capabilities.bestDecoder(mime, probe, false);
            if (hw != null) {
                MediaFormat q = baseFormat(s, maxIn);
                q.setInteger(MediaFormat.KEY_PRIORITY, 0);
                c = tryConfigure(hw, q);
                if (c != null) mode = "hardware";
            }
        }
        // Attempt 3: minimal format on system default decoder.
        if (c == null) {
            c = MediaCodec.createDecoderByType(mime);
            c.configure(baseFormat(s, maxIn), surface, null, 0);
        }
        try {
            c.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT);
            c.start();
        } catch (RuntimeException e) {
            c.release();
            throw e;
        }
        codec = c; settings = s; queuedSinceStart = 0; gotOutput = false;
        android.util.Log.i("MagicScreen", "decoder " + c.getName() + " (" + mime + ") " + width + "x" + height + " " + mode);
        final MediaCodec mine = c;
        new Thread(() -> drain(mine), "pictures").start();
    }
    private MediaFormat baseFormat(byte[] s, int maxIn) {
        MediaFormat f = MediaFormat.createVideoFormat(mime, width, height);
        boolean split = false;
        if (MediaFormat.MIMETYPE_VIDEO_AVC.equals(mime)) {
            byte[] sps = null, pps = null;
            for (int i = 0; i + 4 < s.length; ) {
                if (s[i] == 0 && s[i + 1] == 0 && s[i + 2] == 0 && s[i + 3] == 1) {
                    int next = i + 4;
                    while (next + 3 < s.length && !(s[next] == 0 && s[next + 1] == 0 && s[next + 2] == 0 && s[next + 3] == 1)) next++;
                    if (next + 3 >= s.length) next = s.length;
                    int type = s[i + 4] & 31;
                    if (type == 7 && sps == null) sps = Arrays.copyOfRange(s, i, next);
                    else if (type == 8 && pps == null) pps = Arrays.copyOfRange(s, i, next);
                    i = next;
                } else i++;
            }
            if (sps != null && pps != null) {
                f.setByteBuffer("csd-0", ByteBuffer.wrap(sps));
                f.setByteBuffer("csd-1", ByteBuffer.wrap(pps));
                split = true;
            }
        }
        if (!split) f.setByteBuffer("csd-0", ByteBuffer.wrap(s));
        f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxIn);
        return f;
    }
    private MediaCodec tryConfigure(String name, MediaFormat f) {
        MediaCodec c = null;
        try {
            c = MediaCodec.createByCodecName(name);
            c.configure(f, surface, null, 0);
            return c;
        } catch (RuntimeException | java.io.IOException e) {
            if (c != null) try { c.release(); } catch (RuntimeException ignored) { }
            return null;
        }
    }

    /** Puts each picture on the screen the moment it is ready. If several are ready, only the newest is worth showing. */
    private void drain(MediaCodec c) {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY);
        MediaCodec.BufferInfo i = new MediaCodec.BufferInfo();
        try {
            while (codec == c) {
                boolean busy; synchronized (waiting) { busy = !waiting.isEmpty(); }
                int o = c.dequeueOutputBuffer(i, busy ? 50_000 : 400_000);
                if (o >= 0) {
                    gotOutput = true;
                    for (;;) {
                        long number = i.presentationTimeUs / STEP;
                        int next = c.dequeueOutputBuffer(i, 0);
                        c.releaseOutputBuffer(o, next < 0);
                        done((int) number, true);
                        if (next < 0) break;
                        o = next;
                    }
                } else if (o == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    // Some chips keep the newest picture until another arrives. Confirm it anyway: the Mac then sends the resting picture once more, which pushes it out.
                    long[] old; synchronized (waiting) { old = waiting.peek(); }
                    if (old != null && SystemClock.elapsedRealtime() - old[1] > 90) done((int) old[0], false);
                }
            }
        } catch (IllegalStateException e) { /* stopped, or the chip gave up: the next picture finds out */ }
    }

    private void done(int number, boolean seen) {
        boolean had = false;
        synchronized (waiting) { for (Iterator<long[]> w = waiting.iterator(); w.hasNext(); ) if ((int) w.next()[0] == number) { w.remove(); had = true; } }
        Shown s = shown;
        if (had && s != null) s.shown(number);
    }

    synchronized void stop() {
        MediaCodec c = codec; codec = null; settings = null; last = 0; queuedSinceStart = 0; gotOutput = false;
        synchronized (waiting) { waiting.clear(); }
        if (c != null) { try { c.stop(); } catch (IllegalStateException e) { } c.release(); }
    }

    /** Reads the picture's size out of the video settings (HEVC, sequence parameter set). */
    static final class Sps {
        private final byte[] b; private int bit;
        private Sps(byte[] b) { this.b = b; }
        private int u(int n) { int v = 0; while (n-- > 0) { v = v << 1 | (bit >> 3 < b.length ? b[bit >> 3] >> (7 - (bit & 7)) & 1 : 0); bit++; } return v; }
        private int ue() { int z = 0; while (u(1) == 0 && z < 31) z++; return (1 << z) - 1 + u(z); }

        static int[] size(byte[] s) {
            for (int i = 0; i + 6 < s.length; i++) {
                if (s[i] != 0 || s[i + 1] != 0 || s[i + 2] != 0 || s[i + 3] != 1 || (s[i + 4] >> 1 & 63) != 33) continue;
                // Drop the filler bytes that keep start marks out of the data.
                java.io.ByteArrayOutputStream o = new java.io.ByteArrayOutputStream(); int zeros = 0;
                for (int k = i + 6; k < s.length; k++) {
                    if (zeros >= 2 && s[k] == 3) { zeros = 0; continue; }
                    zeros = s[k] == 0 ? zeros + 1 : 0; o.write(s[k]);
                }
                Sps r = new Sps(o.toByteArray());
                r.u(4); int layers = r.u(3); r.u(1); r.bit += 96;
                boolean[] p = new boolean[8], l = new boolean[8];
                for (int k = 0; k < layers; k++) { p[k] = r.u(1) == 1; l[k] = r.u(1) == 1; }
                if (layers > 0) r.bit += 2 * (8 - layers);
                for (int k = 0; k < layers; k++) r.bit += (p[k] ? 88 : 0) + (l[k] ? 8 : 0);
                r.ue(); int chroma = r.ue(); if (chroma == 3) r.u(1);
                int w = r.ue(), h = r.ue();
                if (r.u(1) == 1) { int x = chroma == 1 || chroma == 2 ? 2 : 1, y = chroma == 1 ? 2 : 1; w -= x * (r.ue() + r.ue()); h -= y * (r.ue() + r.ue()); }
                if (w >= 64 && h >= 64 && w <= 8192 && h <= 8192) return new int[] { w, h };
            }
            return new int[] { 1920, 1200 };
        }
    }

    /** Reads the picture's size out of H.264 video settings (sequence parameter set). */
    static final class AvcSps {
        private final byte[] b; private int bit;
        private AvcSps(byte[] b) { this.b = b; }
        private int u(int n) { int v = 0; while (n-- > 0) { v = v << 1 | (bit >> 3 < b.length ? b[bit >> 3] >> (7 - (bit & 7)) & 1 : 0); bit++; } return v; }
        private int ue() { int z = 0; while (u(1) == 0 && z < 31) z++; return (1 << z) - 1 + u(z); }
        private int se() { int v = ue(); return (v & 1) != 0 ? (v + 1) >> 1 : -(v >> 1); }

        static int[] size(byte[] s) {
            for (int i = 0; i + 5 < s.length; i++) {
                if (s[i] != 0 || s[i + 1] != 0 || s[i + 2] != 0 || s[i + 3] != 1 || (s[i + 4] & 31) != 7) continue;
                java.io.ByteArrayOutputStream o = new java.io.ByteArrayOutputStream(); int zeros = 0;
                for (int k = i + 5; k < s.length; k++) {
                    if (zeros >= 2 && s[k] == 3) { zeros = 0; continue; }
                    zeros = s[k] == 0 ? zeros + 1 : 0; o.write(s[k]);
                }
                AvcSps r = new AvcSps(o.toByteArray());
                int profile = r.u(8); r.u(8); r.u(8); r.ue();
                int chroma = 1;
                if (profile == 100 || profile == 110 || profile == 122 || profile == 244 || profile == 44 || profile == 83 || profile == 86 || profile == 118 || profile == 128) {
                    chroma = r.ue(); if (chroma == 3) r.u(1);
                    r.ue(); r.ue(); r.u(1);
                    if (r.u(1) == 1) {
                        int count = chroma != 3 ? 8 : 12;
                        for (int k = 0; k < count; k++) if (r.u(1) == 1) {
                            int sz = k < 6 ? 16 : 64, last = 8, next = 8;
                            for (int j = 0; j < sz; j++) { if (next != 0) next = (last + r.se() + 256) & 255; last = next == 0 ? last : next; }
                        }
                    }
                }
                r.ue();
                int poc = r.ue();
                if (poc == 0) r.ue();
                else if (poc == 1) { r.u(1); r.se(); r.se(); int n = r.ue(); for (int k = 0; k < n; k++) r.se(); }
                r.ue(); r.u(1);
                int w = (r.ue() + 1) * 16, h = (r.ue() + 1) * 16;
                int mbsOnly = r.u(1);
                if (mbsOnly == 0) r.u(1);
                h *= (2 - mbsOnly);
                r.u(1);
                if (r.u(1) == 1) {
                    int l = r.ue(), ri = r.ue(), t = r.ue(), bo = r.ue();
                    int cx = (chroma == 1 || chroma == 2) ? 2 : 1, cy = (chroma == 1 ? 2 : 1) * (2 - mbsOnly);
                    w -= cx * (l + ri); h -= cy * (t + bo);
                }
                if (w >= 64 && h >= 64 && w <= 8192 && h <= 8192) return new int[] { w, h };
            }
            return new int[] { 1920, 1200 };
        }
    }
}
