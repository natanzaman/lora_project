import Foundation
import MeshKit

/// The personal keys and node registry a desktop operator gives `watch` (Draft 10, spec 15, 16.1,
/// 16.3): their own friend invite (it carries their uid and personal key), friends' invites and
/// the host's node bindings. Holds keys: not `Codable`, and it never prints them.
struct CLIPersonalKeys: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var own: FriendInvite
    var friends: [FriendInvite] = []
    var bindings: [NodeBinding] = []

    var description: String { "CLIPersonalKeys(own: \(own.uid), friends: \(friends.count), <redacted>)" }
    var debugDescription: String { description }

    /// What the session needs to attribute received packets. Friends are held unverified, which
    /// is enough to open their channel; the operator is the host here.
    func receiveContext() throws -> ReceiveContext {
        var keyring = Keyring(ownUid: own.uid)
        try keyring.setOwnKey(own.personalKey)
        for friend in friends { try keyring.addScannedFriend(friend) }
        return ReceiveContext(
            keys: keyring.personalKeys.map { ChannelKey(owner: $0.owner, key: $0.key) },
            registry: NodeRegistry(bindings: bindings), ownUid: keyring.ownUid)
    }
}

/// Reads the `--key-file`, `--friend-file` and `--registry-file` inputs. Every message names the
/// option and at most a path or an error identifier, never what the file held.
enum CLIKeyFiles {
    /// A friend invite or a registry is a few hundred bytes; anything bigger is not one.
    static let maxFileBytes = 1 << 20
    static let maxUidBytes = 64

    /// nil when no option was given. `--friend-file` and `--registry-file` need `--key-file`: the
    /// keyring is built around the operator's own uid.
    static func load(
        keyFile: String?, friendFiles: [String], registryFile: String?,
        stdin: () -> Data? = { try? FileHandle.standardInput.readToEnd() }
    ) throws -> CLIPersonalKeys? {
        guard let keyFile else {
            if !friendFiles.isEmpty { throw CLIUsageError("--friend-file needs --key-file (your own friend invite)") }
            if registryFile != nil { throw CLIUsageError("--registry-file needs --key-file (your own friend invite)") }
            return nil
        }
        let own = try invite(option: "--key-file", file: keyFile, stdin: stdin)
        var friends: [FriendInvite] = []
        for file in friendFiles {
            if file == "-" { throw CLIUsageError("--friend-file reads files only (a file named - needs ./-)") }
            friends.append(try invite(option: "--friend-file", file: file, stdin: stdin))
        }
        var personal = CLIPersonalKeys(own: own, friends: friends)
        if let registryFile { personal.bindings = try registry(file: registryFile) }
        // Checked now, so a bad combination is a usage error and not a failure after the connect.
        do {
            _ = try personal.receiveContext()
        } catch let error as KeyringError {
            throw CLIUsageError("--friend-file: \(describe(error))")
        }
        return personal
    }

    // MARK: Files

    private static func read(option: String, file: String, stdin: () -> Data?) throws -> Data {
        let data: Data
        if file == "-" {
            guard let read = stdin(), !read.isEmpty else { throw CLIUsageError("\(option) -: nothing on stdin") }
            data = read
        } else {
            let path = (file as NSString).expandingTildeInPath
            guard let read = FileManager.default.contents(atPath: path) else {
                throw CLIUsageError("\(option): cannot read \(path)")
            }
            data = read
        }
        guard data.count <= maxFileBytes else { throw CLIUsageError("\(option): file is too large") }
        return data
    }

    private static func invite(option: String, file: String, stdin: () -> Data?) throws -> FriendInvite {
        let data = try read(option: option, file: file, stdin: stdin)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            return try FriendInvite(parsing: text)
        } catch let error as FriendInviteError {
            // `badScheme` is also what a crew link gets: the identifier is enough to tell.
            throw CLIUsageError("\(option): not a valid friend invite (\(error.rawValue))")
        } catch {
            throw CLIUsageError("\(option): not a valid friend invite")
        }
    }

    private struct RegistryEntry: Decodable {
        var uid: String
        var nodeNum: UInt32
    }

    /// `[{"uid": "...", "nodeNum": N}]`. A node number of 0 or the broadcast address is no node.
    private static func registry(file: String) throws -> [NodeBinding] {
        let option = "--registry-file"
        let data = try read(option: option, file: file, stdin: { nil })
        let shape = "must be a JSON array of {\"uid\": string, \"nodeNum\": integer}"
        guard let entries = try? JSONDecoder().decode([RegistryEntry].self, from: data) else {
            throw CLIUsageError("\(option): \(shape)")
        }
        return try entries.map { entry in
            let uidBytes = entry.uid.utf8.count
            guard uidBytes > 0, uidBytes <= maxUidBytes else {
                throw CLIUsageError("\(option): every uid must be 1 to \(maxUidBytes) bytes")
            }
            guard entry.nodeNum != 0, entry.nodeNum != MeshKit.broadcastNode else {
                throw CLIUsageError("\(option): every nodeNum must be a node number (not 0 or broadcast)")
            }
            return NodeBinding(nodeNum: entry.nodeNum, uid: entry.uid)
        }
    }

    private static func describe(_ error: KeyringError) -> String {
        switch error {
        case .ownUid: return "an invite carries your own uid"
        case .duplicateKey: return "the same key is held twice (also your own key)"
        case .confirmationNeeded: return "two invites for the same person"
        case .keyIdCollision: return "two personal keys share a key id"
        case .replacedKey, .notHeld: return "the keyring refused an invite"
        }
    }
}
