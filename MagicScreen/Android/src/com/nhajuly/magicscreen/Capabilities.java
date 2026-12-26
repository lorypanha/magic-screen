package com.nhajuly.magicscreen;

import android.media.*;
import android.os.Build;
import java.util.*;

/**
 * Checks what this device's video chip can actually decode at 60 fps.
 * Skips Google's software decoders (too slow) and Spreadtrum/Unisoc's hardware HEVC decoders (which render a black screen on a SurfaceView).
 * Picks H.264 when HEVC is missing or capped far below the screen's size.
 */
final class Capabilities {
    static final class Choice {
        final String mime;       // MIMETYPE_VIDEO_HEVC or MIMETYPE_VIDEO_AVC
        final String wireCodec;  // "avc" when asking for H.264, null for HEVC (matches older Macs)
        final int maxW, maxH;    // sustainable 60 fps ceiling, or 0 if unknown
        Choice(String mime, String wireCodec, int maxW, int maxH) {
            this.mime = mime; this.wireCodec = wireCodec; this.maxW = maxW; this.maxH = maxH;
        }
    }

    private static MediaCodecInfo[] cached;

    private static synchronized MediaCodecInfo[] codecs() {
        if (cached == null) {
            try { cached = new MediaCodecList(MediaCodecList.ALL_CODECS).getCodecInfos(); }
            catch (RuntimeException e) { cached = new MediaCodecInfo[0]; }
        }
        return cached;
    }

    static boolean isUsableHardware(MediaCodecInfo info, String mime) {
        if (info.isEncoder()) return false;
        boolean matches = false;
        for (String t : info.getSupportedTypes()) if (t.equalsIgnoreCase(mime)) { matches = true; break; }
        if (!matches) return false;
        String name = info.getName().toLowerCase(Locale.ROOT);
        if (name.startsWith("c2.android.") || name.startsWith("omx.google.")) return false;
        if (mime.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC) && (name.startsWith("omx.sprd.") || name.startsWith("c2.sprd."))) return false;
        return true;
    }

    /** First usable hardware decoder for `mime`, optionally requiring Android's low-latency feature. */
    static String bestDecoder(String mime, MediaFormat format, boolean requireLowLatency) {
        if (requireLowLatency && Build.VERSION.SDK_INT < 30) return null;
        for (MediaCodecInfo info : codecs()) {
            if (!isUsableHardware(info, mime)) continue;
            try {
                MediaCodecInfo.CodecCapabilities caps = info.getCapabilitiesForType(mime);
                if (requireLowLatency && !caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) continue;
                if (format == null || caps.isFormatSupported(format)) return info.getName();
            } catch (RuntimeException ignored) { }
        }
        return null;
    }

    /** Largest size that a usable hardware decoder can sustain at `fps`, independent of the current folded/windowed screen size. */
    static int[] maxSize(String mime, double fps) {
        int[] best = null;
        for (MediaCodecInfo info : codecs()) {
            if (!isUsableHardware(info, mime)) continue;
            try {
                MediaCodecInfo.VideoCapabilities vc = info.getCapabilitiesForType(mime).getVideoCapabilities();
                if (vc == null) continue;
                int uw = Math.min(3840, vc.getSupportedWidths().getUpper() & ~15);
                int uh = Math.min(2160, vc.getSupportedHeights().getUpper() & ~15);
                if (uw < 320 || uh < 240) continue;
                int[] fit = fit(vc, uw, uh, fps);
                if (fit != null && (best == null || (long) fit[0] * fit[1] > (long) best[0] * best[1])) best = fit;
            } catch (RuntimeException ignored) { }
        }
        return best;
    }

    private static int[] fit(MediaCodecInfo.VideoCapabilities vc, int uw, int uh, double fps) {
        if (vc.areSizeAndRateSupported(uw, uh, fps)) return new int[] { uw, uh };
        double lo = 0.1, hi = 1.0;
        int[] found = null;
        for (int i = 0; i < 12; i++) {
            double mid = (lo + hi) * 0.5;
            int w = Math.max(320, ((int) Math.round(uw * mid)) & ~15);
            int h = Math.max(240, ((int) Math.round(uh * mid)) & ~15);
            if (vc.areSizeAndRateSupported(w, h, fps)) { found = new int[] { w, h }; lo = mid; }
            else hi = mid;
        }
        return found;
    }

    static Choice pick(Set<String> hostCodecs) {
        boolean allowHevc = hostCodecs == null || hostCodecs.isEmpty() || hostCodecs.contains("hevc");
        boolean allowAvc = hostCodecs != null && hostCodecs.contains("avc");
        int[] hevc = allowHevc ? maxSize(MediaFormat.MIMETYPE_VIDEO_HEVC, 60.0) : null;
        int[] avc = allowAvc ? maxSize(MediaFormat.MIMETYPE_VIDEO_AVC, 60.0) : null;
        if (allowAvc && avc != null && (!allowHevc || hevc == null || (double) avc[0] * avc[1] >= 1.2 * hevc[0] * hevc[1])) {
            return new Choice(MediaFormat.MIMETYPE_VIDEO_AVC, "avc", avc[0], avc[1]);
        }
        if (allowHevc && hevc != null) return new Choice(MediaFormat.MIMETYPE_VIDEO_HEVC, null, hevc[0], hevc[1]);
        if (!allowHevc && allowAvc) return new Choice(MediaFormat.MIMETYPE_VIDEO_AVC, "avc", 0, 0);
        return new Choice(MediaFormat.MIMETYPE_VIDEO_HEVC, null, 0, 0);
    }
}
