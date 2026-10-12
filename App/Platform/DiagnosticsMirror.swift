import Foundation
import MeshKit
import os

/// Copies each diagnostic line to the unified log, so Console.app shows what the Logs view shows.
/// The line is already redacted by MeshKit's closed event types (no text, key, PIN or position),
/// which is why it may be `.public`.
enum DiagnosticsMirror {
    static let subsystem = "com.natanzaman.meshkitdemo"

    private static let loggers: [DiagnosticArea: Logger] = Dictionary(
        uniqueKeysWithValues: DiagnosticArea.allCases.map { ($0, Logger(subsystem: subsystem, category: $0.rawValue)) })

    /// The sink to pass to `DiagnosticLog(mirror:)`.
    static let sink: @Sendable (DiagnosticEvent, String) -> Void = { event, line in
        guard let logger = loggers[event.area] else { return }
        if event.level == .error {
            logger.error("\(line, privacy: .public)")
        } else {
            logger.info("\(line, privacy: .public)")
        }
    }
}
