import Foundation
import MeshProto
import XCTest
@testable import MeshKit
@testable import meshctl

/// Events through `DeliveryEngine` (spec 11, Events): tracked like texts with their own attempt cap,
/// expiry and queue limit, superseding by `ref` bytes, and receipted like texts when they come in.
final class DeliveryEventTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private var me: UInt32 { DeliveryHarness.me }
    private func inboundId(_ n: Int) -> UInt64 { 0x3300_0000_0000_0000 + UInt64(n) }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    private func sentEvents(_ h: DeliveryHarness) async -> [(msgId: UInt64, body: EventMessage)] {
        var out: [(msgId: UInt64, body: EventMessage)] = []
        for p in await h.sender.sent {
            if let o = try? h.open(p), case .event(let b) = o.body { out.append((o.msgId, b)) }
        }
        return out
    }

    private func eventPacket(from node: UInt32, _ event: EventMessage, id: UInt64) throws -> ReceivedPacket {
        let payload = try DeliveryHarness.sealEvent(event, from: node, msgId: id)
        return ReceivedPacket(from: node, payload: payload, hopLimit: 1, hopStart: 3)
    }

    private func outboundEvents(_ c: DeliveryCollector) async -> [OutboundMessage] {
        await c.items.compactMap { if case .record(.outbound(let m)) = $0, m.isEvent { return m } else { return nil } }
    }

    private func incomingEvents(_ c: DeliveryCollector) async -> [IncomingEvent] {
        await c.items.compactMap { if case .record(.incomingEvent(let e)) = $0 { return e } else { return nil } }
    }

    // MARK: Send

    func testEventWalksQueuedHandedDeliveredAsAnEventEnvelope() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let collector = await h.collect()
        let m = try await h.engine.send(event: .going, ref: "pin:7", etaMin: 15)
        XCTAssertEqual(m.state, .queued)
        XCTAssertEqual(m.text, "")
        XCTAssertEqual(m.sentAtMs, h.clock.nowMs())
        XCTAssertEqual(m.event, EventMessage(sentAtMs: h.clock.nowMs(), kind: .going, ref: "pin:7", etaMin: 15))

        // Persisted before anything else; listed with events, never with texts.
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.outbound.map(\.msgId), [m.msgId])
        XCTAssertEqual(snap?.outbound.first?.event, m.event)
        let texts = await h.engine.outbound()
        let events = await h.engine.outboundEvents()
        XCTAssertTrue(texts.isEmpty)
        XCTAssertEqual(events.map(\.msgId), [m.msgId])

        await h.sender.setState(.ready(myNodeNum: h.me))
        let sentOk = await h.waitSent(1)
        XCTAssertTrue(sentOk)
        let packet = await h.sender.sent[0]
        XCTAssertEqual(packet.portNum, MeshKit.privateAppPort)
        XCTAssertEqual(packet.to, MeshKit.broadcastNode)
        XCTAssertTrue(packet.wantAck)
        XCTAssertEqual(packet.hopLimit, 3)
        let opened = try h.open(packet)
        XCTAssertEqual(opened.msgId, m.msgId)
        XCTAssertEqual(opened.body, .event(EventMessage(sentAtMs: m.sentAtMs, kind: .going, ref: "pin:7", etaMin: 15)))

        let packetId = await h.sender.ids[0]
        await h.sender.emit(.handedToNode, packetId: packetId)
        let handed = await h.waitRecord(m.msgId) { $0.state == .handedToNode }
        XCTAssertTrue(handed)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let delivered = await h.record(m.msgId)
        XCTAssertEqual(delivered?.state, .delivered)
        XCTAssertEqual(delivered?.deliveredTo, [peerB])

        let seen = await eventually { await self.outboundEvents(collector).last?.state == .delivered }
        XCTAssertTrue(seen)
        var firstSeen: [DeliveryState] = []
        for s in await outboundEvents(collector).map(\.state) where !firstSeen.contains(s) { firstSeen.append(s) }
        XCTAssertEqual(firstSeen, [.queued, .handedToNode, .delivered])
        // Event records never come out as `.outbound`.
        let textUpdates = await collector.outboundCount
        XCTAssertEqual(textUpdates, 0)
        await h.engine.stop()
    }

    func testRetriesResendIdenticalBytesAndTheThirdAttemptIsTheLast() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(event: .here, ref: "poi:stage")
        // With J = 1: attempts at 0, 20 and 60 s, the failure at 140 s.
        for (n, wait) in [(1, Int64(20_000)), (2, 40_000)] {
            let ok = await h.waitSent(n)
            XCTAssertTrue(ok, "attempt \(n)")
            await h.parked()
            await h.advance(wait - 1)
            await h.settle()
            let early = await h.sender.sent.count
            XCTAssertEqual(early, n, "too early after attempt \(n)")
            await h.advance(1)
        }
        let third = await h.waitSent(3)
        XCTAssertTrue(third)
        let sent = await h.sender.sent
        XCTAssertEqual(sent[0].payload, sent[1].payload)
        XCTAssertEqual(sent[0].payload, sent[2].payload)
        await h.parked()
        await h.advance(79_999)
        await h.settle()
        let waiting = await h.record(m.msgId)
        XCTAssertEqual(waiting?.state, .queued)
        await h.advance(1)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .noReceipt }
        XCTAssertTrue(failed)
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 3)
        await h.engine.stop()
    }

    func testAReadEntryNamingAnEventCountsAsADeliveryReceiptOnly() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(event: .message, code: 3)
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [], reads: [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .delivered)
        XCTAssertEqual(rec?.recipients.first?.node, peerB)
        XCTAssertNotNil(rec?.recipients.first?.deliveredAtMs)
        XCTAssertNil(rec?.recipients.first?.readAtMs)
        await h.engine.stop()
    }

    func testABadBodyIsInvalidEventAndQueuesNothing() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let bad: [(EventKind, String?, UInt32?, UInt32?)] = [
            (.going, nil, nil, nil),            // GOING needs a ref
            (.going, "", nil, nil),             // "" is the absent ref
            (.message, "x", nil, nil),          // MESSAGE needs a code
            (.here, "x", nil, 5),               // HERE takes no eta
            (.sharingPaused, "x", nil, nil),    // sharing kinds carry no ref
            (.going, "a\u{7}b", nil, nil),      // control character
            (.going, "x", nil, 1_441),          // eta above 24 h
        ]
        for (kind, ref, code, eta) in bad {
            do {
                _ = try await h.engine.send(event: kind, ref: ref, code: code, etaMin: eta)
                XCTFail("expected invalidEvent for \(kind) \(String(describing: ref))")
            } catch {
                XCTAssertEqual(error as? DeliveryError, .invalidEvent(.invalidBody), "\(kind)")
            }
        }
        let events = await h.engine.outboundEvents()
        XCTAssertTrue(events.isEmpty)
        let snap = await h.store.snapshot()
        XCTAssertTrue(snap?.outbound.isEmpty ?? true)
        await h.engine.stop()
    }

    // MARK: Superseding

    func testAStatusSupersedesTheUnfinishedStatusOnTheSameRefOnly() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let collector = await h.collect()
        let goingX = try await h.engine.send(event: .going, ref: "X", etaMin: 10)
        let messageX = try await h.engine.send(event: .message, ref: "X", code: 1)
        // A MESSAGE never supersedes, even on the same ref.
        let afterMessage = await h.record(goingX.msgId)
        XCTAssertEqual(afterMessage?.state, .queued)
        let hereY = try await h.engine.send(event: .here, ref: "Y")
        let hereX = try await h.engine.send(event: .here, ref: "X")

        let superseded = await h.record(goingX.msgId)
        XCTAssertEqual(superseded?.state, .failed)
        XCTAssertEqual(superseded?.failure, .superseded)
        let message = await h.record(messageX.msgId)
        let other = await h.record(hereY.msgId)
        XCTAssertEqual(message?.state, .queued)
        XCTAssertEqual(other?.state, .queued)
        let stored = await h.store.snapshot()?.outbound.first { $0.msgId == goingX.msgId }
        XCTAssertEqual(stored?.failure, .superseded)
        let told = await eventually {
            await self.outboundEvents(collector).contains { $0.msgId == goingX.msgId && $0.failure == .superseded }
        }
        XCTAssertTrue(told)

        // Only the three live events go out; the superseded one is never written.
        await h.sender.setState(.ready(myNodeNum: h.me))
        let sent = await h.waitSent(3)
        XCTAssertTrue(sent)
        await h.settle()
        let ids = await sentEvents(h).map(\.msgId)
        XCTAssertEqual(ids, [messageX.msgId, hereY.msgId, hereX.msgId])

        // A late receipt still delivers a superseded event.
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [Receipt(fromNode: h.me, msgId: goingX.msgId)]))
        let late = await h.record(goingX.msgId)
        XCTAssertEqual(late?.state, .delivered)
        XCTAssertNil(late?.failure)
        await h.engine.stop()
    }

    func testANewMessageIsNeverSupersededAndSharingKindsSupersedeEachOther() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let message = try await h.engine.send(event: .message, ref: "X", code: 2)
        let paused = try await h.engine.send(event: .sharingPaused)
        _ = try await h.engine.send(event: .cleared, ref: "X")
        let resumed = try await h.engine.send(event: .sharingResumed)
        let m = await h.record(message.msgId)
        let p = await h.record(paused.msgId)
        let r = await h.record(resumed.msgId)
        XCTAssertEqual(m?.state, .queued)
        XCTAssertEqual(p?.failure, .superseded)
        XCTAssertEqual(r?.state, .queued)
        await h.engine.stop()
    }

    /// Spec 11: `ref` is compared byte for byte. Swift's `==` calls these two equal (canonical
    /// equivalence), the bytes differ, so the first must stay.
    func testSupersedingComparesRefBytesNotCanonicalEquivalence() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let nfd = "Cafe\u{301}"
        let nfc = "Caf\u{E9}"
        XCTAssertEqual(nfd, nfc)
        XCTAssertNotEqual(Array(nfd.utf8), Array(nfc.utf8))
        let first = try await h.engine.send(event: .going, ref: nfd)
        _ = try await h.engine.send(event: .going, ref: nfc)
        let rec = await h.record(first.msgId)
        XCTAssertEqual(rec?.state, .queued)
        XCTAssertNil(rec?.failure)
        // The same bytes do supersede.
        _ = try await h.engine.send(event: .here, ref: nfd)
        let now = await h.record(first.msgId)
        XCTAssertEqual(now?.failure, .superseded)
        await h.engine.stop()
    }

    /// A superseded event whose send is still waiting for a free node slot is never written: the
    /// wait is cancelled, and the superseding event goes out at once, not after the error pause.
    func testSupersedingCancelsASendStillWaitingForANodeSlot() async throws {
        let h = DeliveryHarness()
        let slow = SlotWaitingSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let nonces = h.nonces
        let engine = DeliveryEngine(
            cipher: h.cipher, sender: slow, store: h.store.store, clock: h.clock,
            random: { 0.5 }, nonceSource: { nonces.next() })
        await engine.start()
        let going = try await engine.send(event: .going, ref: "X")
        let waiting = await eventually { await slow.waiting == 1 }
        XCTAssertTrue(waiting)
        let here = try await engine.send(event: .here, ref: "X")
        let written = await eventually { await slow.sent.count == 1 }
        XCTAssertTrue(written)
        let slowSent = await slow.sent
        let packet = try XCTUnwrap(slowSent.first)
        let opened = try h.cipher.open(packet.payload, fromNode: DeliveryHarness.me)
        XCTAssertEqual(opened.msgId, here.msgId)
        let cancelled = await slow.cancelled
        XCTAssertEqual(cancelled, 1)
        let old = await engine.message(msgId: going.msgId)
        XCTAssertEqual(old?.failure, .superseded)
        await engine.stop()
    }

    /// Review fix 1: the superseded events are failed before the new event's save; when that save
    /// fails, memory must go back to what disk says (the old ones `queued`), or a relaunch would
    /// send a status memory thought was superseded.
    func testAFailedSaveOfTheSupersedingEventRestoresTheSupersededOnesToMatchDisk() async throws {
        let flaky = DeliveryFlakyStore()
        let h = DeliveryHarness(store: DeliveryStoreBox(custom: flaky))
        await h.startEngine()
        let collector = await h.collect()
        let going = try await h.engine.send(event: .going, ref: "X")
        let saved = await flaky.snapshot?.outbound.map(\.msgId)
        XCTAssertEqual(saved, [going.msgId])

        await flaky.setSavesFail(true)
        do {
            _ = try await h.engine.send(event: .here, ref: "X")
            XCTFail("expected storageFailed")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .storageFailed)
        }
        // Memory agrees with disk again: the older status is still queued.
        let restored = await h.record(going.msgId)
        XCTAssertEqual(restored?.state, .queued)
        XCTAssertNil(restored?.failure)
        let onDisk = await flaky.snapshot?.outbound.first { $0.msgId == going.msgId }
        XCTAssertEqual(onDisk?.state, .queued)
        XCTAssertEqual(restored, onDisk)
        // Subscribers saw it fail and then saw it restored.
        let states = await outboundEvents(collector).filter { $0.msgId == going.msgId }.map(\.state)
        XCTAssertEqual(states.last, .queued)
        XCTAssertTrue(states.contains(.failed), "\(states)")
        let here = await h.engine.outboundEvents().first { $0.msgId != going.msgId }
        XCTAssertEqual(here?.failure, .storageFailed)

        // A relaunch resumes exactly what memory showed, and sends the going event.
        let memory = await h.engine.outboundEvents()
        await flaky.setSavesFail(false)
        let ready = DeliveryFakeSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let engine = await h.restart(sender: ready)
        await engine.start()
        let resumed = await engine.outboundEvents()
        XCTAssertEqual(resumed, memory)
        let sent = await eventually { await ready.sent.count == 1 }
        XCTAssertTrue(sent)
        let readySent = await ready.sent
        let packet = try XCTUnwrap(readySent.first)
        XCTAssertEqual(try h.open(packet).msgId, going.msgId)
        await engine.stop()
    }

    /// Review fix 3: `send` returns the record as it is after the save, not the pre-save copy, so a
    /// caller whose event was superseded while its save waited sees `failed(superseded)`.
    func testSendReturnsTheRecordAsItIsAfterTheSave() async throws {
        let gated = GatedDeliveryStore()
        let h = DeliveryHarness(store: DeliveryStoreBox(custom: gated))
        await h.startEngine()
        async let a = h.engine.send(event: .going, ref: "X")
        let held = await eventually { await gated.waiting == 1 }
        XCTAssertTrue(held)
        async let b = h.engine.send(event: .here, ref: "X")
        let superseded = await h.waitRecord(DeliveryNonces.msgId(1)) { $0.failure == .superseded }
        XCTAssertTrue(superseded)
        await gated.release()
        let going = try await a
        let here = try await b
        XCTAssertEqual(going.msgId, DeliveryNonces.msgId(1))
        XCTAssertEqual(going.state, .failed)
        XCTAssertEqual(going.failure, .superseded)
        XCTAssertEqual(here.state, .queued)
        await h.engine.stop()
    }

    // MARK: Expiry and limits

    func testAnUnfinishedEventExpiresTwoHoursAfterItWasQueuedWhileATextLivesOn() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let event = try await h.engine.send(event: .going, ref: "pin:1")
        let text = try await h.engine.send(text: "still here")
        XCTAssertEqual(h.config.eventMaxAgeMs, 7_200_000)
        await h.parked()
        await h.advance(7_200_000 - 1)
        await h.settle()
        let notYet = await h.record(event.msgId)
        XCTAssertEqual(notYet?.state, .queued)
        await h.advance(1)
        let expired = await h.waitRecord(event.msgId) { $0.state == .failed && $0.failure == .expired }
        XCTAssertTrue(expired)
        let t = await h.record(text.msgId)
        XCTAssertEqual(t?.state, .queued)
        await h.engine.stop()
    }

    func testTheEventCapAndTheTextCapAreCountedApart() async throws {
        var cfg = DeliveryHarness.quietConfig
        XCTAssertEqual(cfg.maxOutboundEvents, 50)
        XCTAssertEqual(cfg.eventMaxAttempts, 3)
        cfg.maxOutboundEvents = 2
        cfg.maxOutbound = 2
        let h = DeliveryHarness(config: cfg)
        await h.startEngine()
        _ = try await h.engine.send(event: .going, ref: "a")
        _ = try await h.engine.send(event: .going, ref: "b")
        do {
            _ = try await h.engine.send(event: .message, code: 9)
            XCTFail("expected queueFull")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .queueFull)
        }
        // Full of events, texts still queue, up to their own cap.
        _ = try await h.engine.send(text: "one")
        _ = try await h.engine.send(text: "two")
        do {
            _ = try await h.engine.send(text: "three")
            XCTFail("expected queueFull")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .queueFull)
        }
        // Superseding runs before the cap: the third status on "a" is not the one too many.
        let here = try await h.engine.send(event: .here, ref: "a")
        XCTAssertEqual(here.state, .queued)
        let events = await h.engine.outboundEvents()
        XCTAssertEqual(events.filter { !$0.state.isTerminal }.count, 2)
        let texts = await h.engine.outbound()
        XCTAssertEqual(texts.count, 2)
        await h.engine.stop()
    }

    // MARK: Inbound

    func testAnInboundEventIsSurfacedOnceAndReceiptedLikeAText() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let event = EventMessage(sentAtMs: h.clock.nowMs() - 500, kind: .going, ref: "pin:7", etaMin: 20)
        let packet = try eventPacket(from: peerB, event, id: inboundId(1))
        await h.engine.handleInbound(packet)
        let got = await eventually { await self.incomingEvents(collector).count == 1 }
        XCTAssertTrue(got)
        let incoming = await incomingEvents(collector)
        XCTAssertEqual(incoming, [IncomingEvent(
            fromNode: peerB, msgId: inboundId(1), event: event, sentAtMs: event.sentAtMs,
            receivedAtMs: h.clock.nowMs(), hopsAway: 2)])
        let heard = await collector.memberHeard
        XCTAssertEqual(heard, [.memberHeard(node: peerB, atMs: h.clock.nowMs())])

        await h.parked()
        await h.advance(3_000)
        let flushed = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(flushed)
        let sentReceipts = await h.sentReceipts()
        let batch = try XCTUnwrap(sentReceipts.first?.batch)
        XCTAssertEqual(batch.receipts, [Receipt(fromNode: peerB, msgId: inboundId(1))])
        XCTAssertEqual(batch.reads, [])
        await h.engine.stop()
    }

    func testADuplicateEventIsReReceiptedAtMostOncePerTwentySeconds() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try eventPacket(
            from: peerB, EventMessage(sentAtMs: h.clock.nowMs(), kind: .here, ref: "poi:gate"), id: inboundId(2))
        await h.engine.handleInbound(packet)
        await h.parked()
        await h.advance(3_000)
        let first = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(first)
        let booked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(booked)

        // The sender retried: re-receipted, not surfaced again.
        await h.engine.handleInbound(packet)
        await h.parked()
        await h.advance(3_000)
        let second = await eventually { await h.sentReceipts().count == 2 }
        XCTAssertTrue(second)
        let rebooked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(rebooked)

        // Another copy within 20 s of the re-receipt is absorbed.
        await h.engine.handleInbound(packet)
        await h.settle()
        await h.advance(10_000)
        await h.settle()
        let receipts = await h.sentReceipts()
        XCTAssertEqual(receipts.count, 2)
        XCTAssertEqual(receipts.last?.batch.receipts, [Receipt(fromNode: peerB, msgId: inboundId(2))])
        XCTAssertTrue(receipts.allSatisfy { $0.batch.reads.isEmpty })
        let surfaced = await incomingEvents(collector)
        XCTAssertEqual(surfaced.count, 1)
        await h.engine.stop()
    }

    /// Review fix 2 (spec 11: a receiver MUST NOT send a read entry for an event): `markRead` on an
    /// event's pair records nothing and the re-receipt of that event is a receipt only.
    func testMarkReadOnAnEventsPairSendsNoReadEntryNotEvenInItsReReceipt() async throws {
        let h = await readyHarness()
        let packet = try eventPacket(
            from: peerB, EventMessage(sentAtMs: h.clock.nowMs(), kind: .here, ref: "poi:bar"), id: inboundId(3))
        await h.engine.handleInbound(packet)
        let outcome = await h.engine.markReadOutcome(
            fromNode: peerB, msgId: inboundId(3), receivedAtMs: h.clock.nowMs(), now: h.clock.nowMs())
        XCTAssertEqual(outcome, .notSent)
        await h.parked()
        await h.advance(3_000)
        let first = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(first)
        let batch = await h.sentReceipts().first?.batch
        XCTAssertEqual(batch?.receipts, [Receipt(fromNode: peerB, msgId: inboundId(3))])
        XCTAssertEqual(batch?.reads, [])
        let booked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(booked)

        // The sender retried: the re-receipt carries no read either.
        await h.engine.handleInbound(packet)
        await h.parked()
        await h.advance(3_000)
        let second = await eventually { await h.sentReceipts().count == 2 }
        XCTAssertTrue(second)
        let again = await h.sentReceipts().last?.batch
        XCTAssertEqual(again?.receipts, [Receipt(fromNode: peerB, msgId: inboundId(3))])
        XCTAssertEqual(again?.reads, [])
        let stored = await h.store.snapshot()
        XCTAssertEqual(stored?.readPairs, [])
        await h.engine.stop()
    }

    // MARK: Persistence

    func testAnEventRecordRoundTripsThroughTheFileStoreAndOldRecordsHaveNone() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshkit-events-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("delivery.json")
        let event = EventMessage(sentAtMs: 1_000, kind: .message, ref: "poi:bar", code: 12)
        let record = OutboundMessage(
            msgId: 9, payload: .event(event), sentAtMs: 1_000, nextAttemptAtMs: 1_000, updatedAtMs: 1_000,
            nonce: DeliveryNonces.nonce(forMsgId: 9))
        let store = FileDeliveryStore(url: url)
        try await store.save(DeliverySnapshot(outbound: [record]))
        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(raw.contains("\"version\":5"), raw)
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.outbound, [record])

        // A version 2 file (written before events) has no `event` key: its records are texts.
        let text = OutboundMessage(
            msgId: 10, text: "hi", sentAtMs: 1_000, updatedAtMs: 1_000, nonce: DeliveryNonces.nonce(forMsgId: 10))
        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(DeliverySnapshot(outbound: [text]))) as? [String: Any])
        root["version"] = 2
        let records = try XCTUnwrap(root["outbound"] as? [[String: Any]])
        XCTAssertNil(records.first?["event"])
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        let old = try await FileDeliveryStore(url: url).load()
        XCTAssertEqual(old?.version, 2)
        XCTAssertEqual(old?.outbound.first?.event, nil)
        XCTAssertEqual(old?.outbound.first?.text, "hi")
    }

    /// After a restart an event is resumed as an event: same nonce, same sealed body.
    func testAQueuedEventSurvivesARestartAndIsSealedAsAnEvent() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let m = try await h.engine.send(event: .checkedIn, ref: "pin:3")
        let ready = DeliveryFakeSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let engine = await h.restart(sender: ready)
        await engine.start()
        let resumed = await engine.outboundEvents()
        XCTAssertEqual(resumed.map(\.msgId), [m.msgId])
        let sent = await eventually { await ready.sent.count == 1 }
        XCTAssertTrue(sent)
        let readySent = await ready.sent
        let packet = try XCTUnwrap(readySent.first)
        let opened = try h.open(packet)
        XCTAssertEqual(opened.msgId, m.msgId)
        XCTAssertEqual(opened.body, .event(EventMessage(sentAtMs: m.sentAtMs, kind: .checkedIn, ref: "pin:3")))
        await engine.stop()
    }

    // MARK: Simulated node

    func testASimulatedFriendsEventReachesTheEngineOnceAndEarnsOneReceipt() async throws {
        let rig = await SimRig.make(.configured(SimRig.crewKey, blePin: SimRig.pin), crew: SimRig.crewKey)
        await rig.startAndWaitReady()
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: SimRig.crewKey), sender: rig.session, store: InMemoryDeliveryStore(),
            clock: rig.clock)
        await engine.start()
        let collector = DeliveryCollector()
        await collector.attach(await engine.updates())
        let friend = SimulatedNode.sampleFriends[0].nodeNum
        let msgId = try XCTUnwrap(rig.node.receiveEvent(
            from: friend, event: EventMessage(kind: .going, ref: "pin:9", etaMin: 5), copies: 2))
        let arrived = await eventually { rig.received.items.filter { $0.portNum == MeshKit.privateAppPort }.count >= 2 }
        XCTAssertTrue(arrived)
        for packet in rig.received.items { await engine.handleInbound(packet) }
        let surfaced = await eventually { await !self.incomingEvents(collector).isEmpty }
        XCTAssertTrue(surfaced)
        for _ in 0..<150 { await Task.yield() }
        let incoming = await incomingEvents(collector)
        XCTAssertEqual(incoming.map(\.msgId), [msgId])
        XCTAssertEqual(incoming.first?.fromNode, friend)
        XCTAssertEqual(incoming.first?.event, EventMessage(sentAtMs: rig.clock.nowMs(), kind: .going, ref: "pin:9", etaMin: 5))

        // The phone's receipt reaches the node (sealed with the node's number).
        let cipher = CrewCipher(crewKey: SimRig.crewKey)
        let receipted = await eventually {
            await rig.clock.advance(byMs: 1_000)
            return rig.node.packets(port: .privateApp).contains { packet in
                guard case .decoded(let data)? = packet.payloadVariant,
                      let opened = try? cipher.open(data.payload, fromNode: SimulatedNode.ownNodeNum),
                      case .receipts(let batch) = opened.body else { return false }
                return batch.receipts.contains(Receipt(fromNode: friend, msgId: msgId))
            }
        }
        XCTAssertTrue(receipted)
        // A sealing failure is nil, never a packet.
        XCTAssertNil(rig.node.receiveEvent(from: friend, event: EventMessage(kind: .going)))
        await engine.stop()
        await rig.stop()
    }

    /// Review fix 4: with `autoReceipts` the simulated friends receipt the phone's event like a
    /// text, but never read it and never answer it with the scripted reply.
    func testSimulatedFriendsReceiptThePhonesEventWithoutAReadOrAScriptedReply() async throws {
        let rig = await SimRig.make(.configured(SimRig.crewKey, blePin: SimRig.pin), crew: SimRig.crewKey)
        rig.node.autoReceipts = true
        rig.node.receiptDelayMs = 1_500
        rig.node.readDelayMs = 1_000
        rig.node.replyToFirstText = "on my way too"
        await rig.startAndWaitReady()
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: SimRig.crewKey), sender: rig.session, store: InMemoryDeliveryStore(),
            clock: rig.clock)
        await engine.start()
        let collector = DeliveryCollector()
        await collector.attach(await engine.updates())
        let received = rig.received
        let pumped = DeliveryBox<Int>(0)
        let pump = Task {
            while !Task.isCancelled {
                let items = received.items
                while pumped.value < items.count {
                    await engine.handleInbound(items[pumped.value])
                    pumped.value += 1
                }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        let event = try await engine.send(event: .going, ref: "pin:4", etaMin: 10)
        let delivered = await rig.drive { await engine.message(msgId: event.msgId)?.deliveredTo.count == 2 }
        XCTAssertTrue(delivered)
        let record = await engine.message(msgId: event.msgId)
        XCTAssertEqual(record?.state, .delivered)
        XCTAssertEqual(Set(record?.deliveredTo ?? []), Set(SimulatedNode.sampleFriends.map(\.nodeNum)))

        // Well past the read delay: no read entry and no reply ever came.
        for _ in 0..<40 {
            await rig.clock.advance(byMs: 500)
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let reads = await collector.items.compactMap { update -> Int? in
            if case .receiptsReceived(_, _, _, let reads) = update { return reads.count }
            return nil
        }
        XCTAssertFalse(reads.isEmpty)
        XCTAssertEqual(reads.reduce(0, +), 0, "a read entry arrived for an event")
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty, "a scripted reply answered an event")
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    // MARK: meshctl watch

    func testWatchPrintsAnEventsRefCodeAndEta() throws {
        let going = EventMessage(sentAtMs: 5, kind: .going, ref: "pin:7", etaMin: 15)
        let line = CLIFormat.deliveryLine(.record(.incomingEvent(IncomingEvent(
            fromNode: peerB, msgId: 1, event: going, sentAtMs: 5, receivedAtMs: 6))))
        XCTAssertTrue(line.contains("kind GOING ref \"pin:7\" eta_min 15"), line)
        let json = CLIFormat.deliveryJSON(.record(.incomingEvent(IncomingEvent(
            fromNode: peerB, msgId: 1, event: going, sentAtMs: 5, receivedAtMs: 6))), nowMs: 7)
        XCTAssertEqual(json["kind"] as? String, "GOING")
        XCTAssertEqual(json["ref"] as? String, "pin:7")
        XCTAssertEqual(json["eta_min"] as? Int, 15)

        let message = EventMessage(sentAtMs: 5, kind: .message, ref: "poi:bar", code: 42)
        let envelope = try DeliveryHarness.sealEvent(message, from: peerB, msgId: 3)
        let summary = try XCTUnwrap(CLIFormat.envelopeSummary(envelope, from: peerB, cipher: CrewCipher(crewKey: DeliveryHarness.testKey)))
        XCTAssertTrue(summary.contains("kind MESSAGE ref \"poi:bar\" code 42"), summary)
    }

    /// One `.record(.outbound)` case for both kinds: the payload picks the line and the JSON tag.
    func testWatchTellsAnOutboundEventFromAnOutboundText() {
        let event = OutboundMessage(
            msgId: 1, payload: .event(EventMessage(sentAtMs: 5, kind: .going, ref: "pin:7")), sentAtMs: 5)
        let text = OutboundMessage(msgId: 2, text: "hi", sentAtMs: 5)
        let eventLine = CLIFormat.deliveryLine(.record(.outbound(event)))
        XCTAssertTrue(eventLine.hasPrefix("outbound event "), eventLine)
        XCTAssertTrue(eventLine.contains("kind GOING ref \"pin:7\""), eventLine)
        let textLine = CLIFormat.deliveryLine(.record(.outbound(text)))
        XCTAssertTrue(textLine.hasPrefix("outbound "), textLine)
        XCTAssertFalse(textLine.hasPrefix("outbound event"), textLine)
        XCTAssertEqual(CLIFormat.deliveryJSON(.record(.outbound(event)), nowMs: 7)["event"] as? String, "outboundEvent")
        XCTAssertEqual(CLIFormat.deliveryJSON(.record(.outbound(event)), nowMs: 7)["kind"] as? String, "GOING")
        XCTAssertEqual(CLIFormat.deliveryJSON(.record(.outbound(text)), nowMs: 7)["event"] as? String, "outbound")
    }
}

/// A store whose saves wait on a gate until `release()`; loads answer at once.
actor GatedDeliveryStore: DeliveryStore {
    private(set) var snapshot: DeliverySnapshot?
    /// Saves suspended on the gate right now.
    private(set) var waiting = 0
    private var held = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func load() async throws -> DeliverySnapshot? { snapshot }

    func save(_ snapshot: DeliverySnapshot) async throws {
        if held {
            waiting += 1
            await withCheckedContinuation { waiters.append($0) }
            waiting -= 1
        }
        self.snapshot = snapshot
    }

    func release() {
        held = false
        let resumed = waiters
        waiters = []
        for c in resumed { c.resume() }
    }
}

/// A sender whose FIRST write waits for a free node slot until it is cancelled (it never frees
/// up), like `Session.send` on a full node; later writes go straight out.
actor SlotWaitingSender: PacketSender {
    private(set) var sent: [OutgoingPacket] = []
    private(set) var waiting = 0
    private(set) var cancelled = 0
    private let state: PacketSenderState
    private var holdNext = true
    private var nextId: UInt32 = 500
    private var waiter: CheckedContinuation<Void, Never>?

    init(state: PacketSenderState) { self.state = state }

    func requireCrew(_ crewKey: CrewKey?) async {}
    func requireGate(_ identity: SendGateIdentity) async {}
    func sendRefusal(for packet: OutgoingPacket) async -> PacketSendError? { nil }

    func events() -> AsyncStream<PacketSenderEvent> {
        let (stream, continuation) = AsyncStream<PacketSenderEvent>.makeStream()
        continuation.yield(.state(state))
        return stream
    }

    func send(_ packet: OutgoingPacket) async throws -> UInt32 {
        if holdNext {
            holdNext = false
            waiting += 1
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled { c.resume() } else { waiter = c }
                }
            } onCancel: {
                Task { await self.release() }
            }
            waiting -= 1
            cancelled += 1
            throw CancellationError()
        }
        sent.append(packet)
        nextId += 1
        return nextId
    }

    private func release() {
        waiter?.resume()
        waiter = nil
    }
}
