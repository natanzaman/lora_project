import Foundation

/// Timeouts for `BLETransport`. Every one runs on the transport's `MeshClock`.
public struct BLETransportConfig: Sendable, Equatable {
    public static let defaultBluetoothReadyTimeoutMs: Int64 = 5_000
    public static let defaultConnectTimeoutMs: Int64 = 20_000
    public static let defaultSetupTimeoutMs: Int64 = 60_000
    public static let defaultOperationTimeoutMs: Int64 = 10_000

    /// How long connect() waits for the radio to report poweredOn. Not applied while it reports
    /// poweredOff: the wait then lasts until the user switches Bluetooth on or the caller cancels.
    public var bluetoothReadyTimeoutMs: Int64
    /// Bounds only connects made before this transport's first link came up (F40-FR-1); every reconnect after
    /// that waits for the node. nil = wait indefinitely from the start (iOS background reconnect: a CoreBluetooth
    /// connect request never expires).
    public var connectTimeoutMs: Int64?
    /// Discovery, subscribe, and every read/write until the first FromRadio read of a link succeeds. Long because the first encrypted access shows the OS pairing dialog and waits for the user to type the PIN.
    public var setupTimeoutMs: Int64
    /// Every read/write after that. On expiry the link is dropped.
    public var operationTimeoutMs: Int64

    public init(
        bluetoothReadyTimeoutMs: Int64 = defaultBluetoothReadyTimeoutMs,
        connectTimeoutMs: Int64? = defaultConnectTimeoutMs,
        setupTimeoutMs: Int64 = defaultSetupTimeoutMs,
        operationTimeoutMs: Int64 = defaultOperationTimeoutMs
    ) {
        self.bluetoothReadyTimeoutMs = bluetoothReadyTimeoutMs
        self.connectTimeoutMs = connectTimeoutMs
        self.setupTimeoutMs = setupTimeoutMs
        self.operationTimeoutMs = operationTimeoutMs
    }
}

/// What one BLE link can carry, read once when it comes up.
public struct BLELinkInfo: Sendable, Equatable {
    public var maxWriteWithResponse: Int
    public var maxWriteWithoutResponse: Int
    /// Negotiated ATT MTU.
    public var attMTU: Int { maxWriteWithoutResponse + 3 }

    public init(maxWriteWithResponse: Int, maxWriteWithoutResponse: Int) {
        self.maxWriteWithResponse = maxWriteWithResponse
        self.maxWriteWithoutResponse = maxWriteWithoutResponse
    }
}
