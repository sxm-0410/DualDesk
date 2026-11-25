import CoreGraphics

// Display enumeration with public CoreGraphics API only (no private API here).

/// How DualDesk's virtual display identifies itself to macOS.
enum DualDeskDisplayIdentity {
    static let name = "DualDesk Display"
    static let vendorID: UInt32 = 0x4444
    static let productID: UInt32 = 0xD0D1
    static let serialNumber: UInt32 = 0x0001
}

struct DisplaySnapshot: Equatable, CustomStringConvertible {
    let id: CGDirectDisplayID
    /// Points, in the global display space (main display at 0,0, y down).
    let bounds: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let isMain: Bool
    let isBuiltin: Bool
    /// The display this one mirrors, or kCGNullDirectDisplay.
    let mirrorsDisplay: CGDirectDisplayID
    let vendorNumber: UInt32
    let modelNumber: UInt32

    var isDualDeskVirtual: Bool {
        vendorNumber == DualDeskDisplayIdentity.vendorID && modelNumber == DualDeskDisplayIdentity.productID
    }

    var description: String {
        let b = bounds
        var tags: [String] = []
        if isMain { tags.append("main") }
        if isBuiltin { tags.append("built-in") }
        if isDualDeskVirtual { tags.append("DualDesk virtual") }
        if mirrorsDisplay != kCGNullDirectDisplay { tags.append("mirrors \(mirrorsDisplay)") }
        return "id=\(id) origin=(\(Int(b.minX)),\(Int(b.minY))) size=\(Int(b.width))x\(Int(b.height))pt "
            + "pixels=\(pixelWidth)x\(pixelHeight) @\(Int(refreshRate.rounded()))Hz "
            + "vendor=0x\(String(vendorNumber, radix: 16)) model=0x\(String(modelNumber, radix: 16)) [\(tags.joined(separator: ", "))]"
    }
}

extension DisplaySnapshot {
    init(id: CGDirectDisplayID) {
        let mode = CGDisplayCopyDisplayMode(id)
        self.init(
            id: id,
            bounds: CGDisplayBounds(id),
            pixelWidth: mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id)),
            pixelHeight: mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id)),
            refreshRate: mode?.refreshRate ?? 0,
            isMain: CGDisplayIsMain(id) != 0,
            isBuiltin: CGDisplayIsBuiltin(id) != 0,
            mirrorsDisplay: CGDisplayMirrorsDisplay(id),
            vendorNumber: CGDisplayVendorNumber(id),
            modelNumber: CGDisplayModelNumber(id)
        )
    }
}

enum DisplayList {
    /// Displays that can be drawn to (CGGetActiveDisplayList).
    static func activeIDs() -> [CGDirectDisplayID] {
        list(CGGetActiveDisplayList)
    }

    /// Displays that are connected, including ones that are asleep or mirrored (CGGetOnlineDisplayList).
    static func onlineIDs() -> [CGDirectDisplayID] {
        list(CGGetOnlineDisplayList)
    }

    static func active() -> [DisplaySnapshot] {
        activeIDs().map(DisplaySnapshot.init(id:))
    }

    /// The display Mirror mode should capture: the built-in panel, else the main display,
    /// never a DualDesk virtual display.
    static func mirrorSourceID() -> CGDirectDisplayID {
        chooseMirrorSource(from: active()) ?? CGMainDisplayID()
    }

    static func chooseMirrorSource(from displays: [DisplaySnapshot]) -> CGDirectDisplayID? {
        let physical = displays.filter { !$0.isDualDeskVirtual }
        return (physical.first(where: \.isBuiltin) ?? physical.first(where: \.isMain) ?? physical.first)?.id
    }

    private static func list(
        _ fetch: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard fetch(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(count))
        guard fetch(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}
