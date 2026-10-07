import Foundation
import MeshProto
import SwiftProtobuf

/// Blanks secrets in captured FromRadio/ToRadio bytes before they reach disk.
///
/// A capture is made to be shared and committed as a fixture, but the handshake
/// carries the channel PSKs (the crew channel's PSK reads and forges positions), the
/// BLE fixed PIN and the node's private key, and admin messages carry the same.
/// Each secret is replaced by zeros of the same length, so the structure (key
/// present, key size) survives. PSKs of 0 or 1 byte are the public "no key" and
/// "default key" settings and are kept.
public enum CaptureRedaction {
    /// Redacted bytes, or nil when there is nothing to redact (keep the original
    /// bytes exactly) or the bytes do not parse.
    public static func fromRadio(_ bytes: Data) -> Data? {
        guard var message = try? FromRadio(serializedBytes: bytes) else { return nil }
        var changed = false
        switch message.payloadVariant {
        case .channel(var channel):
            if redact(&channel) { message.channel = channel; changed = true }
        case .config(var config):
            if redact(&config) { message.config = config; changed = true }
        case .packet(var packet):
            if redact(&packet) { message.packet = packet; changed = true }
        default:
            break
        }
        return changed ? try? message.serializedData() : nil
    }

    /// Same as `fromRadio` for bytes the phone sent (admin `set_channel`/`set_config`).
    public static func toRadio(_ bytes: Data) -> Data? {
        guard var message = try? ToRadio(serializedBytes: bytes),
              case .packet(var packet) = message.payloadVariant,
              redact(&packet) else { return nil }
        message.packet = packet
        return try? message.serializedData()
    }

    private static func redact(_ packet: inout MeshPacket) -> Bool {
        guard case .decoded(var data) = packet.payloadVariant, data.portnum == .adminApp,
              var admin = try? AdminMessage(serializedBytes: data.payload) else { return false }
        var changed = false
        switch admin.payloadVariant {
        case .getChannelResponse(var channel):
            if redact(&channel) { admin.getChannelResponse = channel; changed = true }
        case .setChannel(var channel):
            if redact(&channel) { admin.setChannel = channel; changed = true }
        case .getConfigResponse(var config):
            if redact(&config) { admin.getConfigResponse = config; changed = true }
        case .setConfig(var config):
            if redact(&config) { admin.setConfig = config; changed = true }
        default:
            break
        }
        guard changed, let payload = try? admin.serializedData() else { return false }
        data.payload = payload
        packet.decoded = data
        return true
    }

    private static func redact(_ channel: inout Channel) -> Bool {
        guard channel.hasSettings, channel.settings.psk.count > 1,
              channel.settings.psk.contains(where: { $0 != 0 }) else { return false }
        channel.settings.psk = Data(count: channel.settings.psk.count)
        return true
    }

    private static func redact(_ config: inout Config) -> Bool {
        switch config.payloadVariant {
        case .bluetooth(var bluetooth) where bluetooth.fixedPin != 0:
            bluetooth.fixedPin = 0
            config.bluetooth = bluetooth
            return true
        case .security(var security) where security.privateKey.contains(where: { $0 != 0 }):
            security.privateKey = Data(count: security.privateKey.count)
            config.security = security
            return true
        default:
            return false
        }
    }
}
