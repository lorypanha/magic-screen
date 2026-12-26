package com.nhajuly.magicscreen;

import java.io.IOException;

/** A plain two-way stream: Wi-Fi or the cable. */
interface Pipe {
    void read(byte[] to, int n) throws IOException;
    void write(byte[] from, int n) throws IOException;
    void close();
}
