import Foundation

/// Plain-language text for the errors MeshKit throws, for the app to show. Pure.
///
/// Nothing here repeats a PIN, key, PSK or setting value: the associated values of errors that
/// might carry one (reasons, steps, names) are never put into a text.
public struct Explanation: Sendable, Equatable {
    public var title: String
    public var detail: String
    /// What the user can try, most likely first.
    public var advice: [String]

    public init(title: String, detail: String, advice: [String] = []) {
        self.title = title
        self.detail = detail
        self.advice = advice
    }
}

public enum FailureExplainer {
    /// A node used over USB refuses Bluetooth pairing until it restarts (decisions F2).
    public static let pairingAdvice =
        "If this node was connected by USB since it last started, restart it (power it off and on) and try again; "
        + "check the six-digit Bluetooth PIN"

    /// Below this a `NO_CHANNEL` answer is the node's own refusal; from here it came back from the
    /// air (decisions F4: remote answers took 2 to 5 s, local ones under 0.3 s).
    public static let remoteAnswerAfterSecs = 1.5

    /// What to tell the user to do when a node is not set up for the crew. The app can say it in
    /// its own words through `crewSetupAdvice` (its setup screen may have another name).
    public static let defaultCrewSetupAdvice = "Join the crew and let the app configure the node"

    /// `appExplanation` is tried first: the app's own wording wins, also for an error MeshKit
    /// knows; nil falls through to MeshKit's. `crewSetupAdvice` replaces the one advice line of
    /// the two `notConfiguredForCrew` cases. The defaults give MeshKit's wording unchanged.
    public static func explain(
        _ error: Error, appExplanation: ((Error) -> Explanation?)? = nil,
        crewSetupAdvice: String = defaultCrewSetupAdvice
    ) -> Explanation {
        if let own = appExplanation?(error) { return own }
        switch error {
        case let e as BLEError: return explain(e)
        case let e as TransportError: return explain(e)
        case let e as NodeConfigError: return explain(e, crewSetupAdvice: crewSetupAdvice)
        case let e as PacketSendError: return explain(e, crewSetupAdvice: crewSetupAdvice)
        case let e as DeliveryError: return explain(e)
        case let e as CrewInviteError: return explain(e)
        case let e as AppSecretsError: return explain(e)
        case let e as AppStateError: return explain(e)
        case is NodeMarkStoreError: return markStoreLost
        case is CancellationError:
            return Explanation(title: "Cancelled", detail: "The action was cancelled before it finished.")
        default:
            return Explanation(
                title: "Something went wrong", detail: "The action did not finish.",
                advice: ["Try again", "If it keeps failing, restart the app"])
        }
    }

    // MARK: Bluetooth

    /// P3-12: said the same way on the node card, the banner and the scan list.
    public static let bluetoothOff = Explanation(
        title: "Bluetooth is off on this phone", detail: "Turn it on in Control Center or Settings.")
    public static let bluetoothUnauthorized = Explanation(
        title: "Bluetooth is not allowed for this app", detail: "Allow Bluetooth for this app in Settings.")
    /// The last line of the two paired variants: the crew still gets the node's position.
    public static let crewKnowsPosition = "Your node still shares your position with the crew."

    /// Location permission refused or restricted (P3-12, P3-15). The first line is the banner's
    /// title, `detail` and the one `advice` line follow as separate short lines. The app never
    /// sends the phone's GPS to the crew, so none of this says "sharing". `nodeFeeding`: the node
    /// is what the user's own map dot shows.
    public static func locationDenied(nodePaired: Bool, nodeFeeding: Bool) -> Explanation {
        let title = "Phone location is off"
        guard nodePaired else {
            return Explanation(
                title: title, detail: "Your position can't be shown on the map.",
                advice: ["Turn on location in Settings to use your phone's GPS."])
        }
        return nodeFeeding
            ? Explanation(
                title: title, detail: "Your map position is still shown from your node.",
                advice: ["Turn on location in Settings to use your phone's GPS instead.", crewKnowsPosition])
            : Explanation(
                title: title, detail: "Your node has no position yet.",
                advice: ["Turn on location in Settings to see yourself on the map without it.", crewKnowsPosition])
    }

    /// What to tell the user about the phone's Bluetooth right now; nil while it works or is just
    /// starting (`unknown`, `resetting`), so a normal launch shows no warning.
    public static func bluetoothProblem(_ state: BLECentralState) -> Explanation? {
        switch state {
        case .poweredOff, .unauthorized, .unsupported: explain(BLEError.unavailable(state))
        case .poweredOn, .unknown, .resetting: nil
        }
    }

    public static func explain(_ error: BLEError) -> Explanation {
        switch error {
        case .unavailable(let state):
            switch state {
            case .unauthorized:
                return bluetoothUnauthorized
            case .poweredOff:
                return bluetoothOff
            case .unsupported:
                return Explanation(
                    title: "Bluetooth is not available on this device",
                    detail: "This device cannot use Bluetooth Low Energy, so it cannot reach a node.")
            case .resetting:
                return Explanation(
                    title: "Bluetooth is restarting", detail: "Bluetooth was reset a moment ago.",
                    advice: ["Wait a few seconds and try again"])
            case .unknown, .poweredOn:
                return Explanation(
                    title: "Bluetooth is not ready yet", detail: "The phone has not reported Bluetooth as ready.",
                    advice: ["Wait a few seconds and try again"])
            }
        case .peripheralNotFound:
            return Explanation(
                title: "Node not found", detail: "This phone does not know the node any more.",
                advice: ["Switch the node on and stay close", "Scan again and pick it from the list"])
        case .connectFailed:
            return Explanation(
                title: "Could not connect to the node", detail: "The Bluetooth connection did not come up.",
                advice: ["Stay within a few metres of the node and check it is switched on", pairingAdvice])
        case .disconnected:
            return Explanation(
                title: "The node disconnected", detail: "The Bluetooth link to the node ended.",
                advice: ["Stay close to the node; the app reconnects by itself", "If it does not, switch the node off and on"])
        case .serviceNotFound, .characteristicNotFound:
            return Explanation(
                title: "This does not look like a Meshtastic node",
                detail: "The device did not offer the Meshtastic Bluetooth service.",
                advice: ["Pick another device", "If this is a node, restart it and scan again"])
        case .authenticationFailed:
            return Explanation(
                title: "Bluetooth pairing failed", detail: "The node refused the pairing or the PIN was wrong.",
                advice: [
                    pairingAdvice,
                    "If the phone has an old pairing for this node, remove it under Settings, then Bluetooth, and pair again",
                ])
        case .operationFailed:
            return Explanation(
                title: "The Bluetooth operation failed", detail: "The phone's Bluetooth stack reported an error.",
                advice: ["Try again", "If it keeps failing, turn Bluetooth off and on"])
        case .busy:
            return Explanation(
                title: "Bluetooth is busy", detail: "Another operation on the same connection is still running.",
                advice: ["Wait a moment and try again"])
        case .cancelled:
            return Explanation(title: "Cancelled", detail: "The connection attempt was cancelled.")
        }
    }

    public static func explain(_ error: TransportError) -> Explanation {
        switch error {
        case .notConnected:
            return Explanation(
                title: "Not connected to a node", detail: "There is no link to a node right now.",
                advice: ["Connect to your node and try again"])
        case .connectFailed:
            return Explanation(
                title: "Could not connect to the node", detail: "The connection did not come up.",
                advice: ["Check the node is switched on and in range", pairingAdvice])
        case .writeFailed:
            return Explanation(
                title: "Could not send to the node", detail: "The node did not take the data.",
                advice: ["Try again", "If it keeps failing, reconnect to the node"])
        }
    }

    // MARK: Node configuration

    public static func explain(
        _ error: NodeConfigError, crewSetupAdvice: String = defaultCrewSetupAdvice
    ) -> Explanation {
        switch error {
        case .missingPin:
            return Explanation(
                title: "A Bluetooth PIN is needed", detail: "The node must get its own six-digit Bluetooth PIN.",
                advice: ["Choose a six-digit PIN"])
        case .badPin:
            return Explanation(
                title: "That Bluetooth PIN cannot be used",
                detail: "The PIN must be six digits, not starting with 0, and not the factory default.",
                advice: ["Choose another six-digit PIN"])
        case .badOwnerName:
            return Explanation(
                title: "That name cannot be used",
                detail: "Both the name and the short name are needed, not empty, not too long, with no control characters.",
                advice: ["Change the name and try again"])
        case .notReady:
            return Explanation(
                title: "The node is not connected yet", detail: "The app is not connected to a node that finished starting.",
                advice: ["Wait for the status to read connected, then try again"])
        case .extraChannelsPresent:
            return Explanation(
                title: "Another channel is switched on",
                detail: "An SOS needs every channel but the SOS channel switched off first.",
                advice: ["Configure the node for your crew again"])
        case .badSOSText:
            return Explanation(
                title: "That SOS text cannot be sent", detail: "The SOS text is empty or too long.",
                advice: ["Shorten the text and try again"])
        case .writeRejected:
            return Explanation(
                title: "The node refused a setting", detail: "The node did not accept one of the changes.",
                advice: ["Try again", "If it keeps failing, restart the node"])
        case .writeFailed(let step, _) where step == NodeConfigExecutor.markStoreStep:
            return markStoreLost
        case .writeFailed:
            return Explanation(
                title: "A setting could not be sent", detail: "The link broke or the write failed while configuring.",
                advice: ["Stay close to the node and try again"])
        case .timedOut:
            return Explanation(
                title: "The node did not answer in time", detail: "The node took too long to answer or to come back after a restart.",
                advice: ["Wait a minute for the node to restart, then check it again"])
        case .incompleteConfig:
            return Explanation(
                title: "The node's settings could not be read completely",
                detail: "The node did not send all of its settings, twice in a row.",
                advice: ["Restart the node and try again"])
        case .notConfiguredForCrew:
            return Explanation(
                title: "This node is not set up for your crew yet",
                detail: "This node is not set up for your crew yet: join the crew to configure it. Nothing was changed on it.",
                advice: [crewSetupAdvice])
        case .transactionDiscarded(_, _, let reboot):
            if reboot == .confirmed {
                return Explanation(
                    title: "The configuration stopped", detail: "A setting failed and the node dropped the unfinished change. Nothing was saved.",
                    advice: ["Try again"])
            }
            return Explanation(
                title: "The configuration stopped", detail: "A setting failed and the node may still hold the unfinished change.",
                advice: ["Power-cycle the node (switch it off and on) before you try again"])
        case .commitUnconfirmed:
            return Explanation(
                title: "The node did not confirm the change",
                detail: "An earlier change may be half-saved: power-cycle the node.",
                advice: ["Power-cycle the node (switch it off and on)", "Then check the node again"])
        }
    }

    /// What a configuration report says beyond "done": nil when it needs no explanation.
    public static func explain(report: NodeConfigReport) -> Explanation? {
        if report.transactionPending {
            return Explanation(
                title: "A node restart is pending",
                detail: "A node restart is pending: the node was left in the middle of a change, so its settings were not compared.",
                advice: ["Wait for the node to restart, then check it again", "If it does not restart, power-cycle it"])
        }
        if report.transactionUnconfirmed {
            return Explanation(
                title: "The node did not confirm an earlier change",
                detail: "An earlier change may be half-saved: power-cycle the node.",
                advice: ["Use \"Restart the node and set it up\" below: the app restarts the node first",
                         "Or power-cycle the node (switch it off and on) yourself first"])
        }
        if !report.remaining.isEmpty {
            let n = report.remaining.count
            return Explanation(
                title: "The node is not fully set up",
                detail: "\(n) setting\(n == 1 ? "" : "s") still differ\(n == 1 ? "s" : "") from the crew setup.",
                advice: ["Configure the node again"])
        }
        if report.commitEvidence == .verifiedByRestart {
            return Explanation(
                title: "Saved after a restart",
                detail: "The node did not answer the final save, so it was restarted and its saved settings were read back.")
        }
        return nil
    }

    // MARK: Sending

    public static func explain(
        _ error: PacketSendError, crewSetupAdvice: String = defaultCrewSetupAdvice
    ) -> Explanation {
        switch error {
        case .notReady:
            return Explanation(
                title: "The node is not connected yet", detail: "Nothing was sent. The app will send when the node is ready.",
                advice: ["Wait for the status to read connected"])
        case .payloadTooLarge:
            return Explanation(
                title: "The message is too long", detail: "It does not fit in one radio packet. Nothing was sent.",
                advice: ["Shorten the message"])
        case .transportFailed:
            return Explanation(
                title: "Could not hand the message to the node", detail: "The link to the node failed. Nothing was sent.",
                advice: ["Check the connection and try again"])
        case .extraChannelEnabled:
            return Explanation(
                title: "Another channel is switched on",
                detail: "A direct message could go out on the public channel, so it was not sent.",
                advice: ["Configure the node for your crew again to switch the extra channel off"])
        case .notConfiguredForCrew:
            return Explanation(
                title: "This node is not set up for your crew yet",
                detail: "This node is not set up for your crew yet: join the crew to configure it. Nothing was sent.",
                advice: [crewSetupAdvice])
        case .notCrewChannel:
            return Explanation(
                title: "Not the crew channel", detail: "Crew messages are only sent on the crew channel. Nothing was sent.")
        case .nodeRestarting:
            return Explanation(
                title: "The node is restarting",
                detail: "The node is restarting (up to about a minute). Messages wait and are sent when it is back.",
                advice: ["Wait for the status to read connected"])
        }
    }

    public static func explain(_ error: DeliveryError) -> Explanation {
        switch error {
        case .invalidText(let e):
            if e == .payloadTooLarge {
                return Explanation(
                    title: "The message is too long", detail: "It does not fit in one radio packet.",
                    advice: ["Shorten the message"])
            }
            return Explanation(
                title: "That message cannot be sent", detail: "The text is empty or has characters that are not allowed.",
                advice: ["Change the text and try again"])
        case .invalidEvent:
            return Explanation(
                title: "That update cannot be sent", detail: "It is missing a detail it needs, or has one that is not allowed.")
        case .queueFull:
            return Explanation(
                title: "Too many messages are waiting", detail: "Earlier messages have not been sent or confirmed yet.",
                advice: ["Wait for the node to connect or for the queue to clear"])
        case .nonceCollision:
            return Explanation(
                title: "The message could not be prepared", detail: "The phone could not make a unique id for it.",
                advice: ["Try again"])
        case .storageFailed:
            return Explanation(
                title: "The message was not saved", detail: "The phone could not save it, so it was not sent.",
                advice: ["Free some storage and send it again"])
        case .stopped:
            return Explanation(
                title: "The crew changed", detail: "Nothing was sent: this crew is no longer active on the phone.",
                advice: ["Write the message again"])
        case .noCrewKey:
            return Explanation(
                title: "No crew to send to", detail: "This phone holds no crew key, so a crew message cannot be sent.",
                advice: ["Join a crew first"])
        case .ambiguousCrew:
            return Explanation(
                title: "Which crew?", detail: "This phone is in more than one crew and the message did not say which.",
                advice: ["Pick the crew to send to"])
        case .noPersonalKey:
            return Explanation(
                title: "Your personal key is missing",
                detail: "Nothing was sent: this phone has no personal key of its own yet.",
                advice: ["Finish setting up your profile, then send it again"])
        case .wrongAudience:
            return Explanation(
                title: "That cannot go to that group",
                detail: "This kind of message is not allowed for the chosen group, or the crew is not active on the phone.",
                advice: ["Choose another group"])
        }
    }

    // MARK: Crew and storage

    public static func explain(_ error: CrewInviteError) -> Explanation {
        switch error {
        case .badScheme, .malformed, .missingField, .badName:
            return Explanation(
                title: "That is not a crew invite", detail: "The code is not a complete crew invite.",
                advice: ["Scan the crew QR code again", "Ask for a new invite"])
        case .unsupportedVersion:
            return Explanation(
                title: "This invite needs a newer app", detail: "The invite uses a newer version than this app knows.",
                advice: ["Update the app"])
        case .badKey, .keyIdMismatch:
            return Explanation(
                title: "The invite is damaged", detail: "The invite's key does not check out.",
                advice: ["Scan the crew QR code again", "Ask for a new invite"])
        }
    }

    private static func explain(_ error: AppSecretsError) -> Explanation {
        Explanation(
            title: "A saved secret could not be read", detail: "What the app saved in the Keychain is damaged.",
            advice: ["Join the crew again and set the node PIN again"])
    }

    /// The phone's record of whether a node was mid-change is gone or unreadable (spec 13.4).
    private static let markStoreLost = Explanation(
        title: "The phone lost track of the node's setup",
        detail: "The phone no longer knows whether the node was in the middle of a change, so it cannot tell if the node is set up.",
        advice: ["Restart the node (power it off and on)", "Then set the node up again"])

    private static func explain(_ error: AppStateError) -> Explanation {
        Explanation(
            title: "Saved data is from a newer app", detail: "The saved settings were written by a newer version, so this one leaves them alone.",
            advice: ["Update the app"])
    }

    // MARK: Packet results

    /// Meaning of a routing error that came back for a packet we handed to the node, or nil when
    /// there is nothing more to say than the delivery state already does (decisions F4).
    /// `secondsAfterHandOff` is nil when unknown.
    public static func explainPacketFailure(
        code: Int, name: String, wasDirect: Bool, secondsAfterHandOff: Double?
    ) -> Explanation? {
        let upper = name.uppercased()
        if code == 6 || upper == "NO_CHANNEL" {
            let remote = secondsAfterHandOff.map { $0 >= remoteAnswerAfterSecs } ?? false
            if wasDirect, remote {
                return Explanation(
                    title: "The other node could not read the direct message",
                    detail: "Likely cause: the other node was probably reset and has a new key: its direct messages cannot be read until this phone sees its new key (wait for it to be heard again, or restart your node).",
                    advice: [
                        "Wait for the other node to be heard again",
                        "Or restart your own node so it asks for the new key",
                    ])
            }
            return Explanation(
                title: "The node has no matching channel",
                detail: "The node answered at once that it has no channel for this message.",
                advice: ["Configure the node for your crew again"])
        }
        if code == 7 || upper == "TOO_LARGE" {
            return Explanation(
                title: "The node refused the message as too large",
                detail: "Your own node refused it before sending anything.", advice: ["Shorten the message"])
        }
        return nil
    }
}
