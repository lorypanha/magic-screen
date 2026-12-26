using System.Buffers.Binary;
using System.Text;

namespace MagicScreen;

/// <summary>Minimal zero-dependency fragmented MP4 (ISO BMFF) muxer for H.264 (avc1) streams, matching Mac/FMP4Muxer.swift.</summary>
public static class FMP4Muxer
{
    public const uint Timescale = 90_000;
    public const uint DefaultFrameDuration = 1_500;          // 60 fps @ 90 kHz

    /// <summary>Extracts the RFC 6381 codec string (e.g. avc1.4D4028) from an H.264 SPS NAL unit.</summary>
    public static string CodecString(ReadOnlySpan<byte> sps) =>
        sps.Length >= 4 ? $"avc1.{sps[1]:X2}{sps[2]:X2}{sps[3]:X2}" : "avc1.4D4028";

    /// <summary>Emits an ftyp + moov initialization segment for the given H.264 SPS/PPS and dimensions.</summary>
    public static byte[] InitSegment(byte[] sps, byte[] pps, int w, int h)
    {
        using var o = new MemoryStream(768);
        o.Write(FtypBox());
        o.Write(MoovBox(sps, pps, w, h));
        return o.ToArray();
    }

    /// <summary>Emits a 1-frame moof + mdat media segment from AVCC (4-byte length-prefixed) NAL data.</summary>
    public static byte[] MediaSegment(byte[] avcc, bool isKey, uint seq, ulong decodeTime, uint duration = DefaultFrameDuration)
    {
        var mfhd = FullBox("mfhd", 0, 0, d => PutU32(d, seq));
        var tfhd = FullBox("tfhd", 0, 0x020000, d => PutU32(d, 1));          // default-base-is-moof, track_ID = 1
        var tfdt = FullBox("tfdt", 1, 0, d => PutU64(d, decodeTime));

        // trun: data_offset(0x001) | duration(0x100) | size(0x200) | sample_flags(0x400) = 0x000701
        // moof(8) + mfhd(16) + traf(8) + tfhd(16) + tfdt(20) + trun(32) = 100 bytes; mdat header = 8 bytes.
        const int trunSize = 32;
        var moofSize = 8 + mfhd.Length + 8 + tfhd.Length + tfdt.Length + trunSize;
        var dataOffset = (uint)(moofSize + 8);
        var sampleFlags = isKey ? 0x0200_0000u : 0x0101_0000u;

        var trun = FullBox("trun", 0, 0x000701, d =>
        {
            PutU32(d, 1);                          // sample_count
            PutU32(d, dataOffset);                 // data_offset from start of moof
            PutU32(d, duration);                   // sample_duration
            PutU32(d, (uint)avcc.Length);          // sample_size
            PutU32(d, sampleFlags);                // sample_flags
        });

        var traf = Box("traf", d => { d.Write(tfhd); d.Write(tfdt); d.Write(trun); });
        var moof = Box("moof", d => { d.Write(mfhd); d.Write(traf); });

        using var o = new MemoryStream(moof.Length + 8 + avcc.Length);
        o.Write(moof);
        PutU32(o, (uint)(8 + avcc.Length));
        PutFourCC(o, "mdat");
        o.Write(avcc);
        return o.ToArray();
    }

    static byte[] FtypBox() => Box("ftyp", d =>
    {
        PutFourCC(d, "isom");
        PutU32(d, 0x0000_0200);
        PutFourCC(d, "isom");
        PutFourCC(d, "iso5");
        PutFourCC(d, "iso6");
        PutFourCC(d, "avc1");
        PutFourCC(d, "mp41");
    });

    static byte[] MoovBox(byte[] sps, byte[] pps, int w, int h)
    {
        var mvhd = FullBox("mvhd", 0, 0, d =>
        {
            PutU32(d, 0); PutU32(d, 0);
            PutU32(d, Timescale);
            PutU32(d, 0);
            PutU32(d, 0x0001_0000);
            PutU16(d, 0x0100);
            PutZeros(d, 10);
            PutIdentityMatrix(d);
            PutZeros(d, 24);
            PutU32(d, 2);
        });

        var tkhd = FullBox("tkhd", 0, 0x000003, d =>
        {
            PutU32(d, 0); PutU32(d, 0);
            PutU32(d, 1);
            PutU32(d, 0);
            PutU32(d, 0);
            PutZeros(d, 8);
            PutU16(d, 0); PutU16(d, 0);
            PutU16(d, 0); PutU16(d, 0);
            PutIdentityMatrix(d);
            PutU32(d, (uint)Math.Max(0, w) << 16);
            PutU32(d, (uint)Math.Max(0, h) << 16);
        });

        var mdhd = FullBox("mdhd", 0, 0, d =>
        {
            PutU32(d, 0); PutU32(d, 0);
            PutU32(d, Timescale);
            PutU32(d, 0);
            PutU16(d, 0x55C4);          // "und"
            PutU16(d, 0);
        });

        var hdlr = FullBox("hdlr", 0, 0, d =>
        {
            PutU32(d, 0);
            PutFourCC(d, "vide");
            PutZeros(d, 12);
            d.Write("VideoHandler\0"u8);
        });

        var vmhd = FullBox("vmhd", 0, 1, d => PutZeros(d, 8));
        var url = FullBox("url ", 0, 1, _ => { });
        var dref = FullBox("dref", 0, 0, d => { PutU32(d, 1); d.Write(url); });
        var dinf = Box("dinf", d => d.Write(dref));

        var avcC = Box("avcC", d =>
        {
            var profile = sps.Length > 1 ? sps[1] : (byte)0x4D;
            var compat = sps.Length > 2 ? sps[2] : (byte)0x40;
            var level = sps.Length > 3 ? sps[3] : (byte)0x28;
            d.WriteByte(1);                               // configurationVersion
            d.WriteByte(profile);
            d.WriteByte(compat);
            d.WriteByte(level);
            d.WriteByte(0xFF);                            // lengthSizeMinusOne = 3
            d.WriteByte(0xE1);                            // numOfSPS = 1
            PutU16(d, (ushort)sps.Length);
            d.Write(sps);
            d.WriteByte(1);                               // numOfPPS = 1
            PutU16(d, (ushort)pps.Length);
            d.Write(pps);
            if (profile is 100 or 110 or 122 or 244)
                d.Write([0xFD, 0xF8, 0xF8, 0x00]);
        });

        var avc1 = Box("avc1", d =>
        {
            PutZeros(d, 6);
            PutU16(d, 1);
            PutZeros(d, 16);
            PutU16(d, (ushort)Math.Clamp(w, 0, ushort.MaxValue));
            PutU16(d, (ushort)Math.Clamp(h, 0, ushort.MaxValue));
            PutU32(d, 0x0048_0000);
            PutU32(d, 0x0048_0000);
            PutU32(d, 0);
            PutU16(d, 1);
            PutZeros(d, 32);
            PutU16(d, 0x0018);
            PutU16(d, 0xFFFF);
            d.Write(avcC);
        });

        var stsd = FullBox("stsd", 0, 0, d => { PutU32(d, 1); d.Write(avc1); });
        var stts = FullBox("stts", 0, 0, d => PutU32(d, 0));
        var stsc = FullBox("stsc", 0, 0, d => PutU32(d, 0));
        var stsz = FullBox("stsz", 0, 0, d => { PutU32(d, 0); PutU32(d, 0); });
        var stco = FullBox("stco", 0, 0, d => PutU32(d, 0));

        var stbl = Box("stbl", d => { d.Write(stsd); d.Write(stts); d.Write(stsc); d.Write(stsz); d.Write(stco); });
        var minf = Box("minf", d => { d.Write(vmhd); d.Write(dinf); d.Write(stbl); });
        var mdia = Box("mdia", d => { d.Write(mdhd); d.Write(hdlr); d.Write(minf); });
        var trak = Box("trak", d => { d.Write(tkhd); d.Write(mdia); });

        var trex = FullBox("trex", 0, 0, d =>
        {
            PutU32(d, 1);
            PutU32(d, 1);
            PutU32(d, DefaultFrameDuration);
            PutU32(d, 0);
            PutU32(d, 0x0101_0000);
        });
        var mvex = Box("mvex", d => d.Write(trex));

        return Box("moov", d => { d.Write(mvhd); d.Write(trak); d.Write(mvex); });
    }

    static byte[] Box(string type, Action<MemoryStream> body)
    {
        using var payload = new MemoryStream();
        body(payload);
        var bytes = payload.ToArray();
        using var o = new MemoryStream(8 + bytes.Length);
        PutU32(o, (uint)(8 + bytes.Length));
        PutFourCC(o, type);
        o.Write(bytes);
        return o.ToArray();
    }

    static byte[] FullBox(string type, byte version, uint flags, Action<MemoryStream> body) =>
        Box(type, d => { PutU32(d, ((uint)version << 24) | (flags & 0x00FF_FFFF)); body(d); });

    static void PutFourCC(Stream s, string fcc) => s.Write(Encoding.ASCII.GetBytes(fcc), 0, 4);
    static void PutU16(Stream s, ushort v) { Span<byte> b = stackalloc byte[2]; BinaryPrimitives.WriteUInt16BigEndian(b, v); s.Write(b); }
    static void PutU32(Stream s, uint v) { Span<byte> b = stackalloc byte[4]; BinaryPrimitives.WriteUInt32BigEndian(b, v); s.Write(b); }
    static void PutU64(Stream s, ulong v) { Span<byte> b = stackalloc byte[8]; BinaryPrimitives.WriteUInt64BigEndian(b, v); s.Write(b); }
    static void PutZeros(Stream s, int count) { Span<byte> b = stackalloc byte[count]; b.Clear(); s.Write(b); }
    static void PutIdentityMatrix(Stream s) { foreach (var v in new uint[] { 0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000 }) PutU32(s, v); }
}
