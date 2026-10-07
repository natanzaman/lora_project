import Foundation

/// The Meshtastic BLE API (MeshBluetoothService), checked against
/// https://meshtastic.org/docs/development/device/client-api/ on 2026-10-07.
public enum MeshtasticBLE {
    public static let service = BLEUUID("6ba1b218-15a8-461f-9fa8-5dcae273eafd")
    /// Write one whole `ToRadio` per write.
    public static let toRadio = BLEUUID("f75c76d2-129e-4dad-a1dd-7866124401e7")
    /// Each read returns the next queued `FromRadio`, or an empty value when the queue is empty.
    public static let fromRadio = BLEUUID("2c55e69e-4993-11ed-b878-0242ac120002")
    /// Read/notify: little-endian `uint32` packet counter. A notify means FromRadio
    /// has data; a value lower than the last one means the node rebooted.
    public static let fromNum = BLEUUID("ed9da18c-a800-4f66-a670-aa7547e34453")
    /// Notify: `LogRecord` protobufs (optional; not used by `BLETransport`).
    public static let logRadio = BLEUUID("5a3d6e49-06e6-4423-9944-e9de8cdf9547")

    /// `ToRadio`/`FromRadio` are at most this long (the Client API's packet limit;
    /// the serial framing treats anything longer as corrupt).
    public static let maxMessageLength = 512
}
