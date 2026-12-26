import Foundation
import CoreMedia

/// One picture on its way to the iPad: number, whether it stands alone, the decoder's settings if so, then the compressed picture.
struct Frame {
    var number: UInt32
    var sets: [Data]          // HEVC parameter sets; empty unless this picture stands alone
    var picture: Data
    var isKey: Bool { !sets.isEmpty }

    func packed() -> Data {
        var d = Data(capacity: picture.count + 256)
        Frame.put(number, &d); d.append(UInt8(sets.count))
        for s in sets { Frame.put(UInt32(s.count), &d); d += s }
        d += picture
        return d
    }

    init(number: UInt32, sets: [Data], picture: Data) { self.number = number; self.sets = sets; self.picture = picture }

    init?(_ raw: Data) {
        var at = raw.startIndex
        func take(_ n: Int) -> Data? { guard n >= 0, raw.endIndex - at >= n else { return nil }; defer { at += n }; return raw.subdata(in: at..<at + n) }
        guard let n = take(4), let c = take(1)?.first, c <= 8 else { return nil }
        number = Frame.read(n); sets = []
        for _ in 0..<c { guard let l = take(4), let s = take(Int(Frame.read(l))), !s.isEmpty else { return nil }; sets.append(s) }
        picture = raw.subdata(in: at..<raw.endIndex)
        guard !picture.isEmpty else { return nil }
    }

    static func put(_ n: UInt32, _ d: inout Data) { withUnsafeBytes(of: n.bigEndian) { d.append(contentsOf: $0) } }
    static func read(_ d: Data) -> UInt32 { d.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
}
