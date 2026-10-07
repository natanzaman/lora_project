import Foundation
import XCTest
@testable import MeshKit

/// Many seeds of the 30 % loss soak, judged on the aggregate delivery rate.
///
/// Model of the policy (spec section 11, `DeliveryConfig` defaults) that the bound comes from:
/// - A text gets at most 5 attempts. The gap after attempt n is 20 s * 2^(n-1) * (1 +/- 0.25),
///   so 15-25, 30-50, 60-100 and 120-200 s, then a final 225-375 s wait for a receipt.
/// - The receiver queues a receipt for the first copy and flushes it at most 10 s after that
///   copy arrived (3 s debounce, 10 s cap), up to 10 per envelope. The mesh delivers at once,
///   so the receipt is on the air before the next attempt (>= 15 s later) or the verdict.
/// - A duplicate copy earns a re-receipt unless one was queued for that (sender, msgId) less
///   than 60 s before (the first copy's receipt does not count). With the gaps above the only
///   suppressed case is a re-receipt at attempt 2 followed by a duplicate at attempt 3
///   (30-50 s apart); 60-100 s gaps are allowed (an entry is pruned at exactly 60 s).
/// - Every copy (text or receipt envelope, per destination) is lost independently with
///   q = 0.3: the rule hashes (seed, sender, destination, content, occurrence).
/// A text is delivered iff some receipt for it arrives. Recursing over the 5 attempts with
/// state (copy already arrived?, attempt of the last re-receipt) gives
/// p = P(delivered) = 0.959877 per text (0.698 if re-receipts were never sent).
///
/// Margin: texts in one seed are correlated (receipts share envelopes), seeds are
/// independent. Whatever the correlation, a seed's delivery rate R_s (in [0, 1]) has
/// variance <= p(1 - p). Bernstein's inequality for the mean of n independent R_s:
/// P(mean <= p - t) <= exp(-n t^2 / (2 p(1-p) + 2t/3)). `margin` solves that for a false
/// failure probability of 1e-6 (t = 0.0995 for n = 200, so the bound is 0.860). The seeds
/// are fixed, so the outcome is too: the 1e-6 is the chance that a correct policy meets a
/// seed set that fails. If the observed rate lands far from p, fix the model, not the bound.
final class IntegrationSoakSweepTests: XCTestCase {
    static let modelDeliveryProbability = 0.959877

    static func margin(seeds n: Int, failureProbability: Double = 1e-6) -> Double {
        let p = modelDeliveryProbability
        let l = -log(failureProbability)
        let variance = p * (1 - p)
        let nn = Double(n)
        // n t^2 - (2/3) l t - 2 variance l = 0, positive root.
        return ((2.0 / 3.0) * l + ((4.0 / 9.0) * l * l + 8 * nn * variance * l).squareRoot()) / (2 * nn)
    }

    /// `MESHKIT_SOAK_SEEDS`: a count `N` (seeds 1...N), a range `A-B`, or a list `A,B,C`.
    static func seeds() -> [UInt64] {
        let fallback = Array(UInt64(1)...200)
        guard let raw = ProcessInfo.processInfo.environment["MESHKIT_SOAK_SEEDS"]?
            .trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return fallback }
        if raw.contains(",") { return raw.split(separator: ",").compactMap { UInt64($0.trimmingCharacters(in: .whitespaces)) } }
        let bounds = raw.split(separator: "-").compactMap { UInt64($0) }
        if bounds.count == 2, bounds[0] <= bounds[1] { return Array(bounds[0]...bounds[1]) }
        if bounds.count == 1, bounds[0] > 0 { return Array(1...bounds[0]) }
        return fallback
    }

    func testThirtyPercentLossAggregateDeliveryRate() async throws {
        let seeds = Self.seeds()
        let started = Date()

        // A seed run is a pure function of its seed only on `IntegrationSerialExecutor` (which
        // `IntegrationSoak.run` installs). `quiesce`'s timed fallback can call the mesh quiet
        // while a woken attempt or flush loop still waits for a thread; that loop then acts
        // after the clock jumped to the next event (about 1 seed run in 2000 alone, most
        // sweeps with five meshes per process under CPU load).
        var outcomes: [IntegrationSoakOutcome] = []
        for seed in seeds {
            // Same label as `IntegrationSoakTests`, so seeds 1-3 must reproduce their signatures.
            outcomes.append(try await IntegrationSoak.run(
                seed: seed, rule: IntegrationRules.randomLoss(0.3, seed: seed), perSide: 20, label: "loss30/\(seed)"))
        }
        let elapsed = Date().timeIntervalSince(started)

        for o in outcomes { IntegrationSoak.assertSound(o) }
        let delivered = outcomes.map(\.delivered).reduce(0, +)
        let total = outcomes.map(\.total).reduce(0, +)
        let rate = Double(delivered) / Double(max(1, total))
        let bound = Self.modelDeliveryProbability - Self.margin(seeds: outcomes.count)
        let low = outcomes.filter { $0.delivered < 30 }
        let sweepHash = IntegrationHash.combine(seed: 0, outcomes.map(\.signatureHash))
        print(String(
            format: "SWEEP seeds=%d texts=%d delivered=%d rate=%.4f bound=%.4f model=%.4f min=%d time=%.1fs hash=%@",
            outcomes.count, total, delivered, rate, bound, Self.modelDeliveryProbability,
            outcomes.map(\.delivered).min() ?? 0, elapsed, String(sweepHash, radix: 16)))
        for o in outcomes where o.seed <= 3 { print("SWEEP \(o.summary)") }
        // Reported, not failed: one seed below the per-test floor says something about the
        // policy's tail, not about a regression.
        for o in low { print("SWEEP below 30: seed=\(o.seed) delivered=\(o.delivered)") }
        XCTAssertEqual(outcomes.count, seeds.count)
        XCTAssertGreaterThanOrEqual(rate, bound, "aggregate delivery rate over \(outcomes.count) seeds")
    }
}
