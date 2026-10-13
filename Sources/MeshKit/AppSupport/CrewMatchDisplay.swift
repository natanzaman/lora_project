import Foundation

/// The crew-match flag the Set up card shows. While Check node re-reads the node the session is
/// `.handshaking` and reports no match; keep the last answer so the red "not set up" row does not
/// flash on every check (the same pattern as `NodeGpsState`, N42).
public enum CrewMatchDisplay {
    public static func shown(fresh: Bool?, previous: Bool?, rereading: Bool, sessionReady: Bool) -> Bool? {
        if rereading && !sessionReady { return previous }
        return fresh
    }
}
