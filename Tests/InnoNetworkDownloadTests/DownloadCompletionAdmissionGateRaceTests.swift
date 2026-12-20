import Foundation
import Testing

@testable import InnoNetworkDownload

@Suite("Download completion admission gate races")
struct DownloadCompletionAdmissionGateRaceTests {
    @Test("A journal established during staging wins a concurrent cancel")
    func journalWinsConcurrentCancel() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "stage-vs-cancel-\(UUID().uuidString)"

        #expect(gate.beginStaging(taskID: taskID))
        async let cancelWasAdmitted = gate.claimDestructiveLifecycle(taskID: taskID)

        gate.finishStaging(taskID: taskID, journaled: true)

        #expect(await cancelWasAdmitted == false)
        #expect(await gate.hasJournalAfterStaging(taskID: taskID))
        #expect(gate.beginStaging(taskID: taskID) == false)

        gate.release(taskID: taskID)
        gate.openAttempt(taskID: taskID, taskIdentifier: 2)
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 2))
        gate.finishStaging(
            taskID: taskID,
            taskIdentifier: 2,
            journaled: false
        )
    }

    @Test("A failed stage admits every concurrent shutdown claim and closes later staging")
    func failedStageAdmitsConcurrentShutdownClaims() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "stage-vs-shutdown-\(UUID().uuidString)"

        #expect(gate.beginStaging(taskID: taskID))
        let claims = Task {
            await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
                for _ in 0..<16 {
                    group.addTask {
                        await gate.claimDestructiveLifecycle(taskID: taskID)
                    }
                }

                var results: [Bool] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }
        }

        gate.finishStaging(taskID: taskID, journaled: false)

        let results = await claims.value
        #expect(results.count == 16)
        #expect(results.allSatisfy { $0 })
        #expect(await gate.hasJournalAfterStaging(taskID: taskID) == false)
        #expect(gate.beginStaging(taskID: taskID) == false)
    }

    @Test("A staged journal rejects every concurrent cancel-all claim")
    func journalRejectsConcurrentCancelAllClaims() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "stage-vs-cancel-all-\(UUID().uuidString)"

        #expect(gate.beginStaging(taskID: taskID))
        let claims = Task {
            await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
                for _ in 0..<16 {
                    group.addTask {
                        await gate.claimDestructiveLifecycle(taskID: taskID)
                    }
                }

                var results: [Bool] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }
        }

        gate.finishStaging(taskID: taskID, journaled: true)

        let results = await claims.value
        #expect(results.count == 16)
        #expect(results.allSatisfy { !$0 })
        #expect(await gate.hasJournalAfterStaging(taskID: taskID))
    }

    @Test("Opening a retry attempt never reopens the retired attempt")
    func retryAttemptDoesNotReopenRetiredAttempt() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "attempt-generation-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 101)

        #expect(await gate.claimDestructiveLifecycle(taskID: taskID))
        gate.openAttempt(taskID: taskID, taskIdentifier: 202)

        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 101) == false)
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 202))
        gate.finishStaging(
            taskID: taskID,
            taskIdentifier: 202,
            journaled: false
        )
    }

    // MARK: - Watchdog reservations

    @Test("A reserved attempt still stages its completion, and the reservation can no longer commit")
    func reservedAttemptStagesAndCommitFails() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-vs-stage-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7))
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 7) == false)
        gate.finishStaging(taskID: taskID, taskIdentifier: 7, journaled: true)
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 7) == false)
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)

        #expect(await gate.hasJournalAfterStaging(taskID: taskID))
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7) == false)
    }

    @Test("A committed reservation refuses the attempt and every attempt never opened")
    func committedReservationClosesAttempt() {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-commit-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 7))
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)

        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7) == false)
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 8) == false)
        // A newer attempt that was opened keeps its own admission.
        gate.openAttempt(taskID: taskID, taskIdentifier: 9)
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 9))
        gate.finishStaging(taskID: taskID, taskIdentifier: 9, journaled: false)
    }

    @Test(
        "A released reservation restores the admission the attempt had",
        arguments: [true, false]
    )
    func releasedReservationRestoresAdmission(explicitlyOpened: Bool) {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-release-\(UUID().uuidString)"
        if explicitlyOpened {
            gate.openAttempt(taskID: taskID, taskIdentifier: 7)
        }

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        // Only one sweep holds a reservation at a time.
        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7) == false)
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)

        // Another attempt's committed cancellation closes the attempts never
        // opened, while an explicitly opened one keeps its admission.
        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 8))
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 8))
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7) == explicitlyOpened)
        if explicitlyOpened {
            gate.finishStaging(taskID: taskID, taskIdentifier: 7, journaled: false)
        }
    }

    @Test("A released reservation of an attempt never opened leaves it admitted")
    func releasedUnknownAttemptStaysAdmitted() {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-release-unknown-\(UUID().uuidString)"

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)

        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7))
        gate.finishStaging(taskID: taskID, taskIdentifier: 7, journaled: false)
    }

    @Test("A destructive claim during a reservation wins over the watchdog")
    func claimDuringReservationWins() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-vs-claim-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        #expect(await gate.claimDestructiveLifecycle(taskID: taskID))
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)

        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7) == false)
    }

    @Test("A reservation that another command's claim ended can no longer commit")
    func claimEndsReservation() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-claim-commit-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        #expect(await gate.claimDestructiveLifecycle(taskID: taskID))
        // The claim closed the attempt for its own command, a pause or a
        // cancel, which now owns it. The watchdog must not take that closed
        // admission for its own commit.
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 7) == false)
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)

        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7) == false)
    }

    @Test("A reservation whose completion staged without a journal can no longer commit")
    func failedStageEndsReservation() {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-failed-stage-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7))
        gate.finishStaging(taskID: taskID, taskIdentifier: 7, journaled: false)
        // The attempt delivered its outcome while it was reserved; that
        // outcome, not the watchdog, settles the task.
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 7) == false)
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)
    }

    @Test("An attempt closed before the reservation still commits, as it has nothing to protect")
    func closedAttemptCommits() async {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-closed-attempt-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)
        #expect(await gate.claimDestructiveLifecycle(taskID: taskID))

        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7))
        #expect(gate.commitReservation(taskID: taskID, taskIdentifier: 7))
        gate.releaseReservation(taskID: taskID, taskIdentifier: 7)
        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7) == false)
    }

    @Test("A journal or a stage in progress refuses the reservation")
    func journalOrStagingRefusesReservation() {
        let gate = DownloadCompletionAdmissionGate()
        let taskID = "reserve-refused-\(UUID().uuidString)"
        gate.openAttempt(taskID: taskID, taskIdentifier: 7)

        #expect(gate.beginStaging(taskID: taskID, taskIdentifier: 7))
        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7) == false)
        gate.finishStaging(taskID: taskID, taskIdentifier: 7, journaled: true)
        #expect(gate.reserveAttempt(taskID: taskID, taskIdentifier: 7) == false)
    }

    @Test("Forgetting a task drops its admission state unless a stage, journal or claim still needs it")
    func forgettingDropsOnlyIdleState() async {
        let gate = DownloadCompletionAdmissionGate()
        let retired = "forget-retired-\(UUID().uuidString)"
        let other = "forget-other-\(UUID().uuidString)"
        for taskID in [retired, other] {
            gate.openAttempt(taskID: taskID, taskIdentifier: 7)
            #expect(await gate.claimDestructiveLifecycle(taskID: taskID))
        }
        gate.forget(taskID: retired)
        #expect(gate.tracksAdmission(taskID: retired) == false)
        // The other task still refuses its retired attempt.
        #expect(gate.tracksAdmission(taskID: other))
        #expect(gate.beginStaging(taskID: other, taskIdentifier: 7) == false)

        // A completion being staged keeps the task, and so does its journal.
        let staging = "forget-staging-\(UUID().uuidString)"
        gate.openAttempt(taskID: staging, taskIdentifier: 8)
        #expect(gate.beginStaging(taskID: staging, taskIdentifier: 8))
        gate.forget(taskID: staging)
        #expect(gate.tracksAdmission(taskID: staging))
        gate.finishStaging(taskID: staging, taskIdentifier: 8, journaled: true)
        gate.forget(taskID: staging)
        #expect(gate.tracksAdmission(taskID: staging))
        gate.release(taskID: staging)
        gate.forget(taskID: staging)
        #expect(gate.tracksAdmission(taskID: staging) == false)
    }

    @Test("Retiring a delivered attempt drops that closed attempt and nothing else")
    func retiringDeliveredAttemptDropsOnlyThatAttempt() async {
        let gate = DownloadCompletionAdmissionGate()
        // A late completion of a forgotten task is recorded again when it is
        // admitted, and retiring the attempt clears that record.
        let forgotten = "retire-forgotten-\(UUID().uuidString)"
        gate.openAttempt(taskID: forgotten, taskIdentifier: 7)
        #expect(await gate.claimDestructiveLifecycle(taskID: forgotten))
        gate.forget(taskID: forgotten)
        #expect(gate.beginStaging(taskID: forgotten, taskIdentifier: 7))
        gate.finishStaging(taskID: forgotten, taskIdentifier: 7, journaled: true)
        gate.release(taskID: forgotten)
        #expect(gate.tracksAdmission(taskID: forgotten))
        gate.retireDeliveredAttempt(taskID: forgotten, taskIdentifier: 7)
        #expect(gate.tracksAdmission(taskID: forgotten) == false)

        // A task the gate still tracks keeps refusing unknown attempts and
        // keeps its other attempts.
        let tracked = "retire-tracked-\(UUID().uuidString)"
        gate.openAttempt(taskID: tracked, taskIdentifier: 7)
        gate.openAttempt(taskID: tracked, taskIdentifier: 8)
        #expect(await gate.claimDestructiveLifecycle(taskID: tracked))
        gate.retireDeliveredAttempt(taskID: tracked, taskIdentifier: 7)
        #expect(gate.tracksAdmission(taskID: tracked))
        #expect(gate.beginStaging(taskID: tracked, taskIdentifier: 7) == false)
        #expect(gate.beginStaging(taskID: tracked, taskIdentifier: 8) == false)

        // A stage in progress stays, so finishing it still records its journal.
        let staging = "retire-staging-\(UUID().uuidString)"
        gate.openAttempt(taskID: staging, taskIdentifier: 9)
        #expect(gate.beginStaging(taskID: staging, taskIdentifier: 9))
        gate.retireDeliveredAttempt(taskID: staging, taskIdentifier: 9)
        gate.finishStaging(taskID: staging, taskIdentifier: 9, journaled: true)
        #expect(gate.beginStaging(taskID: staging, taskIdentifier: 10) == false)
    }

    @Test("Retiring a delivered attempt drops one that is still open or reserved")
    func retiringDeliveredAttemptDropsOpenAndReservedAttempts() {
        let gate = DownloadCompletionAdmissionGate()
        // A start that raced the end of its task opens its attempt after the
        // gate forgot the task. No lifecycle command closes that attempt any
        // more, and it delivers nothing but its cancellation.
        let opened = "retire-open-\(UUID().uuidString)"
        gate.openAttempt(taskID: opened, taskIdentifier: 7)
        #expect(gate.tracksAdmission(taskID: opened))
        gate.retireDeliveredAttempt(taskID: opened, taskIdentifier: 7)
        #expect(gate.tracksAdmission(taskID: opened) == false)

        // The watchdog may hold a reservation on such an attempt. The
        // reservation stays held, but the delivered completion owns the
        // attempt now: the reservation no longer commits, and the watchdog's
        // release drops it without recording the attempt again.
        let reserved = "retire-reserved-\(UUID().uuidString)"
        gate.openAttempt(taskID: reserved, taskIdentifier: 8)
        #expect(gate.reserveAttempt(taskID: reserved, taskIdentifier: 8))
        gate.retireDeliveredAttempt(taskID: reserved, taskIdentifier: 8)
        #expect(gate.tracksAdmission(taskID: reserved) == false)
        #expect(gate.commitReservation(taskID: reserved, taskIdentifier: 8) == false)
        gate.releaseReservation(taskID: reserved, taskIdentifier: 8)
        #expect(gate.tracksAdmission(taskID: reserved) == false)

        // Only that attempt goes: the task's other open attempt still
        // delivers its file.
        let other = "retire-sibling-\(UUID().uuidString)"
        gate.openAttempt(taskID: other, taskIdentifier: 9)
        gate.openAttempt(taskID: other, taskIdentifier: 10)
        gate.retireDeliveredAttempt(taskID: other, taskIdentifier: 9)
        #expect(gate.beginStaging(taskID: other, taskIdentifier: 10))
    }

    @Test("A reservation retired with its attempt cannot commit on a task that refuses unknown attempts")
    func retiredReservationCannotCommit() async {
        let gate = DownloadCompletionAdmissionGate()
        // An earlier command closed the task's unknown attempts, a later
        // start opened this one, and the watchdog reserved it.
        let reopened = "retire-reserved-after-claim-\(UUID().uuidString)"
        #expect(await gate.claimDestructiveLifecycle(taskID: reopened))
        gate.openAttempt(taskID: reopened, taskIdentifier: 7)
        #expect(gate.reserveAttempt(taskID: reopened, taskIdentifier: 7))
        gate.retireDeliveredAttempt(taskID: reopened, taskIdentifier: 7)
        // The attempt is gone, and a missing attempt of such a task reads as
        // one closed before it was reserved, which commits. The reservation
        // still held tells the two apart.
        #expect(gate.commitReservation(taskID: reopened, taskIdentifier: 7) == false)
        gate.releaseReservation(taskID: reopened, taskIdentifier: 7)

        // A command's claim closed the reserved attempt before it delivered.
        let claimed = "retire-reserved-then-claimed-\(UUID().uuidString)"
        gate.openAttempt(taskID: claimed, taskIdentifier: 8)
        #expect(gate.reserveAttempt(taskID: claimed, taskIdentifier: 8))
        #expect(await gate.claimDestructiveLifecycle(taskID: claimed))
        gate.retireDeliveredAttempt(taskID: claimed, taskIdentifier: 8)
        #expect(gate.commitReservation(taskID: claimed, taskIdentifier: 8) == false)
        gate.releaseReservation(taskID: claimed, taskIdentifier: 8)

        // The release ended the reservation. A later sweep finds an attempt
        // that has nothing left to protect, and commits.
        #expect(gate.reserveAttempt(taskID: claimed, taskIdentifier: 8))
        #expect(gate.commitReservation(taskID: claimed, taskIdentifier: 8))
    }

    @Test("A held reservation refuses another sweep after its attempt was closed or retired")
    func heldReservationRefusesAnotherSweep() async {
        let gate = DownloadCompletionAdmissionGate()
        let closed = "reserve-held-closed-\(UUID().uuidString)"
        gate.openAttempt(taskID: closed, taskIdentifier: 7)
        #expect(gate.reserveAttempt(taskID: closed, taskIdentifier: 7))
        #expect(await gate.claimDestructiveLifecycle(taskID: closed))
        // The closed attempt alone would let another sweep reserve it and
        // then release it, and the first sweep would commit an attempt that
        // the command's claim owns.
        #expect(gate.reserveAttempt(taskID: closed, taskIdentifier: 7) == false)
        #expect(gate.commitReservation(taskID: closed, taskIdentifier: 7) == false)
        gate.releaseReservation(taskID: closed, taskIdentifier: 7)

        let retired = "reserve-held-retired-\(UUID().uuidString)"
        #expect(await gate.claimDestructiveLifecycle(taskID: retired))
        gate.openAttempt(taskID: retired, taskIdentifier: 8)
        #expect(gate.reserveAttempt(taskID: retired, taskIdentifier: 8))
        gate.retireDeliveredAttempt(taskID: retired, taskIdentifier: 8)
        #expect(gate.reserveAttempt(taskID: retired, taskIdentifier: 8) == false)
        #expect(gate.commitReservation(taskID: retired, taskIdentifier: 8) == false)
        gate.releaseReservation(taskID: retired, taskIdentifier: 8)
    }
}
