package com.nhajuly.magicscreen;

import android.app.*;
import android.content.*;
import android.graphics.*;
import android.graphics.drawable.*;
import android.hardware.usb.*;
import android.net.nsd.*;
import android.net.wifi.WifiManager;
import android.os.*;
import android.provider.Settings;
import android.util.Base64;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.util.*;

/** Waits for the Mac, shows its pictures, and sends touches back. The Mac always starts the connection. */
public final class Main extends Activity implements Link.Events, Fingers.Out {
    static final int PORT = 52931, BLUE = 0xFF295CF2, BACK = 0xFF090B0F, GREY = 0xFF9AA0AC;
    private static Accessory cable;          // outlives this window: Android can't interrupt a read from the cable
    private static Main front;

    private final Handler main = new Handler(Looper.getMainLooper());
    private SharedPreferences saved; private float dp; private boolean phone;
    private final Player player = new Player();
    private volatile Link link, guest; private boolean active; private volatile boolean wantsKey;
    private volatile ServerSocket door; private NsdManager nsd; private NsdManager.RegistrationListener notice;
    private WifiManager.WifiLock radio; private double[] told; private String mac = "";

    private FrameLayout root, stage; private SurfaceView screen; private LinearLayout page, bar, codeButtons; private TextView title, text, code; private Button connect; private ImageView hand, arrow, icon; private View ring;
    private Fingers fingers; private boolean touch;

    // MARK: Life

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        saved = getSharedPreferences("magic", 0); dp = getResources().getDisplayMetrics().density;
        phone = getResources().getConfiguration().smallestScreenWidthDp < 600; touch = saved.getBoolean("touch", true);
        nsd = getSystemService(NsdManager.class);
        radio = ((WifiManager) getApplicationContext().getSystemService(WIFI_SERVICE)).createWifiLock(Build.VERSION.SDK_INT >= 29 ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY : WifiManager.WIFI_MODE_FULL_HIGH_PERF, "Magic Screen");
        radio.setReferenceCounted(false);
        build();
        if ((getApplicationInfo().flags & android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) try { Class.forName("com.nhajuly.magicscreen.TestPort").getDeclaredMethod("start").invoke(null); } catch (ReflectiveOperationException e) { }
        IntentFilter f = new IntentFilter(ASK); f.addAction(UsbManager.ACTION_USB_ACCESSORY_DETACHED);
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(usb, f, RECEIVER_NOT_EXPORTED); else registerReceiver(usb, f);
        if (Build.VERSION.SDK_INT >= 33) getOnBackInvokedDispatcher().registerOnBackInvokedCallback(0, this::back);
    }
    @Override protected void onNewIntent(Intent i) { super.onNewIntent(i); plug(false); }
    @Override protected void onStart() { super.onStart(); active = true; front = this; listen(); plug(false); }

    /** Out of sight: let go cleanly and use nothing. The Mac waits a moment for us. */
    @Override protected void onStop() {
        super.onStop(); active = false; if (front == this) front = null;
        shut();
        Link g = guest, l = link; guest = link = null;
        if (g != null) g.cut(); if (l != null) l.cut();
        end();
    }
    @Override protected void onDestroy() { super.onDestroy(); unregisterReceiver(usb); player.setSurface(null); }
    @Override public void onBackPressed() { back(); }
    private void back() { if (link != null) showBar(5); else moveTaskToBack(true); }

    /** Folding and unfolding swaps the screen under us. The link stays, and the Mac is told the new size. */
    @Override public void onConfigurationChanged(android.content.res.Configuration c) {
        super.onConfigurationChanged(c);
        fit();
        if (fingers != null) { fingers.cancel(); fingers.setDensity(dp); }
        updateRefreshRate();
    }
    @SuppressWarnings("deprecation")
    private void updateRefreshRate() {
        Display d = Build.VERSION.SDK_INT >= 30 ? getDisplay() : getWindowManager().getDefaultDisplay();
        if (d != null) player.setRefreshRate(d.getRefreshRate());
    }

    // MARK: Being found on the network

    private void listen() {
        if (!active || door != null || link != null) return;
        ServerSocket s;
        try { s = new ServerSocket(); s.setReuseAddress(true); try { s.bind(new InetSocketAddress(PORT)); } catch (BindException e) { s = new ServerSocket(0); } } catch (IOException e) { return; }
        final ServerSocket mine = s; door = mine;
        new Thread(() -> { try { while (true) { Socket c = mine.accept(); try { c.setTrafficClass(0xB8); welcome(new SocketPipe(c)); } catch (IOException e) { c.close(); } } } catch (IOException e) { } }, "door").start();
        NsdServiceInfo i = new NsdServiceInfo(); i.setServiceName(name()); i.setServiceType("_magicscreen._tcp"); i.setPort(mine.getLocalPort());
        notice = new NsdManager.RegistrationListener() {
            public void onServiceRegistered(NsdServiceInfo i) { android.util.Log.i("MagicScreen", "findable as " + i.getServiceName()); }
            public void onRegistrationFailed(NsdServiceInfo i, int e) { android.util.Log.w("MagicScreen", "not findable " + e); }
            public void onServiceUnregistered(NsdServiceInfo i) { }
            public void onUnregistrationFailed(NsdServiceInfo i, int e) { }
        };
        nsd.registerService(i, NsdManager.PROTOCOL_DNS_SD, notice);
    }
    private void shut() {
        ServerSocket d = door; door = null;
        if (d != null) try { d.close(); } catch (IOException e) { }
        if (notice != null) { try { nsd.unregisterService(notice); } catch (IllegalArgumentException e) { } notice = null; }
    }

    // MARK: The cable

    private static final String ASK = "com.nhajuly.magicscreen.CABLE";
    private final BroadcastReceiver usb = new BroadcastReceiver() { public void onReceive(Context c, Intent i) {
        if (ASK.equals(i.getAction())) { if (i.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)) plug(true); }
        else { Accessory a = cable; cable = null; if (a != null) a.close(); }
    } };

    private void plug(boolean asked) {
        if (cable != null && !cable.gone) return;
        cable = null;
        UsbManager m = getSystemService(UsbManager.class); UsbAccessory[] all = m == null ? null : m.getAccessoryList();
        if (all == null || all.length == 0) return;
        UsbAccessory a = all[0];
        if (!"Magic Screen".equals(a.getModel())) return;
        if (!m.hasPermission(a)) {
            if (!asked) m.requestPermission(a, PendingIntent.getBroadcast(this, 0, new Intent(ASK).setPackage(getPackageName()), Build.VERSION.SDK_INT >= 31 ? PendingIntent.FLAG_MUTABLE : 0));
            return;
        }
        ParcelFileDescriptor p = m.openAccessory(a);
        if (p != null) attach(new FileInputStream(p.getFileDescriptor()), new FileOutputStream(p.getFileDescriptor()), p);
    }
    static void attach(InputStream in, OutputStream out, Closeable plug) {
        Accessory a = new Accessory(in, out, plug, p -> { Main f = front; return f != null && f.welcome(p); });
        cable = a; a.onGone = () -> { if (cable == a) cable = null; };
    }

    // MARK: Linking

    /** One at a time, and nobody can interrupt while a code is being compared. Called off the main thread. */
    private synchronized boolean welcome(Pipe p) {
        Link g = guest;
        if (g != null && g.silent()) { guest = null; g.cut(); }          // someone who only knocked
        if (!active || guest != null || root.getWidth() == 0) { p.close(); return false; }
        Link l = new Link(p, id(), name(), Build.MODEL, size(), secrets, this);
        guest = l; l.start(); return true;
    }

    @Override public void compare(Link l, String c, String from) { main.post(() -> {
        if (l != guest) return;
        // Someone new can't take over a screen that is in use.
        if (link != null) { guest = null; l.stop(); return; }
        title.setText("Same code?"); text.setText("Check that " + from + " shows this code. You only do this once."); mac = from;
        code.setText(c); code.setVisibility(View.VISIBLE); codeButtons.setVisibility(View.VISIBLE); connect.setEnabled(true); connect.setAlpha(1);
    }); }

    @Override public void ready(Link l, String from) {
        if (l == guest) player.setCodec(l.mime);
        main.post(() -> {
            if (l != guest) return;
            Link old = link; link = l; guest = null; mac = from;
            if (old != null) { old.cut(); fingers.cancel(); }          // from Wi-Fi to the cable
            player.setCodec(l.mime);
            updateRefreshRate();
            page.setVisibility(View.GONE); hand.setVisibility(View.VISIBLE); full(true);
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            try { radio.acquire(); } catch (RuntimeException e) { }
            // Being findable costs the Wi-Fi radio time. Stop while in use.
            shut(); told = null; tellSize(); tellLight();
            if (old == null) showBar(5);
            placeHand();
        });
    }

    @Override public void video(Link l, byte[] b, int at, int end) {
        if (end - at < 6) return;
        int number = ByteBuffer.wrap(b, at, 4).getInt();
        boolean ok = player.show(b, at, end, n -> l.send(Link.ACK, ByteBuffer.allocate(4).putInt(n).array()));
        if (!ok) {
            l.send(Link.ACK, ByteBuffer.allocate(4).putInt(number).array());
            // Not faster than a few times a second, or the two would keep each other busy.
            if (!wantsKey) { wantsKey = true; main.postDelayed(() -> { wantsKey = false; l.send(Link.NEED_KEY, new byte[0]); }, 80); }
        }
    }

    @Override public void message(Link l, int kind, byte[] b) {
        ByteBuffer d = ByteBuffer.wrap(b);
        if (kind == Link.POINTER) { float x = b.length >= 8 ? d.getFloat() : -1, y = b.length >= 8 ? d.getFloat() : -1; main.post(() -> { arrowX = x; arrowY = y; placeArrow(); }); }
        else if (kind == Link.CURSOR && b.length > 16) {
            float hx = d.getFloat(), hy = d.getFloat(), w = d.getFloat(), h = d.getFloat(); Bitmap i = BitmapFactory.decodeByteArray(b, 16, b.length - 16);
            if (i != null) main.post(() -> { arrow.setImageBitmap(i); hotX = hx; hotY = hy; arrowW = w; arrowH = h; placeArrow(); });
        } else if (kind == Link.BRIGHTNESS && b.length == 4) { float v = d.getFloat(); if (!Float.isNaN(v)) main.post(() -> { if (l == link) light(Math.max(clamp(v), 0.01f)); }); }
    }
    private float arrowX = -1, arrowY = -1, hotX, hotY, arrowW, arrowH;
    /** The Mac's pointer, drawn here so that it moves without waiting for a new picture. */
    private void placeArrow() {
        if (arrowX < 0 || arrowW <= 0) { arrow.setVisibility(View.GONE); return; }
        int w = Math.max(Math.round(arrowW * stage.getWidth()), 1), h = Math.max(Math.round(arrowH * stage.getHeight()), 1);
        ViewGroup.LayoutParams p = arrow.getLayoutParams(); if (p.width != w || p.height != h) { p.width = w; p.height = h; arrow.setLayoutParams(p); }
        arrow.setTranslationX((arrowX - hotX) * stage.getWidth()); arrow.setTranslationY((arrowY - hotY) * stage.getHeight()); arrow.setVisibility(View.VISIBLE);
    }
    /** Only while this app is in front, so no permission is needed and the tablet's own setting stays as it was. Below zero gives it back. */
    private void light(float v) { WindowManager.LayoutParams p = getWindow().getAttributes(); p.screenBrightness = v; getWindow().setAttributes(p); }
    private void tellLight() {
        float now = 0.5f;
        try {
            int raw = Settings.System.getInt(getContentResolver(), Settings.System.SCREEN_BRIGHTNESS);
            now = raw / (raw > 255 ? (raw <= 4095 ? 4095f : 10000f) : 255f);
        } catch (Settings.SettingNotFoundException e) { }
        link.send(Link.BRIGHTNESS, ByteBuffer.allocate(4).putFloat(clamp(now)).array());
    }

    @Override public void closed(Link l, String why) { main.post(() -> {
        if (why != null) android.util.Log.i("MagicScreen", "closed: " + why);
        if (l == guest) { guest = null; if (link == null) { end(); if (why != null && why.startsWith("Update")) text.setText(why); } } else if (l == link) { link = null; end(); }
    }); }

    private void leave() { Link g = guest, l = link; guest = link = null; if (g != null) g.stop(); if (l != null) l.stop(); end(); }

    private void end() {
        fingers.cancel(); player.stop(); main.removeCallbacks(hideBar); bar.setVisibility(View.GONE); hand.setVisibility(View.GONE); full(false);
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (radio.isHeld()) radio.release();
        light(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE); arrowX = -1; placeArrow();
        ready(); listen();
    }
    private void ready() {
        page.setVisibility(View.VISIBLE); code.setVisibility(View.GONE); codeButtons.setVisibility(View.GONE);
        title.setText("Ready for your Mac"); text.setText("Open Magic Screen on the Mac and choose this " + (phone ? "phone" : "tablet") + ".\nUse the same Wi-Fi, or plug in a USB cable.");
    }

    /** Sent as half the real pixels at two pixels a point, whatever Android's own scale is; the Mac decides the rest. */
    private double[] size() { return new double[] { Math.max(stage.getWidth() / 2.0, 200), Math.max(stage.getHeight() / 2.0, 200), 2 }; }
    private final Runnable sizeLater = this::tellSize;
    private void tellSize() {
        Link l = link; double[] s = size();
        if (l == null || stage.getWidth() <= 0 || stage.getHeight() <= 0 || Arrays.equals(s, told)) return;
        told = s; l.sendSize(s);
    }

    // MARK: What is remembered

    private String id() { String s = saved.getString("id", null); if (s == null) { s = UUID.randomUUID().toString().toUpperCase(Locale.ROOT); saved.edit().putString("id", s).apply(); } return s; }
    private String name() {
        ContentResolver r = getContentResolver();
        String s = Settings.Global.getString(r, "device_name");
        if (s == null || s.isEmpty()) s = Settings.Secure.getString(r, "bluetooth_name");
        if (s == null || s.isEmpty()) s = Settings.Global.getString(r, "unified_device_name");
        if (s == null || s.isEmpty()) s = Build.MODEL;
        return s.length() > 40 ? s.substring(0, 40) : s;
    }
    private final Link.Secrets secrets = new Link.Secrets() {
        public byte[] get(String id) { String s = saved.getString("mac " + id, null); return s == null ? null : Base64.decode(s, Base64.NO_WRAP); }
        public void save(String id, byte[] b) { saved.edit().putString("mac " + id, Base64.encodeToString(b, Base64.NO_WRAP)).apply(); }
    };

    // MARK: Touch

    @Override public void touch(int act, float x, float y, float dx, float dy) {
        Link l = link; if (l == null) return;
        l.send(Link.TOUCH, ByteBuffer.allocate(17).put((byte) act).putFloat(x).putFloat(y).putFloat(dx).putFloat(dy).array());
    }
    @Override public void three() { showBar(5); }
    /** Shows that the hold was noticed: lift for a right-click, or move to drag. */
    @Override public void ring(boolean show, float x, float y) {
        if (show) { ring.setTranslationX(x - ring.getWidth() / 2f); ring.setTranslationY(y - ring.getHeight() / 2f); }
        ring.animate().alpha(show ? 1 : 0).setDuration(150);
    }
    private void setTouch(boolean b) {
        touch = b; saved.edit().putBoolean("touch", b).apply(); fingers.setOn(b);
        hand.setImageResource(b ? R.drawable.hand : R.drawable.hand_off); hand.setBackground(circle(b ? BLUE : 0xFF474747)); hand.setContentDescription(b ? "Touch, on" : "Touch, off");
    }

    // MARK: The screen

    private int px(float v) { return Math.round(v * dp); }
    private Drawable circle(int c) { GradientDrawable g = new GradientDrawable(); g.setShape(GradientDrawable.OVAL); g.setColor(c); g.setStroke(px(1), 0x59FFFFFF); return g; }
    private Drawable pill(int c, float r) { GradientDrawable g = new GradientDrawable(); g.setColor(c); g.setCornerRadius(px(r)); return new RippleDrawable(android.content.res.ColorStateList.valueOf(0x33FFFFFF), g, null); }
    private TextView label(float size, int colour, boolean strong) { TextView t = new TextView(this); t.setTextSize(size); t.setTextColor(colour); t.setGravity(Gravity.CENTER); if (strong) { t.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL)); t.setLetterSpacing(0.02f); } t.setLineSpacing(px(4), 1); return t; }
    private Button button(String s, int colour, View.OnClickListener l) { Button b = new Button(this, null, 0, android.R.style.Widget_Material_Button_Borderless); b.setText(s); b.setAllCaps(false); b.setTextSize(17); b.setTextColor(Color.WHITE); b.setBackground(pill(colour, 24)); b.setPadding(px(26), 0, px(26), 0); b.setMinHeight(px(48)); b.setStateListAnimator(null); b.setOnClickListener(l); return b; }
    private LinearLayout.LayoutParams row(int top) { LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-2, -2); p.topMargin = px(top); return p; }

    private void build() {
        root = new FrameLayout(this); root.setBackgroundColor(Color.BLACK);
        stage = new FrameLayout(this); screen = new SurfaceView(this); stage.addView(screen, new FrameLayout.LayoutParams(-1, -1)); root.addView(stage, new FrameLayout.LayoutParams(-1, -1));
        screen.getHolder().addCallback(new SurfaceHolder.Callback() {
            public void surfaceCreated(SurfaceHolder h) { player.setSurface(h.getSurface()); Link l = link; if (l != null) l.send(Link.NEED_KEY, new byte[0]); }
            public void surfaceChanged(SurfaceHolder h, int f, int w, int t) { player.setSurface(h.getSurface()); }
            public void surfaceDestroyed(SurfaceHolder h) { player.setSurface(null); }
        });
        fingers = new Fingers(stage, this);
        stage.setOnTouchListener((v, e) -> link != null && fingers.event(e));
        stage.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> { if (r - l != or - ol || b - t != ob - ot) { main.removeCallbacks(sizeLater); main.postDelayed(sizeLater, 350); main.post(this::placeHand); main.post(this::placeArrow); if (Build.VERSION.SDK_INT >= 29) v.setSystemGestureExclusionRects(Collections.singletonList(new Rect(0, 0, r - l, b - t))); } });
        // A phone's camera cut-out would hide part of the desktop, so stay clear of it.
        root.setOnApplyWindowInsetsListener((v, i) -> { if (Build.VERSION.SDK_INT >= 28) { DisplayCutout c = i.getDisplayCutout(); FrameLayout.LayoutParams p = (FrameLayout.LayoutParams) stage.getLayoutParams(); int l = c == null ? 0 : c.getSafeInsetLeft(), t = c == null ? 0 : c.getSafeInsetTop(), r = c == null ? 0 : c.getSafeInsetRight(), b = c == null ? 0 : c.getSafeInsetBottom(); if (p.leftMargin != l || p.topMargin != t || p.rightMargin != r || p.bottomMargin != b) { p.setMargins(l, t, r, b); stage.setLayoutParams(p); } } return i; });

        ring = new View(this); GradientDrawable g = new GradientDrawable(); g.setShape(GradientDrawable.OVAL); g.setColor(0x2EFFFFFF); g.setStroke(px(2), 0xB3FFFFFF); ring.setBackground(g); ring.setAlpha(0); stage.addView(ring, new FrameLayout.LayoutParams(px(68), px(68)));

        arrow = new ImageView(this); arrow.setScaleType(ImageView.ScaleType.FIT_XY); arrow.setVisibility(View.GONE); stage.addView(arrow, new FrameLayout.LayoutParams(1, 1));
        hand = new ImageView(this); hand.setScaleType(ImageView.ScaleType.CENTER_INSIDE); hand.setPadding(px(11), px(11), px(11), px(11)); hand.setAlpha(0.7f); hand.setVisibility(View.GONE); stage.addView(hand, new FrameLayout.LayoutParams(px(48), px(48)));
        hand.setOnClickListener(v -> setTouch(!touch)); hand.setOnTouchListener(new View.OnTouchListener() {
            float sx, sy, ox, oy; boolean going;
            public boolean onTouch(View v, MotionEvent e) {
                if (e.getActionMasked() == MotionEvent.ACTION_DOWN) { sx = e.getRawX(); sy = e.getRawY(); ox = v.getTranslationX(); oy = v.getTranslationY(); going = false; v.setAlpha(1); }
                else if (e.getActionMasked() == MotionEvent.ACTION_MOVE) { float x = e.getRawX() - sx, y = e.getRawY() - sy; if (Math.hypot(x, y) > px(8)) going = true; if (going) { v.setTranslationX(ox + x); v.setTranslationY(oy + y); } }
                else if (e.getActionMasked() == MotionEvent.ACTION_UP || e.getActionMasked() == MotionEvent.ACTION_CANCEL) {
                    v.setAlpha(0.7f);
                    if (going) { float w = Math.max(stage.getWidth() - v.getWidth() - px(16), 1), h = Math.max(stage.getHeight() - v.getHeight() - px(16), 1); saved.edit().putFloat("handX", clamp((v.getTranslationX() - px(8)) / w)).putFloat("handY", clamp((v.getTranslationY() - px(8)) / h)).apply(); placeHand(); }
                    else if (e.getActionMasked() == MotionEvent.ACTION_UP) v.performClick();
                }
                return true;
            }
        });

        page = new LinearLayout(this); page.setOrientation(LinearLayout.VERTICAL); page.setGravity(Gravity.CENTER); page.setBackgroundColor(BACK); page.setPadding(px(24), px(16), px(24), px(16));
        icon = new ImageView(this); icon.setImageResource(R.drawable.tablet); page.addView(icon, new LinearLayout.LayoutParams(1, 1));
        title = label(24, Color.WHITE, true); page.addView(title, row(8));
        text = label(16, GREY, false); page.addView(text, row(12));
        code = label(40, Color.WHITE, false); code.setTypeface(Typeface.MONOSPACE); page.addView(code, row(14));
        codeButtons = new LinearLayout(this); page.addView(codeButtons, row(16));
        codeButtons.addView(button("Cancel", 0xFF2A2F3A, v -> leave()));
        connect = button("Connect", BLUE, v -> { Link l = guest; if (l == null) return; connect.setEnabled(false); connect.setAlpha(0.5f); text.setText("Now click Codes match on " + mac + "."); l.agree(); });
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-2, -2); p.leftMargin = px(14); codeButtons.addView(connect, p);
        root.addView(page, new FrameLayout.LayoutParams(-1, -1));

        bar = new LinearLayout(this); bar.setOrientation(LinearLayout.VERTICAL); bar.setGravity(Gravity.CENTER); bar.setPadding(px(18), px(16), px(18), px(14)); GradientDrawable bg = new GradientDrawable(); bg.setColor(0xF01B1F28); bg.setCornerRadius(px(18)); bar.setBackground(bg); bar.setVisibility(View.GONE);
        bar.addView(button("Disconnect", BLUE, v -> leave())); TextView hint = label(13, GREY, false); hint.setText("Tap with three fingers to see this again"); bar.addView(hint, row(10));
        FrameLayout.LayoutParams at = new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.CENTER_HORIZONTAL); at.topMargin = px(20); root.addView(bar, at);
        setContentView(root); setTouch(touch); ready(); fit(); getWindow().setStatusBarColor(Color.TRANSPARENT); getWindow().setNavigationBarColor(Color.TRANSPARENT);
    }
    /** Sizes that depend on the screen, which changes when a phone unfolds. */
    private void fit() {
        dp = getResources().getDisplayMetrics().density; phone = getResources().getConfiguration().smallestScreenWidthDp < 600;
        LinearLayout.LayoutParams i = (LinearLayout.LayoutParams) icon.getLayoutParams(); i.width = i.height = px(phone ? 72 : 112); icon.setLayoutParams(i);
        title.setTextSize(phone ? 24 : 34); title.setLayoutParams(row(phone ? 8 : 18)); text.setTextSize(phone ? 16 : 19); code.setTextSize(phone ? 40 : 60);
        ViewGroup.LayoutParams h = hand.getLayoutParams(); h.width = h.height = px(48); hand.setLayoutParams(h); hand.setPadding(px(11), px(11), px(11), px(11));
        if (guest == null && link == null) ready();
    }
    private static float clamp(float v) { return Math.min(Math.max(v, 0), 1); }
    private void placeHand() {
        float w = Math.max(stage.getWidth() - px(48) - px(16), 1), h = Math.max(stage.getHeight() - px(48) - px(16), 1);
        hand.setTranslationX(px(8) + clamp(saved.getFloat("handX", 1)) * w); hand.setTranslationY(px(8) + clamp(saved.getFloat("handY", 0.5f)) * h);
    }
    private final Runnable hideBar = () -> bar.setVisibility(View.GONE);
    private void showBar(int s) { if (link == null) return; bar.setVisibility(View.VISIBLE); main.removeCallbacks(hideBar); main.postDelayed(hideBar, s * 1000L); }

    @SuppressWarnings("deprecation")
    private void full(boolean on) {
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController c = getWindow().getInsetsController(); if (c == null) return;
            c.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            if (on) c.hide(WindowInsets.Type.systemBars()); else c.show(WindowInsets.Type.systemBars());
        } else root.setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | (on ? View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY : 0));
    }
    @Override public void onWindowFocusChanged(boolean has) { super.onWindowFocusChanged(has); if (has && link != null) full(true); }
}
