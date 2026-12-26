import Foundation

/// Minimal zero-dependency fragmented MP4 (ISO BMFF) muxer for H.264 (avc1) streams.
/// Produces an initialization segment (`ftyp` + `moov`) and per-frame media segments (`moof` + `mdat`)
/// for ultra-low-latency MSE / ManagedMediaSource playback in browsers.
enum FMP4Muxer {
    static let timescale: UInt32 = 90_000
    static let defaultFrameDuration: UInt32 = 1_500   // 60 fps @ 90 kHz

    /// Extracts the RFC 6381 codec string (e.g. `avc1.4D4028`) from an H.264 SPS NAL unit.
    static func codecString(sps: Data) -> String {
        guard sps.count >= 4 else { return "avc1.4D4028" }
        let p = sps[sps.startIndex + 1]
        let c = sps[sps.startIndex + 2]
        let l = sps[sps.startIndex + 3]
        return String(format: "avc1.%02X%02X%02X", p, c, l)
    }

    /// Emits `ftyp` + `moov` initialization segment for the given H.264 SPS/PPS and dimensions.
    static func initSegment(sps: Data, pps: Data, width: Int, height: Int) -> Data {
        var out = Data(capacity: 768)
        out.append(ftypBox())
        out.append(moovBox(sps: sps, pps: pps, width: width, height: height))
        return out
    }

    /// Emits a 1-frame `moof` + `mdat` media segment from AVCC (4-byte length-prefixed) NAL data.
    static func mediaSegment(
        avcc: Data,
        isKey: Bool,
        seq: UInt32,
        decodeTime: UInt64,
        duration: UInt32 = defaultFrameDuration
    ) -> Data {
        let mfhd = fullBox("mfhd", version: 0, flags: 0) { d in
            putU32(seq, &d)
        }
        let tfhd = fullBox("tfhd", version: 0, flags: 0x020000) { d in   // default-base-is-moof
            putU32(1, &d)                                                 // track_ID = 1
        }
        let tfdt = fullBox("tfdt", version: 1, flags: 0) { d in
            putU64(decodeTime, &d)
        }

        // trun: data_offset(0x001) | duration(0x100) | size(0x200) | sample_flags(0x400) = 0x000701
        // moof(8) + mfhd(16) + traf(8) + tfhd(16) + tfdt(20) + trun(32) = 100 bytes; mdat header = 8 bytes.
        let trunSize = 32
        let moofSize = 8 + mfhd.count + 8 + tfhd.count + tfdt.count + trunSize
        let dataOffset = UInt32(moofSize + 8)
        let sampleFlags: UInt32 = isKey ? 0x0200_0000 : 0x0101_0000

        let trun = fullBox("trun", version: 0, flags: 0x000701) { d in
            putU32(1, &d)                         // sample_count
            putU32(dataOffset, &d)                // data_offset from start of moof
            putU32(duration, &d)                  // sample_duration
            putU32(UInt32(avcc.count), &d)        // sample_size
            putU32(sampleFlags, &d)               // sample_flags
        }

        let traf = box("traf") { d in
            d.append(tfhd)
            d.append(tfdt)
            d.append(trun)
        }
        let moof = box("moof") { d in
            d.append(mfhd)
            d.append(traf)
        }

        var out = Data(capacity: moof.count + 8 + avcc.count)
        out.append(moof)
        putU32(UInt32(8 + avcc.count), &out)
        putFourCC("mdat", &out)
        out.append(avcc)
        return out
    }

    // MARK: - Init Segment Boxes

    private static func ftypBox() -> Data {
        box("ftyp") { d in
            putFourCC("isom", &d)
            putU32(0x0000_0200, &d)
            putFourCC("isom", &d)
            putFourCC("iso5", &d)
            putFourCC("iso6", &d)
            putFourCC("avc1", &d)
            putFourCC("mp41", &d)
        }
    }

    private static func moovBox(sps: Data, pps: Data, width: Int, height: Int) -> Data {
        let mvhd = fullBox("mvhd", version: 0, flags: 0) { d in
            putU32(0, &d); putU32(0, &d)          // creation, modification
            putU32(timescale, &d)
            putU32(0, &d)                         // duration (unknown / live)
            putU32(0x0001_0000, &d)               // rate 1.0
            putU16(0x0100, &d)                    // volume 1.0
            putZeros(10, &d)
            putIdentityMatrix(&d)
            putZeros(24, &d)
            putU32(2, &d)                         // next_track_ID
        }

        let tkhd = fullBox("tkhd", version: 0, flags: 0x000003) { d in
            putU32(0, &d); putU32(0, &d)          // creation, modification
            putU32(1, &d)                         // track_ID
            putU32(0, &d)                         // reserved
            putU32(0, &d)                         // duration
            putZeros(8, &d)
            putU16(0, &d); putU16(0, &d)          // layer, alternate_group
            putU16(0, &d); putU16(0, &d)          // volume, reserved
            putIdentityMatrix(&d)
            putU32(UInt32(max(0, width)) << 16, &d)
            putU32(UInt32(max(0, height)) << 16, &d)
        }

        let mdhd = fullBox("mdhd", version: 0, flags: 0) { d in
            putU32(0, &d); putU32(0, &d)
            putU32(timescale, &d)
            putU32(0, &d)
            putU16(0x55C4, &d)                    // language "und"
            putU16(0, &d)
        }

        let hdlr = fullBox("hdlr", version: 0, flags: 0) { d in
            putU32(0, &d)
            putFourCC("vide", &d)
            putZeros(12, &d)
            d.append(contentsOf: "VideoHandler\0".utf8)
        }

        let vmhd = fullBox("vmhd", version: 0, flags: 1) { d in
            putZeros(8, &d)
        }

        let urlBox = fullBox("url ", version: 0, flags: 1) { _ in }
        let dref = fullBox("dref", version: 0, flags: 0) { d in
            putU32(1, &d)
            d.append(urlBox)
        }
        let dinf = box("dinf") { $0.append(dref) }

        let avcC = box("avcC") { d in
            let profile: UInt8 = sps.count > 1 ? sps[sps.startIndex + 1] : 0x4D
            let compat: UInt8 = sps.count > 2 ? sps[sps.startIndex + 2] : 0x40
            let level: UInt8 = sps.count > 3 ? sps[sps.startIndex + 3] : 0x28
            d.append(1)                           // configurationVersion
            d.append(profile)
            d.append(compat)
            d.append(level)
            d.append(0xFF)                        // lengthSizeMinusOne = 3 (4-byte NAL lengths)
            d.append(0xE1)                        // numOfSPS = 1
            putU16(UInt16(sps.count), &d)
            d.append(sps)
            d.append(1)                           // numOfPPS = 1
            putU16(UInt16(pps.count), &d)
            d.append(pps)
            if profile == 100 || profile == 110 || profile == 122 || profile == 244 {
                d.append(contentsOf: [0xFD, 0xF8, 0xF8, 0x00])
            }
        }

        let avc1 = box("avc1") { d in
            putZeros(6, &d)
            putU16(1, &d)                         // data_reference_index
            putZeros(16, &d)
            putU16(UInt16(clamping: width), &d)
            putU16(UInt16(clamping: height), &d)
            putU32(0x0048_0000, &d)               // horizresolution 72 dpi
            putU32(0x0048_0000, &d)               // vertresolution 72 dpi
            putU32(0, &d)
            putU16(1, &d)                         // frame_count
            putZeros(32, &d)                      // compressorname
            putU16(0x0018, &d)                    // depth 24
            putU16(0xFFFF, &d)                    // pre_defined = -1
            d.append(avcC)
        }

        let stsd = fullBox("stsd", version: 0, flags: 0) { d in
            putU32(1, &d)
            d.append(avc1)
        }
        let stts = fullBox("stts", version: 0, flags: 0) { putU32(0, &$0) }
        let stsc = fullBox("stsc", version: 0, flags: 0) { putU32(0, &$0) }
        let stsz = fullBox("stsz", version: 0, flags: 0) { d in putU32(0, &d); putU32(0, &d) }
        let stco = fullBox("stco", version: 0, flags: 0) { putU32(0, &$0) }

        let stbl = box("stbl") { d in
            d.append(stsd); d.append(stts); d.append(stsc); d.append(stsz); d.append(stco)
        }
        let minf = box("minf") { d in
            d.append(vmhd); d.append(dinf); d.append(stbl)
        }
        let mdia = box("mdia") { d in
            d.append(mdhd); d.append(hdlr); d.append(minf)
        }
        let trak = box("trak") { d in
            d.append(tkhd); d.append(mdia)
        }

        let trex = fullBox("trex", version: 0, flags: 0) { d in
            putU32(1, &d)                         // track_ID
            putU32(1, &d)                         // default_sample_description_index
            putU32(defaultFrameDuration, &d)
            putU32(0, &d)                         // default_sample_size
            putU32(0x0101_0000, &d)               // default_sample_flags
        }
        let mvex = box("mvex") { $0.append(trex) }

        return box("moov") { d in
            d.append(mvhd)
            d.append(trak)
            d.append(mvex)
        }
    }

    // MARK: - Big-Endian & Box Helpers

    private static func box(_ type: String, _ body: (inout Data) -> Void) -> Data {
        var payload = Data()
        body(&payload)
        var d = Data(capacity: 8 + payload.count)
        putU32(UInt32(8 + payload.count), &d)
        putFourCC(type, &d)
        d.append(payload)
        return d
    }

    private static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ body: (inout Data) -> Void) -> Data {
        box(type) { d in
            putU32((UInt32(version) << 24) | (flags & 0x00FF_FFFF), &d)
            body(&d)
        }
    }

    private static func putFourCC(_ s: String, _ d: inout Data) {
        d.append(contentsOf: s.utf8.prefix(4))
    }

    private static func putU16(_ v: UInt16, _ d: inout Data) {
        withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
    }

    private static func putU32(_ v: UInt32, _ d: inout Data) {
        withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
    }

    private static func putU64(_ v: UInt64, _ d: inout Data) {
        withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
    }

    private static func putZeros(_ count: Int, _ d: inout Data) {
        d.append(contentsOf: repeatElement(UInt8(0), count: count))
    }

    private static func putIdentityMatrix(_ d: inout Data) {
        for v: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] {
            putU32(v, &d)
        }
    }
}
