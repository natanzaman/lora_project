import Foundation

/// Any breach of the decoding rules of spec section 3.2. The envelope maps it
/// to `malformed` (after the version rule of 3.3), a body to `malformedBody`.
struct WireViolation: Error, Equatable {
    enum Reason: Equatable {
        case truncated, varintOverflow, badFieldNumber, badWireType, wireTypeMismatch, badUTF8
    }
    let reason: Reason
    init(_ reason: Reason) { self.reason = reason }
}

/// Hand-written reader for the protobuf subset of spec section 3.2. Generic
/// runtimes (SwiftProtobuf included) differ from the spec on varint overflow,
/// field-number range, groups, UTF-8 and wire-type mismatches, so decoding
/// never goes through them.
///
/// Field order is free and non-minimal varints are accepted; last-wins and
/// repetition are left to callers. Unknown fields come back like known ones
/// so callers skip them without looking inside.
struct WireReader {
    enum Value: Equatable {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes([UInt8])
    }

    static let maxFieldNumber: UInt64 = (1 << 29) - 1

    private let data: [UInt8]
    private var pos = 0

    init(_ data: [UInt8]) { self.data = data }

    /// The next field, nil at the end of input, or a violation.
    mutating func nextField() throws -> (number: UInt64, value: Value)? {
        guard pos < data.count else { return nil }
        let tag = try readVarint()
        // A tag of 2^32 or more has a field number above 2^29 - 1 (rule 2).
        let number = tag >> 3
        guard number >= 1, number <= Self.maxFieldNumber else { throw WireViolation(.badFieldNumber) }
        switch tag & 7 {
        case 0:
            return (number, .varint(try readVarint()))
        case 1:
            return (number, .fixed64(try readFixed(8)))
        case 2:
            let len = try readVarint()
            // Full 64-bit compare: never narrow `len` before it is known to fit.
            guard len <= UInt64(data.count - pos) else { throw WireViolation(.truncated) }
            let n = Int(len)
            defer { pos += n }
            return (number, .bytes(Array(data[pos..<(pos + n)])))
        case 5:
            return (number, .fixed32(UInt32(truncatingIfNeeded: try readFixed(4))))
        default:
            // Groups (3, 4) and the unassigned 6 and 7, known or unknown alike.
            throw WireViolation(.badWireType)
        }
    }

    /// 1 to 10 bytes. The 10th byte may only contribute bit 63, so anything above
    /// 0x01 there (including a continuation bit) overflows 2^64 - 1 (rule 1).
    private mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<10 {
            guard pos < data.count else { throw WireViolation(.truncated) }
            let b = data[pos]
            pos += 1
            if i == 9, b > 0x01 { throw WireViolation(.varintOverflow) }
            result |= UInt64(b & 0x7F) << UInt64(7 * i)
            if b & 0x80 == 0 { return result }
        }
        // Unreachable: the 10th byte either ended the varint or threw above.
        throw WireViolation(.varintOverflow)
    }

    /// Little-endian, as protobuf defines fixed32/fixed64.
    private mutating func readFixed(_ n: Int) throws -> UInt64 {
        guard data.count - pos >= n else { throw WireViolation(.truncated) }
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(data[pos + i]) << UInt64(8 * i) }
        pos += n
        return v
    }

    /// Strict UTF-8 string for a known string field (rule 10).
    static func utf8String(_ bytes: [UInt8]) throws -> String {
        guard StrictUTF8.isValid(bytes) else { throw WireViolation(.badUTF8) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// RFC 3629 validation written out, so the rule does not rest on how a
/// platform's string decoder treats overlongs, surrogates or truncation.
enum StrictUTF8 {
    static func isValid(_ b: [UInt8]) -> Bool {
        var i = 0
        while i < b.count {
            let lead = b[i]
            if lead < 0x80 {
                i += 1
                continue
            }
            // Continuation count and the allowed range of the first continuation
            // byte; the narrowed ranges exclude overlongs, surrogates and > U+10FFFF.
            let extra: Int
            var first: ClosedRange<UInt8> = 0x80...0xBF
            switch lead {
            case 0xC2...0xDF: extra = 1
            case 0xE0: extra = 2; first = 0xA0...0xBF
            case 0xE1...0xEC, 0xEE...0xEF: extra = 2
            case 0xED: extra = 2; first = 0x80...0x9F
            case 0xF0: extra = 3; first = 0x90...0xBF
            case 0xF1...0xF3: extra = 3
            case 0xF4: extra = 3; first = 0x80...0x8F
            default: return false // stray continuation, C0/C1 overlong leads, F5..FF
            }
            guard b.count - i > extra, first.contains(b[i + 1]) else { return false }
            for j in stride(from: 2, through: extra, by: 1) where !(0x80...0xBF).contains(b[i + j]) {
                return false
            }
            i += extra + 1
        }
        return true
    }
}
