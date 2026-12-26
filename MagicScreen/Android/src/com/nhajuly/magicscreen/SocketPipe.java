package com.nhajuly.magicscreen;

import java.io.*;
import java.net.Socket;

final class SocketPipe implements Pipe {
    private final Socket s; private final InputStream in; private final OutputStream out;
    SocketPipe(Socket s) throws IOException { this.s = s; s.setTcpNoDelay(true); in = new BufferedInputStream(s.getInputStream(), 1 << 16); out = s.getOutputStream(); }
    public void read(byte[] to, int n) throws IOException { for (int at = 0; at < n; ) { int r = in.read(to, at, n - at); if (r < 0) throw new EOFException(); at += r; } }
    public void write(byte[] from, int n) throws IOException { out.write(from, 0, n); }
    public void close() { try { s.close(); } catch (IOException e) { } }
}
