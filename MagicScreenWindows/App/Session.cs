using System.Net.Sockets;
using System.Text.Json;

namespace MagicScreen;

public enum Step { NeedsDriver, Looking, Connecting, Compare, On, Returning }
/// <summary>What is remembered between days.</summary>
public sealed class Saved : ISecrets
{
    public string Id { get; set; } = Guid.NewGuid().ToString().ToUpperInvariant(); public string? Chosen { get; set; } public string? Name { get; set; } public string? Cable { get; set; } public int Size { get; set; } = 1; public bool Mirror { get; set; } public Dictionary<string, string> Known { get; set; } = [];
    static string At => Path.Combine(Folder ?? Log.Folder, "saved.json"); public static string? Folder;
    public static Saved Load() { try { return JsonSerializer.Deserialize<Saved>(File.ReadAllText(At)) ?? new(); } catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { return new(); } }
    readonly Lock gate = new();
    public void Keep() { lock (gate) try { Directory.CreateDirectory(Path.GetDirectoryName(At)!); File.WriteAllText(At, JsonSerializer.Serialize(this)); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Note("saving: " + e.Message); } }
    byte[]? ISecrets.Get(string id) { lock (gate) { if (!Known.TryGetValue(id, out var s)) return null; var b = Convert.FromBase64String(s); return OperatingSystem.IsWindows() ? Pc.Lock(b, true) : b; } }
    void ISecrets.Save(string id, byte[] secret) { var b = OperatingSystem.IsWindows() ? Pc.Lock(secret, false) : secret; if (b == null) return; lock (gate) Known[id] = Convert.ToBase64String(b); Keep(); }
}

/// <summary>Finds devices, links to one, and keeps the extra screen going. Everything here runs on the window's thread, except where noted.</summary>
public sealed class Session(IPc pc, Saved saved, Action<Action> post, Func<List<Pad>> look, Func<Pad, Stream> reach)
{
    public Step Step { get; private set; } = Step.Looking; public string Device { get; private set; } = ""; public string Code { get; private set; } = ""; public bool Agreed { get; private set; } public string? Problem { get; private set; } public bool OnCable { get; private set; }
    public string? WebUrl => web?.Url; public bool OnWeb => web != null;
    public List<Pad> Pads { get; private set; } = []; public double Light { get; private set; } = .5; public Saved Saved => saved; /// <summary>Copying the main screen, because there is no display driver.</summary>
    public bool Mirror { get; private set; } public Action? Changed;
    Link? link; Peer? peer; WebReceiver? web; Streamer? streamer; Hand? hand; IDisposable? pointer; ScreenSize size; string? screen; int attempt, failures, showing; bool busy; long touched, back; readonly Lock hands = new();
    Task work = Task.CompletedTask;
    /// <summary>Screen changes are slow, and must never overlap.</summary>
    void Later(Action a) => work = work.ContinueWith(_ => { try { a(); } catch (Exception e) { Log.Note("screen work: " + e); } });

    public void WantDriver() { saved.Mirror = false; saved.Keep(); Step = pc.CanAdd ? Step.Looking : Step.NeedsDriver; Changed?.Invoke(); }
    public void Start() { Mirror = saved.Mirror && !pc.CanAdd; if (!pc.CanAdd && !saved.Mirror) Step = Step.NeedsDriver; else Later(pc.PutAway); Changed?.Invoke(); }
    public void CheckDriver(bool mirror) { saved.Mirror = mirror; saved.Keep(); Mirror = mirror && !pc.CanAdd; if (mirror || pc.CanAdd) { Problem = null; Step = Step.Looking; } else Problem = "It isn't there yet. After installing it, restart the PC if Windows asks."; Changed?.Invoke(); }

    /// <summary>Called every second or two.</summary>
    public void Tick()
    {
        if (Step == Step.Returning && Environment.TickCount64 > back) { Problem = $"Lost {Device}. It reconnects when Magic Screen is open on it."; Step = Step.Looking; screen = null; Later(pc.PutAway); Changed?.Invoke(); }
        if (Step is not (Step.Looking or Step.Returning) || busy) return;
        busy = true;
        Task.Run(look).ContinueWith(t => post(() =>
        {
            busy = false; if (t.IsFaulted) { Log.Note("looking: " + t.Exception!.InnerException!.Message); return; }
            if (!Pads.SequenceEqual(t.Result)) { Pads = t.Result; Changed?.Invoke(); }
            // The cable comes first: it is faster and steadier than Wi-Fi.
            if (saved.Chosen != null && link == null && web == null && Step is Step.Looking or Step.Returning && (Pads.FirstOrDefault(p => p.Number != null && p.Id == saved.Cable) ?? Pads.FirstOrDefault(p => p.Id == saved.Chosen || p.Number == null && p.Id == saved.Name)) is { } p) Connect(p);
        }));
    }

    public void Connect(Pad p)
    {
        if (link != null || Step is Step.Connecting or Step.NeedsDriver) return;
        Problem = null; var mine = ++attempt; Device = p.Name; if (Step != Step.Returning) Step = Step.Connecting; Changed?.Invoke();
        Task.Run(() => reach(p)).ContinueWith(t => post(() =>
        {
            if (mine != attempt) { if (t.IsCompletedSuccessfully) t.Result.Dispose(); return; }
            if (t.IsFaulted) { Log.Note("reaching: " + t.Exception!.InnerException!.Message); Lost("Couldn't reach it. Is Magic Screen open on it, and is it on the same Wi-Fi?"); return; }
            var l = new Link(t.Result, saved.Id, Environment.MachineName, saved); link = l; void On(Action a) => post(() => { if (link == l) a(); });
            l.Compare = (c, who) => On(() => { Step = Step.Compare; Code = c; Device = who.Name; Agreed = false; Changed?.Invoke(); });
            l.Ready = (who, s) => On(() => Linked(p, who, s));
            l.Closed = why => On(() => { link = null; if (why == null && Step == Step.On) Stop(); else Lost(why); });
            l.Message = (k, d) =>          // on the link's thread
            {
                if (k == Kind.Ack && d.Length >= 4) streamer?.Confirm(System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(d));
                else if (k == Kind.NeedKey) streamer?.Restart();
                else if (k == Kind.Touch) { if (Touch.Read(d) is { } x) lock (hands) { Interlocked.Exchange(ref touched, Environment.TickCount64); hand?.Do(x, Environment.TickCount64 / 1000.0); } }
                else if (k == Kind.Brightness && d.Length == 4) { double v = System.Buffers.Binary.BinaryPrimitives.ReadSingleBigEndian(d); if (double.IsFinite(v)) On(() => { Light = Math.Clamp(v, 0, 1); Changed?.Invoke(); }); }
                else if (k == Kind.Size) { try { using var j = JsonDocument.Parse(d); var s = ScreenSize.Read(j.RootElement); if (s.Sane) On(() => { if (s != size) { size = s; Show(); } }); } catch (Exception e) when (e is JsonException or KeyNotFoundException or InvalidOperationException) { } }
            };
            l.Start();
        }));
    }
    void Linked(Pad p, Peer who, ScreenSize s)
    {
        failures = 0; peer = who; size = s; Device = who.Name; OnCable = p.Number != null; saved.Chosen = p.Id; saved.Name = who.Name; if (OnCable) saved.Cable = p.Id; saved.Keep();
        Step = Step.On; Problem = null; Log.Note($"linked{(OnCable ? " by cable" : "")}, {(who.Android ? "Android" : "Apple")}{(who.Avc ? ", avc" : "")}, {s.Width}x{s.Height} at {s.Scale}"); Show(); Changed?.Invoke();
    }
    public void Agree() { if (Step != Step.Compare) return; Agreed = true; link?.Agree(); Changed?.Invoke(); }
    /// <summary>Ends it on purpose. It won't come back by itself.</summary>
    public void Stop()
    {
        saved.Chosen = null; saved.Keep(); attempt++; var l = link; link = null; peer = null; l?.Stop(); StopWeb(notify: false); EndPicture(); screen = null; if (Step != Step.NeedsDriver) Step = Step.Looking; Later(pc.PutAway); Changed?.Invoke();
    }
    void Lost(string? why)
    {
        attempt++; var l = link; link = null; peer = null; l?.Cut(); EndPicture();
        if (screen != null) { if (Step != Step.Returning) { Step = Step.Returning; back = Environment.TickCount64 + 20_000; } }
        else { Step = Step.Looking; Problem = why; if (why == null || ++failures >= 3) { saved.Chosen = null; failures = 0; } }
        Changed?.Invoke();
    }
    /// <summary>Says goodbye, but remembers the device for next time.</summary>
    public void Quit() { attempt++; var l = link; link = null; peer = null; l?.Stop(); StopWeb(notify: false); EndPicture(); Later(pc.PutAway); work.Wait(4000); }

    public void SetSize(int i) { if (i == saved.Size) return; saved.Size = i; saved.Keep(); if (Step == Step.On) { if (web != null) ShowWeb(); else Show(); } }
    public void SetLight(double v) { v = Math.Clamp(v, 0, 1); if (Math.Abs(v - Light) < .004 || link is not { } l) return; Light = v; Task.Run(() => l.Send(Kind.Brightness, Frame.Floats(v))); }

    /// <summary>How big to make the screen. Windows shows things at their normal size on it, so more pixels mean smaller things.</summary>
    public static (int w, int h) Plan(ScreenSize s, int choice)
    {
        double w = s.Width * s.Scale, h = s.Height * s.Scale, side = Math.Max(w, h), want = choice switch { 0 => 1120, 1 => 1440, _ => 1920 }, k = Math.Min(want / side, 1);
        return ((int)Math.Round(w * k / 8) * 8, (int)Math.Round(h * k / 8) * 8);
    }
    /// <summary>Fits a capture size inside the device's hardware decode ceiling, preserving aspect ratio and even 4:2:0 dimensions.</summary>
    public static (int w, int h) FitSize(int w, int h, int maxW, int maxH)
    {
        if (maxW < 320 || maxH < 240) return (w & ~1, h & ~1);
        var (limW, limH) = (h > w) == (maxH > maxW) ? (maxW, maxH) : (maxH, maxW);
        if (w <= limW && h <= limH) return (w & ~1, h & ~1);
        var k = Math.Min(limW / (double)w, limH / (double)h);
        return (Math.Max(16, (int)Math.Round(w * k) & ~1), Math.Max(16, (int)Math.Round(h * k) & ~1));
    }
    void Show()
    {
        EndPicture(); if (link is not { } l) return; var mine = ++showing; var (w, h) = Plan(size, saved.Size); var longest = (int)(Math.Max(size.Width, size.Height) * size.Scale); var mirror = Mirror = saved.Mirror && !pc.CanAdd;
        var avc = peer?.Avc ?? false; int maxW = peer?.MaxW ?? 0, maxH = peer?.MaxH ?? 0;
        Later(() =>
        {
            string name; try { name = pc.Prepare(w, h, mirror); } catch (Exception e) { Log.Note("screen: " + e); post(() => { if (mine == showing) { Stop(); Problem = e.Message; Changed?.Invoke(); } }); return; }
            post(() =>
            {
                if (mine != showing || link != l) return; screen = name;
                var s = new Streamer(() => pc.Open(name, longest, avc, maxW, maxH), f => l.Send(Kind.Video, f), avc); s.Failed = why => post(() => { if (streamer == s) { Stop(); Problem = why; Changed?.Invoke(); } }); streamer = s; Pc.Quick(true); quick = true; s.Start();
                lock (hands) hand = new Hand(pc.Mouse, () => pc.Where(name));
                pointer = pc.Follow(name, (x, y) => l.Send(Kind.Pointer, Frame.Floats(x, y)), () => l.Send(Kind.Pointer), d => l.Send(Kind.Cursor, d), () => Interlocked.Read(ref touched));
            });
        });
    }

    /// <summary>Starts the local HTTP + WebSocket browser receiver for Huawei MatePad (HarmonyOS 5+) and any browser.</summary>
    public void StartWeb()
    {
        if (web != null || link != null || Step == Step.NeedsDriver) return;
        var w = new WebReceiver();
        w.OnConnect = s => post(() =>
        {
            if (web != w) return;
            size = s; peer = new("web", "Browser", false, Avc: true, MaxW: 1920, MaxH: 1080);
            Device = "Browser"; OnCable = false; Step = Step.On; Problem = null;
            Log.Note($"web connected, {s.Width}x{s.Height} at {s.Scale}");
            ShowWeb(); Changed?.Invoke();
        });
        w.OnSize = s => post(() => { if (web == w && s.Sane && s != size) { size = s; ShowWeb(); } });
        w.OnTouch = t => { lock (hands) { Interlocked.Exchange(ref touched, Environment.TickCount64); hand?.Do(t, Environment.TickCount64 / 1000.0); } };
        w.OnNeedKey = () => streamer?.Restart();
        w.OnDisconnect = () => post(() => { if (web == w) Stop(); });
        if (w.Start() == null) { Problem = $"Could not start the browser receiver on port {WebReceiver.Port}."; Changed?.Invoke(); return; }
        web = w; Problem = null; Changed?.Invoke();
    }
    public void StopWeb() => StopWeb(notify: true);
    void StopWeb(bool notify)
    {
        if (web is not { } w) return;
        web = null; w.OnConnect = null; w.OnSize = null; w.OnTouch = null; w.OnNeedKey = null; w.OnDisconnect = null; w.Stop();
        if (notify) Changed?.Invoke();
    }
    void ShowWeb()
    {
        EndPicture(); if (web is not { } w) return; var mine = ++showing; var (pw, ph) = Plan(size, saved.Size); var longest = (int)(Math.Max(size.Width, size.Height) * size.Scale); var mirror = Mirror = saved.Mirror && !pc.CanAdd;
        Later(() =>
        {
            string name; try { name = pc.Prepare(pw, ph, mirror); } catch (Exception e) { Log.Note("screen: " + e); post(() => { if (mine == showing) { Stop(); Problem = e.Message; Changed?.Invoke(); } }); return; }
            post(() =>
            {
                if (mine != showing || web != w) return; screen = name;
                int fw = pw, fh = ph; Streamer s = null!;
                s = new Streamer(() =>
                {
                    var v = pc.Open(name, longest, avc: true, maxW: 1920, maxH: 1080);
                    if (v is ScreenVideo sv) (fw, fh) = (sv.Width, sv.Height);
                    return v;
                }, f =>
                {
                    w.SendPackedFrame(f, fw, fh);
                    s.Confirm(System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(f));
                }, avc: true);
                s.Failed = why => post(() => { if (streamer == s) { Stop(); Problem = why; Changed?.Invoke(); } });
                streamer = s; Pc.Quick(true); quick = true; s.Start();
                lock (hands) hand = new Hand(pc.Mouse, () => pc.Where(name));
                pointer = pc.Follow(name, (x, y) => w.SendPointer(x, y, true), () => w.SendPointer(0, 0, false), _ => { }, () => Interlocked.Read(ref touched));
            });
        });
    }
    bool quick;
    void EndPicture() { showing++; streamer?.Finish(); streamer = null; pointer?.Dispose(); pointer = null; lock (hands) { hand?.Release(); hand = null; } if (quick) { quick = false; Pc.Quick(false); } }

    public static Stream Reach(Pad p)
    {
        if (p.Number is > 0 and var n) return Cable.Connect(n);
        var s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true, SendTimeout = 5000 };
        try { if (!s.ConnectAsync(p.Address!).Wait(8000)) throw new IOException("no answer"); return new NetworkStream(s, true); } catch { s.Dispose(); throw; }
    }
}

/// <summary>Tries this PC's own part without any device: reads the main screen and compresses it for a moment.</summary>
public static class Check
{
    public static string Run()
    {
        try
        {
            Log.Note($"checking this PC. {System.Runtime.InteropServices.RuntimeInformation.OSDescription}, {System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture}");
            var screens = Pc.Screens(); foreach (var s in screens) Log.Note($"display {s.Name} {(s.On ? "on" : "off")}{(s.Extra ? ", extra" : "")}: {s.Text}");
            var sent = 0; var bytes = 0; Streamer st = null!; string? bad = null; using var over = new ManualResetEventSlim();
            st = new Streamer(() => new ScreenVideo(screens.First(s => s.Main).Name, 1600), f => { sent++; bytes += f.Length; if (sent == 1) Log.Note($"first picture: {f.Length} bytes, {f[4]} settings"); st.Confirm(System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(f)); if (sent % 5 == 0) st.Restart(); if (sent >= 30) over.Set(); });
            st.Failed = w => { bad = w; over.Set(); }; st.Start(); over.Wait(6000); st.Finish(); Thread.Sleep(200);
            Log.Note($"check: {sent} pictures, {bytes / 1000} KB, {st.Report}");
            if (bad != null) return bad; if (sent == 0) return "This PC made no picture. Please send me the report.";
            return screens.Any(s => s.Extra) ? "This PC can do it. The display driver is there too." : "This PC can do it. For a real extra screen it still needs the display driver.";
        }
        catch (Exception e) { Log.Note("check: " + e); return "Something went wrong: " + e.Message; }
    }
}
