using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Compression;

namespace MagicScreen;

/// <summary>Where pictures come from: the screen on a real PC, a recording in the tests.</summary>
public interface IVideo : IDisposable
{
    /// <summary>Waits a little for the screen to change. True when there is something new.</summary>
    bool Grab(int ms);
    /// <summary>Starts compressing the newest picture.</summary>
    void Encode(uint number, bool whole);
    bool Take(out uint number, out byte[] annexB);
    void Rate(int bits);
}
/// <summary>The screen changed its size or was taken away for a moment. Open it again.</summary>
public sealed class LostException(string why) : Exception(why);

/// <summary>Sends pictures only as fast as the device shows them, so nothing piles up. When nothing moves, nothing is sent.</summary>
public sealed class Streamer(Func<IVideo> make, Action<byte[]> send, bool avc = false)
{
    public Action<string>? Failed;
    readonly ConcurrentQueue<Action> orders = new(); readonly Dictionary<uint, long> flying = []; volatile bool ended;
    uint number; bool whole = true; double rate = 24e6; int slow, seen; long trips; double tripSum;
    public string Report => $"{trips} pictures, {tripSum / Math.Max(trips, 1):0.0} ms each on average";
    static double Ms(long since) => Stopwatch.GetElapsedTime(since).TotalMilliseconds;

    public void Start() => new Thread(Run) { IsBackground = true, Name = "pictures", Priority = ThreadPriority.AboveNormal }.Start();
    public void Finish() => ended = true;
    /// <summary>The device has shown this picture.</summary>
    public void Confirm(uint n) => orders.Enqueue(() =>
    {
        if (!flying.Remove(n, out var t)) return;
        var trip = Ms(t); trips++; tripSum += trip; if (trip > 50) slow++; if (seen < 45) return;
        // Fewer bits when the Wi-Fi is slow, more when it keeps up.
        var old = rate; if (slow > 10) rate = Math.Max(rate * .7, 4e6); else if (slow == 0) rate = Math.Min(rate * 1.15, 40e6);
        seen = slow = 0; if (rate != old) video?.Rate((int)rate);
    });
    public void Restart() => orders.Enqueue(() => { whole = true; flying.Clear(); waiting = have; });
    IVideo? video; bool waiting, have;

    void Run()
    {
        var failures = 0;
        while (!ended)
            try
            {
                using (video = make()) { whole = true; flying.Clear(); have = waiting = false; video.Rate((int)rate); Loop(video, () => failures = 0); }
            }
            catch (LostException e) { Log.Note("screen: " + e.Message); if (++failures > 20) { Failed?.Invoke("Windows stopped sharing that screen."); return; } Thread.Sleep(250); }
            catch (Exception e) { Log.Note("pictures: " + e); if (++failures > 3) { Failed?.Invoke(e.Message); return; } Thread.Sleep(400); }
        Log.Note("sent " + Report);
    }
    void Loop(IVideo v, Action good)
    {
        var rest = Stopwatch.GetTimestamp(); var polished = true;
        while (!ended)
        {
            while (orders.TryDequeue(out var o)) o();
            if (v.Grab(flying.Count > 0 || waiting ? 1 : polished ? 30 : 8)) { seen++; waiting = have = true; polished = false; rest = Stopwatch.GetTimestamp(); }
            if (waiting && flying.Count < 3) Encode(v);
            // Once the picture rests, send it one more time so small text ends up crisp.
            else if (have && !waiting && !polished && flying.Count == 0 && Ms(rest) > 250) { polished = true; Encode(v); }
            while (v.Take(out var n, out var raw))
            {
                var f = Frame.Pack(n, raw, avc); if (f == null) { flying.Remove(n); whole = true; waiting = true; continue; }
                good(); send(f);
            }
            // A picture nobody answers for must not block the rest.
            foreach (var n in flying.Where(p => Ms(p.Value) > 2000).Select(p => p.Key).ToList()) { flying.Remove(n); whole = true; waiting = true; }
        }
    }
    void Encode(IVideo v) { waiting = false; number++; flying[number] = Stopwatch.GetTimestamp(); v.Encode(number, whole); whole = false; }
}

/// <summary>The same packing as Shared/Frame.swift: number, decoder settings if the picture stands alone, then the parts with their lengths in front.</summary>
public static class Frame
{
    /// <summary>Finds the parts of a compressed picture between their start marks.</summary>
    public static List<Range> Parts(ReadOnlySpan<byte> d)
    {
        var r = new List<Range>(); var start = -1; var i = 0;
        while (i + 2 < d.Length)
        {
            var j = d[i..].IndexOf((ReadOnlySpan<byte>)[0, 0, 1]); if (j < 0) break;
            i += j; if (start >= 0) Add(d, start, i); start = i + 3; i = start;
        }
        if (start >= 0) Add(d, start, d.Length);
        return r;
        void Add(ReadOnlySpan<byte> s, int a, int b) { while (b > a && s[b - 1] == 0) b--; if (b - a > 2) r.Add(a..b); }
    }
    public static byte[]? Pack(uint number, byte[] raw, bool avc = false)
    {
        var sets = new List<byte[]>(); using var body = new MemoryStream(raw.Length + 64); var alone = false; Span<byte> n = stackalloc byte[4];
        foreach (var p in Parts(raw))
        {
            var part = raw.AsSpan(p); var type = avc ? part[0] & 31 : part[0] >> 1 & 63;
            if (avc ? type is 7 or 8 : type is 32 or 33 or 34) { sets.Add(part.ToArray()); continue; }          // decoder settings
            if (avc ? type is 6 or 9 or 12 : type is >= 35 and <= 40) continue;          // separators, filler and notes the decoder does not need
            if (avc ? type == 5 : type is >= 16 and <= 21) alone = true;
            BinaryPrimitives.WriteInt32BigEndian(n, part.Length); body.Write(n); body.Write(part);
        }
        if (body.Length == 0 || alone && sets.Count is 0 or > 8) return null;
        if (!alone) sets.Clear();
        using var o = new MemoryStream(raw.Length + 128); BinaryPrimitives.WriteUInt32BigEndian(n, number); o.Write(n); o.WriteByte((byte)sets.Count);
        foreach (var s in sets) { BinaryPrimitives.WriteInt32BigEndian(n, s.Length); o.Write(n); o.Write(s); }
        body.WriteTo(o); return o.ToArray();
    }
    public static byte[] Floats(params ReadOnlySpan<double> v) { var d = new byte[v.Length * 4]; for (var i = 0; i < v.Length; i++) BinaryPrimitives.WriteSingleBigEndian(d.AsSpan(i * 4), (float)v[i]); return d; }
}

/// <summary>A small PNG writer, for the pointer's shape.</summary>
public static class Png
{
    static readonly uint[] table = [.. Enumerable.Range(0, 256).Select(i => { var c = (uint)i; for (var k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ c >> 1 : c >> 1; return c; })];
    public static byte[] Write(byte[] rgba, int w, int h)
    {
        using var o = new MemoryStream(); o.Write([137, 80, 78, 71, 13, 10, 26, 10]);
        var head = new byte[13]; BinaryPrimitives.WriteInt32BigEndian(head, w); BinaryPrimitives.WriteInt32BigEndian(head.AsSpan(4), h); head[8] = 8; head[9] = 6; Chunk("IHDR"u8, head);
        using var z = new MemoryStream(); using (var c = new ZLibStream(z, CompressionLevel.Fastest, true)) for (var y = 0; y < h; y++) { c.WriteByte(0); c.Write(rgba, y * w * 4, w * 4); }
        Chunk("IDAT"u8, z.ToArray()); Chunk("IEND"u8, []); return o.ToArray();
        void Chunk(ReadOnlySpan<byte> t, byte[] d)
        {
            byte[] all = [.. t, .. d]; var crc = uint.MaxValue; foreach (var b in all) crc = table[(crc ^ b) & 255] ^ crc >> 8;
            Span<byte> n = stackalloc byte[4]; BinaryPrimitives.WriteInt32BigEndian(n, d.Length); o.Write(n); o.Write(all); BinaryPrimitives.WriteUInt32BigEndian(n, ~crc); o.Write(n);
        }
    }
}
