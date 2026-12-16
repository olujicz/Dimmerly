//
//  StandbyReviewFixTests.swift
//  DimmerlyTests
//

import AppKit
import CoreGraphics
@testable import Dimmerly
import Foundation
import SwiftUI
import Testing

#if !APPSTORE

    /// Fixes from the independent review of the first standby release build.
    @MainActor
    struct StandbyReviewFixTests {
        private func settings(standby: Bool) throws -> AppSettings {
            let defaults = try #require(UserDefaults(suiteName: "StandbyReview-\(UUID().uuidString)"))
            let settings = AppSettings(defaults: defaults)
            settings.preventScreenLock = false
            settings.ddcEnabled = true
            settings.monitorStandbyEnabled = standby
            return settings
        }

        private func settle(_ condition: () -> Bool) async throws {
            for _ in 0 ..< 200 where !condition() {
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        // MARK: Idle Timer

        @Test func theIdleTimerLocksAndUsesStandbyWhenEnabledAndQualified() async throws {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil { fixture.locked = false }
            }
            let coordinator = fixture.makeCoordinator()
            try DisplayAction.performSleep(settings: settings(standby: true), sleepDisplays: nil) { coordinator }
            try await settle { fixture.events.contains("disarm") }
            #expect(fixture.events.contains("lock"))
            #expect(!fixture.events.contains("native"))
        }

        @Test func theIdleTimerIsPlainDisplaySleepWithTheToggleOffOrNoCoordinator() async throws {
            let off = StandbyFixture()
            let coordinator = off.makeCoordinator()
            try DisplayAction.performSleep(settings: settings(standby: false), sleepDisplays: nil) { coordinator }
            try await settle { off.events.contains("native") }
            #expect(off.events == ["native"])

            var slept = false
            let sleepDisplays: () async -> Result<Void, DisplayError> = {
                slept = true
                return .success(())
            }
            let settings = try settings(standby: true)
            DisplayAction.performSleep(settings: settings, sleepDisplays: sleepDisplays, standby: { nil })
            try await settle { slept }
            #expect(slept)
        }

        // MARK: Lost journal

        @Test func aLostJournalNeedsAVerifiedWakeAndShowsAFailureWhenItFails() async {
            let fixture = StandbyFixture()
            fixture.journalReadable = false
            fixture.probeClean = false
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(coordinator.problem == .wakeUnconfirmed)
            #expect(coordinator.needsQuarantineProbe)
            #expect(fixture.events.contains("alert"))

            fixture.probeClean = true
            await coordinator.retryRecovery()
            #expect(coordinator.problem == nil)
            #expect(!coordinator.needsQuarantineProbe)
        }

        @Test func stopWaitingDismissesAnUnconfirmedLostJournal() async {
            let fixture = StandbyFixture()
            fixture.journalReadable = false
            fixture.probeClean = false
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            await coordinator.stopWaitingForWake()
            #expect(coordinator.problem == nil)
            #expect(!coordinator.needsQuarantineProbe)
        }

        @Test func launchedForRecoveryAlwaysProbes() {
            let fixture = StandbyFixture()
            let coordinator = DisplayStandbyCoordinator(
                operations: fixture.makeCoordinator().operations, pending: [], qualifications: [],
                saveQualifications: { _ in }, probeAtLaunch: true
            )
            #expect(coordinator.needsLaunchRecovery)
        }

        // MARK: Stuck recovery

        @Test func aStalledDriverCallDoesNotKeepTheCoordinatorBusy() async {
            let fixture = StandbyFixture(pending: true)
            fixture.stallWake = true
            fixture.ioLimit = .milliseconds(100)
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(!coordinator.isBusy)
            #expect(!coordinator.pending.isEmpty)
        }

        @Test func stopWaitingEndsTheHoldEvenWhileADriverCallIsStalled() async throws {
            let fixture = StandbyFixture(pending: true)
            fixture.stallWake = true
            fixture.ioLimit = .milliseconds(400)
            let coordinator = fixture.makeCoordinator()
            let pass = Task { await coordinator.recoverPending() }
            try await settle { coordinator.isBusy }

            await coordinator.stopWaitingForWake()

            // The record and the hold end at once; the stalled call itself is dropped at `ioLimit`.
            #expect(coordinator.pending.isEmpty)
            #expect(fixture.holds.last?.routes == [])
            #expect(fixture.events.contains("clear"))
            await pass.value
            #expect(!coordinator.blocksSleep)
            #expect(coordinator.pending.isEmpty, "the late result must not bring the record back")
        }

        @Test func theHoldEndsAfterItsUpperBound() async throws {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            fixture.holdLimit = .milliseconds(150)
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(coordinator.blocksSleep)
            try await settle { !coordinator.blocksSleep }
            #expect(!coordinator.blocksSleep)
            #expect(coordinator.recoveryGaveUp)
            #expect(fixture.holds.last?.routes == [])
            #expect(!coordinator.pending.isEmpty, "the record stays so Wake Monitors Now still works")
        }

        // MARK: Visible failures

        @Test func aMissingHelperFallsBackBeforeLocking() async {
            let fixture = StandbyFixture()
            fixture.helperInstalled = false
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(!fixture.events.contains("lock"))
            #expect(fixture.events.contains("native"))
            #expect(coordinator.problem == .helper)
        }

        @Test func anUnwritableJournalFallsBackBeforeLocking() async {
            let fixture = StandbyFixture()
            fixture.failJournalCheck = true
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(!fixture.events.contains("lock"))
            #expect(fixture.events.contains("native"))
            #expect(!coordinator.journalAvailable)
        }

        @Test func stopWaitingThatCannotSaveFallsBackToDiscardingTheJournal() async {
            let fixture = StandbyFixture(pending: true)
            fixture.failJournal = true
            let coordinator = fixture.makeCoordinator()
            await coordinator.stopWaitingForWake()
            #expect(coordinator.pending.isEmpty)
            #expect(fixture.events.contains("discard"))
            #expect(coordinator.problem == nil)
        }

        @Test func stopWaitingThatCannotClearAnythingSaysSo() async {
            let fixture = StandbyFixture(pending: true)
            fixture.failJournal = true
            fixture.failDiscard = true
            let coordinator = fixture.makeCoordinator()
            await coordinator.stopWaitingForWake()
            #expect(!coordinator.pending.isEmpty)
            #expect(coordinator.problem == .clearFailed)
        }
    }

    /// The ways out of a monitor wake that cannot be confirmed, and of a recovery record that is unusable.
    @MainActor
    struct StandbyRecoveryControlTests {
        @Test func stopWaitingForWakeForgetsTheRecordAndReleasesTheHold() async {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            #expect(coordinator.blocksSleep)
            #expect(fixture.holds.last?.routes == [fixture.target.route])

            await coordinator.stopWaitingForWake()

            #expect(coordinator.pending.isEmpty)
            #expect(!coordinator.blocksSleep)
            #expect(fixture.events.contains("clear"))
            #expect(fixture.holds.last?.routes == [])
        }

        @Test func stopWaitingForWakeWithNothingPendingChangesNothing() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            await coordinator.stopWaitingForWake()
            #expect(!fixture.events.contains("clear"))
        }

        @Test func anUnreadableJournalPausesStandbyUntilItCanBeRetried() async {
            let fixture = StandbyFixture()
            fixture.journalReadable = false
            let coordinator = fixture.makeCoordinator()
            #expect(!coordinator.journalAvailable)
            #expect(coordinator.needsLaunchRecovery)

            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["native"], "Turn Displays Off keeps working with plain display sleep")

            await coordinator.retryRecovery()
            #expect(coordinator.journalAvailable)
            #expect(fixture.events.contains("quarantine probe"))
            #expect(fixture.events.last == "clear")
        }

        @Test func retryRecoveryStaysPausedWhileTheJournalCannotBeWritten() async {
            let fixture = StandbyFixture()
            fixture.journalReadable = false
            fixture.failJournal = true
            let coordinator = fixture.makeCoordinator()
            await coordinator.retryRecovery()
            #expect(!coordinator.journalAvailable)
        }

        @Test func retryRecoveryWakesAPendingMonitorNow() async {
            let fixture = StandbyFixture(pending: true)
            let coordinator = fixture.makeCoordinator()
            await coordinator.retryRecovery()
            #expect(coordinator.pending.isEmpty)
            #expect(fixture.events.prefix(2) == ["wake", "clear"])
        }

        @Test func launchRecoveryDoesNotWaitForAMonitorThatNeverAnswers() async {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            fixture.sleepMultiplier = 1
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPendingAtLaunch()
            #expect(fixture.elapsed < .seconds(5), "launch waited \(fixture.elapsed) for recovery")
            #expect(!coordinator.pending.isEmpty)
        }
    }

#endif
