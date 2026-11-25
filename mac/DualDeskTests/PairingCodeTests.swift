import XCTest
@testable import DualDesk

final class PairingCodeTests: XCTestCase {
    func testGeneratedCodesAreValidSixDigits() {
        for _ in 0..<2_000 {
            let c = PairingCode.generate()
            XCTAssertEqual(c.count, 6)
            XCTAssertTrue(PairingCode.isValid(c), c)
        }
    }

    func testGeneratedCodesVary() {
        let codes = Set((0..<200).map { _ in PairingCode.generate() })
        XCTAssertGreaterThan(codes.count, 190)
    }

    func testZeroPadding() {
        XCTAssertEqual(PairingCode.generate(randomUInt32: { 0 }), "000000")
        XCTAssertEqual(PairingCode.generate(randomUInt32: { 42 }), "000042")
        XCTAssertEqual(PairingCode.generate(randomUInt32: { 1_000_007 }), "000007")
    }

    func testRejectionSamplingDiscardsBiasedTail() {
        XCTAssertEqual(PairingCode.rejectionLimit, 4_294_000_000)
        // Values at or above the limit must be redrawn, not reduced modulo 10^6.
        var draws: [UInt32] = [UInt32.max, 4_294_000_000, 4_294_000_123, 123_456]
        let c = PairingCode.generate(randomUInt32: { draws.removeFirst() })
        XCTAssertEqual(c, "123456")
        XCTAssertTrue(draws.isEmpty)
        // Just below the limit is accepted.
        XCTAssertEqual(PairingCode.generate(randomUInt32: { 4_293_999_999 }), "999999")
    }

    func testValidation() {
        for good in ["000000", "123456", "999999"] { XCTAssertTrue(PairingCode.isValid(good), good) }
        for bad in ["", "12345", "1234567", "12345a", " 12345", "12 456", "-12345", "١٢٣٤٥٦", "１２３４５６", "123456\n"] {
            XCTAssertFalse(PairingCode.isValid(bad), bad)
        }
    }
}
