using System.Buffers.Binary;
using System.Globalization;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace MagicScreen;

/// <summary>Zero-dependency HTTP + RFC 6455 WebSocket server on port 52932 serving a single-file browser receiver (Huawei MatePad HarmonyOS 5+, Linux, ChromeOS, any browser).</summary>
public sealed class WebReceiver
{
    public const int Port = 52932;
    const int MaxHttpBytes = 8192, MaxWsPayload = 65536;

    public Action<ScreenSize>? OnConnect;
    public Action<ScreenSize>? OnSize;
    public Action<Touch>? OnTouch;
    public Action? OnNeedKey;
    public Action? OnDisconnect;
    public string? Url { get; private set; }

    readonly Lock gate = new();
    TcpListener? listener;
    string token = "";
    WsSession? active;

    // fMP4 muxer state for the active WebSocket session
    bool sentInit, waitingForKey;
    long lastNeedKey;
    uint seq;
    ulong decodeTime;
    int lastW, lastH;
    byte[] lastSps = [], lastPps = [];

    public string? Start()
    {
        Stop();
        var newToken = RandomToken(12);
        var ip = LocalIPv4() ?? "127.0.0.1";
        var url = $"http://{ip}:{Port}/#t={newToken}";

        TcpListener l;
        try
        {
            l = new TcpListener(IPAddress.Any, Port);
            l.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            l.Start();
        }
        catch (Exception e) { Log.Note("web: " + e.Message); return null; }

        lock (gate) { token = newToken; listener = l; Url = url; }
        new Thread(() => AcceptLoop(l)) { IsBackground = true, Name = "web-accept" }.Start();
        Log.Note("web receiver listening on " + url);
        return url;
    }

    public void Stop()
    {
        TcpListener? old;
        WsSession? client;
        lock (gate)
        {
            old = listener; listener = null;
            client = active; active = null;
            token = ""; Url = null;
            ResetMuxerLocked();
        }
        try { old?.Stop(); } catch { }
        client?.Dispose();
    }

    /// <summary>Muxes a packed H.264 frame (from Frame.Pack(..., avc: true)) into fMP4 and streams it over WebSocket.</summary>
    public void SendPackedFrame(byte[] packed, int width, int height)
    {
        if (packed.Length < 5) return;
        int setCount = packed[4], offset = 5;
        byte[]? sps = null, pps = null;
        for (var i = 0; i < setCount; i++)
        {
            if (offset + 4 > packed.Length) return;
            var len = BinaryPrimitives.ReadInt32BigEndian(packed.AsSpan(offset)); offset += 4;
            if (len <= 0 || offset + len > packed.Length) return;
            var nal = packed.AsSpan(offset, len);
            var type = nal[0] & 31;
            if (type == 7) sps = nal.ToArray();
            else if (type == 8) pps = nal.ToArray();
            offset += len;
        }
        if (offset >= packed.Length) return;
        var avcc = packed[offset..];
        var isKey = sps != null && pps != null;

        Action? needKey = null;
        lock (gate)
        {
            if (active is not { } ws) return;
            var pending = ws.Pending;
            if (pending >= 6 || (pending >= 3 && !isKey))
            {
                waitingForKey = true;
                needKey = RequestKeyLocked();
            }
            else if (waitingForKey && !isKey)
            {
                needKey = RequestKeyLocked();
            }
            else
            {
                if (isKey)
                {
                    waitingForKey = false;
                    var needsInit = !sentInit || lastW != width || lastH != height
                        || !sps!.AsSpan().SequenceEqual(lastSps) || !pps!.AsSpan().SequenceEqual(lastPps);
                    if (needsInit)
                    {
                        var codec = FMP4Muxer.CodecString(sps!);
                        var meta = $"{{\"type\":\"codec\",\"codec\":\"{codec}\",\"width\":{width},\"height\":{height}}}";
                        ws.Enqueue(0x01, Encoding.UTF8.GetBytes(meta));

                        var initSeg = FMP4Muxer.InitSegment(sps!, pps!, width, height);
                        var packet = new byte[1 + initSeg.Length];
                        packet[0] = 0x01;
                        initSeg.CopyTo(packet, 1);
                        ws.Enqueue(0x02, packet);

                        sentInit = true; lastW = width; lastH = height;
                        lastSps = sps!; lastPps = pps!;
                        seq = 0; decodeTime = 0;
                    }
                }
                if (sentInit)
                {
                    seq++;
                    var seg = FMP4Muxer.MediaSegment(avcc, isKey, seq, decodeTime, FMP4Muxer.DefaultFrameDuration);
                    decodeTime += FMP4Muxer.DefaultFrameDuration;
                    var packet = new byte[1 + seg.Length];
                    packet[0] = 0x02;
                    seg.CopyTo(packet, 1);
                    ws.Enqueue(0x02, packet);
                }
            }
        }
        needKey?.Invoke();
    }

    public void SendPointer(double x, double y, bool visible)
    {
        lock (gate)
        {
            if (active is not { } ws || ws.Pending >= 2) return;
            var cx = Math.Clamp(x, 0, 1); var cy = Math.Clamp(y, 0, 1);
            var msg = string.Create(CultureInfo.InvariantCulture, $"{{\"type\":\"ptr\",\"x\":{cx:F4},\"y\":{cy:F4},\"v\":{(visible ? "true" : "false")}}}");
            ws.Enqueue(0x01, Encoding.UTF8.GetBytes(msg));
        }
    }

    Action? RequestKeyLocked()
    {
        var now = Environment.TickCount64;
        if (now - lastNeedKey < 300) return null;
        lastNeedKey = now;
        return OnNeedKey;
    }

    void ResetMuxerLocked()
    {
        sentInit = false; waitingForKey = false; lastNeedKey = 0;
        seq = 0; decodeTime = 0; lastW = 0; lastH = 0;
        lastSps = []; lastPps = [];
    }

    void AcceptLoop(TcpListener l)
    {
        while (true)
        {
            TcpClient c;
            try { c = l.AcceptTcpClient(); }
            catch (Exception e) when (e is SocketException or ObjectDisposedException) { return; }
            c.NoDelay = true;
            _ = Task.Run(() => HandleConnection(c));
        }
    }

    void HandleConnection(TcpClient client)
    {
        var upgraded = false;
        try
        {
            var stream = client.GetStream();
            stream.ReadTimeout = 5000;
            var buf = new byte[MaxHttpBytes];
            var total = 0;
            var headerEnd = -1;
            while (total < MaxHttpBytes)
            {
                var n = stream.Read(buf, total, MaxHttpBytes - total);
                if (n <= 0) return;
                total += n;
                headerEnd = buf.AsSpan(0, total).IndexOf("\r\n\r\n"u8);
                if (headerEnd >= 0) break;
            }
            if (headerEnd < 0) return;

            var text = Encoding.UTF8.GetString(buf, 0, headerEnd);
            var leftover = buf[(headerEnd + 4)..total];
            var lines = text.Split("\r\n");
            if (lines.Length == 0) return;
            var parts = lines[0].Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 2 || parts[0] != "GET") { SendHttp(stream, "405 Method Not Allowed", "text/plain", "Method Not Allowed"u8); return; }

            var target = parts[1];
            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            for (var i = 1; i < lines.Length; i++)
            {
                var colon = lines[i].IndexOf(':');
                if (colon > 0) headers[lines[i][..colon].Trim()] = lines[i][(colon + 1)..].Trim();
            }

            // Route 1: WebSocket upgrade at /ws?t=<token>
            if (target == "/ws" || target.StartsWith("/ws?", StringComparison.Ordinal))
            {
                string currentToken;
                lock (gate) currentToken = token;
                if (string.IsNullOrEmpty(currentToken) || QueryParam("t", target) != currentToken)
                {
                    SendHttp(stream, "403 Forbidden", "text/plain", "Invalid token"u8);
                    return;
                }
                if (!headers.TryGetValue("upgrade", out var up) || !up.Equals("websocket", StringComparison.OrdinalIgnoreCase)
                    || !headers.TryGetValue("sec-websocket-key", out var wsKey) || string.IsNullOrEmpty(wsKey))
                {
                    SendHttp(stream, "400 Bad Request", "text/plain", "Expected WebSocket upgrade"u8);
                    return;
                }

                var accept = WebSocketAcceptKey(wsKey);
                var resp = $"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n";
                stream.Write(Encoding.ASCII.GetBytes(resp));
                stream.Flush();
                stream.ReadTimeout = Timeout.Infinite;

                upgraded = true;
                var ws = new WsSession(client, stream);
                WsSession? previous;
                lock (gate) { previous = active; active = ws; ResetMuxerLocked(); }
                previous?.Dispose();

                RunWebSocket(ws, leftover);
                return;
            }

            // Route 2: Receiver HTML
            if (target == "/" || target.StartsWith("/?", StringComparison.Ordinal) || target == "/index.html")
            {
                SendHttp(stream, "200 OK", "text/html; charset=utf-8", ReceiverHtmlBytes);
                return;
            }

            SendHttp(stream, "404 Not Found", "text/plain", "Not Found"u8);
        }
        catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException) { }
        catch (Exception e) { Log.Note("web conn: " + e.Message); }
        finally { if (!upgraded) client.Dispose(); }
    }

    void RunWebSocket(WsSession ws, byte[] initial)
    {
        var hasConnected = false;
        var buf = new List<byte>(initial);
        var chunk = new byte[16384];
        try
        {
            ws.StartWriter();
            while (!ws.Closed)
            {
                while (TryParseFrame(buf, out var opcode, out var payload, out var fatal))
                {
                    if (fatal) return;
                    switch (opcode)
                    {
                        case 0x01: HandleClientText(payload, ref hasConnected); break;
                        case 0x08: ws.Enqueue(0x08, []); return;
                        case 0x09: ws.Enqueue(0x0A, payload); break;
                    }
                }
                var n = ws.Stream.Read(chunk, 0, chunk.Length);
                if (n <= 0) break;
                for (var i = 0; i < n; i++) buf.Add(chunk[i]);
                if (buf.Count > MaxWsPayload + 16) break;
            }
        }
        catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException) { }
        finally
        {
            var shouldNotify = false;
            lock (gate)
            {
                if (active == ws)
                {
                    active = null;
                    ResetMuxerLocked();
                    shouldNotify = hasConnected;
                }
            }
            ws.Dispose();
            if (shouldNotify) OnDisconnect?.Invoke();
        }
    }

    static bool TryParseFrame(List<byte> buf, out byte opcode, out byte[] payload, out bool fatal)
    {
        opcode = 0; payload = []; fatal = false;
        if (buf.Count < 2) return false;
        var b0 = buf[0]; var b1 = buf[1];
        opcode = (byte)(b0 & 0x0F);
        var masked = (b1 & 0x80) != 0;
        var len7 = b1 & 0x7F;
        var offset = 2;
        int payloadLen;
        if (len7 < 126) payloadLen = len7;
        else if (len7 == 126)
        {
            if (buf.Count < offset + 2) return false;
            payloadLen = (buf[offset] << 8) | buf[offset + 1];
            offset += 2;
        }
        else
        {
            if (buf.Count < offset + 8) return false;
            ulong v = 0;
            for (var i = 0; i < 8; i++) v = (v << 8) | buf[offset + i];
            if (v > MaxWsPayload) { fatal = true; return true; }
            payloadLen = (int)v;
            offset += 8;
        }
        if (payloadLen > MaxWsPayload) { fatal = true; return true; }
        var maskLen = masked ? 4 : 0;
        var total = offset + maskLen + payloadLen;
        if (buf.Count < total) return false;

        payload = new byte[payloadLen];
        buf.CopyTo(offset + maskLen, payload, 0, payloadLen);
        if (masked)
        {
            Span<byte> mask = [buf[offset], buf[offset + 1], buf[offset + 2], buf[offset + 3]];
            for (var i = 0; i < payload.Length; i++) payload[i] ^= mask[i & 3];
        }
        buf.RemoveRange(0, total);
        return true;
    }

    void HandleClientText(byte[] data, ref bool hasConnected)
    {
        try
        {
            using var doc = JsonDocument.Parse(data);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var tEl) || tEl.ValueKind != JsonValueKind.String) return;
            switch (tEl.GetString())
            {
                case "size":
                    if (!root.TryGetProperty("width", out var wEl) || !root.TryGetProperty("height", out var hEl)) return;
                    var w = Math.Clamp(wEl.GetDouble(), 200, 4000);
                    var h = Math.Clamp(hEl.GetDouble(), 200, 4000);
                    var scale = root.TryGetProperty("scale", out var sEl) ? Math.Clamp(sEl.GetDouble(), 1, 4) : 1.0;
                    var size = new ScreenSize(w, h, scale);
                    if (!size.Sane) return;
                    if (!hasConnected) { hasConnected = true; OnConnect?.Invoke(size); }
                    else OnSize?.Invoke(size);
                    break;
                case "touch":
                    if (!root.TryGetProperty("act", out var aEl) || ParseTouchAct(aEl) is not { } act) return;
                    if (!root.TryGetProperty("x", out var xEl) || !root.TryGetProperty("y", out var yEl)) return;
                    float x = (float)xEl.GetDouble(), y = (float)yEl.GetDouble();
                    float dx = root.TryGetProperty("dx", out var dxEl) ? (float)dxEl.GetDouble() : 0f;
                    float dy = root.TryGetProperty("dy", out var dyEl) ? (float)dyEl.GetDouble() : 0f;
                    if (!float.IsFinite(x) || !float.IsFinite(y) || !float.IsFinite(dx) || !float.IsFinite(dy)) return;
                    OnTouch?.Invoke(new Touch(act, Math.Clamp(x, 0, 1), Math.Clamp(y, 0, 1), Math.Clamp(dx, -2000, 2000), Math.Clamp(dy, -2000, 2000)));
                    break;
            }
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { }
    }

    static Act? ParseTouchAct(JsonElement el) => el.ValueKind switch
    {
        JsonValueKind.String => el.GetString() switch
        {
            "down" => Act.Down, "drag" => Act.Drag, "up" => Act.Up, "right" => Act.Right, "scroll" => Act.Scroll,
            "tap" => Act.Tap, "swipe" => Act.Swipe, "move" => Act.Move, "lift" => Act.Lift, "glide" => Act.Glide, _ => null
        },
        JsonValueKind.Number when el.TryGetByte(out var b) && b is >= 1 and <= 10 => (Act)b,
        _ => null
    };

    static void SendHttp(Stream stream, string status, string contentType, ReadOnlySpan<byte> body)
    {
        var head = $"HTTP/1.1 {status}\r\nContent-Type: {contentType}\r\nContent-Length: {body.Length}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
        stream.Write(Encoding.ASCII.GetBytes(head));
        stream.Write(body);
        stream.Flush();
    }

    static string WebSocketAcceptKey(string key) =>
        Convert.ToBase64String(SHA1.HashData(Encoding.UTF8.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));

    static string? QueryParam(string name, string target)
    {
        var q = target.IndexOf('?');
        if (q < 0) return null;
        foreach (var pair in target[(q + 1)..].Split('&'))
        {
            var eq = pair.IndexOf('=');
            if (eq > 0 && pair[..eq] == name) return Uri.UnescapeDataString(pair[(eq + 1)..]);
        }
        return null;
    }

    static string RandomToken(int length)
    {
        const string alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
        Span<char> chars = stackalloc char[length];
        for (var i = 0; i < length; i++) chars[i] = alphabet[RandomNumberGenerator.GetInt32(alphabet.Length)];
        return new string(chars);
    }

    static string? LocalIPv4()
    {
        try
        {
            var candidates = new List<(int prio, string ip)>();
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != OperationalStatus.Up || ni.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
                var props = ni.GetIPProperties();
                var hasGw = props.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(IPAddress.Any));
                foreach (var ua in props.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    var ip = ua.Address.ToString();
                    if (ip.StartsWith("169.254.", StringComparison.Ordinal)) continue;
                    var prio = (hasGw ? 0 : 10) + ni.NetworkInterfaceType switch { NetworkInterfaceType.Wireless80211 => 0, NetworkInterfaceType.Ethernet => 1, _ => 3 };
                    candidates.Add((prio, ip));
                }
            }
            return candidates.OrderBy(c => c.prio).Select(c => c.ip).FirstOrDefault();
        }
        catch { return null; }
    }

    sealed class WsSession(TcpClient client, NetworkStream stream) : IDisposable
    {
        readonly Lock qGate = new();
        readonly Queue<(byte opcode, byte[] payload)> queue = [];
        readonly AutoResetEvent wake = new(false);
        volatile bool closed;

        public NetworkStream Stream => stream;
        public bool Closed => closed;
        public int Pending { get { lock (qGate) return queue.Count; } }

        public void StartWriter() => new Thread(WriteLoop) { IsBackground = true, Name = "web-write" }.Start();

        public void Enqueue(byte opcode, byte[] payload)
        {
            if (closed) return;
            lock (qGate) { if (closed) return; queue.Enqueue((opcode, payload)); }
            try { wake.Set(); } catch (ObjectDisposedException) { }
        }

        void WriteLoop()
        {
            Span<byte> head = stackalloc byte[10];
            try
            {
                while (!closed)
                {
                    (byte opcode, byte[] payload) item;
                    lock (qGate)
                    {
                        if (queue.Count == 0) { }
                        else { item = queue.Dequeue(); goto Send; }
                    }
                    wake.WaitOne(250);
                    continue;
                Send:
                    head[0] = (byte)(0x80 | (item.opcode & 0x0F));
                    int headLen, len = item.payload.Length;
                    if (len < 126) { head[1] = (byte)len; headLen = 2; }
                    else if (len < 65536) { head[1] = 126; BinaryPrimitives.WriteUInt16BigEndian(head[2..], (ushort)len); headLen = 4; }
                    else { head[1] = 127; BinaryPrimitives.WriteUInt64BigEndian(head[2..], (ulong)len); headLen = 10; }
                    stream.Write(head[..headLen]);
                    if (len > 0) stream.Write(item.payload);
                    stream.Flush();
                }
            }
            catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException) { Dispose(); }
            finally { wake.Dispose(); }
        }

        public void Dispose()
        {
            if (closed) return;
            closed = true;
            try { wake.Set(); } catch (ObjectDisposedException) { }
            try { client.Dispose(); } catch { }
        }
    }

    static readonly byte[] ReceiverHtmlBytes = Encoding.UTF8.GetBytes("""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<title>Magic Screen</title>
<style>
*{box-sizing:border-box;margin:0;padding:0;-webkit-tap-highlight-color:transparent}
html,body{width:100%;height:100%;overflow:hidden;background:#000;color:#f5f5f7;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","HarmonyOS Sans",system-ui,sans-serif;touch-action:none;user-select:none;-webkit-user-select:none}
#stage{position:fixed;inset:0;display:flex;align-items:center;justify-content:center;background:#000}
video{width:100%;height:100%;object-fit:contain;background:#000;pointer-events:none}
#hud{position:fixed;top:max(14px,env(safe-area-inset-top));left:50%;transform:translateX(-50%);display:flex;align-items:center;gap:10px;padding:7px 12px 7px 14px;border-radius:999px;background:rgba(24,24,27,.72);backdrop-filter:blur(18px);-webkit-backdrop-filter:blur(18px);border:1px solid rgba(255,255,255,.12);font-size:12px;letter-spacing:.01em;z-index:20;transition:opacity .35s ease,transform .35s ease}
#hud.hidden{opacity:0;transform:translate(-50%,-10px);pointer-events:none}
.dot{width:8px;height:8px;border-radius:50%;background:#f59e0b;box-shadow:0 0 8px rgba(245,158,11,.7);flex-shrink:0}
.dot.live{background:#30d158;box-shadow:0 0 8px rgba(48,209,88,.7)}
.dot.err{background:#ff453a;box-shadow:0 0 8px rgba(255,69,58,.7)}
#meta{color:rgba(245,245,247,.62);font-variant-numeric:tabular-nums}
button{appearance:none;border:0;background:rgba(255,255,255,.12);color:#fff;font:inherit;font-size:11px;font-weight:500;padding:5px 10px;border-radius:999px;cursor:pointer;transition:background .15s}
button:hover{background:rgba(255,255,255,.22)}
button:active{transform:scale(.96)}
#cursor{position:fixed;top:0;left:0;width:22px;height:22px;pointer-events:none;z-index:15;opacity:0;will-change:transform;transition:opacity .12s}
</style>
</head>
<body>
<div id="stage">
  <video id="v" autoplay muted playsinline></video>
  <svg id="cursor" viewBox="0 0 24 24" aria-hidden="true">
    <path d="M4 2.5L4 19.5L8.7 15.2L12.1 22L14.5 20.8L11.1 14L17.5 14Z" fill="#fff" stroke="#000" stroke-width="1.5" stroke-linejoin="round"/>
  </svg>
</div>
<div id="hud">
  <span class="dot" id="dot"></span>
  <span id="status">Connecting…</span>
  <span id="meta"></span>
  <button id="fsBtn" type="button">Fullscreen</button>
</div>
<script>
(() => {
  const video = document.getElementById('v');
  const stage = document.getElementById('stage');
  const hud = document.getElementById('hud');
  const dot = document.getElementById('dot');
  const statusEl = document.getElementById('status');
  const metaEl = document.getElementById('meta');
  const fsBtn = document.getElementById('fsBtn');
  const cursorEl = document.getElementById('cursor');

  const token = new URLSearchParams(location.hash.replace(/^#/, '')).get('t') || '';
  const MS = window.ManagedMediaSource || window.MediaSource;
  let ws = null, ms = null, sb = null, msUrl = null;
  let codec = 'avc1.4D4028', streamW = 0, streamH = 0;
  let queue = [], initSeg = null, needInit = true;
  let hudTimer = null, reconnDelay = 500, resizeTimer = null;

  function setStatus(text, state) {
    statusEl.textContent = text;
    dot.className = 'dot' + (state ? ' ' + state : '');
  }
  function showHud(autoHide) {
    hud.classList.remove('hidden');
    clearTimeout(hudTimer);
    if (autoHide) hudTimer = setTimeout(() => hud.classList.add('hidden'), 2600);
  }
  fsBtn.onclick = (e) => {
    e.stopPropagation();
    const doc = document, el = doc.documentElement;
    if (!doc.fullscreenElement && !doc.webkitFullscreenElement) {
      (el.requestFullscreen || el.webkitRequestFullscreen || (() => {})).call(el);
    } else {
      (doc.exitFullscreen || doc.webkitExitFullscreen || (() => {})).call(doc);
    }
    showHud(true);
  };
  document.addEventListener('fullscreenchange', () => {
    fsBtn.textContent = document.fullscreenElement ? 'Exit' : 'Fullscreen';
  });

  function setupMSE(newCodec) {
    if (!MS) { setStatus('MSE unsupported', 'err'); return; }
    codec = newCodec || codec;
    queue = [];
    needInit = true;
    if (msUrl) { URL.revokeObjectURL(msUrl); msUrl = null; }
    ms = new MS();
    sb = null;
    if (window.ManagedMediaSource && ms instanceof window.ManagedMediaSource) {
      video.disableRemotePlayback = true;
      video.srcObject = ms;
    } else {
      msUrl = URL.createObjectURL(ms);
      video.src = msUrl;
    }
    ms.addEventListener('sourceopen', () => {
      const mime = `video/mp4; codecs="${codec}"`;
      if (!MS.isTypeSupported(mime)) { setStatus('H.264 unsupported', 'err'); return; }
      try {
        sb = ms.addSourceBuffer(mime);
        sb.mode = 'segments';
        sb.addEventListener('updateend', onUpdateEnd);
        if (initSeg) { queue.unshift(initSeg); needInit = false; }
        pump();
      } catch (e) { setStatus('Decoder error', 'err'); }
    }, { once: true });
  }

  function trimAndCatchUp() {
    if (!video.buffered.length) return;
    const end = video.buffered.end(video.buffered.length - 1);
    const start = video.buffered.start(0);
    if (end - video.currentTime > 0.15) {
      video.currentTime = Math.max(0, end - 0.03);
    }
    if (sb && !sb.updating && video.currentTime - start > 1.8) {
      try { sb.remove(start, video.currentTime - 1.0); return true; } catch (_) {}
    }
    return false;
  }

  function onUpdateEnd() {
    if (video.paused && video.buffered.length) video.play().catch(() => {});
    if (trimAndCatchUp()) return;
    pump();
  }

  function pump() {
    if (!sb || sb.updating || !queue.length || !ms || ms.readyState !== 'open') return;
    if (queue.length > 4) queue = queue.slice(-2);
    try { sb.appendBuffer(queue.shift()); } catch (_) {}
  }

  function sendJSON(obj) {
    if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
  }

  function sendSize() {
    const w = Math.max(200, Math.round(window.innerWidth));
    const h = Math.max(200, Math.round(window.innerHeight));
    const scale = Math.min(4, Math.max(1, window.devicePixelRatio || 1));
    sendJSON({ type: 'size', width: w, height: h, scale });
  }

  function connect() {
    if (!token) { setStatus('Missing token', 'err'); showHud(false); return; }
    setStatus('Connecting…', '');
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    ws = new WebSocket(`${proto}//${location.host}/ws?t=${encodeURIComponent(token)}`);
    ws.binaryType = 'arraybuffer';

    ws.onopen = () => {
      reconnDelay = 500;
      setStatus('Live', 'live');
      showHud(true);
      sendSize();
    };
    ws.onmessage = (ev) => {
      if (typeof ev.data === 'string') {
        try {
          const m = JSON.parse(ev.data);
          if (m.type === 'ptr') {
            updateCursor(m.x, m.y, m.v);
          } else if (m.type === 'codec') {
            streamW = m.width || 0; streamH = m.height || 0;
            metaEl.textContent = streamW && streamH ? `${streamW}×${streamH}` : '';
            initSeg = null;
            setupMSE(m.codec);
          }
        } catch (_) {}
        return;
      }
      const bytes = new Uint8Array(ev.data);
      if (bytes.length < 2) return;
      const kind = bytes[0];
      const payload = bytes.subarray(1);
      if (kind === 1) {
        initSeg = payload;
        if (!ms) setupMSE(codec);
        needInit = false;
        queue.push(payload);
        pump();
      } else if (kind === 2 && !needInit) {
        queue.push(payload);
        pump();
      }
    };
    ws.onclose = () => {
      setStatus('Reconnecting…', 'err');
      showHud(false);
      setTimeout(connect, reconnDelay);
      reconnDelay = Math.min(3000, Math.round(reconnDelay * 1.5));
    };
    ws.onerror = () => { try { ws.close(); } catch (_) {} };
  }

  function videoRect() {
    const vw = video.videoWidth || streamW || stage.clientWidth;
    const vh = video.videoHeight || streamH || stage.clientHeight;
    const sw = stage.clientWidth, sh = stage.clientHeight;
    const vr = vw / vh, sr = sw / sh;
    let w, h, l, t;
    if (sr > vr) { h = sh; w = sh * vr; l = (sw - w) / 2; t = 0; }
    else { w = sw; h = sw / vr; l = 0; t = (sh - h) / 2; }
    return { l, t, w, h };
  }
  function normPos(clientX, clientY) {
    const r = videoRect();
    return [
      Math.min(1, Math.max(0, (clientX - r.l) / (r.w || 1))),
      Math.min(1, Math.max(0, (clientY - r.t) / (r.h || 1)))
    ];
  }
  function updateCursor(nx, ny, visible) {
    if (!visible) { cursorEl.style.opacity = '0'; return; }
    const r = videoRect();
    const px = r.l + nx * r.w, py = r.t + ny * r.h;
    cursorEl.style.transform = `translate3d(${px - 4}px,${py - 2}px,0)`;
    cursorEl.style.opacity = '1';
  }
  function sendTouch(act, x, y, dx = 0, dy = 0) {
    sendJSON({ type: 'touch', act, x, y, dx, dy });
  }

  let mouseDown = false, downX = 0, downY = 0;
  stage.addEventListener('pointerdown', (e) => {
    if (e.pointerType === 'touch') return;
    if (e.clientY < 48) showHud(true);
    const [x, y] = normPos(e.clientX, e.clientY);
    if (e.button === 2) { sendTouch('right', x, y); return; }
    if (e.button !== 0) return;
    mouseDown = true; downX = e.clientX; downY = e.clientY;
    stage.setPointerCapture(e.pointerId);
    sendTouch('down', x, y);
  });
  stage.addEventListener('pointermove', (e) => {
    if (e.pointerType === 'touch') return;
    if (e.clientY < 36) showHud(true);
    if (mouseDown) {
      const [x, y] = normPos(e.clientX, e.clientY);
      sendTouch('drag', x, y);
    }
  });
  stage.addEventListener('pointerup', (e) => {
    if (e.pointerType === 'touch' || !mouseDown) return;
    mouseDown = false;
    const [x, y] = normPos(e.clientX, e.clientY);
    sendTouch('up', x, y);
  });
  stage.addEventListener('contextmenu', (e) => e.preventDefault());
  stage.addEventListener('wheel', (e) => {
    e.preventDefault();
    const [x, y] = normPos(e.clientX, e.clientY);
    sendTouch('scroll', x, y, -e.deltaX, -e.deltaY);
  }, { passive: false });

  let tMode = null, tStart = null, tLast = null, longTimer = null;
  function clearLong() { if (longTimer) { clearTimeout(longTimer); longTimer = null; } }

  stage.addEventListener('touchstart', (e) => {
    e.preventDefault();
    clearLong();
    if (e.touches.length === 1) {
      const t = e.touches[0];
      if (t.clientY < 44) showHud(true);
      tMode = 'one';
      tStart = { x: t.clientX, y: t.clientY, dragged: false };
      tLast = { x: t.clientX, y: t.clientY };
      longTimer = setTimeout(() => {
        if (tMode === 'one' && tStart && !tStart.dragged) {
          const [nx, ny] = normPos(tStart.x, tStart.y);
          sendTouch('right', nx, ny);
          tMode = 'long';
        }
      }, 450);
    } else if (e.touches.length === 2) {
      tMode = 'two';
      const mx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
      const my = (e.touches[0].clientY + e.touches[1].clientY) / 2;
      tLast = { x: mx, y: my };
    }
  }, { passive: false });

  stage.addEventListener('touchmove', (e) => {
    e.preventDefault();
    if (tMode === 'one' && e.touches.length === 1 && tStart) {
      const t = e.touches[0];
      const [nx, ny] = normPos(t.clientX, t.clientY);
      if (!tStart.dragged && Math.hypot(t.clientX - tStart.x, t.clientY - tStart.y) > 7) {
        clearLong();
        tStart.dragged = true;
        const [sx, sy] = normPos(tStart.x, tStart.y);
        sendTouch('down', sx, sy);
      }
      if (tStart.dragged) sendTouch('drag', nx, ny);
      tLast = { x: t.clientX, y: t.clientY };
    } else if (tMode === 'two' && e.touches.length === 2 && tLast) {
      const mx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
      const my = (e.touches[0].clientY + e.touches[1].clientY) / 2;
      const dx = mx - tLast.x, dy = my - tLast.y;
      tLast = { x: mx, y: my };
      const [nx, ny] = normPos(mx, my);
      sendTouch('scroll', nx, ny, dx * 2, dy * 2);
    }
  }, { passive: false });

  stage.addEventListener('touchend', (e) => {
    e.preventDefault();
    clearLong();
    if (tMode === 'one' && tStart && tLast) {
      const [nx, ny] = normPos(tLast.x, tLast.y);
      sendTouch(tStart.dragged ? 'up' : 'tap', nx, ny);
    }
    if (e.touches.length === 0) { tMode = null; tStart = null; tLast = null; }
  }, { passive: false });

  stage.addEventListener('touchcancel', () => { clearLong(); tMode = null; tStart = null; tLast = null; });

  new ResizeObserver(() => {
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(sendSize, 200);
  }).observe(document.documentElement);

  setInterval(trimAndCatchUp, 500);
  connect();
})();
</script>
</body>
</html>
""");
}
