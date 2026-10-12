import Foundation

/// The "Fix GPS" request to show the Apply dialog (P3-18), as pure decisions. The app keeps the ids
/// the check found; the dialog is shown only while setup still holds exactly those ids.
public enum FixGpsRequest {
    public static let gpsModeId = "position.gps_mode"

    /// The ids to remember after Fix GPS's check, or nil: nothing to present (the differences do not
    /// concern the GPS, so they stay on screen for the user).
    public static func idsToRequest(afterCheck ids: [String]) -> [String]? {
        ids.contains(gpsModeId) ? ids : nil
    }

    /// `currentDifferences`: the ids of the setup state when it is `.differences`, else nil.
    public static func shouldPresent(requested: [String]?, currentDifferences: [String]?) -> Bool {
        guard let requested, let currentDifferences else { return false }
        return requested == currentDifferences && requested.contains(gpsModeId)
    }

    /// What to keep of a stored request after the setup state changed: dropped unless it still holds
    /// the same ids (a manual Check node passes through `.checking`).
    public static func surviving(requested: [String]?, currentDifferences: [String]?) -> [String]? {
        requested != nil && requested == currentDifferences ? requested : nil
    }
}
