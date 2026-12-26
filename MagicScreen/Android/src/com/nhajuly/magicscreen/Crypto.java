package com.nhajuly.magicscreen;

import java.io.ByteArrayOutputStream;
import java.math.BigInteger;
import java.security.*;
import java.util.Arrays;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

final class Crypto {
    static final SecureRandom random = new SecureRandom();
    static byte[] random(int n) { byte[] b = new byte[n]; random.nextBytes(b); return b; }

    static byte[] join(byte[]... parts) { ByteArrayOutputStream o = new ByteArrayOutputStream(); for (byte[] p : parts) o.write(p, 0, p.length); return o.toByteArray(); }
    static byte[] sha(byte[]... parts) throws GeneralSecurityException { MessageDigest d = MessageDigest.getInstance("SHA-256"); for (byte[] p : parts) d.update(p); return d.digest(); }
    static byte[] hmac(byte[] key, byte[]... parts) throws GeneralSecurityException { Mac m = Mac.getInstance("HmacSHA256"); m.init(new SecretKeySpec(key, "HmacSHA256")); for (byte[] p : parts) m.update(p); return m.doFinal(); }
    /** HKDF with SHA-256, 32 bytes out. */
    static byte[] derive(byte[] shared, byte[] salt, byte[] info) throws GeneralSecurityException { return hmac(hmac(salt, shared), info, new byte[] { 1 }); }

    // X25519 (RFC 7748). Android offers it only from version 13, and this has to run on older tablets too. Each key is used for one link and then thrown away.
    private static final BigInteger P = BigInteger.ONE.shiftLeft(255).subtract(BigInteger.valueOf(19)), A24 = BigInteger.valueOf(121665);
    static byte[] publicKey(byte[] secret) { byte[] nine = new byte[32]; nine[0] = 9; return x25519(secret, nine); }

    /** The shared secret. Refuses the few broken keys that would give the same result for everyone. */
    static byte[] agree(byte[] secret, byte[] theirs) throws GeneralSecurityException {
        if (theirs.length != 32) throw new GeneralSecurityException("key");
        byte[] s = x25519(secret, theirs); int any = 0;
        for (byte b : s) any |= b;
        if (any == 0) throw new GeneralSecurityException("key");
        return s;
    }

    static byte[] x25519(byte[] secret, byte[] u) {
        byte[] k = secret.clone(), p = u.clone();
        k[0] &= (byte) 248; k[31] &= 127; k[31] |= 64; p[31] &= 127;
        BigInteger x1 = number(p).mod(P), x2 = BigInteger.ONE, z2 = BigInteger.ZERO, x3 = x1, z3 = BigInteger.ONE;
        boolean swap = false;
        for (int t = 254; t >= 0; t--) {
            boolean bit = (k[t >> 3] >> (t & 7) & 1) == 1;
            if (swap != bit) { BigInteger a = x2; x2 = x3; x3 = a; a = z2; z2 = z3; z3 = a; }
            swap = bit;
            BigInteger a = x2.add(z2), aa = a.multiply(a).mod(P), b = x2.subtract(z2), bb = b.multiply(b).mod(P), e = aa.subtract(bb);
            BigInteger da = x3.subtract(z3).multiply(a).mod(P), cb = x3.add(z3).multiply(b).mod(P), s = da.add(cb), d = da.subtract(cb);
            x3 = s.multiply(s).mod(P); z3 = x1.multiply(d.multiply(d).mod(P)).mod(P);
            x2 = aa.multiply(bb).mod(P); z2 = e.multiply(aa.add(A24.multiply(e))).mod(P);
        }
        if (swap) { x2 = x3; z2 = z3; }
        byte[] big = x2.multiply(z2.modPow(P.subtract(BigInteger.valueOf(2)), P)).mod(P).toByteArray(), out = new byte[32];
        for (int i = 0; i < big.length && i < 32; i++) out[i] = big[big.length - 1 - i];
        return out;
    }
    private static BigInteger number(byte[] little) { byte[] b = new byte[little.length]; for (int i = 0; i < b.length; i++) b[i] = little[b.length - 1 - i]; return new BigInteger(1, b); }
}
