using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Styling;
using Avalonia.Threading;
using MagicScreen;
using Dns = MagicScreen.Dns;

/// <summary>Everything that can be checked without a PC. "live" plays a recording to a real device running Magic Screen, "shots" draws the window.</summary>
static class Tests
{
    static int bad; static void Ok(bool y, string what) { if (!y) bad++; Console.WriteLine((y ? "ok    " : "FAIL  ") + what); }
    static byte[] Hex(string s) => Convert.FromHexString(s);
    [STAThread] static int Main(string[] a)
    {
        if (a.FirstOrDefault() == "live") return Live(a[1], a[2], int.Parse(a[3]));
        if (a.FirstOrDefault() == "shots") return Shots(a[1]);

        // The published examples for this key agreement
        Ok(Convert.ToHexStringLower(X25519.Agree(Hex("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4"), Hex("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c"))) == "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552", "key agreement, first published example");
        Ok(Convert.ToHexStringLower(X25519.Agree(Hex("4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d"), Hex("e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493"))) == "95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957", "key agreement, second published example");

        byte[] key = [0, 0, 0, 1, 64, 1, 7, 7, 0, 0, 0, 1, 66, 1, 8, 0, 0, 1, 68, 1, 9, 0, 0, 1, 78, 1, 5, 5, 0, 0, 1, 38, 1, 0xAA, 0xBB, 0]; var f = Frame.Pack(9, key)!;
        Ok(f.SequenceEqual(new byte[] { 0, 0, 0, 9, 3, 0, 0, 0, 4, 64, 1, 7, 7, 0, 0, 0, 3, 66, 1, 8, 0, 0, 0, 3, 68, 1, 9, 0, 0, 0, 4, 38, 1, 0xAA, 0xBB }), "a whole picture is packed with its settings first");
        Ok(Frame.Pack(10, [0, 0, 1, 2, 1, 5, 6])!.SequenceEqual(new byte[] { 0, 0, 0, 10, 0, 0, 0, 0, 4, 2, 1, 5, 6 }), "a following picture has no settings");
        Ok(Frame.Pack(1, [0, 0, 1, 38, 1, 5]) == null, "a whole picture without settings is refused");

        // H.264 Frame.Pack(..., avc: true): SPS(7) + PPS(8) + AUD(9) + SEI(6) + IDR(5), P-frame(1), missing SPS/PPS refusal
        byte[] avcKey = [0, 0, 0, 1, 0x09, 0x10, 0x00, 0, 0, 0, 1, 0x67, 0x4D, 0x40, 0x28, 0, 0, 1, 0x68, 0xEE, 0x3C, 0x80, 0, 0, 1, 0x06, 0x05, 0x01, 0, 0, 1, 0x65, 0x88, 0xAA, 0xBB, 0];
        var avcPacked = Frame.Pack(12, avcKey, avc: true)!;
        Ok(avcPacked.SequenceEqual(new byte[] { 0, 0, 0, 12, 2, 0, 0, 0, 4, 0x67, 0x4D, 0x40, 0x28, 0, 0, 0, 4, 0x68, 0xEE, 0x3C, 0x80, 0, 0, 0, 4, 0x65, 0x88, 0xAA, 0xBB }), "H.264 keyframe packs SPS/PPS first and strips AUD/SEI");
        Ok(Frame.Pack(13, [0, 0, 1, 0x41, 0x9A, 0x11, 0x22], avc: true)!.SequenceEqual(new byte[] { 0, 0, 0, 13, 0, 0, 0, 0, 4, 0x41, 0x9A, 0x11, 0x22 }), "H.264 P-frame packs with zero parameter sets");
        Ok(Frame.Pack(14, [0, 0, 1, 0x65, 0x88, 0xAA], avc: true) == null, "H.264 IDR without SPS/PPS is refused");

        // Link Hello.codecs + Reply.codec/maxW/maxH parsing
        TestLinkHandshake();

        // Session.FitSize (portrait/landscape transposition + even 4:2:0 clamping)
        Ok(Session.FitSize(2560, 1600, 1920, 1080) == (1728, 1080), "FitSize clamps landscape to 1920x1080 preserving aspect & even");
        Ok(Session.FitSize(1600, 2560, 1920, 1080) == (1080, 1728), "FitSize transposes ceiling for portrait");
        Ok(Session.FitSize(1440, 900, 1920, 1080) == (1440, 900), "FitSize keeps smaller capture unchanged");
        Ok(Session.FitSize(1921, 1081, 0, 0) == (1920, 1080), "FitSize without ceiling still enforces even 4:2:0");

        // FMP4Muxer box layout (ftyp/moov/moof/mdat + exact dataOffset)
        byte[] sps = [0x67, 0x4D, 0x40, 0x28, 0x9A, 0x74], pps = [0x68, 0xEE, 0x3C, 0x80];
        Ok(FMP4Muxer.CodecString(sps) == "avc1.4D4028", "FMP4Muxer builds RFC 6381 codec string");
        var initSeg = FMP4Muxer.InitSegment(sps, pps, 1920, 1080);
        var ftypLen = (int)BinaryPrimitives.ReadUInt32BigEndian(initSeg);
        var moovLen = (int)BinaryPrimitives.ReadUInt32BigEndian(initSeg.AsSpan(ftypLen));
        Ok(Encoding.ASCII.GetString(initSeg, 4, 4) == "ftyp" && Encoding.ASCII.GetString(initSeg, ftypLen + 4, 4) == "moov" && ftypLen + moovLen == initSeg.Length, "FMP4Muxer initSegment has valid ftyp + moov");
        byte[] avccSample = [0, 0, 0, 4, 0x65, 0x88, 0xAA, 0xBB];
        var mediaSeg = FMP4Muxer.MediaSegment(avccSample, isKey: true, seq: 1, decodeTime: 0);
        var moofLen = (int)BinaryPrimitives.ReadUInt32BigEndian(mediaSeg);
        var mdatLen = (int)BinaryPrimitives.ReadUInt32BigEndian(mediaSeg.AsSpan(moofLen));
        var trunOff = mediaSeg.AsSpan().IndexOf("trun"u8);
        var dataOffset = BinaryPrimitives.ReadUInt32BigEndian(mediaSeg.AsSpan(trunOff + 12));
        Ok(Encoding.ASCII.GetString(mediaSeg, 4, 4) == "moof" && Encoding.ASCII.GetString(mediaSeg, moofLen + 4, 4) == "mdat" && moofLen + mdatLen == mediaSeg.Length && dataOffset == moofLen + 8 && mediaSeg.AsSpan((int)dataOffset).SequenceEqual(avccSample), "FMP4Muxer mediaSegment has valid moof + mdat and exact dataOffset");

        var m = new Pretend(); var where = new Box(1000, 100, 1440, 1000); var h = new Hand(m, () => where);
        List<string> Do(params (Touch t, double at)[] ts) { m.Log.Clear(); foreach (var (t, at) in ts) h.Do(t, at); return [.. m.Log]; }
        Ok(string.Join(" ", Do((new(Act.Tap, 0, 0), 1))) == "to1000,100 L+ L-", "a tap clicks in the right place");
        Ok(string.Join(" ", Do((new(Act.Tap, .01f, 0), 1.3))) == "to1000,100 L+ L-", "a near second tap makes a double-click"); Ok(string.Join(" ", Do((new(Act.Tap, 1, 1), 5))) == "to2439,1099 L+ L-", "the far corner stays on the screen");
        Ok(string.Join(" ", Do((new(Act.Right, 0, 0), 9))) == "to1000,100 R+ R-", "a hold right-clicks");
        Ok(string.Join(" ", Do((new(Act.Down, 0, 0), 9), (new(Act.Drag, 1, 0), 9), (new(Act.Up, 1, 0), 9))) == "to1000,100 L+ to2439,100 to2439,100 L-", "hold and move drags");
        Ok(string.Join(" ", Do((new(Act.Swipe, 0, 0), 9), (new(Act.Move, 0, 0, 0, -50), 9), (new(Act.Lift, 0, 0, 1), 9), (new(Act.Glide, 0, 0, 0, -10), 9), (new(Act.Glide, 0, 0), 9), (new(Act.Glide, 0, 0, 0, -10), 9))) == "to1000,100 w0,-60 w0,-12", "a swipe up scrolls down, glides, and stops");
        m.Bar = true; Ok(string.Join(" ", Do((new(Act.Swipe, 0, 0), 9), (new(Act.Move, 1, 0), 9), (new(Act.Lift, 1, 0), 9))) == "to1000,100 L+ to2439,100 L-", "a swipe on a title bar moves the window");
        Do((new(Act.Down, 0, 0), 9)); m.Log.Clear(); h.Release(); Ok(m.Log.SequenceEqual(["L-"]), "the button is let go when the link ends");
        var raw = new byte[17]; raw[0] = 6; BinaryPrimitives.WriteSingleBigEndian(raw.AsSpan(1), .5f); BinaryPrimitives.WriteSingleBigEndian(raw.AsSpan(5), 7f); Ok(Touch.Read(raw) == new Touch(Act.Tap, .5f, 1), "touches are read and kept on the screen"); BinaryPrimitives.WriteSingleBigEndian(raw.AsSpan(1), float.NaN); Ok(Touch.Read(raw) == null && Touch.Read(new byte[3]) == null, "broken touches are ignored");

        const string x = "<?xml version='1.0' encoding='utf-8'?>\n<vdd_settings>\n <monitors><count>1</count></monitors>\n <!-- mine -->\n <resolutions>\n  <resolution><width>800</width><height>600</height><refresh_rate>30</refresh_rate></resolution>\n </resolutions>\n <options><HardwareCursor>true</HardwareCursor></options>\n</vdd_settings>";
        var y = Pc.AddSize(x, 1440, 1000)!; Ok(y.Contains("<width>1440</width>") && y.Contains("<!-- mine -->") && y.Contains("HardwareCursor") && y.Contains("<width>800</width>") && Pc.AddSize(y, 1440, 1000) == y, "a size is added to the driver's list once, and the rest is kept"); Ok(Pc.AddSize("<other/>", 1, 1) == null, "an unknown settings file is left alone");
        foreach (var (n, s) in new[] { ("iPad", new ScreenSize(1180, 820, 2)), ("iPhone", new ScreenSize(844, 390, 3)), ("tablet", new ScreenSize(960, 600, 2)), ("upright", new ScreenSize(820, 1180, 2)) }) for (var i = 0; i < 3; i++) { var (w, t) = Session.Plan(s, i); Ok(w % 8 == 0 && t % 8 == 0 && Math.Abs(w / (double)t / (s.Width / s.Height) - 1) < .02 && w <= s.Width * s.Scale + 4, $"{n}, size {i}: {w} x {t}"); }

        byte[] dark = [0, 0, 0, 0, 10, 20, 30, 0, 255, 255, 255, 0, 64, 64, 64, 0], light = [255, 255, 255, 0, 10, 20, 30, 0, 0, 0, 0, 0, 191, 191, 191, 0]; var see = Pc.See(dark, light);
        Ok(see[3] == 0 && see[4..8].SequenceEqual(new byte[] { 30, 20, 10, 255 }) && see[8..12].SequenceEqual(new byte[] { 0, 0, 0, 255 }) && see[15] == 128, "the pointer's picture: clear, solid, inverting and half clear");
        File.WriteAllBytes(Path.Combine(Path.GetTempPath(), "pointer.png"), Png.Write([.. Enumerable.Repeat(new byte[] { 255, 0, 0, 128 }, 32 * 16).SelectMany(b => b)], 32, 16));

        var p = (Dictionary<string, object>)Cable.Plist(Encoding.UTF8.GetBytes("<?xml version=\"1.0\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>DeviceList</key><array><dict><key>DeviceID</key><integer>4</integer><key>On</key><true/></dict></array></dict></plist>"));
        Ok(((List<object>)p["DeviceList"])[0] is Dictionary<string, object> d && d["DeviceID"] is 4L && d["On"] is true, "the cable service's list is read");
        var q = Dns.Question("_magicscreen._tcp.local"); var name = q.Length - 4 - 12; byte[] ans = [0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 0, 7, .. "My iPad"u8, .. q[12..(12 + name)], 0, 33, 0x80, 1, 0, 0, 0, 120, 0, 9, 0, 0, 0, 0, 0xCE, 0xC3, 1, (byte)'x', 0];
        Ok(Dns.Answers(ans, "_magicscreen._tcp.local") is [("My iPad", 52931, false)], "a device's answer on the network is read"); try { Dns.Answers([0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0xC0, 12], "x"); Ok(false, "a looping answer is refused"); } catch (FormatException) { Ok(true, "a looping answer is refused"); }
        Layout();
        Console.WriteLine(bad == 0 ? "All passed" : $"{bad} failed"); return bad;
    }
    /// <summary>The sizes Windows' own headers give for these.</summary>
    static void Layout() { foreach (var (n, want) in new[] { ("Device", 840), ("Mode", 220), ("CursorInfo", 24), ("IconInfo", 32), ("BitmapHead", 40), ("Bitmap", 32) }) Ok(Marshal.SizeOf(typeof(Pc).GetNestedType(n, BindingFlags.NonPublic)!) == want, $"{n} is {want} bytes"); }

    sealed class NoSecrets : ISecrets { public byte[]? Get(string id) => null; public void Save(string id, byte[] secret) { } }
    static void TestLinkHandshake()
    {
        using var server = new TcpListener(IPAddress.Loopback, 0); server.Start();
        var port = ((IPEndPoint)server.LocalEndpoint).Port;
        using var client = new TcpClient(); client.Connect(IPAddress.Loopback, port);
        using var peerSock = server.AcceptTcpClient();
        var ps = peerSock.GetStream();
        Peer? compared = null; using var done = new ManualResetEventSlim();
        var link = new Link(client.GetStream(), "pc-1", "TestPC", new NoSecrets());
        link.Compare = (_, p) => { compared = p; done.Set(); };
        link.Start();

        byte[] ReadMsg() { var h = new byte[4]; ps.ReadExactly(h); var d = new byte[BinaryPrimitives.ReadInt32BigEndian(h)]; ps.ReadExactly(d); return d; }
        void WriteMsg(byte[] d) { var a = new byte[4 + d.Length]; BinaryPrimitives.WriteInt32BigEndian(a, d.Length); d.CopyTo(a, 4); ps.Write(a); ps.Flush(); }

        var helloBytes = ReadMsg();
        using var hello = JsonDocument.Parse(helloBytes);
        var codecs = hello.RootElement.GetProperty("codecs").EnumerateArray().Select(e => e.GetString()).ToArray();
        Ok(hello.RootElement.GetProperty("v").GetInt32() == 4 && codecs.SequenceEqual(["hevc", "avc"]), "Link Hello stays on v4 and advertises hevc+avc codecs");

        var padKey = RandomNumberGenerator.GetBytes(32); var padPub = X25519.Public(padKey); var padNonce = RandomNumberGenerator.GetBytes(32);
        var replyBytes = JsonSerializer.SerializeToUtf8Bytes(new { v = 4, id = "pad-1", name = "MatePad", os = "android", codec = "avc", maxW = 1920, maxH = 1080, key = Convert.ToBase64String(padPub), nonce = Convert.ToBase64String(padNonce), size = new { width = 1200.0, height = 800.0, scale = 2.0 } });
        WriteMsg(replyBytes);
        var revealBytes = ReadMsg();
        using var reveal = JsonDocument.Parse(revealBytes);
        var pcPub = Convert.FromBase64String(reveal.RootElement.GetProperty("key").GetString()!);
        var pcNonce = Convert.FromBase64String(reveal.RootElement.GetProperty("nonce").GetString()!);
        var transcript = SHA256.HashData([.. helloBytes, .. replyBytes, .. revealBytes]);
        var shared = X25519.Agree(padKey, pcPub);
        byte[] salt = [.. pcNonce, .. padNonce];
        var toMac = new AesGcm(HKDF.DeriveKey(HashAlgorithmName.SHA256, shared, 32, salt, [.. Encoding.UTF8.GetBytes("magic screen 1 to mac"), .. transcript]), 16);
        ulong sent = 0;
        void SendEnc(Kind k, byte[] body)
        {
            byte[] plain = [(byte)k, .. body], box = new byte[plain.Length + 16], iv = new byte[12];
            BinaryPrimitives.WriteUInt64BigEndian(iv.AsSpan(4), sent++);
            toMac.Encrypt(iv, plain, box.AsSpan(0, plain.Length), box.AsSpan(plain.Length));
            WriteMsg(box);
        }
        _ = ReadMsg();          // Link's Proof
        SendEnc(Kind.Proof, new byte[32]);
        _ = ReadMsg();          // Link's Agree
        SendEnc(Kind.Agree, [0]);
        Ok(done.Wait(3000) && compared is { Android: true, Avc: true, MaxW: 1920, MaxH: 1080 }, "Link Greet parses codec=avc and maxW/maxH into Peer");
        link.Cut();
    }

    sealed class Pretend : IMouse { public readonly List<string> Log = []; public bool Bar, Say; void A(string s) { Log.Add(s); if (Say) Console.WriteLine("mouse " + s); } public void To(int x, int y) => A($"to{x},{y}"); public void Button(bool r, bool d) => A((r ? "R" : "L") + (d ? "+" : "-")); public void Wheel(int x, int y) => A($"w{x},{y}"); public bool Drags(int x, int y) => Bar; }
    /// <summary>A recording in place of a screen.</summary>
    sealed class Tape(List<byte[]> pictures) : IVideo
    {
        readonly Queue<(uint, byte[])> o = []; int i; long next; bool any;
        public bool Grab(int ms) { var now = Environment.TickCount64; if (now < next && any) { Thread.Sleep(Math.Min(ms, (int)(next - now))); if (Environment.TickCount64 < next) return false; } next = Environment.TickCount64 + 16; any = true; return true; }
        public void Encode(uint n, bool whole) { if (whole || i >= pictures.Count) i = 0; o.Enqueue((n, pictures[i++])); }
        public bool Take(out uint n, out byte[] d) { if (o.TryDequeue(out var x)) { (n, d) = x; return true; } n = 0; d = []; return false; }
        public void Rate(int b) => Log.Note($"rate {b / 1e6:0.0}"); public void Dispose() { }
        public static List<byte[]> Cut(byte[] d) { var r = new List<byte[]>(); var cur = new List<byte>(); var pic = false; foreach (var p in Frame.Parts(d)) { var x = d[p]; var t = x[0] >> 1 & 63; if (pic && (t >= 32 || (x[2] & 0x80) != 0)) { r.Add([.. cur]); cur.Clear(); pic = false; } cur.AddRange([0, 0, 0, 1, .. x]); if (t < 32) pic = true; } if (pic) r.Add([.. cur]); return r; }
    }
    sealed class Stage(List<byte[]> pictures) : IPc
    {
        Box b; public bool CanAdd => true; public string Prepare(int w, int h, bool m) { b = new(2000, 0, w, h); Log.Note($"prepare {w}x{h}"); return "tape"; } public void PutAway() => Log.Note("put away"); public Box Where(string s) => b; public IVideo Open(string s, int l, bool avc = false, int maxW = 0, int maxH = 0) => new Tape(pictures); public IMouse Mouse { get; } = new Pretend { Say = true };
        public IDisposable Follow(string s, Action<double, double>? place, Action gone, Action<byte[]> shape, Func<long> touched) { shape([.. Frame.Floats(0, 0, .04, .04), .. Png.Write([.. Enumerable.Repeat(new byte[] { 255, 0, 0, 255 }, 32 * 32).SelectMany(b => b)], 32, 32)]); place?.Invoke(.25, .25); return new MemoryStream(); }
    }
    static int Live(string tape, string folder, int seconds)
    {
        Log.Echo = true; Saved.Folder = folder; var all = Tape.Cut(File.ReadAllBytes(tape)); Console.WriteLine($"{all.Count} pictures"); var todo = new BlockingCollection<Action>(); using var finder = new Finder();
        var s = new Session(new Stage(all), Saved.Load(), todo.Add, () => Environment.GetEnvironmentVariable("AT") is { } at ? [new("at", "at", IPEndPoint.Parse(at), null)] : [.. Cable.Find(), .. finder.Found], Session.Reach); var only = Environment.GetEnvironmentVariable("ONLY"); var last = ""; var said = false;
        s.Changed += () => { var l = $"{s.Step} pads:{s.Pads.Count} {(s.Step == Step.Compare ? "code " + s.Code : "")} {s.Problem}"; if (l != last) Console.WriteLine($"{DateTime.Now:HH:mm:ss.f} == {last = l}"); if (s.Step == Step.Looking && s.Pads.FirstOrDefault(p => only == null || p.Address?.ToString() == only || p.Name.Contains(only)) is { } p && !said) { said = true; todo.Add(() => s.Connect(p)); } if (s.Step == Step.Compare && !s.Agreed) todo.Add(s.Agree); };
        s.Start(); var end = Environment.TickCount64 + seconds * 1000; var tick = 0L; var lit = false; while (Environment.TickCount64 < end) { if (todo.TryTake(out var x, 50)) x(); if (Environment.TickCount64 > tick) { tick = Environment.TickCount64 + 1000; s.Tick(); if (s.Step == Step.On && !lit) { lit = true; s.SetLight(.8); } } }
        s.Quit(); Thread.Sleep(400); return 0;
    }

    sealed class TestApp : Application { public override void Initialize() => Styles.Add(Look.Theme()); }
    static int Shots(string folder)
    {
        AppBuilder.Configure<TestApp>().UseSkia().UseHeadless(new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false }).SetupWithoutStarting(); Saved.Folder = folder; void Set(Session s, string n, object v) => typeof(Session).GetProperty(n)!.SetValue(s, v);
        foreach (var v in new[] { ThemeVariant.Light, ThemeVariant.Dark })
            foreach (var step in Enum.GetValues<Step>())
            {
                var s = new Session(new Stage([]), new Saved(), a => a(), () => [], _ => throw new IOException()); Set(s, "Step", step); Set(s, "Device", "Living room iPad"); Set(s, "Code", "042 917"); if (step == Step.Looking) Set(s, "Pads", new List<Pad> { new("a", "Living room iPad", new(IPAddress.Loopback, 1), null), new("b", "iPhone on the cable", null, 3) });
                var w = new MainWindow(s) { RequestedThemeVariant = v }; w.Show(); for (var i = 0; i < 12; i++) { AvaloniaHeadlessPlatform.ForceRenderTimerTick(); Dispatcher.UIThread.RunJobs(); Thread.Sleep(10); }
                w.CaptureRenderedFrame()!.Save(Path.Combine(folder, $"{(v == ThemeVariant.Dark ? "dark" : "light")}-{(int)step}.png")); w.Quitting = true; w.Close();
            }
        return 0;
    }
}
