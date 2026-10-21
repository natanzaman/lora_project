import CommonCrypto
import Foundation

/// A decrypted channel plaintext that is a valid `meshtastic.Data` (spec 15.3).
public struct ChannelData: Sendable, Equatable {
    /// `PRIVATE_APP`: its payloads are envelopes (spec 16.4).
    public static let privateAppPortnum: UInt64 = 256

    /// The last `portnum`, as the full 64-bit value; never 0.
    public let portnum: UInt64
    /// The last `payload` (empty when absent).
    public let payload: Data

    public init(portnum: UInt64, payload: Data = Data()) {
        self.portnum = portnum
        self.payload = payload
    }

    /// Compared as the full 64-bit value: 2^32 + 256 is another port (spec 15.3).
    public var isPrivateApp: Bool { portnum == Self.privateAppPortnum }
}

/// The Meshtastic channel layer a Draft 10 phone decrypts itself (spec section 15):
/// the channel hash, AES-256-CTR with the firmware's counter block, and the
/// valid-`Data` check. Pure functions; nothing here touches a node.
public enum ChannelLayer {
    /// `channelPSK` length (spec 15.2: AES-256 only).
    public static let pskByteCount = 32

    public enum CipherError: String, Error, Sendable, Equatable {
        /// The PSK is not 32 bytes; spec 15.2 is AES-256 only.
        case badKeyLength
    }

    // MARK: 15.1 Channel hash

    /// `X(name) xor X(psk)` for any byte strings, empty ones included. Unlike the
    /// firmware it never substitutes a preset name or expands a 1-byte PSK (spec 15.1).
    public static func channelHash(name: Data, psk: Data) -> UInt8 {
        xorAll(name) ^ xorAll(psk)
    }

    /// The key's channel hash: name `fm<keyId>` and its 32-byte `channelPSK` (spec 15.1, 2).
    public static func channelHash(of key: CrewKey) -> UInt8 {
        channelHash(name: Data(key.channelName.utf8), psk: key.channelPSK)
    }

    private static func xorAll(_ d: Data) -> UInt8 { d.reduce(0, ^) }

    // MARK: 15.2 Cipher

    /// AES-256-CTR under `psk`; encryption and decryption are the same call and the
    /// output has the input's length (spec 15.2). There is no integrity: a flipped
    /// ciphertext byte flips only the same plaintext byte.
    public static func crypt(_ input: Data, psk: Data, packetId: UInt32, from: UInt32) throws -> Data {
        guard psk.count == pskByteCount else { throw CipherError.badKeyLength }
        return xorKeystream(input, psk: psk, packetId: packetId, from: from)
    }

    /// The initial counter block: id as u64 LE (bytes 4 to 7 zero, never sign
    /// extended), `from` as u32 LE, then a zero 32-bit block counter (spec 15.2).
    static func counterBlock(packetId: UInt32, from: UInt32) -> [UInt8] {
        var block = [UInt8](repeating: 0, count: 16)
        for i in 0..<4 {
            block[i] = UInt8(truncatingIfNeeded: packetId >> UInt32(8 * i))
            block[8 + i] = UInt8(truncatingIfNeeded: from >> UInt32(8 * i))
        }
        return block
    }

    /// Callers guarantee a 32-byte `psk`. The keystream is AES-ECB over the counter
    /// blocks (a 128-bit big-endian increment), which is standard CTR without
    /// relying on CommonCrypto's CTR mode options.
    static func xorKeystream(_ input: Data, psk: Data, packetId: UInt32, from: UInt32) -> Data {
        guard !input.isEmpty else { return Data() }
        let blockCount = (input.count + 15) / 16
        var counters = [UInt8]()
        counters.reserveCapacity(blockCount * 16)
        var block = counterBlock(packetId: packetId, from: from)
        for _ in 0..<blockCount {
            counters.append(contentsOf: block)
            increment(&block)
        }
        var stream = [UInt8](repeating: 0, count: counters.count)
        var moved = 0
        let status = psk.withUnsafeBytes { keyPtr in
            CCCrypt(
                CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                keyPtr.baseAddress, psk.count, nil,
                counters, counters.count, &stream, stream.count, &moved
            )
        }
        // ECB over whole blocks with a valid AES-256 key cannot fail.
        precondition(status == kCCSuccess && moved == counters.count, "AES-ECB keystream failed")
        let bytes = Array(input)
        return Data((0..<bytes.count).map { bytes[$0] ^ stream[$0] })
    }

    /// Big-endian increment of the whole 16-byte block, wrapping at 2^128.
    private static func increment(_ block: inout [UInt8]) {
        for i in stride(from: 15, through: 0, by: -1) {
            block[i] &+= 1
            if block[i] != 0 { return }
        }
    }

    // MARK: 15.3 Valid plaintext

    /// The `portnum` and last `payload` of a valid `Data`, or nil (spec 15.3).
    /// Reuses the envelope's reader so rules 1 to 4 and 6 of 3.2 hold exactly.
    public static func validData(_ plaintext: Data) -> ChannelData? {
        guard !plaintext.isEmpty else { return nil }
        var reader = WireReader(Array(plaintext))
        var portnum: UInt64 = 0
        var payload: [UInt8] = []
        do {
            while let f = try reader.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): portnum = v
                case (2, .bytes(let b)): payload = b
                case (3, .varint), (9, .varint): break
                case (4, .fixed32), (5, .fixed32), (6, .fixed32), (7, .fixed32), (8, .fixed32): break
                // A known field with another wire type, on any occurrence (a later
                // correct one does not repair it).
                case (1...9, _): return nil
                default: break // unknown fields are skipped uninspected
                }
            }
        } catch {
            return nil
        }
        guard portnum != 0 else { return nil }
        return ChannelData(portnum: portnum, payload: Data(payload))
    }
}
