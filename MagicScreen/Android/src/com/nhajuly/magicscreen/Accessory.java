package com.nhajuly.magicscreen;

import java.io.*;
import java.nio.ByteBuffer;
import java.util.ArrayDeque;

/**
 * The USB cable. Android sees the Mac as an accessory, so no developer mode is needed.
 * Every USB transfer is one packet: kind, session, length, bytes. The session number keeps leftovers of an earlier link out of the next one.
 * Android can't interrupt a read on this channel, so one reader lives as long as the plug does, and links come and go on top of it. Must match Mac/Android.swift.
 */
final class Accessory {
    static final int OPEN = 1, OPENED = 2, DATA = 3, CLOSE = 4, HEAD = 5, MOST = 16_000;
    interface Knock { boolean knock(Pipe p); }          // on the reader's thread; false when the app is not in use

    private final InputStream in; private final OutputStream out; private final Closeable plug; private final Knock knock;
    private volatile Session now; volatile boolean gone;
    Runnable onGone;

    Accessory(InputStream in, OutputStream out, Closeable plug, Knock k) { this.in = in; this.out = out; this.plug = plug; knock = k; new Thread(this::run, "cable").start(); }

    private void run() {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY);
        byte[] b = new byte[16384];
        try {
            for (;;) {
                int n = in.read(b);
                if (n < 0) break;
                if (n < HEAD) continue;
                ByteBuffer h = ByteBuffer.wrap(b); int kind = h.get(), id = h.getShort() & 0xffff, len = h.getShort() & 0xffff;
                if (len > n - HEAD) continue;
                Session s = now;
                if (kind == OPEN) {
                    if (s != null && s.id == id && !s.over) { put(OPENED, id, null, 0, 0); continue; }          // asked again before the answer arrived
                    if (s != null) s.end();
                    Session mine = new Session(id); now = mine;
                    put(OPENED, id, null, 0, 0);
                    if (!knock.knock(mine)) mine.close();
                } else if (s != null && s.id == id) { if (kind == DATA) s.take(b, HEAD, len); else if (kind == CLOSE) s.end(); }
            }
        } catch (IOException e) { /* unplugged */ }
        gone = true;
        Session s = now; if (s != null) s.end();
        close();
        if (onGone != null) onGone.run();
    }

    void close() { try { plug.close(); } catch (IOException e) { } }

    private final byte[] packet = new byte[16384];
    private synchronized void put(int kind, int id, byte[] b, int at, int n) throws IOException {
        ByteBuffer.wrap(packet).put((byte) kind).putShort((short) id).putShort((short) n);
        if (n > 0) System.arraycopy(b, at, packet, HEAD, n);
        int all = HEAD + n;
        if (all % 512 == 0) all++;          // a transfer that fills its last USB packet exactly would not be seen as finished
        out.write(packet, 0, all);
    }

    private final class Session implements Pipe {
        final int id; volatile boolean over;
        private final ArrayDeque<byte[]> got = new ArrayDeque<>(); private int used, held;
        Session(int id) { this.id = id; }

        synchronized void take(byte[] b, int at, int n) {
            // If the app falls behind, let the cable wait too.
            while (held > 8_000_000 && !over) try { wait(); } catch (InterruptedException e) { return; }
            if (n == 0) return;
            byte[] c = new byte[n]; System.arraycopy(b, at, c, 0, n); got.add(c); held += n; notifyAll();
        }
        synchronized void end() { over = true; notifyAll(); }

        public synchronized void read(byte[] to, int n) throws IOException {
            for (int at = 0; at < n; ) {
                while (got.isEmpty()) { if (over) throw new EOFException(); try { wait(); } catch (InterruptedException e) { throw new IOException(e); } }
                byte[] c = got.peek(); int m = Math.min(n - at, c.length - used);
                System.arraycopy(c, used, to, at, m); at += m; used += m;
                if (used == c.length) { got.poll(); used = 0; held -= c.length; notifyAll(); }
            }
        }
        public void write(byte[] from, int n) throws IOException { for (int at = 0; at < n; at += MOST) { if (over) throw new EOFException(); put(DATA, id, from, at, Math.min(MOST, n - at)); } }
        public void close() { if (over) return; end(); try { put(CLOSE, id, null, 0, 0); } catch (IOException e) { } }
    }
}
