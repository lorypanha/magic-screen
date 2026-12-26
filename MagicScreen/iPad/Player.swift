import UIKit
import AVFoundation

/// Shows the pictures. The iPad's video chip decodes them straight to the screen; nothing is redrawn by the app.
final class Player: UIView {
    /// The pictures get a view of their own: nothing drawn on top of a video layer itself would show.
    private final class Pictures: UIView { override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self } }
    private let pictures = Pictures()
    private var screen: AVSampleBufferDisplayLayer!      // kept, because pictures arrive off the main thread
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    var onSize: ((ScreenSize) -> Void)?
    private var pending: DispatchWorkItem?, told: ScreenSize?

    private(set) lazy var fingers = Fingers(self)
    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { fingers.began(e) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { fingers.moved(e) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { fingers.ended(e, t) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { fingers.cancel() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        screen = (pictures.layer as! AVSampleBufferDisplayLayer)
        pictures.isUserInteractionEnabled = false; pictures.frame = bounds; addSubview(pictures)
        backgroundColor = .black; isOpaque = true
        isMultipleTouchEnabled = true; isUserInteractionEnabled = false
        screen.videoGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError() }

    static func currentSize(_ v: UIView) -> ScreenSize { ScreenSize(width: v.bounds.width, height: v.bounds.height, scale: Double(v.window?.screen.nativeScale ?? 2)) }

    override func layoutSubviews() {
        super.layoutSubviews()
        pictures.frame = bounds; placeArrow()
        // Turning the iPad or changing the window: tell the Mac once it settles.
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            let s = Player.currentSize(self)
            if s.isSane, s != self.told { self.told = s; self.onSize?(s) }
        }
        pending = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    /// False when a whole picture is needed to carry on.
    func show(_ f: Frame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if f.isKey {
            format = Player.format(f.sets)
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

    // MARK: The Mac's pointer

    private let arrow = CALayer()
    private var hot = CGPoint.zero, arrowSize = CGSize.zero, arrowAt: CGPoint?
    private static func floats(_ d: Data, _ n: Int) -> [Double]? {
        guard d.count >= n * 4 else { return nil }
        let v = (0..<n).map { Double(Float(bitPattern: Frame.read(d.dropFirst($0 * 4)))) }
        return v.allSatisfy(\.isFinite) ? v : nil
    }
    /// Where it is, from 0 to 1, or nothing when it is elsewhere.
    func pointer(_ d: Data) { arrowAt = Player.floats(d, 2).map { CGPoint(x: $0[0], y: $0[1]) }; placeArrow() }
    func cursor(_ d: Data) {
        guard let v = Player.floats(d, 4), let i = UIImage(data: Data(d.dropFirst(16)))?.cgImage else { return }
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
        if arrow.superlayer == nil { arrow.zPosition = 1; layer.addSublayer(arrow) }
        guard let p = arrowAt else { arrow.isHidden = true; return }
        arrow.isHidden = false
        let r = videoRect
        arrow.frame = CGRect(x: r.minX + (p.x - hot.x) * r.width, y: r.minY + (p.y - hot.y) * r.height, width: arrowSize.width * r.width, height: arrowSize.height * r.height)
    }

    func clear() { arrowAt = nil; placeArrow(); lock.lock(); defer { lock.unlock() }; format = nil; told = nil; screen.flushAndRemoveImage() }

    private static func format(_ sets: [Data]) -> CMVideoFormatDescription? {
        guard !sets.isEmpty else { return nil }
        let kept = sets.map { $0 as NSData }          // keeps the bytes in place while they are read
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
