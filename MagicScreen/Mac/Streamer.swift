import Foundation
import ScreenCaptureKit
import VideoToolbox
import IOKit.pwr_mgt

/// Reads the extra display and compresses it on the chip's video engine. When nothing on it moves, macOS sends no pictures and this does no work.
final class Streamer: NSObject, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((Frame) -> Void)?       // called on `queue`
    var onStop: ((_ byPerson: Bool) -> Void)?

    let queue: DispatchQueue
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var codec: CMVideoCodecType = kCMVideoCodecType_HEVC
    private var awake: IOPMAssertionID = 0
    private var ended = false

    // Pictures sent and not yet confirmed by the iPad. Past the limit, only the newest waits; the rest are skipped before any work goes into them.
    private var inFlight: [UInt32: UInt64] = [:]
    private let limit = 3
    private var waiting: CVPixelBuffer?
    private var last: CVPixelBuffer?
    private var number: UInt32 = 0
    private var needKey = true
    private var polish: DispatchWorkItem?

    private var rate = 24_000_000.0
    private var slow = 0, seen = 0
    private(set) var encoded = 0, bytes = 0, worstTrip = 0.0, trips = 0.0, confirmed = 0

    init(queue: DispatchQueue) { self.queue = queue }

    func start(display id: CGDirectDisplayID, width: Int, height: Int, codec: CMVideoCodecType = kCMVideoCodecType_HEVC) async throws {
        self.codec = codec
        try makeEncoder(width, height, codec)
        if awake == 0 {
            var a: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Magic Screen is sharing an extra display" as CFString, &a) == kIOReturnSuccess { awake = a }
        }
        #if TESTCOPY
        if CommandLine.arguments.contains("--pattern") { return pattern(width, height) }
        #endif
        // A new display takes a moment to be listed.
        var found: SCDisplay?
        for _ in 0..<25 {
            found = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false).displays.first { $0.displayID == id }
            if found != nil { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        guard let found else { throw NSError(domain: "Magic Screen", code: 1, userInfo: [NSLocalizedDescriptionKey: "The extra display did not appear."]) }
        let c = SCStreamConfiguration()
        c.width = width; c.height = height
        c.minimumFrameInterval = CMTime(value: 1, timescale: 120)   // the display itself runs at 60; asking for exactly 60 here makes pictures wait
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange     // what the video engine reads directly
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.colorSpaceName = CGColorSpace.sRGB
        c.queueDepth = 5
        c.showsCursor = false          // the device draws it, see Arrow
        let s = SCStream(filter: SCContentFilter(display: found, excludingWindows: []), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        queue.async { if self.ended { s.stopCapture { _ in } } else { self.stream = s } }
    }

    func finish() { queue.async { self.stop() } }

    private func stop() {
        ended = true; onFrame = nil; onStop = nil
        polish?.cancel(); waiting = nil; last = nil
        stream?.stopCapture { _ in }; stream = nil
        if let e = encoder {
            VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(e)
        }
        encoder = nil
        if awake != 0 { IOPMAssertionRelease(awake); awake = 0 }
        #if TESTCOPY
        timer?.cancel(); timer = nil
        #endif
    }

    // MARK: Pictures in

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let a = CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = a.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete, let p = b.imageBuffer else { return }
        take(p)
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        let byPerson = (error as? SCStreamError)?.code == .userStopped
        queue.async { self.onStop?(byPerson) }
    }

    private func take(_ p: CVPixelBuffer) {
        guard !ended else { return }
        seen += 1; polish?.cancel(); polish = nil
        if inFlight.count >= limit { waiting = p } else { encode(p) }
    }

    private func encode(_ p: CVPixelBuffer, polishing: Bool = false) {
        guard let e = encoder else { return }
        waiting = nil; last = p
        number &+= 1
        let n = number, key = needKey
        needKey = false
        inFlight[n] = DispatchTime.now().uptimeNanoseconds
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let avc = codec == kCMVideoCodecType_H264
        let s = VTCompressionSessionEncodeFrame(e, imageBuffer: p, presentationTimeStamp: CMTime(value: CMTimeValue(n), timescale: 60), duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, out in
            guard let self else { return }
            let f = status == noErr ? out.flatMap { Streamer.frame($0, n, avc: avc) } : nil
            self.queue.async {
                guard !self.ended else { return }
                guard let f else { self.inFlight[n] = nil; self.needKey = true; return self.next() }
                self.encoded += 1; self.bytes += f.picture.count
                self.onFrame?(f)
            }
        }
        if s != noErr { inFlight[n] = nil; needKey = true }
        // Once the picture rests, send it one more time so small text ends up crisp. Then nothing, until something moves.
        if !polishing {
            let w = DispatchWorkItem { [weak self] in
                guard let self, !self.ended, self.inFlight.isEmpty, let l = self.last else { return }
                self.encode(l, polishing: true)
            }
            polish = w; queue.asyncAfter(deadline: .now() + 0.25, execute: w)
        }
    }

    private func next() { if inFlight.count < limit, let w = waiting { encode(w) } }

    /// The iPad has shown picture `n`.
    func confirm(_ n: UInt32) {
        guard let t = inFlight.removeValue(forKey: n) else { return }
        let trip = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9
        worstTrip = max(worstTrip, trip)
        trips += trip; confirmed += 1
        adapt(trip)
        next()
    }

    func restartPicture() { needKey = true; inFlight.removeAll(); if let p = waiting ?? last { encode(p) } }

    /// Fewer bits when the Wi-Fi is slow, more when it keeps up.
    private func adapt(_ trip: Double) {
        slow += trip > 0.05 ? 1 : 0
        guard seen >= 45 else { return }
        let old = rate
        if slow > 10 { rate = max(rate * 0.7, 4_000_000) } else if slow == 0 { rate = min(rate * 1.15, 40_000_000) }
        seen = 0; slow = 0
        if rate != old, let e = encoder { VTSessionSetProperty(e, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as CFNumber) }
    }

    // MARK: The video engine

    private func makeEncoder(_ w: Int, _ h: Int, _ codec: CMVideoCodecType) throws {
        var e: VTCompressionSession?
        // Never the processor: without the hardware, stop.
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let s = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: codec, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &e)
        guard s == noErr, let e else { throw NSError(domain: "Magic Screen", code: 2, userInfo: [NSLocalizedDescriptionKey: "This Mac's video engine is not available."]) }
        let profile: CFString = codec == kCMVideoCodecType_H264 ? kVTProfileLevel_H264_Main_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
        let p: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,      // measured: 7 ms a picture, 10 to 11 in the other modes
            kVTCompressionPropertyKey_ProfileLevel: profile,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_AverageBitRate: rate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 1_000_000,       // nothing is lost on the way, so whole pictures are only sent when asked for
            kVTCompressionPropertyKey_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCMFormatDescriptionTransferFunction_sRGB,
            kVTCompressionPropertyKey_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        for (k, v) in p { let r = VTSessionSetProperty(e, key: k, value: v as CFTypeRef); if r != noErr { NSLog("Magic Screen: encoder setting \(k) refused (\(r))") } }
        VTCompressionSessionPrepareToEncodeFrames(e)
        encoder = e
    }

    private static func frame(_ b: CMSampleBuffer, _ n: UInt32, avc: Bool) -> Frame? {
        guard let block = b.dataBuffer, let f = b.formatDescription else { return nil }
        var picture = Data(count: block.dataLength)
        let r = picture.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        guard r == noErr, !picture.isEmpty else { return nil }
        let a = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[CFString: Any]])?.first
        var sets: [Data] = []
        if a?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
            var count = 0
            if avc {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var p: UnsafePointer<UInt8>?, size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p { sets.append(Data(bytes: p, count: size)) }
                }
            } else {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var p: UnsafePointer<UInt8>?, size = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p { sets.append(Data(bytes: p, count: size)) }
                }
            }
        }
        return Frame(number: n, sets: sets, picture: picture)
    }

    #if TESTCOPY
    // A moving picture made here, so the whole route can be tried without the Screen Recording permission.
    private var timer: DispatchSourceTimer?
    private func pattern(_ w: Int, _ h: Int) {
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h, kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)
        let t = DispatchSource.makeTimerSource(queue: queue); var i = 0
        let still = CommandLine.arguments.contains("--still")
        t.schedule(deadline: .now(), repeating: 1.0 / 60)
        t.setEventHandler { [weak self] in
            i += 1
            if still && i > 30 { return }
            var b: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &b); guard let b else { return }
            CVPixelBufferLockBaseAddress(b, [])
            let g = CGContext(data: CVPixelBufferGetBaseAddress(b), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            g.setFillColor(CGColor(srgbRed: 0.1, green: 0.12, blue: 0.16, alpha: 1)); g.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for (k, c) in [(1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0), (1.0, 1.0, 1.0)].enumerated() {
                g.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)); g.fill(CGRect(x: 40 + k * 220, y: 40, width: 200, height: 200))
            }
            g.setFillColor(CGColor(srgbRed: 0.16, green: 0.36, blue: 0.95, alpha: 1)); g.fill(CGRect(x: (i * 12) % w, y: h / 2, width: 160, height: 160))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Extra screen \(w) x \(h)  picture \(i)", attributes: [.init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 56, nil), .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)]))
            g.textPosition = CGPoint(x: 40, y: h - 100); CTLineDraw(line, g)
            CVPixelBufferUnlockBaseAddress(b, [])
            self?.take(b)
        }
        t.resume(); timer = t
    }
    #endif
}
