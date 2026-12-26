using System.Buffers.Binary;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace MagicScreen;

public enum Kind : byte { Proof = 1, Agree, Video, Ack, Size, NeedKey, Ping, Bye, Touch, Pointer, Cursor, Brightness }
public record struct ScreenSize(double Width, double Height, double Scale)
{
    public readonly bool Sane => Width is >= 200 and <= 4000 && Height is >= 200 and <= 4000 && Scale is >= 1 and <= 4;
    public static ScreenSize Read(JsonElement e) => new(e.GetProperty("width").GetDouble(), e.GetProperty("height").GetDouble(), e.GetProperty("scale").GetDouble());
}
public sealed record Peer(string Id, string Name, bool Android, bool Avc = false, int MaxW = 0, int MaxH = 0);
public interface ISecrets { byte[]? Get(string id); void Save(string id, byte[] secret); }

/// <summary>One encrypted connection from this PC to a tablet or phone. The same as the Mac's half of Shared/Link.swift in MagicScreen, and it has to match it exactly.</summary>
public sealed class Link(Stream pipe, string id, string name, ISecrets secrets)
{
    public const int Port = 52931, Version = 4, Oldest = 4;
    /// <summary>All of these are called on the link's own thread.</summary>
    public Action<string, Peer>? Compare; public Action<Peer, ScreenSize>? Ready; public Action<Kind, byte[]>? Message; public Action<string?>? Closed;

    enum Stage { Reply, Proof, Comparing, Ready, Closed }
    readonly Lock state = new(), sending = new();
    readonly byte[] key = RandomNumberGenerator.GetBytes(32), nonce = RandomNumberGenerator.GetBytes(32);
    volatile int stage = (int)Stage.Reply; Peer? peer; ScreenSize size; byte[] transcript = [], fresh = []; string code = "";
    AesGcm? seal, open; ulong sent, received; long heard = Environment.TickCount64; Timer? beat;
    bool iAgree, theyAgree, theyKnowUs, theyTrustOld, peerJudged, judged;
    Stage At => (Stage)stage;

    public void Start()
    {
        beat = new Timer(_ => { if (At == Stage.Closed) return; if (Environment.TickCount64 - heard > 6000) Close("The other device stopped answering."); else if (At is Stage.Comparing or Stage.Ready) Send(Kind.Ping); }, null, 1500, 1500);
        new Thread(Read) { IsBackground = true, Name = "link", Priority = ThreadPriority.AboveNormal }.Start();
    }

    void Read()
    {
        try
        {
            var mine = X25519.Public(key);
            Plain(new Dictionary<string, object> { ["v"] = Version, ["id"] = id, ["name"] = name, ["commit"] = Convert.ToBase64String(SHA256.HashData([.. mine, .. nonce])), ["codecs"] = new[] { "hevc", "avc" } });
            var head = new byte[4];
            while (At != Stage.Closed)
            {
                pipe.ReadExactly(head); var n = BinaryPrimitives.ReadInt32BigEndian(head);
                // Strangers get to send very little.
                if (n <= 0 || n > (At == Stage.Ready ? 24_000_000 : 4096)) { Close("The other device sent something unexpected."); return; }
                var d = new byte[n]; pipe.ReadExactly(d); heard = Environment.TickCount64;
                if (At == Stage.Reply) { Greet(d, mine); continue; }
                if (n <= 16) throw new CryptographicException();
                var plain = new byte[n - 16]; open!.Decrypt(Iv(received++), d.AsSpan(0, n - 16), d.AsSpan(n - 16), plain);
                var kind = (Kind)plain[0]; var body = plain[1..];
                if (kind == Kind.Ping) continue;
                if (kind == Kind.Bye) { Close(null); return; }
                if (At == Stage.Ready) { if (Enum.IsDefined(kind)) Message?.Invoke(kind, body); } else Judge(kind, body);
            }
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException or EndOfStreamException) { Close("The link was cut."); }
        catch (Exception e) { Log.Note("link: " + e.Message); Close("The link could not be secured. Try again."); }
    }

    void Greet(byte[] d, byte[] mine)
    {
        using var j = JsonDocument.Parse(d); var r = j.RootElement; var v = r.GetProperty("v").GetInt32(); var theirs = Convert.FromBase64String(r.GetProperty("key").GetString()!);
        if (v < Oldest || v > Version || theirs.Length != 32) { Close("Update Magic Screen on both devices."); return; }
        size = ScreenSize.Read(r.GetProperty("size")); if (!size.Sane) throw new FormatException("size");
        var called = r.GetProperty("name").GetString() ?? ""; var padNonce = Convert.FromBase64String(r.GetProperty("nonce").GetString()!);
        var avc = r.TryGetProperty("codec", out var co) && co.ValueKind == JsonValueKind.String && co.GetString() == "avc";
        int maxW = 0, maxH = 0;
        if (r.TryGetProperty("maxW", out var mw) && mw.TryGetInt32(out var wv) && r.TryGetProperty("maxH", out var mh) && mh.TryGetInt32(out var hv) && wv is >= 320 and <= 8192 && hv is >= 240 and <= 8192) (maxW, maxH) = (wv, hv);
        peer = new(r.GetProperty("id").GetString()!, called.Length > 60 ? called[..60] : called, r.TryGetProperty("os", out var os) && os.GetString() == "android", avc, maxW, maxH);
        transcript = [.. transcript, .. d];
        Plain(new Dictionary<string, object> { ["key"] = Convert.ToBase64String(mine), ["nonce"] = Convert.ToBase64String(nonce) });
        var shared = X25519.Agree(key, theirs); if (shared.All(b => b == 0)) throw new CryptographicException();
        lock (state)
        {
            transcript = SHA256.HashData(transcript); byte[] salt = [.. nonce, .. padNonce];
            byte[] Derive(string what) => HKDF.DeriveKey(HashAlgorithmName.SHA256, shared, 32, salt, [.. Encoding.UTF8.GetBytes("magic screen 1 " + what), .. transcript]);
            seal = new AesGcm(Derive("to ipad"), 16); open = new AesGcm(Derive("to mac"), 16); fresh = Derive("remember");
            var c = BinaryPrimitives.ReadUInt64BigEndian(Derive("code")) % 1_000_000; code = $"{c / 1000:000} {c % 1000:000}";
            stage = (int)Stage.Proof;
            Send(Kind.Proof, HMACSHA256.HashData(secrets.Get(peer.Id) ?? RandomNumberGenerator.GetBytes(32), (byte[])[.. "mac"u8, .. transcript]));
        }
    }

    void Judge(Kind kind, byte[] body)
    {
        lock (state)
        {
            if (At == Stage.Proof && kind == Kind.Proof)
            {
                theyKnowUs = secrets.Get(peer!.Id) is { } s && CryptographicOperations.FixedTimeEquals(body, HMACSHA256.HashData(s, (byte[])[.. "ipad"u8, .. transcript]));
                Send(Kind.Agree, [(byte)(theyKnowUs ? 1 : 0)]); stage = (int)Stage.Comparing; Settle();
            }
            else if (kind == Kind.Agree && body.Length > 0) { if (body[0] == 1 && !peerJudged) theyTrustOld = true; else if (body[0] == 2) theyAgree = true; peerJudged = true; Settle(); }
            else throw new FormatException("order");
        }
    }
    void Settle()
    {
        if (At != Stage.Comparing || !peerJudged) return;
        var known = theyKnowUs && theyTrustOld;
        if (known || iAgree && theyAgree) { if (!known) secrets.Save(peer!.Id, fresh); stage = (int)Stage.Ready; Ready?.Invoke(peer!, size); }
        else if (!judged) { judged = true; Compare?.Invoke(code, peer!); }
    }
    /// <summary>The person says the codes match.</summary>
    public void Agree() { lock (state) { if (At != Stage.Comparing || iAgree) return; iAgree = true; Send(Kind.Agree, [2]); Settle(); } }

    void Plain(Dictionary<string, object> v) { var d = JsonSerializer.SerializeToUtf8Bytes(v); transcript = [.. transcript, .. d]; lock (sending) Write(d, d.Length); }
    public void Send(Kind kind, ReadOnlySpan<byte> body = default)
    {
        if (seal == null || At == Stage.Closed) return;
        try
        {
            var plain = new byte[body.Length + 1]; plain[0] = (byte)kind; body.CopyTo(plain.AsSpan(1)); var box = new byte[plain.Length + 16];
            lock (sending) { seal.Encrypt(Iv(sent++), plain, box.AsSpan(0, plain.Length), box.AsSpan(plain.Length)); Write(box, box.Length); }
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException) { Close("The link was cut."); }
    }
    void Write(byte[] d, int n) { var all = new byte[n + 4]; BinaryPrimitives.WriteInt32BigEndian(all, n); d.AsSpan(0, n).CopyTo(all.AsSpan(4)); pipe.Write(all); pipe.Flush(); }
    static byte[] Iv(ulong n) { var b = new byte[12]; BinaryPrimitives.WriteUInt64BigEndian(b.AsSpan(4), n); return b; }

    /// <summary>On purpose, telling the other side.</summary>
    public void Stop() { Send(Kind.Bye); Close(null); }
    /// <summary>Without a goodbye.</summary>
    public void Cut() => Close(null);
    int ended;
    void Close(string? why) { if (Interlocked.Exchange(ref ended, 1) == 1) return; stage = (int)Stage.Closed; beat?.Dispose(); _ = Task.Delay(300).ContinueWith(_ => pipe.Dispose()); Closed?.Invoke(why); }
}

/// <summary>The key agreement both sides use (RFC 7748). Each key is used once and thrown away.</summary>
public static class X25519
{
    static readonly BigInteger P = BigInteger.Pow(2, 255) - 19;
    static BigInteger Mod(BigInteger v) { v %= P; return v.Sign < 0 ? v + P : v; }
    public static byte[] Public(byte[] k) { var b = new byte[32]; b[0] = 9; return Agree(k, b); }
    public static byte[] Agree(byte[] key, byte[] point)
    {
        var k = (byte[])key.Clone(); k[0] &= 248; k[31] &= 127; k[31] |= 64; var u = (byte[])point.Clone(); u[31] &= 127; var x1 = Mod(new BigInteger(u, true));
        BigInteger x2 = 1, z2 = 0, x3 = x1, z3 = 1; var swap = 0;
        for (var t = 254; t >= 0; t--)
        {
            var bit = k[t >> 3] >> (t & 7) & 1; if ((swap ^ bit) == 1) { (x2, x3) = (x3, x2); (z2, z3) = (z3, z2); } swap = bit;
            BigInteger a = Mod(x2 + z2), aa = Mod(a * a), b = Mod(x2 - z2), bb = Mod(b * b), e = Mod(aa - bb), da = Mod(Mod(x3 - z3) * a), cb = Mod(Mod(x3 + z3) * b);
            x3 = Mod((da + cb) * (da + cb)); z3 = Mod(x1 * Mod((da - cb) * (da - cb))); x2 = Mod(aa * bb); z2 = Mod(e * (aa + 121665 * e));
        }
        if (swap == 1) { (x2, x3) = (x3, x2); (z2, z3) = (z3, z2); }
        var r = Mod(x2 * BigInteger.ModPow(z2, P - 2, P)).ToByteArray(true); Array.Resize(ref r, 32); return r;
    }
}

/// <summary>Notes for finding problems on PCs I can't see. No keys, codes or pictures.</summary>
public static class Log
{
    static readonly Lock gate = new(); static readonly List<string> lines = [];
    public static string Folder => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Magic Screen");
    public static bool Echo;
    public static void Note(string s)
    {
        lock (gate) { var l = $"{DateTime.Now:HH:mm:ss.f} {s}"; lines.Add(l); if (lines.Count > 600) lines.RemoveRange(0, 100); if (Echo) Console.WriteLine(l); try { Directory.CreateDirectory(Folder); File.WriteAllLines(Path.Combine(Folder, "report.txt"), lines); } catch { } }
    }
    public static string All { get { lock (gate) return string.Join(Environment.NewLine, lines); } }
}
