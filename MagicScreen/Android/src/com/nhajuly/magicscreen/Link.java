package com.nhajuly.magicscreen;

import android.media.MediaFormat;
import android.os.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.*;
import javax.crypto.Cipher;
import javax.crypto.spec.*;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * One encrypted connection to a Mac: the other half of Shared/Link.swift, and it has to match it exactly.
 * The first time, people compare a six-digit code. After that, a secret kept on both devices proves they are the same two.
 */
final class Link {
    /** See Shared/Link.swift: any two versions must be able to talk, so the older one's is spoken. */
    static final int VERSION = 4, OLDEST = 4;
    static final int PROOF = 1, AGREE = 2, VIDEO = 3, ACK = 4, SIZE = 5, NEED_KEY = 6, PING = 7, BYE = 8, TOUCH = 9, POINTER = 10, CURSOR = 11, BRIGHTNESS = 12;

    interface Events {
        void compare(Link l, String code, String mac);
        void ready(Link l, String mac);
        /** On the link's own thread. */
        void message(Link l, int kind, byte[] body);
        /** On the link's own thread. The bytes are only good until this returns. */
        void video(Link l, byte[] b, int at, int end);
        /** `why` is worth showing, or null. */
        void closed(Link l, String why);
    }
    interface Secrets { byte[] get(String id); void save(String id, byte[] secret); }

    private enum Stage { HELLO, REVEAL, PROOF, COMPARING, READY, CLOSED }
    private final Pipe pipe; private final Events events; private final Secrets secrets;
    private final String id, name, model; private final double[] size;
    volatile String mime = MediaFormat.MIMETYPE_VIDEO_HEVC;
    private final byte[] key = Crypto.random(32), nonce = Crypto.random(32), pub = Crypto.publicKey(key);
    private final HandlerThread thread = new HandlerThread("link", android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY);
    private Handler out;
    private volatile Stage stage = Stage.HELLO;
    private String peerId, peerName, code;
    private byte[] commit, transcript = new byte[0], newSecret;
    private SecretKeySpec sendKey, receiveKey; private Cipher seal, open;
    private long sent, received;
    private boolean iAgree, theyAgree, theyKnowUs, theyTrustOld, peerJudged, judged;
    private volatile long heard = SystemClock.elapsedRealtime();

    Link(Pipe p, String id, String name, String model, double[] size, Secrets s, Events e) {
        pipe = p; this.id = id; this.name = name; this.model = model; this.size = size;
        secrets = s; events = e;
    }

    void start() {
        thread.start(); out = new Handler(thread.getLooper());
        out.postDelayed(beat, 1500);
        Thread r = new Thread(this::run, "reader"); r.start();
    }

    private final Runnable beat = new Runnable() { public void run() {
        if (stage == Stage.CLOSED) return;
        if (SystemClock.elapsedRealtime() - heard > 6000) { close("The Mac stopped answering."); return; }
        if (stage == Stage.COMPARING || stage == Stage.READY) write(PING, new byte[0]);
        out.postDelayed(this, 1500);
    } };

    // MARK: Reading

    private void run() {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY);
        byte[] head = new byte[4], in = new byte[8192], plain = new byte[8192];
        try {
            while (stage != Stage.CLOSED) {
                pipe.read(head, 4);
                int n = ByteBuffer.wrap(head).getInt();
                // Strangers get to send very little.
                if (n <= 0 || n > (stage == Stage.READY ? 24_000_000 : 4096)) { close("The Mac sent something unexpected."); return; }
                if (in.length < n) { in = new byte[n + n / 2]; plain = new byte[n + n / 2]; }
                pipe.read(in, n);
                heard = SystemClock.elapsedRealtime();
                if (stage == Stage.HELLO || stage == Stage.REVEAL) { greet(Arrays.copyOf(in, n)); continue; }
                if (n <= 16) throw new IllegalStateException();
                open.init(Cipher.DECRYPT_MODE, receiveKey, new GCMParameterSpec(128, iv(received++)));
                int m = open.doFinal(in, 0, n, plain, 0);
                if (m < 1) throw new IllegalStateException();
                if (stage == Stage.READY && plain[0] == VIDEO) events.video(this, plain, 1, m); else handle(plain[0], Arrays.copyOfRange(plain, 1, m));
            }
        } catch (java.io.IOException e) { close("The link was cut."); }
        catch (Exception e) { close("The link could not be secured. Try again."); }
    }

    private synchronized void greet(byte[] d) throws Exception {
        JSONObject j = new JSONObject(new String(d, StandardCharsets.UTF_8));
        transcript = Crypto.join(transcript, d);
        if (stage == Stage.HELLO) {
            int theirs = j.getInt("v"); boolean same = theirs >= OLDEST;
            Set<String> hostCodecs = new HashSet<>();
            JSONArray ca = j.optJSONArray("codecs");
            if (ca != null) for (int i = 0; i < ca.length(); i++) {
                String c = ca.optString(i, null);
                if (c != null) hostCodecs.add(c.toLowerCase(Locale.ROOT));
            }
            if (hostCodecs.isEmpty()) hostCodecs.add("hevc");
            Capabilities.Choice choice = Capabilities.pick(hostCodecs);
            mime = choice.mime;
            JSONObject r = new JSONObject().put("v", same ? Math.min(theirs, VERSION) : VERSION).put("id", id).put("name", name).put("os", "android").put("model", model)
                .put("key", text(same ? pub : new byte[0])).put("nonce", text(same ? nonce : new byte[0])).put("size", size(size));
            if (choice.wireCodec != null) r.put("codec", choice.wireCodec);
            if (choice.maxW > 0 && choice.maxH > 0) { r.put("maxW", choice.maxW); r.put("maxH", choice.maxH); }
            byte[] b = r.toString().getBytes(StandardCharsets.UTF_8);
            if (!same) { out.post(() -> { frame(b, b.length); close("Update Magic Screen on both devices."); }); return; }
            peerId = j.getString("id"); peerName = j.getString("name"); if (peerName.length() > 60) peerName = peerName.substring(0, 60);
            commit = bytes(j.getString("commit")); transcript = Crypto.join(transcript, b);
            stage = Stage.REVEAL;
            out.post(() -> frame(b, b.length));
        } else {
            byte[] k = bytes(j.getString("key")), n = bytes(j.getString("nonce"));
            if (!MessageDigest.isEqual(Crypto.sha(k, n), commit)) throw new IllegalStateException();
            lock(k, n);
        }
    }

    private void lock(byte[] theirs, byte[] macNonce) throws Exception {
        byte[] shared = Crypto.agree(key, theirs), salt = Crypto.join(macNonce, nonce);
        transcript = Crypto.sha(transcript);
        receiveKey = new SecretKeySpec(derive(shared, salt, "to ipad"), "AES"); sendKey = new SecretKeySpec(derive(shared, salt, "to mac"), "AES");
        seal = Cipher.getInstance("AES/GCM/NoPadding"); open = Cipher.getInstance("AES/GCM/NoPadding");
        newSecret = derive(shared, salt, "remember");
        long n = Long.remainderUnsigned(ByteBuffer.wrap(derive(shared, salt, "code")).getLong(), 1_000_000);
        code = String.format(Locale.ROOT, "%03d %03d", n / 1000, n % 1000);
        stage = Stage.PROOF;
        byte[] old = secrets.get(peerId);
        send(PROOF, Crypto.hmac(old != null ? old : Crypto.random(32), "ipad".getBytes(StandardCharsets.UTF_8), transcript));
    }
    private byte[] derive(byte[] shared, byte[] salt, String what) throws Exception { return Crypto.derive(shared, salt, Crypto.join(("magic screen 1 " + what).getBytes(StandardCharsets.UTF_8), transcript)); }

    private synchronized void handle(int kind, byte[] body) throws Exception {
        if (kind == PING || stage == Stage.CLOSED) return;
        if (kind == BYE) { close(null); return; }
        if (stage == Stage.PROOF && kind == PROOF) {
            byte[] s = secrets.get(peerId);
            theyKnowUs = s != null && MessageDigest.isEqual(body, Crypto.hmac(s, "mac".getBytes(StandardCharsets.UTF_8), transcript));
            send(AGREE, new byte[] { (byte) (theyKnowUs ? 1 : 0) });
            stage = Stage.COMPARING; settle();
        } else if ((stage == Stage.PROOF || stage == Stage.COMPARING) && kind == AGREE && body.length > 0) {
            if (body[0] == 1 && !peerJudged) theyTrustOld = true; else if (body[0] == 2) theyAgree = true;
            peerJudged = true; settle();
        } else if (stage == Stage.READY) events.message(this, kind, body);
        else throw new IllegalStateException();
    }

    // MARK: Trust

    private void settle() {
        if (stage != Stage.COMPARING || !peerJudged) return;
        boolean known = theyKnowUs && theyTrustOld;
        if (known || (iAgree && theyAgree)) {
            if (!known) secrets.save(peerId, newSecret);
            stage = Stage.READY; events.ready(this, peerName); return;
        }
        if (!judged) { judged = true; events.compare(this, code, peerName); }
    }
    /** The person says the codes match. */
    synchronized void agree() { if (stage != Stage.COMPARING || iAgree) return; iAgree = true; send(AGREE, new byte[] { 2 }); settle(); }

    // MARK: Sending

    void send(int kind, byte[] body) { if (stage != Stage.CLOSED) out.post(() -> write(kind, body)); }
    void sendLater(int kind, long ms) { if (stage != Stage.CLOSED) out.postDelayed(() -> write(kind, new byte[0]), ms); }
    void sendSize(double[] s) { try { send(SIZE, size(s).toString().getBytes(StandardCharsets.UTF_8)); } catch (Exception e) { } }

    private void write(int kind, byte[] body) {
        if (stage == Stage.CLOSED || sendKey == null) return;
        try {
            seal.init(Cipher.ENCRYPT_MODE, sendKey, new GCMParameterSpec(128, iv(sent++)));
            seal.update(new byte[] { (byte) kind });
            byte[] b = seal.doFinal(body);
            frame(b, b.length);
        } catch (Exception e) { close(null); }
    }
    private void frame(byte[] b, int n) {
        byte[] d = new byte[n + 4]; ByteBuffer.wrap(d).putInt(n).put(b, 0, n);
        try { pipe.write(d, d.length); } catch (java.io.IOException e) { close("The link was cut."); }
    }

    private static byte[] iv(long n) { return ByteBuffer.allocate(12).putInt(0).putLong(n).array(); }
    private static String text(byte[] b) { return Base64.getEncoder().encodeToString(b); }
    private static byte[] bytes(String s) { return Base64.getDecoder().decode(s); }
    private static JSONObject size(double[] s) throws Exception { return new JSONObject().put("width", s[0]).put("height", s[1]).put("scale", s[2]); }

    // MARK: Ending

    boolean silent() { return stage == Stage.HELLO; }
    /** On purpose, telling the Mac. */
    void stop() { out.post(() -> { write(BYE, new byte[0]); close(null); }); }
    /** Without a goodbye, so the Mac waits for this device to come back. */
    void cut() { close(null); }

    private void close(String why) {
        synchronized (this) { if (stage == Stage.CLOSED) return; stage = Stage.CLOSED; }
        new Thread(pipe::close, "goodbye").start(); thread.quitSafely();          // the cable may have to wait, and the screen must not
        events.closed(this, why);
    }
}
