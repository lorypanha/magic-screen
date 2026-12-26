using System.ComponentModel;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml.Linq;

namespace MagicScreen;

/// <summary>What the rest of the app needs from the computer, so the tests can stand in for it.</summary>
public interface IPc
{
    /// <summary>True when the free display driver is installed, so an extra screen can be made.</summary>
    bool CanAdd { get; }
    /// <summary>Gets a screen ready for a device of this size and returns its name.</summary>
    string Prepare(int w, int h, bool mirror);
    /// <summary>Takes the extra screen away again, so no window gets lost on it.</summary>
    void PutAway();
    Box Where(string screen); IVideo Open(string screen, int longest, bool avc = false, int maxW = 0, int maxH = 0); IMouse Mouse { get; }
    /// <summary>Follows the pointer: place (0 to 1, or null when it is elsewhere), and shape when it changes.</summary>
    IDisposable Follow(string screen, Action<double, double>? place, Action gone, Action<byte[]> shape, Func<long> touched);
}

public sealed unsafe partial class Pc : IPc
{
    // MARK: Screens
    [StructLayout(LayoutKind.Explicit, Size = 840, CharSet = CharSet.Unicode)] struct Device { [FieldOffset(0)] public int Size; [FieldOffset(4)] public fixed char Name[32]; [FieldOffset(68)] public fixed char Text[128]; [FieldOffset(324)] public uint Flags; [FieldOffset(328)] public fixed char Id[128]; [FieldOffset(584)] public fixed char Key[128]; }
    [StructLayout(LayoutKind.Explicit, Size = 220)] struct Mode { [FieldOffset(68)] public ushort Size; [FieldOffset(72)] public uint Fields; [FieldOffset(76)] public int X; [FieldOffset(80)] public int Y; [FieldOffset(168)] public uint Bits; [FieldOffset(172)] public uint W; [FieldOffset(176)] public uint H; [FieldOffset(184)] public uint Hz; }
    [LibraryImport("user32", EntryPoint = "EnumDisplayDevicesW", StringMarshalling = StringMarshalling.Utf16)] private static partial int EnumDisplayDevices(string? of, uint i, Device* d, uint flags);
    [LibraryImport("user32", EntryPoint = "EnumDisplaySettingsExW", StringMarshalling = StringMarshalling.Utf16)] private static partial int EnumDisplaySettings(string of, uint i, Mode* m, uint flags);
    [LibraryImport("user32", EntryPoint = "ChangeDisplaySettingsExW", StringMarshalling = StringMarshalling.Utf16)] private static partial int ChangeDisplay(string? of, Mode* m, IntPtr z, uint flags, IntPtr p);
    public sealed record Screen(string Name, string Text, bool On, bool Main, bool Extra);

    public static List<Screen> Screens()
    {
        var r = new List<Screen>();
        for (uint i = 0; ; i++)
        {
            Device d = default; d.Size = sizeof(Device); if (EnumDisplayDevices(null, i, &d, 0) == 0) break;
            string name = new(d.Name), text = new(d.Text), id = new(d.Id); Device m = default; m.Size = sizeof(Device); if (EnumDisplayDevices(name, 0, &m, 0) != 0) { text += ", " + new string(m.Text); id += " " + new string(m.Id); }
            if ((d.Flags & 8) != 0) continue;          // a mirroring helper, not a screen
            var all = (text + " " + id).ToLowerInvariant(); var extra = new[] { "virtual display", "virtualdisplay", "vdd by mtt", "mttvdd", "iddsample" }.Any(all.Contains);
            r.Add(new(name, text, (d.Flags & 1) != 0, (d.Flags & 4) != 0, extra));
        }
        return r;
    }
    public bool CanAdd => Screens().Any(s => s.Extra);
    static List<(int w, int h, int hz)> Modes(string s) { var r = new List<(int, int, int)>(); for (uint i = 0; i < 5000; i++) { Mode m = default; m.Size = (ushort)sizeof(Mode); if (EnumDisplaySettings(s, i, &m, 0) == 0) break; if (m.Bits == 32) r.Add(((int)m.W, (int)m.H, (int)m.Hz)); } return r; }

    public string Prepare(int w, int h, bool mirror)
    {
        foreach (var s in Screens()) Log.Note($"display {s.Name} {(s.On ? "on" : "off")}{(s.Main ? ", main" : "")}{(s.Extra ? ", extra" : "")}: {s.Text}");
        if (mirror) return Screens().First(s => s.Main).Name;
        var x = Extra(); if (!Modes(x.Name).Any(m => m.w == w && m.h == h)) { TeachDriver(w, h); var until = Environment.TickCount64 + 9000; while (Environment.TickCount64 < until) { Thread.Sleep(400); if (Screens().FirstOrDefault(s => s.Extra) is { } n && Modes(n.Name).Any(m => m.w == w && m.h == h)) break; } x = Extra(); }
        var modes = Modes(x.Name); if (modes.Count == 0) throw new InvalidOperationException("The display driver offers no screen sizes. Restart the PC and try again.");
        // The exact size, or else the nearest in shape and then in size.
        var best = modes.OrderBy(m => Math.Abs(Math.Log(m.w / (double)m.h / (w / (double)h))) * 4 + Math.Abs(Math.Log(m.w * (double)m.h / (w * (double)h)))).ThenBy(m => Math.Abs(m.hz - 60)).First();
        Log.Note($"wanted {w}x{h}, using {best.w}x{best.h} at {best.hz}");
        Mode d = default; d.Size = (ushort)sizeof(Mode); d.Fields = 0x20 | 0x40000 | 0x80000 | 0x100000 | 0x400000; d.Bits = 32; d.W = (uint)best.w; d.H = (uint)best.h; d.Hz = (uint)best.hz;
        if (x.On) { var b = Where(x.Name); (d.X, d.Y) = (b.X, b.Y); } else { d.X = Screens().Where(s => s.On && !s.Extra).Select(s => Where(s.Name)).Select(b => b.X + b.W).DefaultIfEmpty(0).Max(); d.Y = 0; }
        var r = ChangeDisplay(x.Name, &d, 0, 0x10000001, 0); if (r == 0) r = ChangeDisplay(null, null, 0, 0, 0);
        if (r != 0) { Log.Note("display change refused: " + r); if (!x.On) throw new InvalidOperationException("Windows would not switch the extra screen on. Open Windows' display settings and choose Extend these displays."); }
        for (var i = 0; i < 25 && !(Screens().FirstOrDefault(s => s.Name == x.Name)?.On ?? false); i++) Thread.Sleep(100);
        return x.Name;
        static Screen Extra() => Screens().FirstOrDefault(s => s.Extra) ?? throw new InvalidOperationException("The extra display is not there. Is the display driver still installed?");
    }
    public void PutAway()
    {
        foreach (var s in Screens().Where(s => s.Extra && s.On && !s.Main)) { Mode d = default; d.Size = (ushort)sizeof(Mode); d.Fields = 0x20 | 0x80000 | 0x100000; if (ChangeDisplay(s.Name, &d, 0, 0x10000001, 0) == 0) ChangeDisplay(null, null, 0, 0, 0); }
    }

    /// <summary>Adds the device's size to the driver's own list, keeping everything else in it, and asks the driver to read it again.</summary>
    static void TeachDriver(int w, int h)
    {
        const string file = @"C:\VirtualDisplayDriver\vdd_settings.xml";
        try
        {
            if (!File.Exists(file)) { Log.Note("the driver's settings file is not there"); return; }
            var text = File.ReadAllText(file); if (AddSize(text, w, h) is not { } better) { Log.Note("the driver's settings look different than expected"); return; }
            if (!File.Exists(file + ".before-magic-screen")) File.Copy(file, file + ".before-magic-screen");
            if (better != text) File.WriteAllText(file, better);
            using var p = new NamedPipeClientStream(".", "MTTVirtualDisplayPipe", PipeDirection.InOut); p.Connect(1500); p.Write(Encoding.Unicode.GetBytes("RELOAD_DRIVER\0")); p.Flush(); Log.Note("asked the driver to read its settings again"); Thread.Sleep(1200);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or TimeoutException or System.Xml.XmlException) { Log.Note("driver settings: " + e.Message); }
    }
    public static string? AddSize(string xml, int w, int h)
    {
        var d = XDocument.Parse(xml, LoadOptions.PreserveWhitespace); var list = d.Root?.Element("resolutions"); if (list == null) return null;
        if (list.Elements("resolution").Any(r => (int?)r.Element("width") == w && (int?)r.Element("height") == h)) return xml;
        list.Add(new XElement("resolution", new XElement("width", w), new XElement("height", h), new XElement("refresh_rate", 60)), "\n"); return (d.Declaration == null ? "" : d.Declaration + "\n") + d;
    }

    public Box Where(string screen) { Mode m = default; m.Size = (ushort)sizeof(Mode); return EnumDisplaySettings(screen, uint.MaxValue, &m, 0) != 0 ? new(m.X, m.Y, (int)m.W, (int)m.H) : default; }
    public IVideo Open(string screen, int longest, bool avc = false, int maxW = 0, int maxH = 0) => new ScreenVideo(screen, longest, avc, maxW, maxH);

    // MARK: Mouse
    public IMouse Mouse { get; } = new RealMouse();
    [StructLayout(LayoutKind.Sequential)] struct MouseInput { public uint Type; public int X, Y; public int Data; public uint Flags, Time; public nuint Extra; }
    [LibraryImport("user32")] private static partial uint SendInput(uint n, MouseInput* i, int size);
    [LibraryImport("user32")] private static partial int GetSystemMetrics(int i);
    [LibraryImport("user32")] private static partial IntPtr WindowFromPoint(long point);
    [LibraryImport("user32")] private static partial IntPtr GetAncestor(IntPtr w, uint f);
    [LibraryImport("user32", EntryPoint = "SendMessageTimeoutW")] private static partial IntPtr Ask(IntPtr w, uint m, IntPtr a, IntPtr b, uint f, uint ms, out IntPtr r);
    sealed class RealMouse : IMouse
    {
        // On 64-bit Windows the mouse part starts 8 bytes in, because it holds a pointer.
        [StructLayout(LayoutKind.Explicit, Size = 40)] struct Input { [FieldOffset(0)] public uint Type; [FieldOffset(8)] public int X; [FieldOffset(12)] public int Y; [FieldOffset(16)] public int Data; [FieldOffset(20)] public uint Flags; }
        static void Send(uint flags, int x = 0, int y = 0, int data = 0) { var i = new Input { X = x, Y = y, Data = data, Flags = flags }; SendInput(1, (MouseInput*)&i, sizeof(Input)); }
        public void To(int x, int y) { int l = GetSystemMetrics(76), t = GetSystemMetrics(77), w = Math.Max(GetSystemMetrics(78), 1), h = Math.Max(GetSystemMetrics(79), 1); Send(0x0001 | 0x8000 | 0x4000, (int)(((x - l) * 65536L + 32768) / w), (int)(((y - t) * 65536L + 32768) / h)); }
        public void Button(bool right, bool down) => Send(right ? down ? 0x0008u : 0x0010u : down ? 0x0002u : 0x0004u);
        public void Wheel(int across, int up) { if (up != 0) Send(0x0800, data: up); if (across != 0) Send(0x1000, data: across); }
        public bool Drags(int x, int y)
        {
            var w = WindowFromPoint((long)(uint)x | (long)y << 32); if (w == 0) return false; var place = (IntPtr)(int)((uint)(ushort)x | (uint)(ushort)y << 16);
            foreach (var one in new[] { w, GetAncestor(w, 2) }) if (one != 0 && Ask(one, 0x0084, 0, place, 2, 60, out var r) != 0 && (int)r is 2 or 6 or 7 or >= 10 and <= 17) return true;          // title bar, scroll bars, edges
            return false;
        }
    }

    // MARK: Pointer
    [StructLayout(LayoutKind.Sequential)] struct CursorInfo { public int Size; public uint Flags; public IntPtr Cursor; public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct IconInfo { public int Icon; public int HotX, HotY; public IntPtr Mask, Color; }
    [StructLayout(LayoutKind.Sequential)] struct BitmapHead { public int Size, Width, Height; public ushort Planes, Bits; public uint Compression, ImageSize; public int Px, Py; public uint Used, Important; }
    [StructLayout(LayoutKind.Sequential)] struct Bitmap { public int Type, Width, Height, WidthBytes; public ushort Planes, Bits; public IntPtr Data; }
    [LibraryImport("user32")] private static partial int GetCursorInfo(CursorInfo* c);
    [LibraryImport("user32")] private static partial int GetIconInfo(IntPtr c, IconInfo* i);
    [LibraryImport("user32")] private static partial int DrawIconEx(IntPtr dc, int x, int y, IntPtr c, int w, int h, uint step, IntPtr brush, uint f);
    [LibraryImport("gdi32", EntryPoint = "GetObjectW")] private static partial int GetObject(IntPtr o, int n, Bitmap* b);
    [LibraryImport("gdi32")] private static partial IntPtr CreateCompatibleDC(IntPtr dc);
    [LibraryImport("gdi32")] private static partial IntPtr CreateDIBSection(IntPtr dc, BitmapHead* h, uint use, out IntPtr bits, IntPtr s, uint o);
    [LibraryImport("gdi32")] private static partial IntPtr SelectObject(IntPtr dc, IntPtr o);
    [LibraryImport("gdi32")] private static partial int DeleteObject(IntPtr o);
    [LibraryImport("gdi32")] private static partial int DeleteDC(IntPtr dc);
    [LibraryImport("gdi32")] private static partial int GdiFlush();

    /// <summary>The pointer's picture and its hot spot. Drawn on black and on white: the difference tells how see-through each dot is.</summary>
    static (byte[] rgba, int w, int h, int hotX, int hotY)? Shape(IntPtr cursor)
    {
        IconInfo i; if (GetIconInfo(cursor, &i) == 0) return null;
        try
        {
            Bitmap b; if (GetObject(i.Mask, sizeof(Bitmap), &b) == 0) return null; int w = b.Width, h = i.Color == 0 ? b.Height / 2 : b.Height; if (w is < 1 or > 256 || h is < 1 or > 256) return null;
            var head = new BitmapHead { Size = sizeof(BitmapHead), Width = w, Height = -h, Planes = 1, Bits = 32 }; var dc = CreateCompatibleDC(0); var dib = CreateDIBSection(dc, &head, 0, out var bits, 0, 0); if (dib == 0) { DeleteDC(dc); return null; } var old = SelectObject(dc, dib); var n = w * h * 4; var p = (byte*)bits;
            byte[] Draw(byte back) { new Span<byte>(p, n).Fill(back); DrawIconEx(dc, 0, 0, cursor, w, h, 0, 0, 3); GdiFlush(); return new Span<byte>(p, n).ToArray(); }
            byte[] dark = Draw(0), light = Draw(255); SelectObject(dc, old); DeleteObject(dib); DeleteDC(dc); return (See(dark, light), w, h, i.HotX, i.HotY);
        }
        finally { if (i.Mask != 0) DeleteObject(i.Mask); if (i.Color != 0) DeleteObject(i.Color); }
    }
    public static byte[] See(byte[] dark, byte[] light)
    {
        var o = new byte[dark.Length];
        for (var k = 0; k < o.Length; k += 4)
        {
            int d = dark[k + 1], l = light[k + 1];
            if (l < d) { o[k + 3] = 255; continue; }          // a dot that inverts what is behind it, such as the text bar: draw it black
            var a = 255 - (l - d); if (a <= 0) continue; for (var c = 0; c < 3; c++) o[k + c] = (byte)Math.Min(255, dark[k + 2 - c] * 255 / a); o[k + 3] = (byte)a;
        }
        return o;
    }
    sealed class Watch : IDisposable { public volatile bool Over; public void Dispose() => Over = true; }
    public IDisposable Follow(string screen, Action<double, double>? place, Action gone, Action<byte[]> shape, Func<long> touched)
    {
        var w = new Watch();
        new Thread(() =>
        {
            var shown = false; int px = int.MinValue, py = 0; IntPtr last = 0; var b = Where(screen); var looked = Environment.TickCount64;
            while (!w.Over)
            {
                Thread.Sleep(8); var now = Environment.TickCount64; if (now - looked > 1000) { looked = now; b = Where(screen); }
                var c = new CursorInfo { Size = sizeof(CursorInfo) }; if (GetCursorInfo(&c) == 0 || b.W < 1) continue;
                // A finger moves the pointer too. Hide it, and wait until the real mouse moves.
                if (now - touched() < 200) { px = c.X; py = c.Y; if (shown) { shown = false; gone(); } continue; }
                var moved = c.X != px || c.Y != py; (px, py) = (c.X, c.Y);
                if (!b.Has(c.X, c.Y) || (c.Flags & 1) == 0) { if (shown) { shown = false; gone(); } continue; }
                if (moved) { shown = true; place?.Invoke((c.X - b.X) / (double)b.W, (c.Y - b.Y) / (double)b.H); }
                if (shown && c.Cursor != last && Shape(c.Cursor) is { } s) { last = c.Cursor; shape([.. Frame.Floats(s.hotX / (double)b.W, s.hotY / (double)b.H, s.w / (double)b.W, s.h / (double)b.H), .. Png.Write(s.rgba, s.w, s.h)]); }
            }
        }) { IsBackground = true, Name = "pointer" }.Start();
        return w;
    }

    // MARK: Small things
    [LibraryImport("winmm")] private static partial uint timeBeginPeriod(uint ms);
    [LibraryImport("winmm")] private static partial uint timeEndPeriod(uint ms);
    /// <summary>Lets short waits really be short while a device is connected.</summary>
    public static void Quick(bool on) { if (!OperatingSystem.IsWindows()) return; _ = on ? timeBeginPeriod(1) : timeEndPeriod(1); }
    [StructLayout(LayoutKind.Sequential)] struct Blob { public int Size; public byte* Data; }
    [LibraryImport("crypt32")] private static partial int CryptProtectData(Blob* i, IntPtr d, IntPtr e, IntPtr r, IntPtr p, uint f, Blob* o);
    [LibraryImport("crypt32")] private static partial int CryptUnprotectData(Blob* i, IntPtr d, IntPtr e, IntPtr r, IntPtr p, uint f, Blob* o);
    [LibraryImport("kernel32")] private static partial IntPtr LocalFree(IntPtr p);
    /// <summary>Locks a secret so only this Windows account can read it.</summary>
    public static byte[]? Lock(byte[] d, bool open) { fixed (byte* p = d) { Blob i = new() { Size = d.Length, Data = p }, o; if ((open ? CryptUnprotectData(&i, 0, 0, 0, 0, 1, &o) : CryptProtectData(&i, 0, 0, 0, 0, 1, &o)) == 0) return null; var r = new Span<byte>(o.Data, o.Size).ToArray(); LocalFree((IntPtr)o.Data); return r; } }
}
