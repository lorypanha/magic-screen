import Foundation
import AppKit
import CoreGraphics

/// The extra display the Mac believes is plugged in. It disappears when this object does.
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    private var observer: NSObjectProtocol?
    private(set) var points = CGSize.zero
    var id: CGDirectDisplayID { display.displayID }
    var bounds: CGRect { CGDisplayBounds(id) }

    /// `serial` stays the same for each iPad, so macOS remembers where it was placed.
    init?(name: String, serial: UInt32, points: CGSize) {
        guard NSClassFromString("CGVirtualDisplay") != nil, NSClassFromString("CGVirtualDisplayDescriptor") != nil else { return nil }
        let d = CGVirtualDisplayDescriptor()
        d.queue = DispatchQueue.main
        d.name = name
        d.vendorID = 0x4E48; d.productID = 0x4D53; d.serialNum = serial
        // Room for either way up and for "More space". Past this limit macOS quietly drops to a blurry, non-Retina picture.
        let side = max(UInt32(max(points.width, points.height)) * 3, 4400)
        d.maxPixelsWide = side; d.maxPixelsHigh = side
        d.sizeInMillimeters = CGSize(width: points.width * 25.4 / 132, height: points.height * 25.4 / 132)
        d.redPrimary = CGPoint(x: 0.680, y: 0.320); d.greenPrimary = CGPoint(x: 0.265, y: 0.690)
        d.bluePrimary = CGPoint(x: 0.150, y: 0.060); d.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        guard let v = CGVirtualDisplay(descriptor: d) else { return nil }
        display = v
        guard resize(points) else { return nil }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.keepPhysicalMain()
        }
        keepPhysicalMain()
    }

    deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    /// Never let macOS move the Menu Bar and Dock onto the virtual display when a real display is attached.
    private func keepPhysicalMain() {
        guard CGMainDisplayID() == id else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return }
        guard let real = ids.prefix(Int(count)).first(where: { $0 != id }) else { return }
        let realBounds = CGDisplayBounds(real)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        CGConfigureDisplayOrigin(config, real, 0, 0)
        CGConfigureDisplayOrigin(config, id, Int32(realBounds.width), 0)
        CGCompleteDisplayConfiguration(config, .permanently)
    }

    func resize(_ size: CGSize) -> Bool {
        let s = CGVirtualDisplaySettings()
        s.hiDPI = 1
        s.modes = [CGVirtualDisplayMode(width: UInt32(size.width), height: UInt32(size.height), refreshRate: 60)]
        guard display.apply(s) else { return false }
        points = size
        return true
    }
}
