//
//  StandbySafetyTests.swift
//  DimmerlyTests
//

import AppKit
import CoreGraphics
@testable import Dimmerly
import Foundation
import SwiftUI
import Synchronization
import Testing

#if !APPSTORE

    /// A monitor that may be in standby stays unresolved until a 01 readback or the person says otherwise.
    @MainActor
    struct StandbySafetyTests {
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
                if fixture.standbyAt != nil {
                    fixture.locked = false
                }
            }
            let coordinator = fixture.makeCoordinator()
            try DisplayAction.performSleep(settings: settings(standby: true), sleepDisplays: nil) { coordinator }
            try await settle { fixture.events.contains("disarm") }
            let lock = try #require(fixture.events.firstIndex(of: "lock"))
            let off = try #require(fixture.events.firstIndex(of: "off"), "Set 04 is what standby means")
            #expect(lock < off)
            #expect(fixture.offRoutes == [fixture.target.route])
            #expect(!fixture.events.contains("native"))
        }

        /// The person comes back while the monitors are being checked.
        @Test(arguments: ["qualified", "unqualified", "unresolved"])
        func theIdleTimerLocksNobodyOutWhoCameBack(setup: String) async throws {
            let fixture = StandbyFixture(qualified: setup != "unqualified", pending: setup == "unresolved")
            fixture.wakeResult = { _ in .unverified() }
            fixture.locked = false
            let coordinator = fixture.makeCoordinator()
            var idle = 400.0
            let timer = IdleTimerManager(idleSecondsProvider: { idle }, displaySleepPreventedProvider: { false })
            let settings = try settings(standby: true)
            timer.onIdleThresholdReached = {
                DisplayAction.performSleep(
                    settings: settings, sleepDisplays: nil, stillIdle: { timer.isStillIdle }, standby: { coordinator }
                )
            }
            timer.checkIdleTime()
            #expect(timer.isStillIdle)
            idle = 0.2
            try await settle { fixture.samples > 0 && !coordinator.isBusy }
            try await Task.sleep(for: .milliseconds(100))
            for event in ["lock", "off", "native", "dim", "lock alert"] {
                #expect(!fixture.events.contains(event))
            }
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test(arguments: [false, true])
        func followNeedsAQualifiedSetupAndOtherwiseLeavesTheFixedTimerRunning(canFollow: Bool) {
            var fired = 0
            let timer = IdleTimerManager(idleSecondsProvider: { 3000 }, displaySleepPreventedProvider: { false })
            timer.canFollow = { canFollow }
            timer.sessionIdleSecondsProvider = { 3000 }
            timer.displaySleepMinutes = { 10 }
            timer.onIdleThresholdReached = { fired += 1 }
            timer.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: true)
            timer.checkIdleTime()
            #expect(fired == (canFollow ? 0 : 1))
            timer.stop()
        }

        @Test func followIsOfferedOnlyWhereStandbyCanStart() {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            #expect(coordinator.canFollow)
            fixture.setupQualifies = false
            #expect(!coordinator.canFollow)
            fixture.setupQualifies = true
            fixture.driverStalled = true
            #expect(!coordinator.canFollow)
            #expect(!StandbyFixture(pending: true).makeCoordinator().canFollow)
        }

        @Test func aSetupQualifiesOnlyWhenEveryConnectedDisplayPassedInIt() {
            func route(_ path: String, _ serial: UInt32) -> StandbyRoute {
                StandbyRoute(path: path, vendor: 1, product: 2, serial: serial, address: 0x37)
            }
            let (first, second) = (route("a", 3), route("b", 4))
            let both: Set = [first, second]
            let passed = Set(both.map { StandbyQualification(route: $0, setup: both) })
            let displays = both.map(StandbyDisplayIdentity.init)
            #expect(StandbyQualification.cover(displays, in: passed))
            #expect(!StandbyQualification.cover(displays, in: passed.filter { $0.route == first }))
            #expect(!StandbyQualification.cover([.init(first)], in: passed))
            #expect(!StandbyQualification.cover(displays + [.init(vendor: 9, product: 9, serial: 9)], in: passed))
            #expect(!StandbyQualification.cover([], in: passed))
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

        // MARK: What the caller is told

        /// Shortcuts, the widget and Control Center repeat this answer.
        private func requestSleep(_ coordinator: DisplayStandbyCoordinator) throws -> () -> Bool? {
            var report: Bool?
            try DisplayAction.performSleep(
                settings: settings(standby: true), sleepDisplays: nil, report: { report = $0 }, standby: { coordinator }
            )
            return { report }
        }

        @Test func successIsReportedOnceDarkAndNotWhenTheMonitorsWake() async throws {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            let first = try requestSleep(coordinator)
            let whileEntering = try requestSleep(coordinator)
            try await settle { first() != nil && whileEntering() != nil }
            #expect(first() == true)
            #expect(whileEntering() == true, "the first request took the displays down")
            #expect(fixture.standbyAt != nil)
            #expect(fixture.wakeTimes.isEmpty)
            let whileDark = try requestSleep(coordinator)
            try await settle { whileDark() != nil }
            #expect(whileDark() == true)
            #expect(fixture.offRoutes.count == 1)
            await coordinator.prepareToQuit()
        }

        @Test func anOverlappingRequestFailsWhileTheLockScreenIsLit() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            var late: (() -> Bool?)?
            fixture.afterSleep = { fixture in
                if late == nil, fixture.events.last == "clear" {
                    late = try? requestSleep(coordinator)
                } else if late?() != nil {
                    fixture.locked = false
                }
            }
            await coordinator.perform(enabled: true)
            fixture.afterSleep = { _ in }
            #expect(late?() == false)
            #expect(fixture.offRoutes.count == 1)
        }

        /// An unverified wake rules out display sleep, and without a lock nothing may dim.
        @Test func failureIsReportedWhenTheLockFailsAndTheDisplaysStayOn() async throws {
            let fixture = StandbyFixture(locks: false, pending: true)
            fixture.locked = false
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            let report = try requestSleep(coordinator)
            try await settle { report() != nil }
            #expect(report() == false)
            #expect(fixture.events.contains("lock"))
            #expect(!fixture.events.contains("dim"))
            #expect(!fixture.events.contains("native"))
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test(arguments: [false, true])
        func theDimmersAndDisplaySleepsOwnAnswersArePassedOn(works: Bool) async throws {
            let unqualified = StandbyFixture(qualified: false)
            unqualified.nativeSucceeds = works
            let native = try requestSleep(unqualified.makeCoordinator())
            try await settle { native() != nil }
            #expect(native() == works)

            let (fixture, coordinator) = await stuck()
            fixture.dims = works
            let dim = try requestSleep(coordinator)
            try await settle { dim() != nil }
            #expect(dim() == works)
            #expect(fixture.events.contains("dim"))
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test func aTestOfOneMonitorDoesNotCountAsTurningTheDisplaysOff() async throws {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            let test = Task { await coordinator.enroll(fixture.candidate) }
            await fixture.waitUntil(withinSteps: 20) { fixture.standbyAt != nil }
            let report = try requestSleep(coordinator)
            try await settle { report() != nil }
            #expect(report() == false)
            await coordinator.prepareToQuit()
            _ = await test.value
        }

        // MARK: Driver calls

        @Test func openingTheDisplaysSettingsNeverAsksTheStandbyDriver() async throws {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            let settings = try settings(standby: false)
            let host = NSHostingView(
                rootView: Form { DisplayStandbySettings(coordinator: coordinator).environment(settings) }
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 600),
                styleMask: [], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            // The window must not follow the form's size while it settles.
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
            window.contentView?.addSubview(host)
            host.layoutSubtreeIfNeeded()
            try await settle { fixture.candidateCalls > 0 }
            let listed = fixture.candidateCalls
            #expect(listed > 0, "the view must have appeared")
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            try await settle { fixture.candidateCalls > listed }
            #expect(fixture.candidateCalls > listed)
            // Work that ends must not start a driver call either.
            await coordinator.retryRecovery()
            try await Task.sleep(for: .milliseconds(100))
            #expect(fixture.targetCalls == 0)
            #expect(fixture.events.isEmpty)

            #expect(await coordinator.enroll(fixture.candidate) != .couldNotStart)
            #expect(fixture.targetCalls > 0, "starting the test is what asks the driver")
            host.removeFromSuperview()
        }

        /// The toggle is off and no wake is pending.
        @Test func nothingAsksTheStandbyDriverWhenItIsNotInUse() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPendingAtLaunch()
            await coordinator.recoverPending()
            _ = coordinator.canFollow
            await coordinator.perform(enabled: false, automaticEntry: .stub(true))
            await coordinator.perform(enabled: false)
            #expect(fixture.targetCalls == 0)
            #expect(fixture.events == ["native"])
        }

        @Test func aTestIsOfferedOnlyWhenEveryDisplayIsSupported() {
            func display(_ id: UInt32, _ vendor: UInt32, _ product: UInt32) -> StandbyCandidate {
                StandbyCandidate(id: id, identity: .init(vendor: vendor, product: product, serial: 1))
            }
            let (philips, anmite) = (display(1, 0x410C, 0xC18F), display(2, 0x4A8B, 0x2555))
            #expect(StandbyCandidate.all(in: [philips, anmite]) == [philips, anmite])
            #expect(StandbyCandidate.all(in: [philips, display(3, 0x610, 0xA050)]).isEmpty)
            #expect(StandbyCandidate.all(in: [philips, anmite, philips]).isEmpty)
            #expect(StandbyCandidate.all(in: []).isEmpty)
        }

        /// The queue comes back in time to verify the wake, so only the stall stops another round.
        @Test(arguments: [false, true])
        func aLockedSessionDoesNotEnterStandbyAgainAfterAStall(stalled: Bool) async {
            let fixture = StandbyFixture()
            fixture.afterStandby = { $0.driverStalled = stalled }
            fixture.afterSleep = { fixture in
                if fixture.offRoutes.count == 2 {
                    fixture.locked = false
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.offRoutes.count == (stalled ? 1 : 2))
            #expect(fixture.wakeTimes.count == fixture.offRoutes.count)
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.events.suffix(2) == ["release", "disarm"])
        }

        /// A request that waited for a recovery which stalled the driver, although the wake was verified.
        @Test func aStallDuringTheRecoveryBeforeARequestLeavesStandbyOut() async {
            let fixture = StandbyFixture(pending: true)
            fixture.beforeWakeReturns = { fixture.driverStalled = true }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.events == ["assert", "wake", "clear", "release", "native"])
        }

        /// The driver stalls after the session started, before it sent anything.
        @Test func aStallBeforeTheFirstStandbyWriteStopsTheSession() async {
            let fixture = StandbyFixture()
            fixture.beforeLockDispatch = { fixture.driverStalled = true }
            let coordinator = fixture.makeCoordinator()
            var result: Bool?
            await coordinator.perform(enabled: true, report: { result = $0 })
            #expect(fixture.events == ["read", "assert", "lock", "helper", "release", "disarm"])
            #expect(coordinator.unresolved.isEmpty)
            #expect(result == false)
        }

        // MARK: Two monitors

        private func twoMonitors() -> (StandbyFixture, StandbyTarget) {
            let fixture = StandbyFixture()
            let other = StandbyTarget(
                route: StandbyRoute(path: "other", vendor: 1, product: 2, serial: 4, address: 0x37),
                id: 2, proxy: 3, x: 100, y: 0
            )
            fixture.otherTarget = other
            fixture.samplesBeforeInput = .max
            return (fixture, other)
        }

        @Test(arguments: [false, true])
        func aSecondJournalFailureSleepsTheDisplaysOnlyAfterTheFirstMonitorIsVerifiedAwake(verified: Bool) async {
            let (fixture, _) = twoMonitors()
            fixture.failsToSave = { $0.records.count == 2 }
            fixture.wakeResult = { _ in verified ? .verified : .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)

            #expect(fixture.offRoutes == [fixture.target.route], "the unrecorded monitor is never written to")
            #expect(fixture.events.contains("native") == verified)
            #expect(fixture.events.contains("dim") == !verified, "the Mac is locked already")
            #expect(fixture.events.contains("release") == verified, "the signal is held while it is unresolved")
            #expect(coordinator.unresolved.records.map(\.route) == (verified ? [] : [fixture.target.route]))
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test func aSecondWriteThatFailsKeepsBothMonitorsOnRecord() async {
            let (fixture, other) = twoMonitors()
            fixture.replies = [.readback(4), .readback(nil)]
            fixture.wakeResult = { _ in .unverified() }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)

            #expect(fixture.offRoutes == [fixture.target.route, other.route])
            #expect(coordinator.unresolved.records.map(\.route) == [fixture.target.route, other.route])
            #expect(fixture.saved == coordinator.unresolved)
            #expect(!fixture.events.contains("native"))
            #expect(!fixture.events.contains("disarm"))
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
            #expect(fixture.events.suffix(2) == ["release", "disarm"])
        }

        @Test func aWriteThatWasNeverSentLeavesNoRecord() async {
            let (fixture, _) = twoMonitors()
            fixture.replies = [.aborted]
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.wakeTimes.isEmpty)
            #expect(fixture.events.suffix(4) == ["off", "clear", "release", "disarm"])
        }

        // MARK: After the limit

        private func stuck() async -> (StandbyFixture, DisplayStandbyCoordinator) {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(coordinator.blocksSleep)
            #expect(fixture.holds.last?.routes == [fixture.target.route])
            await fixture.waitUntil(withinSteps: 600) { coordinator.waitingExpired && !coordinator.isBusy }
            return (fixture, coordinator)
        }

        @Test func afterAMinuteControlsAreReleasedAndEveryActionLocksBeforeItDims() async {
            let (fixture, coordinator) = await stuck()
            #expect(fixture.elapsed >= .seconds(60) && fixture.elapsed < .seconds(62))
            #expect(!coordinator.blocksSleep)
            #expect(fixture.holds.last?.routes == [])
            #expect(fixture.events.count(where: { $0 == "alert" }) == 1)

            fixture.locked = false
            for enabled in [true, false] {
                await coordinator.perform(enabled: enabled)
                #expect(fixture.events.suffix(2) == ["lock", "dim"])
                fixture.retryInputs += 1
                await fixture.waitUntil(withinSteps: 10) { fixture.events.contains("undim") }
                fixture.events.removeAll { $0 == "undim" }
                fixture.locked = false
            }
            await coordinator.perform(enabled: true, automaticEntry: .stub(true))
            #expect(fixture.events.count(where: { $0 == "dim" }) == 2, "follow mode leaves it to macOS")
            #expect(!fixture.events.contains("native"))
            #expect(!fixture.events.contains("release"))
            #expect(coordinator.unresolved.records.count == 1)
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        /// Before and after the limit: dark screens must never hide an unlocked session.
        @Test(arguments: [false, true])
        func nothingGoesDarkWhenTheLockIsNotConfirmed(expired: Bool) async {
            let fixture = StandbyFixture(locks: false, pending: true)
            fixture.locked = false
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            if expired {
                await coordinator.recoverPending()
                await fixture.waitUntil(withinSteps: 600) { coordinator.waitingExpired && !coordinator.isBusy }
            }
            await coordinator.perform(enabled: true)
            #expect(fixture.events.contains("lock"))
            #expect(fixture.events.last == "lock alert")
            #expect(!fixture.events.contains("dim"))
            #expect(!fixture.events.contains("native"))
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test func aKeyThatStaysDownEndsTheRequestWithoutDimming() async {
            let (fixture, coordinator) = await stuck()
            let start = fixture.elapsed
            fixture.releaseAfter = start + .seconds(600)
            var result: Bool?
            await coordinator.perform(enabled: true, report: { result = $0 })
            #expect(result == false)
            #expect(!fixture.events.contains("dim"))
            #expect(fixture.elapsed - start < .seconds(20))
            fixture.releaseAfter = .zero
            await coordinator.perform(enabled: true)
            #expect(fixture.events.contains("dim"), "the next request starts afresh")
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test func theScreensComeBackAtTheLockScreenWithoutTheDimmersHelp() async {
            let (fixture, coordinator) = await stuck()
            fixture.locked = false
            await coordinator.perform(enabled: true)
            #expect(fixture.events.last == "dim")
            fixture.locked = false
            await fixture.waitUntil(withinSteps: 10) { fixture.events.last == "undim" }
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test func theIdleTimerFiresOnceAfterTheLimitAndDims() async throws {
            let (fixture, coordinator) = await stuck()
            let settings = try settings(standby: true)
            let idle = IdleTimerManager(idleSecondsProvider: { 400 }, displaySleepPreventedProvider: { false })
            idle.mayFireIdleAction = { !coordinator.blocksSleep }
            idle.onIdleThresholdReached = {
                DisplayAction.performSleep(settings: settings, sleepDisplays: nil) { coordinator }
            }
            idle.checkIdleTime()
            idle.checkIdleTime()
            try await settle { fixture.events.contains("dim") }
            #expect(fixture.events.count(where: { $0 == "dim" }) == 1)
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test(arguments: [false, true])
        func quittingAfterTheLimitStillRecovers(verified: Bool) async {
            let (fixture, coordinator) = await stuck()
            let attempts = fixture.wakeTimes.count
            #expect(coordinator.needsQuitRecovery)
            fixture.wakeResult = { _ in verified ? .verified : .unverified(mode: 4) }
            await coordinator.prepareToQuit()
            #expect(fixture.wakeTimes.count > attempts)
            #expect(coordinator.unresolved.isEmpty == verified)
            #expect(fixture.saved == coordinator.unresolved)
        }

        @Test func wakeMonitorsNowStartsTheLimitAgain() async {
            let (fixture, coordinator) = await stuck()
            await coordinator.retryRecovery()
            #expect(coordinator.blocksSleep)
            fixture.wakeResult = { _ in .verified }
            await coordinator.retryRecovery()
            #expect(coordinator.unresolved.isEmpty)
            #expect(!coordinator.waitingExpired)
        }

        // MARK: The person's confirmation

        @Test func confirmingThePictureEndsEverything() async {
            let (fixture, coordinator) = await stuck()
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.saved.isEmpty)
            #expect(fixture.events.suffix(2) == ["clear", "release"])
            #expect(!coordinator.waitingExpired)
        }

        @Test func confirmingDuringARunningWakeStandsWhateverTheWakeReturns() async throws {
            let fixture = StandbyFixture(pending: true)
            var running: CheckedContinuation<Void, Never>?
            fixture.beforeWakeReturns = {
                await withCheckedContinuation { running = $0 }
            }
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            let pass = Task { await coordinator.recoverPending() }
            try await settle { running != nil }
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.holds.last?.routes == [])
            running?.resume()
            await pass.value
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.events.last == "release")
        }

        /// A picture seen now proves nothing while the driver can still deliver the write.
        @Test func aWriteInsideTheDriverKeepsItsRecordWhateverThePersonSees() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.driverHoldsWrites = true
            fixture.replies = [.readback(nil)]
            fixture.wakeResult = { _ in .unverified() }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            let record = coordinator.unresolved
            #expect(record.records.count == 1)
            #expect(!coordinator.canConfirmPicture)
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved == record)
            #expect(!fixture.events.contains("release"))
            #expect(!fixture.events.contains("disarm"))

            // A crash here, before the callback: the journal and the helper both still know the monitor.
            #expect(fixture.saved == record)
            #expect(StandbyRelaunch.unfinished(
                fixture.helperRecords, journal: .readable(fixture.saved), consoleSessionActive: true
            ) == record.records)

            fixture.driverReturns()
            #expect(coordinator.unresolved == record, "the earlier answer is not used")
            #expect(coordinator.canConfirmPicture)
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)
        }

        @Test func aStalledDriverEndsStandbyForThisRunAndKeepsTheRecord() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.replies = [.readback(nil)]
            fixture.wakeResult = { _ in .unverified() }
            fixture.afterStandby = { $0.driverStalled = true }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(coordinator.unresolved.records.count == 1)
            #expect(fixture.wakeTimes.count == 1, "the foreground does not wait for a driver that is stuck")
            fixture.wakeResult = { _ in .verified }
            await coordinator.retryRecovery()
            #expect(coordinator.unresolved.isEmpty)
            #expect(!coordinator.canEnroll)
            await coordinator.perform(enabled: true)
            #expect(fixture.events.last == "native")
            #expect(fixture.offRoutes.count == 1)
        }

        @Test func confirmingDoesNothingWhileTheMonitorsAreInStandbyOnPurpose() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            let run = Task { await coordinator.perform(enabled: true) }
            await fixture.waitUntil(withinSteps: 20) { fixture.standbyAt != nil }
            #expect(!coordinator.needsAttention)
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.records.count == 1)
            await coordinator.prepareToQuit()
            await run.value
            #expect(coordinator.unresolved.isEmpty)
        }

        @Test func aConfirmationThatCannotBeSavedStillEndsTheWaitAndPausesStandby() async {
            let (fixture, coordinator) = await stuck()
            fixture.failsToSave = { _ in true }
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)
            #expect(!coordinator.journalAvailable)
            fixture.failsToSave = { _ in false }
            await coordinator.retryRecovery()
            #expect(coordinator.journalAvailable)
            #expect(fixture.saved.isEmpty)
        }

        // MARK: Lost journal

        @Test func aLostJournalStaysUnresolvedUntilThePersonConfirms() async {
            let fixture = StandbyFixture()
            fixture.journalLost = true
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(fixture.events == ["assert", "wake all"])
            #expect(coordinator.needsAttention)
            #expect(fixture.pictureQuestions == 0, "nobody can answer at the lock screen")
            fixture.locked = false
            await coordinator.retryRecovery()
            await coordinator.retryRecovery()
            #expect(fixture.pictureQuestions == 1)
            await coordinator.perform(enabled: true)
            #expect(fixture.events.last == "dim")
            #expect(!fixture.events.contains("native"))
            #expect(!fixture.events.contains("release"))
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.saved.isEmpty)
        }

        @Test func anotherPersonsSessionGetsNoWakes() async {
            let fixture = StandbyFixture(pending: true)
            fixture.journalLost = true
            fixture.consoleActive = false
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(fixture.events == ["assert"])
            #expect(coordinator.unresolved.records.count == 1)
            fixture.consoleActive = true
            await coordinator.recoverPending()
            #expect(fixture.events.suffix(3) == ["wake", "journal", "wake all"])
            fixture.locked = false
            coordinator.confirmPictureIsBack()
        }

        @Test func aCopyFromTheHelperIsRecovered() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            let record = StandbyRecord(session: UUID(), route: fixture.target.route)
            #expect(coordinator.adopt(.init(records: [record])))
            #expect(coordinator.unresolved.records == [record])
            #expect(fixture.saved.records == [record])
            await fixture.waitUntil(withinSteps: 60) { coordinator.unresolved.isEmpty }
            #expect(fixture.events == ["journal", "assert", "wake", "clear", "release"])
        }

        // MARK: Before the lock

        @Test func aMissingHelperFallsBackBeforeLocking() async {
            let fixture = StandbyFixture()
            fixture.helperInstalled = false
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "native"])
            #expect(coordinator.helperUnavailable)
        }

        @Test func anUnwritableJournalFallsBackBeforeLocking() async {
            let fixture = StandbyFixture()
            fixture.failsToSave = { _ in true }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "native"])
            #expect(!coordinator.journalAvailable)
        }

        @Test func launchRecoveryDoesNotWaitForAMonitorThatNeverAnswers() async {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPendingAtLaunch()
            #expect(fixture.elapsed < .seconds(5), "launch waited \(fixture.elapsed) for recovery")
            #expect(!coordinator.unresolved.isEmpty)
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        // MARK: Quit and update

        @Test(arguments: [false, true])
        func theHelperStaysArmedOnlyForAnUnresolvedQuitWithoutAnUpdate(updating: Bool) async {
            let fixture = StandbyFixture()
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            await coordinator.prepareToQuit(updating: updating)
            #expect(fixture.events.contains("disarm") == updating)
            #expect(fixture.saved.records.count == 1, "the next launch still knows the monitor")
        }

        @Test func quittingWithALostJournalLeavesItForTheNextLaunch() async {
            let fixture = StandbyFixture()
            fixture.journalLost = true
            let coordinator = fixture.makeCoordinator()
            #expect(coordinator.needsQuitRecovery)
            await coordinator.prepareToQuit()
            #expect(fixture.events.contains("wake all"))
            #expect(fixture.saved == .init(unidentified: true))
            #expect(fixture.pictureQuestions == 0)
        }

        @Test func theHelperHoldsACopyOfEveryRecordTheSessionWrites() async {
            let (fixture, _) = twoMonitors()
            fixture.wakeResult = { _ in .unverified() }
            let coordinator = fixture.makeCoordinator()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await coordinator.perform(enabled: true) }
                await fixture.waitUntil(withinSteps: 30) { fixture.offRoutes.count == 2 }
                coordinator.interrupt()
            }
            #expect(fixture.helperRecords == coordinator.unresolved.records)
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }
    }

    // MARK: - Journal and helper

    @MainActor
    struct StandbyRelaunchTests {
        private let record = StandbyRecord(session: UUID(), route: StandbyFixture().target.route)
        private var exact: StandbyUnresolved {
            .init(records: [record])
        }

        private func withJournal(_ contents: Data?, _ body: (URL) throws -> Void) throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "pending-wake.json")
            try contents?.write(to: url)
            try body(url)
        }

        @Test(arguments: ["broken JSON", #"{"revision":2,"records":[]}"#])
        func aDamagedJournalIsUnresolvedAtEveryLaunchUntilItIsSettled(contents: String) throws {
            try withJournal(Data(contents.utf8)) { url in
                for _ in 0 ..< 2 {
                    let loaded = StandbyJournal.loadForApp(from: url, used: false)
                    #expect(loaded.unresolved == .init(unidentified: true))
                    #expect(loaded.available)
                    #expect(StandbyJournal.needsRecovery(at: url))
                }
                try StandbyJournal.write(.init(), to: url)
                #expect(StandbyJournal.loadForApp(from: url, used: true).unresolved.isEmpty)
            }
        }

        @Test func aMissingJournalIsUnresolvedOnlyWhereOneMustExist() throws {
            try withJournal(nil) { url in
                #expect(StandbyJournal.loadForApp(from: url, used: false).unresolved.isEmpty)
                #expect(StandbyJournal.inspect(at: url) == .missing, "an unused feature writes nothing")
                #expect(StandbyJournal.loadForApp(from: url, used: true).unresolved.unidentified)
                #expect(StandbyJournal.inspect(at: url) == .readable(.init(unidentified: true)))
            }
        }

        @Test(arguments: [nil, "broken"])
        func theHelpersCopyReplacesALostJournal(contents: String?) throws {
            try withJournal(contents.map { Data($0.utf8) }) { url in
                try StandbyJournal.saveHelperCopy([record], besides: url)
                #expect(StandbyJournal.needsRecovery(at: url), "even where no monitor had passed yet")
                #expect(StandbyJournal.loadForApp(from: url, used: true).unresolved == exact)
                #expect(StandbyJournal.inspect(at: url) == .readable(exact))
                #expect(StandbyJournal.helperCopy(besides: url) == nil)
            }
        }

        /// The app opened first, found no journal and saved that something is unresolved.
        @Test func exactRecordsAndALostJournalAreMergedInEitherOrder() throws {
            try withJournal(nil) { url in
                #expect(StandbyJournal.loadForApp(from: url, used: true).unresolved.unidentified)
                let left = StandbyRelaunch.unfinished(
                    [record], journal: StandbyJournal.inspect(at: url), consoleSessionActive: true
                )
                #expect(left == [record])
                try StandbyJournal.saveHelperCopy(left, besides: url)
                // The app writes what it knows over the journal again. The copy is not its file.
                try StandbyJournal.write(.init(unidentified: true), to: url)
                let merged = StandbyJournal.loadForApp(from: url, used: true).unresolved
                #expect(merged == .init(records: [record], unidentified: true))
            }
        }

        @Test func theHelpersCopyStaysUntilTheJournalHasIt() throws {
            try withJournal(nil) { url in
                let other = StandbyRecord(session: UUID(), route: record.route)
                try StandbyJournal.saveHelperCopy([record], besides: url)
                try StandbyJournal.saveHelperCopy([other], besides: url)
                #expect(StandbyJournal.helperCopy(besides: url)?.records == [record, other])
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                #expect(!StandbyJournal.loadForApp(from: url, used: true).available)
                #expect(StandbyJournal.helperCopy(besides: url)?.records == [record, other])
            }
        }

        @Test func aJournalFromAnEarlierBuildStillLoads() throws {
            let route = #"{"path":"p","vendor":1,"product":2,"serial":3,"address":55}"#
            let saved = #"{"revision":1,"records":[{"session":"\#(UUID())","route":\#(route),"readLegacyShape":true}]}"#
            try withJournal(Data(saved.utf8)) { url in
                let loaded = StandbyJournal.loadForApp(from: url, used: true)
                #expect(loaded.unresolved.records.count == 1)
                #expect(!loaded.unresolved.unidentified)
            }
        }

        @Test func theHelperReopensOnlyForWhatIsUnfinished() {
            let other = StandbyRecord(session: UUID(), route: record.route)
            func unfinished(_ journal: StandbyJournal.Presence, active: Bool = true) -> [StandbyRecord] {
                StandbyRelaunch.unfinished([record], journal: journal, consoleSessionActive: active)
            }
            #expect(unfinished(.readable(.init(records: [record]))) == [record])
            #expect(unfinished(.readable(.init())).isEmpty)
            #expect(unfinished(.readable(.init(records: [other]))).isEmpty)
            for lost in [StandbyJournal.Presence.missing, .unreadable] {
                #expect(unfinished(lost) == [record])
                #expect(unfinished(lost, active: false).isEmpty)
            }
        }

        @Test func recordsSurviveTheHelpersCommandLine() throws {
            let copy = try #require(StandbyRelaunch.encode([record]))
            #expect(StandbyRelaunch.decode(copy) == [record])
            #expect(StandbyRelaunch.decode("{") == nil)
        }

        private func relaunch(
            running: @escaping (Int) -> StandbyRelaunch.Running, opens: @escaping (Int) -> Bool
        ) async -> (result: Bool, opened: Int) {
            var opened = 0
            var asked = 0
            let result = await StandbyRelaunch(
                running: {
                    asked += 1
                    return running(asked)
                },
                open: {
                    opened += 1
                    return opens(opened)
                },
                sleep: { _ in }
            ).run()
            return (result, opened)
        }

        @Test func onlyTheAppThatStartedTheHelperCounts() async {
            #expect(await relaunch(running: { _ in .thisApp }, opens: { _ in true }) == (true, 0))
            #expect(await relaunch(running: { _ in .none }, opens: { _ in true }) == (true, 1))
            #expect(await relaunch(running: { _ in .none }, opens: { $0 == 3 }) == (true, 3))
            #expect(await relaunch(running: { _ in .none }, opens: { _ in false }) == (false, 5))
            #expect(await relaunch(running: { _ in .otherCopy }, opens: { _ in true }) == (false, 0))
            #expect(await relaunch(running: { $0 < 3 ? .otherCopy : .none }, opens: { _ in true }) == (true, 1))
        }
    }

    // MARK: - What is sent

    /// Records every packet. `reply` answers each read with a mode, or nil for silence.
    private final nonisolated class Wire: Sendable {
        private let packets = Mutex<[[UInt8]]>([])
        let onSend: @Sendable (Int) -> Void
        let reply: @Sendable (Int) -> UInt16?
        private let reads = Mutex(0)
        var received: Int {
            reads.withLock { $0 }
        }

        init(onSend: @escaping @Sendable (Int) -> Void = { _ in }, reply: @escaping @Sendable (Int) -> UInt16?) {
            self.onSend = onSend
            self.reply = reply
        }

        static let get = DDCPacketCodec.getRequest(for: .powerMode, includeHostAddress: false)
        static func set(_ mode: UInt16) -> [UInt8] {
            DDCPacketCodec.setRequest(for: .powerMode, value: mode, includeHostAddress: false)
        }

        var sent: [[UInt8]] {
            packets.withLock { $0 }
        }

        var link: StandbyPowerLink {
            StandbyPowerLink(
                send: { packet in
                    let sent = packet
                    let count = self.packets.withLock { packets in
                        packets.append(sent)
                        return packets.count
                    }
                    self.onSend(count)
                    return true
                },
                receive: { register, length in
                    #expect(register == 0 && length == 11)
                    let count = self.reads.withLock { reads in
                        reads += 1
                        return reads
                    }
                    return self.reply(count).map(Self.packet)
                },
                pause: { _ in }
            )
        }

        private static func packet(_ mode: UInt16) -> [UInt8] {
            var bytes: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0xD6, 0x00, 0x00, 0x05, 0x00, UInt8(mode)]
            bytes.append(bytes.reduce(0x50, ^))
            return bytes
        }
    }

    struct StandbyPowerLinkTests {
        private let gets = [Wire.get, Wire.get]

        @Test func standbyIsTwoWritesThenTheShippedRead() {
            let wire = Wire { _ in 4 }
            let ticket = StandbyIOTicket()
            #expect(wire.link.enterStandby(ticket) { true } == .readback(4))
            #expect(wire.sent == [Wire.set(4), Wire.set(4)] + gets)
            #expect(ticket.sentStandby)
        }

        @Test func aMonitorThatReadsOneIsLeftAlone() {
            let wire = Wire { _ in 1 }
            #expect(wire.link.wake(StandbyIOTicket()) == .verified)
            #expect(wire.sent == gets)
        }

        @Test(arguments: [UInt16(0), 2, 3, 4, 5])
        func anyOtherReadbackGetsAWakeAndOnlyOneVerifiesIt(mode: UInt16) {
            let wakes = Wire { $0 == 1 ? mode : 1 }
            #expect(wakes.link.wake(StandbyIOTicket()) == .verified)
            #expect(wakes.sent == gets + [Wire.set(1), Wire.set(1)] + gets)
            let stays = Wire { _ in mode }
            #expect(stays.link.wake(StandbyIOTicket()) == .unverified(mode: mode))
        }

        @Test func aSilentMonitorIsWokenAndStaysUnverified() {
            let wire = Wire { _ in nil }
            #expect(wire.link.wake(StandbyIOTicket()) == .unverified())
            #expect(wire.sent.count(where: { $0 == Wire.set(1) }) == 2)
        }

        @Test func aCancelledCallSendsNothing() {
            let wire = Wire { _ in 4 }
            let ticket = StandbyIOTicket()
            ticket.cancel()
            #expect(wire.link.enterStandby(ticket) { true } == .aborted)
            #expect(wire.link.wake(ticket) == .unverified())
            #expect(wire.link.readMode(ticket) == nil)
            #expect(wire.sent.isEmpty)
            #expect(!ticket.start())
        }

        @Test(arguments: 1 ... 6)
        func nothingFollowsACancellationAtAnyPointOfAWake(point: Int) {
            let ticket = StandbyIOTicket()
            let wire = Wire(onSend: { count in
                if count == point {
                    ticket.cancel()
                }
            }, reply: { _ in 4 })
            #expect(wire.link.wake(ticket) != .verified)
            #expect(wire.sent.count == point)
            // Sends 1 and 2 ask for the first read, 3 and 4 are the wake, 5 and 6 ask for the second.
            #expect(wire.received == (point <= 2 ? 0 : 1), "a read after the cancellation")
        }

        @Test func aPermissionLostBetweenTheTwoWritesStopsTheSecondAndKeepsTheRecord() {
            let wire = Wire { _ in 4 }
            let ticket = StandbyIOTicket()
            var asked = 0
            let result = wire.link.enterStandby(ticket) {
                asked += 1
                return asked == 1
            }
            #expect(result == .readback(4))
            #expect(wire.sent.count(where: { $0 == Wire.set(4) }) == 1)
            let refused = Wire { _ in 4 }
            #expect(refused.link.enterStandby(StandbyIOTicket()) { false } == .aborted)
            #expect(refused.sent.isEmpty)
        }

        @Test func aRecordNeedsExactlyOneEndpointOnItsOwnConnection() {
            func target(_ path: String, proxy: UInt64) -> (target: StandbyTarget, link: String) {
                let route = StandbyRoute(path: path, vendor: 1, product: 2, serial: 3, address: 0x37)
                return (StandbyTarget(route: route, id: 1, proxy: proxy, x: 0, y: 0), path)
            }
            let wanted = target("a", proxy: 1)
            func find(_ endpoints: [(target: StandbyTarget, link: String)]) -> String {
                switch StandbyEndpointMatch.find(wanted.target.route, in: endpoints) {
                case let .found(_, link): link
                case .missing: "missing"
                case .ambiguous: "ambiguous"
                }
            }
            #expect(find([wanted, target("b", proxy: 2)]) == "a")
            #expect(find([]) == "missing")
            #expect(find([target("b", proxy: 1)]) == "missing")
            #expect(find([wanted, wanted]) == "ambiguous")
            #expect(find([wanted, target("b", proxy: 1)]) == "ambiguous")
        }
    }

    /// A 01 from a monitor that may have taken the place of the recorded one proves nothing.
    struct StandbyIdentityTests {
        @Test(arguments: [
            (UInt32(77), UInt64(1), "now", 1, true), // Same connection since.
            (77, 2, "now", 1, true), (77, 1, "earlier", 1, true), // Reconnected, but the serial is its own.
            (77, 2, "now", 2, false), // Two units share the serial.
            (0, 1, "now", 1, true), (0, 2, "now", 1, false), (0, 1, "earlier", 1, false),
            (0x0101_0101, 2, "now", 1, false), (1, 2, "now", 1, false), (.max, 2, "now", 1, false),
        ])
        func identity(serial: UInt32, proxy: UInt64, boot: String, units: Int, certain: Bool) {
            func target(_ path: String, proxy: UInt64) -> StandbyTarget {
                let route = StandbyRoute(path: path, vendor: 1, product: 2, serial: serial, address: 0x37)
                return StandbyTarget(route: route, id: 1, proxy: proxy, x: 0, y: 0)
            }
            let found = target("a", proxy: proxy)
            let record = StandbyRecord(session: UUID(), route: found.route, proxy: 1, bootSession: boot)
            let connected = [found] + (1 ..< units).map { target("other \($0)", proxy: 9) }
            #expect(record.isSurelySameMonitor(as: found, among: connected, bootSession: "now") == certain)
        }
    }

    // MARK: - The queue

    @MainActor
    struct StandbyBusTests {
        /// A queue and a clock that move only when the test says so.
        @MainActor
        private final class Rig {
            var queue: [@Sendable () -> Void] = []
            var clocks: [CheckedContinuation<Void, Never>] = []
            lazy var bus = StandbyBus(
                limit: .seconds(5),
                sleep: { _ in
                    await withCheckedContinuation { self.clocks.append($0) }
                },
                submit: { self.queue.append($0) }
            )

            func passLimit() {
                let due = clocks
                clocks = []
                due.forEach { $0.resume() }
            }

            func until(_ condition: () -> Bool) async throws {
                for _ in 0 ..< 400 where !condition() {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(condition())
            }
        }

        @Test func aCallThatIsStillQueuedAtTheLimitNeverStartsAndIsNoStall() async throws {
            let rig = Rig()
            let wire = Wire { _ in 4 }
            let ticket = StandbyIOTicket()
            let call = Task { await rig.bus.run(ticket: ticket) { wire.link.enterStandby($0) { true } } }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            rig.passLimit()
            #expect(await call.value == nil)
            #expect(!ticket.sentStandby)
            #expect(!rig.bus.isStalled)

            // Nothing more is queued until the queue moves.
            for _ in 0 ..< 50 {
                #expect(await rig.bus.run { _ in true } == nil)
            }
            #expect(rig.queue.count == 1)
            rig.queue.removeFirst()()
            try await Task.sleep(for: .milliseconds(20))
            #expect(wire.sent.isEmpty)
            let next = Task { await rig.bus.run { _ in true } }
            try await rig.until { rig.queue.count == 1 }
            rig.queue.removeFirst()()
            #expect(await next.value == true)
            rig.passLimit()
        }

        @Test func aCallThatStartedLateStillGetsItsFullTime() async throws {
            let rig = Rig()
            let release = DispatchSemaphore(value: 0)
            let call = Task {
                await rig.bus.run { _ in
                    release.wait()
                    return true
                }
            }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            DispatchQueue.global().async(execute: rig.queue.removeFirst())
            try await Task.sleep(for: .milliseconds(20))
            rig.passLimit()
            try await rig.until { rig.clocks.count == 1 }
            release.signal()
            #expect(await call.value == true)
            #expect(!rig.bus.isStalled)
            rig.passLimit()
        }

        @Test func aStandbyWriteStuckInTheDriverSendsAndReadsNothingMore() async throws {
            let rig = Rig()
            let release = DispatchSemaphore(value: 0)
            let wire = Wire(onSend: { _ in release.wait() }, reply: { _ in 4 })
            let ticket = StandbyIOTicket()
            var returned = 0
            let countReturn: @MainActor @Sendable () -> Void = {
                returned += 1
            }
            let call = Task {
                await rig.bus.run(ticket: ticket, onReturn: countReturn) { wire.link.enterStandby($0) { true } }
            }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            DispatchQueue.global().async(execute: rig.queue.removeFirst())
            try await rig.until { wire.sent.count == 1 }
            rig.passLimit()
            try await rig.until { rig.clocks.count == 1 }
            rig.passLimit()
            #expect(await call.value == nil)
            #expect(ticket.sentStandby, "the record must stay")
            #expect(rig.bus.isStalled)
            #expect(returned == 0)
            #expect(await rig.bus.run { _ in true } == nil)
            #expect(rig.queue.isEmpty)

            release.signal()
            try await rig.until { returned == 1 }
            #expect(wire.sent == [Wire.set(4)], "the second write and the read were fenced off")
            #expect(wire.received == 0)
            #expect(rig.bus.isStalled, "no new standby in this run")
            // Recovery may try again.
            let again = Task { await rig.bus.run { _ in true } }
            try await rig.until { rig.queue.count == 1 }
            rig.queue.removeFirst()()
            #expect(await again.value == true)
            rig.passLimit()
        }

        /// Standby and brightness share one real queue: nothing reaches a monitor while a call is inside it.
        @Test func brightnessWaitsForAStandbyCallInsteadOfTalkingOverIt() async throws {
            let display: CGDirectDisplayID = 990_001
            let manager = HardwareBrightnessManager(
                forTesting: true, ddcInterface: MockDDCInterface(), connectedExternalDisplayIDsProvider: { [display] },
                displayRefreshHandler: {}, hardwareBrightnessReadHandler: { _, _ in }
            )
            manager.enable()
            let release = DispatchSemaphore(value: 0)
            let started = Mutex(false)
            let call = Task {
                await manager.standbyBus.run { _ in
                    started.withLock { $0 = true }
                    release.wait()
                    return true
                }
            }
            for _ in 0 ..< 400 where !started.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            manager.probeAllDisplays()
            try await Task.sleep(for: .milliseconds(100))
            #expect(manager.capabilities[display] == nil)
            release.signal()
            #expect(await call.value == true)
            for _ in 0 ..< 400 where manager.capabilities[display] == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(manager.capabilities[display] != nil)
            await manager.disable()
        }
    }

#endif
