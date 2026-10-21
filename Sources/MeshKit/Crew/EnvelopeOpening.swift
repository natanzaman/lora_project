import Foundation

/// The sender's refusal of spec 16.4 step 2: a body type its key's role does not allow.
/// A caller error, final: nothing is sealed or written.
public enum AudienceError: String, Error, Sendable, Equatable {
    case wrongAudience
}

/// The audience table of spec 16.2, used by the sender before Seal and by the receiver
/// after Open (16.4 step 2). Types are the envelope's `type` numbers: 1 text,
/// 2 receipts, 3 roster announce, 4 event.
public enum Audience {
    /// A personal key carries only roster announces (3) and events (4) to all friends;
    /// a crew key only texts (1), receipts (2) and events (4). Any other `type` is in
    /// no audience.
    public static func allows(_ role: KeyRole.Kind, type: UInt64) -> Bool {
        switch role {
        case .personal: return type == 3 || type == 4
        case .crew: return type == 1 || type == 2 || type == 4
        }
    }

    public static func allows(_ role: KeyRole.Kind, body: EnvelopeBody) -> Bool {
        allows(role, type: UInt64(CrewCipher.payloadType(of: body).rawValue))
    }

    /// The sender's check before Seal: throws `wrongAudience` when `role` may not seal `body`.
    public static func checkBeforeSeal(_ role: KeyRole.Kind, body: EnvelopeBody) throws {
        guard allows(role, body: body) else { throw AudienceError.wrongAudience }
    }
}

/// Why an envelope on P's channel was dropped (spec 16.4 steps 1 and 2).
public enum EnvelopeOpenError: Error, Sendable, Equatable {
    /// An Open error of section 7, after the key choice of step 1.
    case open(EnvelopeError)
    /// It opened, but its key's role does not allow its type (step 2).
    case wrongAudience

    /// The exact error string of spec section 10 (`audience.json` `open_as`).
    public var identifier: String {
        switch self {
        case .open(let e): return e.rawValue
        case .wrongAudience: return AudienceError.wrongAudience.rawValue
        }
    }
}

/// An envelope that opened and passed the audience check, with the key that opened it.
public struct OpenedAs: Sendable, Equatable {
    public let envelope: OpenedEnvelope
    /// The opening key's role: P's personal key (owner P) or a crew key.
    public let role: KeyRole
    public let keyId: UInt32

    public init(envelope: OpenedEnvelope, role: KeyRole, keyId: UInt32) {
        self.envelope = envelope
        self.role = role
        self.keyId = keyId
    }

    /// The opened `type` (1 to 4).
    public var type: UInt64 { UInt64(CrewCipher.payloadType(of: envelope.body).rawValue) }

    /// What the replay window keys this envelope's entry by (section 9, Draft 10).
    public var replayKey: ReplayKey { ReplayKey(role: role.kind, keyId: keyId) }
}

/// Opening an envelope carried by a packet already accepted as person P's (spec 16.4
/// steps 1 and 2). Steps 3 on (echo rule, replay window, receipts) are the caller's.
public enum EnvelopeOpening {
    /// Steps 1 and 2 with the keys allowed on P's channel: P's personal key
    /// (`senderKey`, nil when none is held) and the client's crew keys, never another
    /// personal key. The result does not depend on the order of `crewKeys`.
    ///
    /// Open's checks 1 to 3 run once before any key is chosen. Of the allowed keys, those
    /// whose `keyId` equals the envelope's `key_id` (absent is 0) are tried, P's key first;
    /// none is `keyIdMismatch`, then a short ciphertext is `ciphertextTooShort`; the first
    /// key that opens is the envelope's key and only its role is audience-checked; when
    /// none opens, the error of a key that authenticated (`malformedBody` or
    /// `invalidBody`), else `authFailed`.
    public static func open(
        _ envelope: Data, fromNode: UInt32, sender: String, senderKey: CrewKey?, crewKeys: [CrewKey]
    ) throws -> OpenedAs {
        let parsed: ParsedEnvelope
        do {
            parsed = try ParsedEnvelope.parse(Array(envelope))
        } catch let e as EnvelopeError {
            throw EnvelopeOpenError.open(e)
        } catch {
            throw EnvelopeOpenError.open(.malformed) // unreachable: the parser throws only EnvelopeError
        }
        // Open's key-independent checks 2 and 3 (check 1 is the parse above).
        guard parsed.type >= 1, parsed.type <= 4 else { throw EnvelopeOpenError.open(.unknownType) }
        guard parsed.nonce.count == CrewCipher.nonceLength else { throw EnvelopeOpenError.open(.badNonceLength) }

        var tried: [(role: KeyRole, key: CrewKey)] = []
        if let senderKey, senderKey.keyId == parsed.keyId { tried.append((.personal(owner: sender), senderKey)) }
        tried += crewKeys.filter { $0.keyId == parsed.keyId }.map { (KeyRole.crew, $0) }
        guard !tried.isEmpty else { throw EnvelopeOpenError.open(.keyIdMismatch) }
        // Check 5 is the same under every key, so it is decided once, after check 4.
        guard parsed.ciphertext.count >= CrewCipher.tagLength + 1 else {
            throw EnvelopeOpenError.open(.ciphertextTooShort)
        }

        var bodyError: EnvelopeError?
        for (role, key) in tried {
            let opened: OpenedEnvelope
            do {
                opened = try CrewCipher(crewKey: key).open(envelope, fromNode: fromNode)
            } catch EnvelopeError.authFailed {
                continue
            } catch let e as EnvelopeError {
                // It authenticated, so its body error is the result unless another key opens.
                if bodyError == nil { bodyError = e }
                continue
            } catch {
                // Unreachable: Open reports every failure as an EnvelopeError.
                continue
            }
            // The first key that opens is the envelope's key: its role alone decides.
            guard Audience.allows(role.kind, body: opened.body) else { throw EnvelopeOpenError.wrongAudience }
            return OpenedAs(envelope: opened, role: role, keyId: key.keyId)
        }
        throw EnvelopeOpenError.open(bodyError ?? .authFailed)
    }

    /// Steps 1 and 2 for an envelope from person `sender` with the keyring's keys: P's
    /// personal key is the one held for `sender`, which is the client's own key exactly
    /// when `sender` is the client's own uid (compared as UTF-8 bytes); other friends'
    /// keys are never tried.
    public static func open(_ envelope: Data, fromNode: UInt32, sender: String, keyring: Keyring) throws -> OpenedAs {
        try open(
            envelope, fromNode: fromNode, sender: sender,
            senderKey: keyring.personalKey(of: sender)?.key, crewKeys: keyring.crewKeys
        )
    }
}
