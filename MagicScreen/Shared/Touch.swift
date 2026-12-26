import Foundation

/// What a finger did, sent to the Mac. Places are 0 to 1 across the picture, so size and rotation don't matter.
struct Touch: Equatable {
    enum Act: UInt8 { case down = 1, drag, up, right, scroll, tap, swipe, move, lift, glide }
    var act: Act, x: Float, y: Float
    var dx: Float = 0, dy: Float = 0          // scrolling, in points on the device

    func packed() -> Data {
        var d = Data([act.rawValue])
        for v in [x, y, dx, dy] { Frame.put(v.bitPattern, &d) }
        return d
    }
    init(_ act: Act, _ x: Float, _ y: Float, dx: Float = 0, dy: Float = 0) { self.act = act; self.x = x; self.y = y; self.dx = dx; self.dy = dy }
    init?(_ raw: Data) {
        guard raw.count == 17, let a = raw.first.flatMap(Act.init) else { return nil }
        let v = (0..<4).map { Float(bitPattern: Frame.read(raw.dropFirst(1 + $0 * 4))) }
        guard v.allSatisfy(\.isFinite) else { return nil }
        self.init(a, min(max(v[0], 0), 1), min(max(v[1], 0), 1), dx: min(max(v[2], -2000), 2000), dy: min(max(v[3], -2000), 2000))
    }
}
