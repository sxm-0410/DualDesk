import Foundation
import Security

/// Six-digit one-time pairing codes (docs/protocol.md, "Code rules").
enum PairingCode {
    static let length = 6
    private static let space: UInt64 = 1_000_000
    /// Largest multiple of 10^6 that fits in 2^32. Draws at or above it are rejected so every code is equally likely.
    static let rejectionLimit: UInt64 = (1 << 32) - ((1 << 32) % space)

    /// A uniformly random, zero-padded 6-digit code from the system CSPRNG.
    static func generate() -> String {
        generate(randomUInt32: secureRandomUInt32)
    }

    /// Rejection sampling over a caller-supplied 32-bit source (injectable for tests).
    static func generate(randomUInt32: () -> UInt32) -> String {
        while true {
            let v = UInt64(randomUInt32())
            if v < rejectionLimit {
                return format(v % space)
            }
        }
    }

    /// True for exactly six ASCII digits ("000000"..."999999"). Rejects non-ASCII digits such as Arabic-Indic numerals.
    static func isValid(_ code: String) -> Bool {
        let bytes = Array(code.utf8)
        return bytes.count == length && bytes.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    static func format(_ value: UInt64) -> String {
        let s = String(value)
        return String(repeating: "0", count: max(0, length - s.count)) + s
    }

    private static func secureRandomUInt32() -> UInt32 {
        var v: UInt32 = 0
        let status = withUnsafeMutableBytes(of: &v) { buf in
            SecRandomCopyBytes(kSecRandomDefault, buf.count, buf.baseAddress!)
        }
        if status == errSecSuccess { return v }
        // SecRandomCopyBytes essentially never fails; SystemRandomNumberGenerator is also a CSPRNG on Apple platforms.
        var rng = SystemRandomNumberGenerator()
        return rng.next()
    }
}
