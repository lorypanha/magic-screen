using System.Buffers.Binary;

namespace MagicScreen;

public enum Act : byte { Down = 1, Drag, Up, Right, Scroll, Tap, Swipe, Move, Lift, Glide }
public record struct Touch(Act Act, float X, float Y, float Dx = 0, float Dy = 0)
{
    public static Touch? Read(ReadOnlySpan<byte> d)
    {
        if (d.Length != 17 || d[0] is < 1 or > 10) return null;
        var v = new float[4]; for (var i = 0; i < 4; i++) { v[i] = BinaryPrimitives.ReadSingleBigEndian(d[(1 + i * 4)..]); if (!float.IsFinite(v[i])) return null; }
        return new((Act)d[0], Math.Clamp(v[0], 0, 1), Math.Clamp(v[1], 0, 1), Math.Clamp(v[2], -2000, 2000), Math.Clamp(v[3], -2000, 2000));
    }
}
public record struct Box(int X, int Y, int W, int H) { public readonly bool Has(int x, int y) => x >= X && y >= Y && x < X + W && y < Y + H; }
public interface IMouse
{
    void To(int x, int y); void Button(bool right, bool down); void Wheel(int across, int up);
    /// <summary>True on title bars, window edges and scroll bars, where a swipe should drag.</summary>
    bool Drags(int x, int y);
}

/// <summary>Turns touches into mouse actions on the extra screen. Same rules as the Mac's Pointer.swift.</summary>
public sealed class Hand(IMouse mouse, Func<Box> where)
{
    enum Swipe { None, Drag, Scroll }
    Swipe swipe; bool held; (double time, int fx, int fy, int x, int y) last; double restX, restY;
    /// <summary>Windows counts 120 for one wheel click, which moves a page about 100 points.</summary>
    const double Notch = 1.2;

    public void Do(Touch t, double now)
    {
        var b = where(); if (b.W < 2 || b.H < 2) return;
        int x = b.X + (int)Math.Round(t.X * (b.W - 1)), y = b.Y + (int)Math.Round(t.Y * (b.H - 1));
        switch (t.Act)
        {
            case Act.Tap:
                Release(); var again = now - last.time < .45 && double.Hypot(x - last.fx, y - last.fy) < 26 * Math.Max(1, b.W / 1400.0);
                // A second tap goes exactly where the first one did, so double-taps are easy.
                last = again ? (now, x, y, last.x, last.y) : (now, x, y, x, y);
                mouse.To(last.x, last.y); mouse.Button(false, true); mouse.Button(false, false); break;
            case Act.Down: Release(); Press(x, y); break;
            case Act.Drag: if (held) mouse.To(x, y); break;
            case Act.Up: if (held) { mouse.To(x, y); Release(); } break;
            case Act.Right: Release(); mouse.To(x, y); mouse.Button(true, true); mouse.Button(true, false); break;
            case Act.Swipe: Release(); restX = restY = 0; if (mouse.Drags(x, y)) { swipe = Swipe.Drag; Press(x, y); } else { swipe = Swipe.Scroll; mouse.To(x, y); } break;
            case Act.Scroll: if (swipe != Swipe.Scroll) { Release(); swipe = Swipe.Scroll; restX = restY = 0; mouse.To(x, y); } Wheel(t); break;
            case Act.Move: if (swipe == Swipe.Drag) { if (held) mouse.To(x, y); } else if (swipe == Swipe.Scroll) Wheel(t); break;
            case Act.Lift: if (swipe == Swipe.Drag) Release(); else if (t.Dx == 0) swipe = Swipe.None; break;          // Dx is 1 when the page will go on gliding
            case Act.Glide: if (swipe != Swipe.Scroll) break; if (t.Dx == 0 && t.Dy == 0) swipe = Swipe.None; else Wheel(t); break;
        }
    }
    void Press(int x, int y) { mouse.To(x, y); mouse.Button(false, true); held = true; }
    /// <summary>Never leaves the button held down, whatever happens to the link.</summary>
    public void Release() { if (held) { held = false; mouse.Button(false, false); } swipe = Swipe.None; }
    void Wheel(Touch t) { restX -= t.Dx * Notch; restY += t.Dy * Notch; int x = (int)restX, y = (int)restY; restX -= x; restY -= y; if (x != 0 || y != 0) mouse.Wheel(x, y); }
}
