import CoreGraphics
import XCTest
@testable import DualDesk

/// Pure display-engine logic only: nothing here creates, moves or reads a real display.
final class DisplayLayoutTests: XCTestCase {
    // A 14" MacBook built-in panel (points) and a 1920x1080 virtual display.
    let main = CGRect(x: 0, y: 0, width: 1710, height: 1112)
    let size = CGSize(width: 1920, height: 1080)

    private func origin(_ p: DisplayPlacement, _ a: DisplayAlignment, anchor: CGRect? = nil, size: CGSize? = nil) -> CGPoint {
        DisplayLayout.origin(for: DisplayArrangement(placement: p, alignment: a), anchor: anchor ?? main, size: size ?? self.size)
    }

    func testRight() {
        XCTAssertEqual(origin(.right, .start), CGPoint(x: 1710, y: 0))
        XCTAssertEqual(origin(.right, .center), CGPoint(x: 1710, y: 16))
        XCTAssertEqual(origin(.right, .end), CGPoint(x: 1710, y: 32))
    }

    func testLeft() {
        XCTAssertEqual(origin(.left, .start), CGPoint(x: -1920, y: 0))
        XCTAssertEqual(origin(.left, .center), CGPoint(x: -1920, y: 16))
        XCTAssertEqual(origin(.left, .end), CGPoint(x: -1920, y: 32))
    }

    func testAbove() {
        XCTAssertEqual(origin(.above, .start), CGPoint(x: 0, y: -1080))
        XCTAssertEqual(origin(.above, .center), CGPoint(x: -105, y: -1080))
        XCTAssertEqual(origin(.above, .end), CGPoint(x: -210, y: -1080))
    }

    func testBelow() {
        XCTAssertEqual(origin(.below, .start), CGPoint(x: 0, y: 1112))
        XCTAssertEqual(origin(.below, .center), CGPoint(x: -105, y: 1112))
        XCTAssertEqual(origin(.below, .end), CGPoint(x: -210, y: 1112))
    }

    func testEveryCaseSharesAnEdgeWithoutOverlap() {
        for p in DisplayPlacement.allCases {
            for a in DisplayAlignment.allCases {
                let frame = CGRect(origin: origin(p, a), size: size)
                XCTAssertFalse(frame.intersection(main).width > 0 && frame.intersection(main).height > 0, "\(p)/\(a) overlaps")
                let touches: Bool
                switch p {
                case .right: touches = frame.minX == main.maxX
                case .left: touches = frame.maxX == main.minX
                case .above: touches = frame.maxY == main.minY
                case .below: touches = frame.minY == main.maxY
                }
                XCTAssertTrue(touches, "\(p)/\(a) does not touch the main display")
            }
        }
    }

    func testSmallerDisplayAndOddDifferenceRoundsDown() {
        let small = CGSize(width: 1280, height: 720)
        XCTAssertEqual(origin(.right, .center, size: small), CGPoint(x: 1710, y: 196))
        XCTAssertEqual(origin(.below, .center, size: small), CGPoint(x: 215, y: 1112))
        // (1112 - 1441) / 2 = -164.5 -> -165
        XCTAssertEqual(origin(.left, .center, size: CGSize(width: 1280, height: 1441)), CGPoint(x: -1280, y: -165))
    }

    func testAnchorNotAtOrigin() {
        let anchor = CGRect(x: 100, y: -50, width: 1000, height: 800)
        XCTAssertEqual(origin(.right, .end, anchor: anchor, size: CGSize(width: 1280, height: 720)), CGPoint(x: 1100, y: 30))
        XCTAssertEqual(origin(.above, .end, anchor: anchor, size: CGSize(width: 1280, height: 720)), CGPoint(x: -180, y: -770))
    }

    func testRequestValidation() throws {
        try VirtualDisplayRequest(width: 1280, height: 720, hiDPI: false, refreshRate: 30).validate()
        try VirtualDisplayRequest(width: 2560, height: 1440, hiDPI: true, refreshRate: 60).validate()
        XCTAssertThrowsError(try VirtualDisplayRequest(width: 1024, height: 768, hiDPI: false, refreshRate: 60).validate()) {
            XCTAssertEqual($0 as? DisplayError, .unsupportedSize(width: 1024, height: 768))
        }
        XCTAssertThrowsError(try VirtualDisplayRequest(width: 3840, height: 2160, hiDPI: false, refreshRate: 60).validate())
        XCTAssertThrowsError(try VirtualDisplayRequest(width: 1920, height: 1080, hiDPI: false, refreshRate: 120).validate()) {
            XCTAssertEqual($0 as? DisplayError, .unsupportedRefreshRate(120))
        }
    }

    func testRequestPixelsAndModeMatching() {
        let hi = VirtualDisplayRequest(width: 1920, height: 1080, hiDPI: true, refreshRate: 60)
        XCTAssertEqual(hi.pixelSize, CGSize(width: 3840, height: 2160))
        XCTAssertTrue(hi.matches(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60))
        XCTAssertFalse(hi.matches(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60))
        XCTAssertFalse(hi.matches(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30))
        let lo = VirtualDisplayRequest(width: 1280, height: 720, hiDPI: false, refreshRate: 30)
        XCTAssertEqual(lo.pixelSize, CGSize(width: 1280, height: 720))
        XCTAssertTrue(lo.matches(width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refreshRate: 30.0))
        XCTAssertLessThanOrEqual(hi.pixelWidth, VirtualDisplayRequest.maxPixelWidth)
    }

    func testMirrorSourcePrefersBuiltinAndSkipsVirtual() {
        func snap(_ id: CGDirectDisplayID, main: Bool, builtin: Bool, virtual: Bool) -> DisplaySnapshot {
            DisplaySnapshot(id: id, bounds: .zero, pixelWidth: 0, pixelHeight: 0, refreshRate: 60, isMain: main,
                            isBuiltin: builtin, mirrorsDisplay: kCGNullDirectDisplay,
                            vendorNumber: virtual ? DualDeskDisplayIdentity.vendorID : 0x610,
                            modelNumber: virtual ? DualDeskDisplayIdentity.productID : 0xA062)
        }
        let builtin = snap(1, main: false, builtin: true, virtual: false)
        let external = snap(2, main: true, builtin: false, virtual: false)
        let virtualMain = snap(3, main: true, builtin: false, virtual: true)
        XCTAssertEqual(DisplayList.chooseMirrorSource(from: [external, virtualMain, builtin]), 1)
        XCTAssertEqual(DisplayList.chooseMirrorSource(from: [virtualMain, external]), 2)
        XCTAssertNil(DisplayList.chooseMirrorSource(from: [virtualMain]))
    }
}
