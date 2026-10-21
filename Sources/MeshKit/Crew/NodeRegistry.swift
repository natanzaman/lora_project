import Foundation

/// One host binding: node `nodeNum` belongs to person `uid` (spec 16.3).
public struct NodeBinding: Sendable, Equatable, Hashable, Codable {
    public var nodeNum: UInt32
    public var uid: String

    public init(nodeNum: UInt32, uid: String) {
        self.nodeNum = nodeNum
        self.uid = uid
    }
}

/// Node numbers to persons, built only from the host's bindings (spec 16.3).
/// There is deliberately no way to add an entry from a mesh message: a roster
/// announce or a NodeDB entry never changes whose node it is.
///
/// Uids are compared as UTF-8 bytes (spec 16.1): Swift's `String ==` treats
/// canonically equivalent strings as equal, which the spec does not.
public struct NodeRegistry: Sendable, Equatable {
    /// nil marks a node the host listed under two persons: registered to none.
    private var owners: [UInt32: [UInt8]?] = [:]

    public init(bindings: [NodeBinding] = []) {
        for b in bindings {
            let uid = Array(b.uid.utf8)
            switch owners[b.nodeNum] {
            case .none: owners[b.nodeNum] = .some(uid)
            case .some(.some(let held)) where held != uid: owners[b.nodeNum] = .some(nil)
            case .some: break // same person again is one registration; a conflict stays one
            }
        }
    }

    public init(_ bindings: [(nodeNum: UInt32, uid: String)]) {
        self.init(bindings: bindings.map { NodeBinding(nodeNum: $0.nodeNum, uid: $0.uid) })
    }

    /// The person `nodeNum` is registered to, or nil (unlisted, or listed under two persons).
    public func owner(of nodeNum: UInt32) -> String? {
        guard case .some(.some(let uid)) = owners[nodeNum] else { return nil }
        return String(decoding: uid, as: UTF8.self)
    }

    /// Whether `nodeNum` is registered to `uid`, compared as UTF-8 bytes.
    public func isRegistered(_ nodeNum: UInt32, to uid: String) -> Bool {
        guard case .some(.some(let held)) = owners[nodeNum] else { return false }
        return held.elementsEqual(uid.utf8)
    }
}
