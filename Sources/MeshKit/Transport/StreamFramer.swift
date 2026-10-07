import Foundation

/// One item read from the Meshtastic serial ("stream") line.
public enum StreamFrame: Sendable, Equatable {
    /// One whole protobuf payload (1...512 bytes); the framer does not parse protobuf.
    case packet(Data)
    /// One line of node log output, without the trailing `\r\n` or `\n`.
    case debugText(String)
}

public enum StreamFramerError: Error, Sendable, Equatable {
    case payloadTooLarge
}

/// Reassembles Meshtastic serial frames (`0x94 0xC3 <len_hi> <len_lo> <protobuf>`,
/// length big-endian, payload at most 512 bytes) from arbitrarily chunked reads.
///
/// The node also prints plain-text log lines on the same line, between (never
/// inside) frames, so everything that is not a frame is handed through as
/// `.debugText`. A byte stream gives identical output however it is chunked.
///
/// Limitation: the framer cannot validate protobuf, so a corrupt length that is
/// still <= 512 goes undetected. The consumer treats an unparsable payload as
/// dropped, and a bogus length may swallow the bytes of the following frame.
public struct StreamFramer: Sendable {
    public static let startByte1: UInt8 = 0x94
    public static let startByte2: UInt8 = 0xC3
    public static let maxPayloadBytes = 512

    /// Caps a text line so binary junk cannot grow the buffer without bound.
    static let maxTextLineBytes = 1024
    private static let headerBytes = 4

    /// Bytes not yet consumed: a possible frame header or an incomplete frame.
    private var pending: [UInt8] = []
    /// Debug-text line being accumulated (no terminator yet).
    private var line: [UInt8] = []

    /// Diagnostics: lone `0x94` bytes that turned out not to start a frame,
    /// frames rejected for length > 512, zero-length frames dropped, and
    /// incomplete frames discarded by `flush()`. Cumulative; `reset()` keeps it.
    public private(set) var resyncCount: Int = 0

    public init() {}

    /// Feed any chunk of bytes read from the port; returns every frame completed by it, in order.
    public mutating func push(_ bytes: Data) -> [StreamFrame] {
        pending.append(contentsOf: bytes)
        var out: [StreamFrame] = []
        var i = 0
        let n = pending.count

        scan: while i < n {
            let b = pending[i]
            guard b == Self.startByte1 else {
                appendText(b, to: &out)
                i += 1
                continue
            }
            // Hold back a possible header cut off by the end of the chunk.
            guard i + 1 < n else { break scan }
            guard pending[i + 1] == Self.startByte2 else {
                // Junk 0x94: rescan at the next byte, which may itself be 0x94.
                resyncCount += 1
                appendText(b, to: &out)
                i += 1
                continue
            }
            guard i + Self.headerBytes <= n else { break scan }
            let length = Int(pending[i + 2]) << 8 | Int(pending[i + 3])
            guard length <= Self.maxPayloadBytes else {
                // Only the first 0x94 is junk: the real frame start may lie inside this header.
                resyncCount += 1
                appendText(b, to: &out)
                i += 1
                continue
            }
            guard i + Self.headerBytes + length <= n else { break scan }

            // A valid frame start: emit the partial text line first to keep order.
            emitLine(strippingCR: true, to: &out)
            if length == 0 {
                resyncCount += 1
            } else {
                let start = i + Self.headerBytes
                out.append(.packet(Data(pending[start..<(start + length)])))
            }
            i += Self.headerBytes + length
        }

        pending.removeSubrange(0..<i)
        return out
    }

    /// Emits any buffered partial debug-text line (call on idle/close). An
    /// incomplete frame header or body is discarded and counted, not emitted.
    public mutating func flush() -> [StreamFrame] {
        var out: [StreamFrame] = []
        if !pending.isEmpty {
            resyncCount += 1
            pending.removeAll()
        }
        emitLine(strippingCR: true, to: &out)
        return out
    }

    /// Drops all buffered bytes (e.g. on reconnect). Diagnostics counters are kept.
    public mutating func reset() {
        pending.removeAll()
        line.removeAll()
    }

    /// Encode one ToRadio for the wire. Throws `.payloadTooLarge` if > 512 bytes.
    public static func frame(_ payload: Data) throws -> Data {
        guard payload.count <= maxPayloadBytes else { throw StreamFramerError.payloadTooLarge }
        var out = Data(capacity: headerBytes + payload.count)
        out.append(startByte1)
        out.append(startByte2)
        out.append(UInt8(payload.count >> 8))
        out.append(UInt8(payload.count & 0xFF))
        out.append(payload)
        return out
    }

    // MARK: - Debug text

    private mutating func appendText(_ b: UInt8, to out: inout [StreamFrame]) {
        switch b {
        case 0x0A:
            emitLine(strippingCR: true, to: &out)
        case 0x00:
            // NUL is serial noise, never useful as text.
            break
        default:
            line.append(b)
            if line.count >= Self.maxTextLineBytes {
                emitLine(strippingCR: false, to: &out)
            }
        }
    }

    private mutating func emitLine(strippingCR: Bool, to out: inout [StreamFrame]) {
        if strippingCR, line.last == 0x0D { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        guard !line.isEmpty else { return }
        // Lossy on purpose: invalid bytes become U+FFFD, decoding never fails.
        out.append(.debugText(String(decoding: line, as: UTF8.self)))
    }
}
