# Phase 4c: spec 11 checklist (P1 to P30) mapped to tests (4c chat 2)

Properties are in `phase4c-S-checklist.md`. Test files are under `Tests/MeshKitTests/Delivery/` unless named. "Added" = written in 4c chat 2 (fix set F1, `DeliveryReceiptChecklistTests.swift`). Every property now has at least one test; none needs a vector (section 11 has no vectors).

| P | Test(s) |
|---|---------|
| P1 | `DeliveryPolicyTests.testBurstOfDuplicatesEarnsOneReReceiptThenAnotherAfterTheInterval`; `DeliveryReReceiptLimitTests.testADuplicateAt19999MsIsAbsorbedAndAt20000MsIsReReceipted` |
| P2 | `DeliveryReReceiptLimitTests.testADuplicateAt19999Ms...`; `DeliveryReadReceiptTests.testAReReceiptOfAReadTextGoesOutInBothListsAndTheTwentySecondLimitStillApplies` |
| P3 | `DeliveryPolicyTests.testFirstReceiptDoesNotCountAgainstTheLimit` |
| P4 | `DeliveryInboundTests.testDuplicateTextIsNotSurfacedTwiceButEarnsAnotherReceipt`; `DeliveryReceiptEventsTests.testNoReceivedEventForADuplicateOrADroppedEnvelope` |
| P5 | added `testP5ADuplicateMatchingAPendingEntryRestartsTheDebounceAndStartsNoClock`; `DeliveryPolicyTests.testDuplicateWhileStillPendingIsNotAddedTwiceAndKeepsTheReReceipt`; `DeliveryReReceiptLimitTests.testADuplicateMeetingAPendingReadOnlyEntryStartsNoClock` |
| P6 | added `testP6ADuplicateAbsorbedByTheTwentySecondLimitRestartsNoTimer` |
| P7 | `DeliveryReadReceiptTests.testAReReceiptOfAReadTextGoesOutInBothListsAndTheTwentySecondLimitStillApplies`, `testADuplicateMeetingAPendingReadOnlyEntryAddsTheReceiptToIt` |
| P8 | `DeliveryReReceiptLimitTests.testEveryEventRetryIsReceiptedAtBothEndsOfTheJitter`; `DeliveryEventTests.testMarkReadOnAnEventsPairSendsNoReadEntryNotEvenInItsReReceipt`; added `testP8ARestoredEventReceiptNeverGetsAReadEntry` |
| P9 | `DeliveryReReceiptLimitTests.testEveryTextRetryFromTheSecondToTheFifthIsReceiptedAtTheShortestSchedule`, `...AtTheLongestSchedule`, `testEveryEventRetryIsReceiptedAtBothEndsOfTheJitter` |
| P10 | `DeliveryReceiptRefusalTests.testARefusedEnvelopeKeepsItsEntriesAndIsSealedAfreshAfterTheHoldOff` |
| P11 | `DeliveryReceiptRefusalTests.testTooLargeDropsTheEntriesAndStartsNoHoldOff` (res 7 maps to `.tooLarge`, `SessionSendTests`), `testAnEnvelopeTheNodeTookIsDoneWithEvenIfARefusalFollows`, `testARoutingFailureChangesNothingAndARefusalAfterItStillRestores`, `testTheWaitForTheAnswerLastsFifteenSecondsAfterTheWrite` |
| P12 | added `testP12ARefusalForAPacketIdNoEnvelopeHasChangesNothing` |
| P13 | `DeliveryReceiptRefusalTests.testARefusedEnvelopeKeepsItsEntries...`, `testAnEntryWhoseThirtyMinutesHavePassedAtTheRefusalIsDropped`, `testAPairAlreadyPendingKeepsItsOwnEntryAndAge`; read-carries-receipt-age covered by the existing read-receipt age test |
| P14 | `DeliveryReceiptRefusalTests.testAPairAlreadyPendingKeepsItsOwnEntryAndAge` |
| P15 | `DeliveryReceiptRefusalTests.testTheHoldOffIsTenSecondsTimesAJitterDrawnForEachRefusal`, `testTheHoldOffHoldsNewArrivalsThenFlushesEverythingAtOnce`, `testARefusalThatRestoresNothingStillFlushesAtTheEndOfItsHoldOff` (R1-1) |
| P16 | `DeliveryReceiptRefusalTests.testARefusedEnvelopeKeepsItsEntriesAndIsSealedAfreshAfterTheHoldOff` (new nonce); added `testP16ARestoredEntryIsSealedUnderTheCurrentNodeNumberWithAFreshPacketId` |
| P17 | `DeliveryInboundTests.testMoreThanTenReceiptsSplitIntoOrderedEnvelopes`; `DeliveryReceiptRefusalTests.testTwelveEntriesAtTheEndOfTheHoldOffGoOutAsTenAndTwoAtOnce`; `DeliveryReadReceiptTests.testTwelveMixedPendingEntriesFlushAsTenAndTwoKeepingTheirKind` |
| P18 | `DeliveryReceiptRefusalTests.testRestoringLeavesTheReReceiptClockAlone` |
| P19 | `DeliveryReceiptRefusalTests.testTheWaitForTheAnswerLastsFifteenSecondsAfterTheWrite` |
| P20 | same; `testARefusalAfterTheLinkWasLostIsIgnored` |
| P21 | `DeliveryRestartTests.testAReceiptsBatchHeldByARestartingNodeKeepsItsEntries`; `DeliveryGateTests.testAGatedReceiptsBatchIsNotSealedAndKeepsItsEntries`, `testAReceiptsBatchRefusedAsNotCrewChannelIsDroppedWithItsEntries`; added `testP21ABatchTheClientRefusesKeepsItsEntriesAndWritesNothing` (nodeRestarting, no free slot) |
| P22 | `DeliveryReceiptRefusalTests.testTextRefusalsAreUnchanged` |
| P23 | `DeliveryReceiptRefusalTests.testOnlyTheFirstRefusalOfAnEnvelopeCounts`; added `testP23ARoutingReplyAfterTheRefusalRestoresAndDropsNothing` |
| P24 | `DeliveryReceiptRefusalTests.testWithReadsOffARestoredReadIsDroppedAndItsReceiptKept` |
| P25 | `DeliveryReceiptRefusalTests.testARestoredReceiptAndThePendingReadOfItsPairGoInOneEnvelope`; `DeliveryReadReceiptTests.testSixUpgradedPairsGoOutAsTwoEnvelopesAndNoPairIsSplit`, `testAReadAfterTheFlushQueuesOneReadAndNeverASecond` |
| P26 | `DeliveryInboundTests.testFlushesAfterDebounceWithCorrectEnvelope`, `testEachArrivalRestartsTheDebounce`, `testMaxDelayCapsTheDebounceFromTheFirstArrival`; `DeliveryReceiptRefusalTests.testTheHoldOffHoldsNewArrivalsThenFlushesEverythingAtOnce` |
| P27 | `DeliveryReceiptRefusalTests.testARefusalAfterTheLinkWasLostIsIgnored` |
| P28 | `DeliveryReceiptRefusalTests.testAPairCarriedByALaterEnvelopeIsNotRestoredByALateRefusal` |
| P29 | `DeliveryInboundTests.testStaleAndFutureAreDroppedWithoutReceipt`; `DeliveryPolicyTests.testOnlyTextDuplicatesAreReReceipted`, `testAuthenticEnvelopeWithABadBodyEarnsNoReceiptAndLeavesTheWindowAlone`; `IntegrationScenarioTests.testPeerWithAnotherCrewKeyDropsTheTextAndSendsNoReceipt` |
| P30 | `DeliveryReceiptRefusalTests.testAnEntryWhoseThirtyMinutesHavePassedAtTheRefusalIsDropped` |

Gaps left: none. Partly covered: P29's "Receipts or roster envelope earns no receipt" rests on `testOnlyTextDuplicatesAreReReceipted` and the inbound kind switch, not a dedicated roster test.
