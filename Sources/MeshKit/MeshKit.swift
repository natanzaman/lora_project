/// Package-level constants shared by the whole library.
public enum MeshKit {
    /// Bumped when the wire format in spec/PROTOCOL.md changes.
    public static let wireVersion: UInt8 = 1

    /// Meshtastic broadcast address (`MeshPacket.to`).
    public static let broadcastNode: UInt32 = 0xFFFF_FFFF
    /// `PortNum.PRIVATE_APP`: where every `FestyEnvelope` travels (spec section 1).
    public static let privateAppPort = 256
    /// Kept at the firmware default: 7 hops floods a crowded festival channel.
    public static let defaultHopLimit: UInt32 = 3

    /// Largest broadcast `Data.payload` the node sends: the firmware adds a 2-byte
    /// bitfield to the 239-byte `Data` budget (spec 6.1, measured on 2.7.26).
    public static let maxBroadcastPayloadBytes = 231
    /// Largest direct-packet payload: PKI encryption costs 12 more bytes (spec 6.1).
    public static let maxDirectPayloadBytes = 219
    /// Above this the node drops the `ToRadio` without any answer (spec 6.1).
    public static let maxToRadioPayloadBytes = 233
}
