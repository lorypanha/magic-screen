import AppKit
import SwiftUI
import AVFoundation

/// Shows an incoming extra screen on this Mac using hardware video decode.
final class MacPlayer: NSView {
    private let screen = AVSampleBufferDisplayLayer()
    private let arrow = CALayer()
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var pending: DispatchWorkItem?, told: ScreenSize?
    var onSize: ((ScreenSize) -> Void)?
    var onTouch: ((Touch) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        screen.videoGravity = .resizeAspect
        layer?.addSublayer(screen)
        arrow.zPosition = 1
        arrow.isHidden = true
        layer?.addSublayer(arrow)
    }
    required init?(coder: NSCoder) { fatalError() }

    static func currentSize(_ v: MacPlayer) -> ScreenSize {
        if v.bounds.width >= 200, v.bounds.height >= 200 {
            return ScreenSize(width: v.bounds.width, height: v.bounds.height, scale: Double(v.window?.backingScaleFactor ?? 2))
        }
        let s = NSScreen.main
        let f = s?.frame.size ?? CGSize(width: 1440, height: 900)
        return ScreenSize(width: f.width, height: f.height, scale: Double(s?.backingScaleFactor ?? 2))
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        screen.frame = bounds
        CATransaction.commit()
        placeArrow()
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            let s = MacPlayer.currentSize(self)
            if s.isSane, s != self.told { self.told = s; self.onSize?(s) }
        }
        pending = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    /// False when a whole picture is needed to carry on.
    func show(_ f: Frame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if f.isKey {
            format = MacPlayer.format(f.sets)
            DispatchQueue.main.async { [weak self] in self?.placeArrow() }
        }
        guard let format else { return false }
        if screen.status == .failed || screen.requiresFlushToResumeDecoding { screen.flush(); if !f.isKey { return false } }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        let n = f.picture.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              f.picture.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }) == noErr else { return false }
        var size = n
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return false }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let d = a.first {
            d[kCMSampleAttachmentKey_DisplayImmediately] = true
            if !f.isKey { d[kCMSampleAttachmentKey_NotSync] = true }
        }
        screen.enqueue(sample)
        return screen.status != .failed
    }

    // MARK: Local input forwarding

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func normalized(_ e: NSEvent) -> (Float, Float)? {
        let vr = videoRect
        guard vr.width > 0, vr.height > 0 else { return nil }
        let p = convert(e.locationInWindow, from: nil)
        let x = min(max((p.x - vr.minX) / vr.width, 0), 1)
        let y = min(max(1.0 - (p.y - vr.minY) / vr.height, 0), 1)
        return (Float(x), Float(y))
    }

    override func mouseDown(with e: NSEvent) {
        guard let (x, y) = normalized(e) else { return }
        onTouch?(Touch(.down, x, y))
    }

    override func mouseDragged(with e: NSEvent) {
        guard let (x, y) = normalized(e) else { return }
        onTouch?(Touch(.drag, x, y))
    }

    override func mouseUp(with e: NSEvent) {
        guard let (x, y) = normalized(e) else { return }
        onTouch?(Touch(.up, x, y))
    }

    override func rightMouseDown(with e: NSEvent) {
        guard let (x, y) = normalized(e) else { return }
        onTouch?(Touch(.right, x, y))
    }

    override func scrollWheel(with e: NSEvent) {
        guard let (x, y) = normalized(e) else { return }
        if e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 {
            onTouch?(Touch(.scroll, x, y, dx: Float(e.scrollingDeltaX), dy: Float(e.scrollingDeltaY)))
        }
        if e.phase == .ended || e.phase == .cancelled {
            onTouch?(Touch(.lift, x, y))
        }
    }

    // MARK: The sender's pointer

    private var hot = CGPoint.zero, arrowSize = CGSize.zero, arrowAt: CGPoint?

    private static func floats(_ d: Data, _ n: Int) -> [Double]? {
        guard d.count >= n * 4 else { return nil }
        let v = (0..<n).map { Double(Float(bitPattern: Frame.read(d.dropFirst($0 * 4)))) }
        return v.allSatisfy(\.isFinite) ? v : nil
    }

    func pointer(_ d: Data) { arrowAt = MacPlayer.floats(d, 2).map { CGPoint(x: $0[0], y: $0[1]) }; placeArrow() }

    func cursor(_ d: Data) {
        guard let v = MacPlayer.floats(d, 4),
              let i = NSImage(data: Data(d.dropFirst(16)))?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        hot = CGPoint(x: v[0], y: v[1]); arrowSize = CGSize(width: v[2], height: v[3])
        CATransaction.begin(); CATransaction.setDisableActions(true); arrow.contents = i; CATransaction.commit()
        placeArrow()
    }

    var videoRect: CGRect {
        lock.lock()
        let f = format
        lock.unlock()
        guard let f else { return bounds }
        let d = CMVideoFormatDescriptionGetDimensions(f)
        guard d.width > 0, d.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: CGSize(width: Int(d.width), height: Int(d.height)), insideRect: bounds)
    }

    private func placeArrow() {
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        guard let p = arrowAt else { arrow.isHidden = true; return }
        arrow.isHidden = false
        let r = videoRect
        let w = arrowSize.width * r.width, h = arrowSize.height * r.height
        let x = r.minX + (p.x - hot.x) * r.width
        let y = r.maxY - (p.y - hot.y) * r.height - h
        arrow.frame = CGRect(x: x, y: y, width: w, height: h)
    }

    func clear() {
        arrowAt = nil; placeArrow()
        lock.lock(); defer { lock.unlock() }
        format = nil; told = nil
        screen.flushAndRemoveImage()
    }

    private static func format(_ sets: [Data]) -> CMVideoFormatDescription? {
        guard !sets.isEmpty else { return nil }
        let kept = sets.map { $0 as NSData }
        let p = kept.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }, n = kept.map(\.length)
        var f: CMVideoFormatDescription?
        if sets.count >= 2 && ((sets[0].first ?? 0) & 0x1F) == 7 {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: p, parameterSetSizes: n, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
        } else {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: p, parameterSetSizes: n, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &f)
        }
        return withExtendedLifetime(kept) { f }
    }
}

struct MacPlayerView: NSViewRepresentable {
    let player: MacPlayer
    func makeNSView(context: Context) -> MacPlayer { player }
    func updateNSView(_ v: MacPlayer, context: Context) {}
}
