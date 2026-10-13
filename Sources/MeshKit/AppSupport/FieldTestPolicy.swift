import Foundation

/// Pure rules for the field-test helpers in the app, kept out of the views and the runtime so they
/// can be tested.
public enum FieldTestPolicy {
    /// Whether the second phone GPS (for the accuracy lines) may run: only while the switch is on,
    /// a node is connected and the app is open. Every other case stops it at once.
    public static func shouldRunPhoneGps(modeOn: Bool, linkReady: Bool, sceneActive: Bool) -> Bool {
        modeOn && linkReady && sceneActive
    }

    /// The phone battery as a percentage for the log, from `UIDevice.batteryLevel` (0...1, or -1
    /// when unknown, as in the Simulator). Nil when unknown or not a number.
    public static func batteryPercent(level: Float) -> Int? {
        guard level.isFinite, level >= 0 else { return nil }
        return min(100, Int((level * 100).rounded()))
    }
}
