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
}
