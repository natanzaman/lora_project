import Foundation

// The only types a diagnostic event may carry besides counts, sizes, ages and enum states.
// Each one is built so that text, keys and places cannot get in: a node is four hex
// characters, an error is a code from a fixed table, a version has a tiny alphabet.

/// The last 4 hex characters of a node number (`0xf1b1cefe` is `cefe`): enough to tell crew
/// members apart in a log, not enough to name a node. Encodes as that 4-character string.
public struct NodeTag: Sendable, Hashable, Codable, CustomStringConvertible {
    public let value: String

    public init(_ node: UInt32) {
        let digits = Array("0123456789abcdef")
        var out = ""
        for shift in stride(from: 12, through: 0, by: -4) {
            out.append(digits[Int((node >> UInt32(shift)) & 0xF)])
        }
        value = out
    }

    public var description: String { value }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard text.utf8.count == 4, text.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad node tag"))
        }
        value = text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// A 64-bit message id, written as 16 hex characters. The id is random per text and says
/// nothing about its content.
public struct DiagnosticMsgId: Sendable, Hashable, Codable, CustomStringConvertible {
    public let value: UInt64

    public init(_ value: UInt64) {
        self.value = value
    }

    public var description: String {
        let hex = String(value, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard text.utf8.count == 16, let parsed = UInt64(text, radix: 16) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad message id"))
        }
        value = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// A short machine-readable code, `[a-z0-9_.]{1,48}`. Public construction is only from a
/// string literal (`StaticString`, so no runtime text can be passed) or from a known error.
public struct DiagnosticCode: Sendable, Hashable, Codable, CustomStringConvertible {
    public static let maxLength = 48

    public let rawValue: String

    public var description: String { rawValue }

    /// Whether `text` is a well-formed code.
    public static func isValid(_ text: String) -> Bool {
        let bytes = text.utf8
        guard (1...maxLength).contains(bytes.count) else { return false }
        return bytes.allSatisfy(isAllowed)
    }

    private static func isAllowed(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F || b == 0x2E
    }

    /// A literal in source. One that breaks the alphabet is repaired (lowercased, bad characters
    /// to `_`, cut at 48) rather than crashing the app, and the tests catch it.
    public init(_ literal: StaticString) {
        self.init(sanitising: literal.description)
    }

    /// For text that came from our own tables (enum raw values, type names), never from
    /// user data. Not public on purpose.
    init(sanitising text: String) {
        var out = [UInt8]()
        for b in text.lowercased().utf8 {
            out.append(Self.isAllowed(b) ? b : 0x5F)
            if out.count == Self.maxLength { break }
        }
        rawValue = out.isEmpty ? "invalid" : String(decoding: out, as: UTF8.self)
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard Self.isValid(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad code"))
        }
        rawValue = text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    // MARK: Errors

    /// `camelCase` to `snake_case`.
    static func snake(_ text: String) -> String {
        var out = ""
        for ch in text {
            if ch.isUppercase {
                if !out.isEmpty { out.append("_") }
                out.append(contentsOf: ch.lowercased())
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private init(group: String, _ name: String) {
        self.init(sanitising: group + "." + name)
    }

    /// The code for an error: its type and case, never its message or associated values.
    /// An error type not listed here is `other.<type name>` (in snake case).
    public init(describing error: Error) {
        switch error {
        case let e as TransportError:
            switch e {
            case .notConnected: self.init(group: "transport", "not_connected")
            case .connectFailed: self.init(group: "transport", "connect_failed")
            case .writeFailed: self.init(group: "transport", "write_failed")
            }
        case let e as BLEError:
            switch e {
            case .unavailable: self.init(group: "ble", "unavailable")
            case .peripheralNotFound: self.init(group: "ble", "peripheral_not_found")
            case .connectFailed: self.init(group: "ble", "connect_failed")
            case .disconnected: self.init(group: "ble", "disconnected")
            case .serviceNotFound: self.init(group: "ble", "service_not_found")
            case .characteristicNotFound: self.init(group: "ble", "characteristic_not_found")
            case .authenticationFailed: self.init(group: "ble", "authentication_failed")
            case .operationFailed: self.init(group: "ble", "operation_failed")
            case .busy: self.init(group: "ble", "busy")
            case .cancelled: self.init(group: "ble", "cancelled")
            }
        case let e as CrewKeyError: self.init(group: "crew_key", Self.snake(e.rawValue))
        case let e as CrewInviteError: self.init(group: "invite", Self.snake(e.rawValue))
        case let e as EnvelopeError: self.init(group: "envelope", Self.snake(e.rawValue))
        case let e as StreamFramerError:
            switch e {
            case .payloadTooLarge: self.init(group: "framer", "payload_too_large")
            }
        case let e as AppStateError:
            switch e {
            case .newerVersion: self.init(group: "app_state", "newer_version")
            }
        case let e as AppSecretsError:
            switch e {
            case .corrupt: self.init(group: "secrets", "corrupt")
            }
        case let e as NodeMarkStoreError:
            switch e {
            case .corrupt: self.init(group: "node_marks", "corrupt")
            }
        case let e as DeliveryError:
            switch e {
            case .invalidText: self.init(group: "delivery", "invalid_text")
            case .invalidEvent: self.init(group: "delivery", "invalid_event")
            case .queueFull: self.init(group: "delivery", "queue_full")
            case .nonceCollision: self.init(group: "delivery", "nonce_collision")
            case .storageFailed: self.init(group: "delivery", "storage_failed")
            case .stopped: self.init(group: "delivery", "stopped")
            case .noCrewKey: self.init(group: "delivery", "no_crew_key")
            case .ambiguousCrew: self.init(group: "delivery", "ambiguous_crew")
            case .noPersonalKey: self.init(group: "delivery", "no_personal_key")
            case .wrongAudience: self.init(group: "delivery", "wrong_audience")
            }
        case let e as PacketSendError:
            switch e {
            case .notReady: self.init(group: "send", "not_ready")
            case .payloadTooLarge: self.init(group: "send", "payload_too_large")
            case .transportFailed: self.init(group: "send", "transport_failed")
            case .extraChannelEnabled: self.init(group: "send", "extra_channel_enabled")
            case .notConfiguredForCrew: self.init(group: "send", "not_configured_for_crew")
            case .notCrewChannel: self.init(group: "send", "not_crew_channel")
            case .nodeRestarting: self.init(group: "send", "node_restarting")
            }
        case let e as NodeConfigError:
            switch e {
            case .missingPin: self.init(group: "node_config", "missing_pin")
            case .badPin: self.init(group: "node_config", "bad_pin")
            case .badOwnerName: self.init(group: "node_config", "bad_owner_name")
            case .notReady: self.init(group: "node_config", "not_ready")
            case .extraChannelsPresent: self.init(group: "node_config", "extra_channels_present")
            case .badSOSText: self.init(group: "node_config", "bad_sos_text")
            case .writeRejected: self.init(group: "node_config", "write_rejected")
            case .writeFailed: self.init(group: "node_config", "write_failed")
            case .timedOut: self.init(group: "node_config", "timed_out")
            case .incompleteConfig: self.init(group: "node_config", "incomplete_config")
            case .notConfiguredForCrew: self.init(group: "node_config", "not_configured_for_crew")
            case .transactionDiscarded: self.init(group: "node_config", "transaction_discarded")
            case .commitUnconfirmed: self.init(group: "node_config", "commit_unconfirmed")
            }
        default:
            self = Self.foreign(error)
        }
    }

    /// An error from outside MeshKit: an `NSError` (which is what `CBError` and the other system
    /// errors are) becomes `nserror.<domain suffix>.<code>`; anything else `other.<type name>`.
    private static func foreign(_ error: Error) -> DiagnosticCode {
        let ns = error as NSError
        // System domains end in "Domain" (`CBErrorDomain`); a Swift error's bridged domain is its type name.
        if ns.domain.hasSuffix("Domain") {
            let suffix = ns.domain.split(separator: ".").last.map(String.init) ?? ns.domain
            let sign = ns.code < 0 ? "n" : ""
            return DiagnosticCode(sanitising: "nserror.\(suffix).\(sign)\(ns.code.magnitude)")
        }
        let typeName = String(describing: type(of: error)).split(separator: ".").last.map(String.init) ?? "error"
        return DiagnosticCode(sanitising: "other." + snake(typeName))
    }
}

/// A version or build string from the app (`1.4.2`, `37`, `17.5.1`): letters, digits and
/// `. _ + -`, at most 24 characters, anything else dropped. Too small to hold a message.
public struct DiagnosticVersion: Sendable, Hashable, Codable, CustomStringConvertible {
    public static let maxLength = 24

    public let value: String

    public var description: String { value }

    private static func isAllowed(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
            || b == 0x2E || b == 0x5F || b == 0x2B || b == 0x2D
    }

    /// Internal: only MeshKit builds one from text (`DiagnosticAppInfo.current()`); the app cannot.
    init(_ text: String) {
        let kept = text.utf8.filter(Self.isAllowed).prefix(Self.maxLength)
        value = kept.isEmpty ? "unknown" : String(decoding: kept, as: UTF8.self)
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard (1...Self.maxLength).contains(text.utf8.count), text.utf8.allSatisfy(Self.isAllowed) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad version"))
        }
        value = text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}
