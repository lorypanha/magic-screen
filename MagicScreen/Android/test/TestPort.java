package com.nhajuly.magicscreen;

import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;

/** Only in the test copy: a pretend cable. Each USB transfer travels over a socket with its length in front. */
final class TestPort {
    static void start() {
        new Thread(() -> {
            try (ServerSocket s = new ServerSocket(52932)) {
                for (;;) {
                    Socket c = s.accept(); c.setTcpNoDelay(true);
                    DataInputStream in = new DataInputStream(new BufferedInputStream(c.getInputStream(), 1 << 16)); OutputStream out = c.getOutputStream();
                    InputStream a = new InputStream() {
                        public int read() { throw new IllegalStateException(); }
                        public int read(byte[] b, int o, int l) throws IOException { int n; try { n = in.readInt(); } catch (EOFException e) { return -1; } if (n > l) throw new IOException("too long " + n); in.readFully(b, o, n); return n; }
                    };
                    OutputStream z = new OutputStream() {
                        public void write(int b) { throw new IllegalStateException(); }
                        public void write(byte[] b, int o, int n) throws IOException { if (n % 512 == 0 || n > 16384) throw new IOException("bad length " + n); byte[] d = new byte[n + 4]; ByteBuffer.wrap(d).putInt(n).put(b, o, n); out.write(d); }
                    };
                    Main.attach(a, z, c);
                }
            } catch (IOException e) { android.util.Log.w("MagicScreen", "test port", e); }
        }).start();
    }
}
