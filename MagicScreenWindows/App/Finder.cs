using System.Buffers.Binary;
using System.ComponentModel;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Xml;
using System.Xml.Linq;

namespace MagicScreen;

/// <summary>A device on which Magic Screen is open. Number is set for one on the cable.</summary>
public sealed record Pad(string Id, string Name, IPEndPoint? Address, int? Number);

/// <summary>Asks the network which devices have Magic Screen open (the question Apple calls Bonjour, answered by the tablets and phones themselves).</summary>
public sealed class Finder : IDisposable
{
    const string Service = "_magicscreen._tcp.local"; static readonly IPEndPoint Everyone = new(IPAddress.Parse("224.0.0.251"), 5353);
    readonly List<Socket> sockets = []; readonly Dictionary<string, (Pad pad, long at)> seen = []; readonly Lock gate = new(); readonly Timer timer; bool over;
    public Finder() { timer = new(_ => Ask(), null, 0, 2500); }
    public List<Pad> Found { get { lock (gate) return [.. seen.Values.Where(v => Environment.TickCount64 - v.at < 15000).Select(v => v.pad).OrderBy(p => p.Name)]; } }

    void Ask()
    {
        try
        {
            var mine = NetworkInterface.GetAllNetworkInterfaces().Where(n => n.OperationalStatus == OperationalStatus.Up && n.SupportsMulticast)
                .SelectMany(n => n.GetIPProperties().UnicastAddresses).Select(a => a.Address).Where(a => a.AddressFamily == AddressFamily.InterNetwork).ToList();
            lock (gate)
            {
                if (over) return;
                foreach (var a in mine.Where(a => !sockets.Any(s => ((IPEndPoint)s.LocalEndPoint!).Address.Equals(a))))
                    try
                    {
                        var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp); s.Bind(new IPEndPoint(a, 0));
                        s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 255); s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, a.GetAddressBytes());
                        sockets.Add(s); new Thread(() => Listen(s)) { IsBackground = true, Name = "finder" }.Start();
                    }
                    catch (SocketException e) { Log.Note($"finder: {e.SocketErrorCode}"); }
                foreach (var s in sockets.ToList()) try { s.SendTo(Dns.Question(Service), Everyone); } catch (SocketException) { s.Dispose(); sockets.Remove(s); }
            }
        }
        catch (Exception e) { Log.Note("finder: " + e.Message); }
    }
    void Listen(Socket s)
    {
        var b = new byte[9000];
        while (true)
            try
            {
                EndPoint from = new IPEndPoint(IPAddress.Any, 0); var n = s.ReceiveFrom(b, ref from); var ip = ((IPEndPoint)from).Address;
                foreach (var (name, port, gone) in Dns.Answers(b.AsSpan(0, n), Service))
                    lock (gate) { if (gone) seen.Remove(name); else { if (!seen.ContainsKey(name)) Log.Note("found a device on the network"); seen[name] = (new(name, name, new(ip, port), null), Environment.TickCount64); } }
            }
            catch (SocketException e) when (e.SocketErrorCode == SocketError.ConnectionReset) { }
            catch (Exception e) when (e is SocketException or ObjectDisposedException) { return; }
            catch (Exception e) { Log.Note("finder answer: " + e.Message); }
    }
    public void Dispose() { timer.Dispose(); lock (gate) { over = true; sockets.ForEach(s => s.Dispose()); sockets.Clear(); } }
}

/// <summary>Just enough of the DNS format to ask one question and read the answers.</summary>
public static class Dns
{
    public static byte[] Question(string service)
    {
        var o = new List<byte> { 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 };
        foreach (var l in service.Split('.')) { var t = Encoding.UTF8.GetBytes(l); o.Add((byte)t.Length); o.AddRange(t); }
        o.AddRange([0, 0, 12, 0x80, 1]); return [.. o];          // who offers this? Please answer me directly
    }
    public static List<(string name, int port, bool gone)> Answers(ReadOnlySpan<byte> d, string service)
    {
        var r = new List<(string, int, bool)>(); if (d.Length < 12) return r;
        int U16(ReadOnlySpan<byte> b, int at) => BinaryPrimitives.ReadUInt16BigEndian(b[at..]);
        int questions = U16(d, 4), records = U16(d, 6) + U16(d, 8) + U16(d, 10), i = 12;
        for (var q = 0; q < questions; q++) { Name(d, ref i); i += 4; }
        for (var k = 0; k < records && i < d.Length; k++)
        {
            var labels = Name(d, ref i); if (i + 10 > d.Length) break;
            int type = U16(d, i), size = U16(d, i + 8), at = i + 10; var ttl = BinaryPrimitives.ReadUInt32BigEndian(d[(i + 4)..]); i = at + size; if (i > d.Length) break;
            if (type == 33 && labels.Count > 1 && string.Join('.', labels.Skip(1)).Equals(service, StringComparison.OrdinalIgnoreCase)) r.Add((labels[0], U16(d, at + 4), ttl == 0));
            if (type == 12 && ttl == 0) { var j = at; var gone = Name(d, ref j); if (gone.Count > 0) r.Add((gone[0], 0, true)); }
        }
        return r;
    }
    static List<string> Name(ReadOnlySpan<byte> d, ref int i)
    {
        var r = new List<string>(); int at = i, jumps = 0; var moved = false;
        while (at < d.Length)
        {
            int n = d[at];
            if (n == 0) { if (!moved) i = at + 1; return r; }
            if (n >= 0xC0) { if (at + 1 >= d.Length || ++jumps > 20) break; var to = (n & 63) << 8 | d[at + 1]; if (!moved) { i = at + 2; moved = true; } at = to; continue; }
            if (at + 1 + n > d.Length) break; r.Add(Encoding.UTF8.GetString(d.Slice(at + 1, n))); at += n + 1;
        }
        throw new FormatException("name");
    }
}

/// <summary>Reaches an iPad or iPhone through the USB cable, using Apple's own service. On Windows it comes with the Apple Devices app or iTunes.</summary>
public static class Cable
{
    static Stream Service()
    {
        var s = OperatingSystem.IsWindows() ? new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true } : new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        try { s.Connect(OperatingSystem.IsWindows() ? new IPEndPoint(IPAddress.Loopback, 27015) : new UnixDomainSocketEndPoint("/var/run/usbmuxd")); s.ReceiveTimeout = s.SendTimeout = 4000; return new NetworkStream(s, true); } catch { s.Dispose(); throw; }
    }
    /// <summary>The service's own message format: a 16-byte head, then a property list.</summary>
    static Dictionary<string, object> Ask(Stream s, params (string k, object v)[] m)
    {
        var x = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>" + string.Concat(m.Append(("ClientVersionString", (object)"Magic Screen")).Append(("ProgName", "Magic Screen")).Select(p => $"<key>{p.Item1}</key>" + (p.Item2 is int n ? $"<integer>{n}</integer>" : $"<string>{p.Item2}</string>"))) + "</dict></plist>";
        var body = Encoding.UTF8.GetBytes(x); var head = new byte[16]; foreach (var (v, i) in new[] { 16 + body.Length, 1, 8, 1 }.Select((v, i) => (v, i))) BinaryPrimitives.WriteInt32LittleEndian(head.AsSpan(i * 4), v);
        s.Write([.. head, .. body]); s.ReadExactly(head); var size = BinaryPrimitives.ReadInt32LittleEndian(head) - 16; if (size is <= 0 or > 1_000_000) throw new IOException("reply"); var b = new byte[size]; s.ReadExactly(b);
        return (Dictionary<string, object>)Plist(b);
    }
    public static object Plist(byte[] b)
    {
        using var r = XmlReader.Create(new MemoryStream(b), new() { DtdProcessing = DtdProcessing.Ignore, XmlResolver = null }); return Value(XDocument.Load(r).Root!.Elements().First());
        static object Value(XElement e) => e.Name.LocalName switch
        {
            "dict" => e.Elements().Chunk(2).Where(p => p.Length == 2).ToDictionary(p => p[0].Value, p => Value(p[1])), "array" => e.Elements().Select(Value).ToList(), "integer" => long.Parse(e.Value), var n => n is "true" or "false" ? n == "true" : e.Value
        };
    }
    static List<Pad> List()
    {
        using var s = Service(); var r = Ask(s, ("MessageType", "ListDevices")); var o = new List<Pad>();
        foreach (var d in (r.GetValueOrDefault("DeviceList") as List<object> ?? []).OfType<Dictionary<string, object>>())
            if (d.GetValueOrDefault("Properties") is Dictionary<string, object> p && p.GetValueOrDefault("ConnectionType") as string == "USB" && d.GetValueOrDefault("DeviceID") is long n)
                o.Add(new("cable " + p.GetValueOrDefault("SerialNumber"), (p.GetValueOrDefault("ProductID") is 0x12A8L ? "iPhone" : "iPad") + " on the cable", null, (int)n));
        return o;
    }
    public static Stream Connect(int device)
    {
        var s = Service();
        try { var r = Ask(s, ("MessageType", "Connect"), ("DeviceID", device), ("PortNumber", (int)BinaryPrimitives.ReverseEndianness((ushort)Link.Port))); if (r.GetValueOrDefault("Number") is not 0L) throw new IOException("Magic Screen isn't open on it."); s.ReadTimeout = Timeout.Infinite; return s; }
        catch { s.Dispose(); throw; }
    }
    /// <summary>The plugged-in devices on which Magic Screen is open.</summary>
    public static List<Pad> Find()
    {
        List<Pad> all; try { all = List(); } catch (Exception e) when (e is SocketException or IOException) { return []; }
        return [.. all.Where(p => { try { Connect(p.Number!.Value).Dispose(); return true; } catch (Exception e) when (e is SocketException or IOException) { return false; } })];
    }
}

/// <summary>Optional Android USB cable discovery via adb port forwarding. Silently skipped when adb is not installed.</summary>
public static class AndroidCable
{
    static readonly Lock gate = new(); static readonly Dictionary<string, int> ports = []; static int nextPort = 52940; static long skipUntil;

    public static List<Pad> Find()
    {
        if (Environment.TickCount64 < Interlocked.Read(ref skipUntil)) return [];
        var list = Run("devices");
        if (list == null) return [];
        var found = new List<Pad>();
        foreach (var raw in list.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var tab = raw.IndexOf('\t');
            if (tab <= 0 || raw[(tab + 1)..].Trim() != "device") continue;
            var serial = raw[..tab].Trim();
            int port;
            lock (gate) { if (!ports.TryGetValue(serial, out port)) ports[serial] = port = nextPort++; }
            if (Run("-s", serial, "forward", $"tcp:{port}", $"tcp:{Link.Port}") != null)
                found.Add(new("adb " + serial, "Android on the cable", new IPEndPoint(IPAddress.Loopback, port), 0));
        }
        return found;
    }

    static string? Run(params string[] args)
    {
        try
        {
            var psi = new ProcessStartInfo("adb") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
            foreach (var a in args) psi.ArgumentList.Add(a);
            using var p = Process.Start(psi);
            if (p == null) return null;
            var read = p.StandardOutput.ReadToEndAsync();
            if (!p.WaitForExit(1500)) { try { p.Kill(true); } catch { } return null; }
            return p.ExitCode == 0 ? read.GetAwaiter().GetResult() : null;
        }
        catch (Exception e) when (e is Win32Exception or FileNotFoundException) { Interlocked.Exchange(ref skipUntil, Environment.TickCount64 + 30_000); return null; }
        catch { return null; }
    }
}
