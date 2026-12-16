//
//  FollowDisplaySleepTests.swift
//  DimmerlyTests
//
//  Follow mode: start monitor standby shortly before the macOS display-sleep deadline.
//

import AppKit
@testable import Dimmerly
import IOKit.pwr_mgt
import XCTest

#if !APPSTORE
    @MainActor
    private final class Box<Value> {
        var value: Value
        init(_ value: Value) {
            self.value = value
        }
    }

    @MainActor
    final class FollowDisplaySleepTests: XCTestCase {
        private struct Rig {
            let manager: IdleTimerManager
            let center: NotificationCenter
            let idle: Box<TimeInterval>
            let session: Box<TimeInterval>
            let minutes: Box<Int?>
            let held: Box<Bool?>
            let eligible: Box<Bool>
            let unavailable: Box<Bool>
            let busy: Box<Bool>
            let starts: Box<Int>
            let entry: Box<AutomaticStandbyEntry?>
            let fixedFires: Box<Int>
            let authorizationChanges: Box<Int>
            let uptime: Box<TimeInterval>
        }

        private func makeRig(minutes: Int? = 10, follow: Bool = true, lead: TimeInterval = 10) -> Rig {
            let idle = Box<TimeInterval>(0)
            let center = NotificationCenter()
            let rig = Rig(
                manager: IdleTimerManager(
                    idleSecondsProvider: { idle.value }, displaySleepPreventedProvider: { false },
                    workspaceCenter: center, screenParametersCenter: center
                ),
                center: center, idle: idle, session: Box(0), minutes: Box(minutes), held: Box(false),
                eligible: Box(true), unavailable: Box(false), busy: Box(false), starts: Box(0),
                entry: Box(nil), fixedFires: Box(0), authorizationChanges: Box(0), uptime: Box(1000)
            )
            rig.manager.uptime = { rig.uptime.value }
            rig.manager.displaySleepMinutes = { rig.minutes.value }
            rig.manager.followLead = { lead }
            rig.manager.followEligible = { rig.eligible.value }
            rig.manager.screenUnavailable = { rig.unavailable.value }
            rig.manager.sessionIdleSecondsProvider = { rig.session.value }
            rig.manager.externalHold = { _ in rig.held.value }
            rig.manager.mayFireIdleAction = { !rig.busy.value }
            rig.manager.onFollowDeadlineApproaching = { entry in
                rig.starts.value += 1
                rig.entry.value = entry
            }
            rig.manager.onFollowAuthorizationChanged = { rig.authorizationChanges.value += 1 }
            rig.manager.onIdleThresholdReached = { rig.fixedFires.value += 1 }
            rig.manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: follow)
            return rig
        }

        private func tick(_ rig: Rig, idle: TimeInterval, session: TimeInterval? = nil) {
            rig.idle.value = idle
            rig.session.value = session ?? idle
            rig.manager.checkIdleTime()
        }

        func testStartsOnceAtTheLeadBeforeTheDeadline() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            for idle in [0, 100, 580, 589.5] as [TimeInterval] {
                tick(rig, idle: idle)
            }
            XCTAssertEqual(rig.starts.value, 0)
            tick(rig, idle: 590)
            tick(rig, idle: 592)
            XCTAssertEqual(rig.starts.value, 1)
            XCTAssertEqual(rig.fixedFires.value, 0, "No competing fixed-minute timer in follow mode")
        }

        func testMissedDeadlineIsSkippedUntilInputResets() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 594)
            tick(rig, idle: 595)
            XCTAssertEqual(rig.starts.value, 0, "Too late: enabled mid-idle, delayed timer or wake")
            tick(rig, idle: 3)
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testDisabledOrUnreadableTimeoutNeverStarts() {
            let rig = makeRig(minutes: 0)
            defer { rig.manager.stop() }
            for value in [0, nil] as [Int?] {
                rig.minutes.value = value
                tick(rig, idle: 590)
            }
            XCTAssertEqual(rig.starts.value, 0)
        }

        func testOneMinuteTimeoutWithShortAndLongLeads() {
            typealias Policy = FollowStandbyPolicy
            XCTAssertEqual(Policy.decision(idle: 57, timeoutMinutes: 1, lead: 2), .wait(1))
            XCTAssertEqual(Policy.decision(idle: 58, timeoutMinutes: 1, lead: 2), .start)
            XCTAssertEqual(Policy.decision(idle: 30, timeoutMinutes: 1, lead: 60), .skipIdlePeriod)
            XCTAssertEqual(Policy.decision(idle: 50, timeoutMinutes: 1, lead: 10), .start)
        }

        func testWaitsWhileAnotherProcessHoldsTheDisplayAndStartsInsideTheWindow() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.held.value = true
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 0)
            rig.held.value = false
            tick(rig, idle: 591)
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testUnreadableHoldStateNeverStarts() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.held.value = nil
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 0, "An indeterminate answer is a veto")
        }

        func testIneligibleBusyOrUnavailableScreenNeverStarts() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.eligible.value = false
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 0)
            // The fixed timer had this idle period. The next one is follow mode's again.
            rig.eligible.value = true
            tick(rig, idle: 1)
            rig.busy.value = true
            tick(rig, idle: 590)
            rig.busy.value = false
            rig.unavailable.value = true
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 0)
            rig.unavailable.value = false
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testChecksBeforeHoldAndBeforeLockCatchEveryChange() throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            let entry = try XCTUnwrap(rig.entry.value)
            tick(rig, idle: 591)
            XCTAssertTrue(entry.readyToLock(.beforeHold, nil))
            XCTAssertTrue(entry.readyToLock(.beforeLock, 42))

            rig.idle.value = 2
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Local input before the lock")
            rig.idle.value = 592
            rig.session.value = 1
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Remote input only in the combined session")
            rig.session.value = 592

            rig.minutes.value = 15
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Timeout changed")
            rig.minutes.value = nil
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Timeout unreadable")
            rig.minutes.value = 10

            rig.held.value = true
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "External hold")
            rig.held.value = nil
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Hold state unreadable")
            rig.held.value = false

            rig.unavailable.value = true
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Locked, asleep or off console")
            rig.unavailable.value = false

            rig.eligible.value = false
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Mode switched off")
            XCTAssertFalse(entry.authorized())
            rig.eligible.value = true

            rig.idle.value = 599.5
            rig.session.value = 599.5
            XCTAssertFalse(entry.readyToLock(.beforeHold, nil), "Too little time left to take the hold")
            XCTAssertTrue(entry.readyToLock(.beforeLock, 42), "Once held, macOS no longer sleeps the display")
        }

        func testSwitchingTheModeOffRevokesAnAttemptBeforeAndAfterTheLock() throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            let entry = try XCTUnwrap(rig.entry.value)
            XCTAssertTrue(entry.authorized())
            rig.manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: false)
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "A pending attempt ends when the manager restarts")
            rig.eligible.value = false
            XCTAssertFalse(entry.authorized(), "A locked session ends when the live opt-in is off")
        }

        func testMostRecentActivityDecidesEligibility() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590, session: 1)
            tick(rig, idle: 1, session: 590)
            XCTAssertEqual(rig.starts.value, 0, "Either clock showing recent input blocks the start")
            tick(rig, idle: 590, session: 591)
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testRemoteInputStartingAfterTheTickCancelsTheLock() throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590, session: 591)
            let entry = try XCTUnwrap(rig.entry.value)
            rig.session.value = 2
            rig.idle.value = 592
            XCTAssertFalse(entry.readyToLock(.beforeHold, nil))
            rig.session.value = 593
            XCTAssertTrue(entry.readyToLock(.beforeLock, 42), "Both clocks only moved forward")
        }

        func testScreenSleepDoesNotRevokeAnEstablishedLockedSession() async throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            let entry = try XCTUnwrap(rig.entry.value)
            let changesBefore = rig.authorizationChanges.value
            rig.center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Before the lock the event cancels")
            XCTAssertTrue(entry.authorized(), "After the lock the coordinator's recovery owns it")
            XCTAssertEqual(rig.authorizationChanges.value, changesBefore, "No revocation callback for a display sleep")
        }

        func testWakeLatchOnlyClearsOnFreshInputNotOnTimeoutChanges() async throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            rig.center.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await Task.sleep(for: .milliseconds(100))
            for minutes in [0, nil, 20, 10] as [Int?] {
                rig.minutes.value = minutes
                tick(rig, idle: 591)
            }
            tick(rig, idle: 592)
            XCTAssertEqual(rig.starts.value, 1, "Timeout reads and a moved target never rearm it")
            tick(rig, idle: 3)
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 2)
        }

        func testTheOneShotReallyFiresAtTheTarget() async throws {
            let began = ContinuousClock.now
            let idle = Box<TimeInterval>(0)
            let starts = Box(0)
            let manager = IdleTimerManager(
                idleSecondsProvider: { idle.value }, displaySleepPreventedProvider: { false },
                workspaceCenter: NotificationCenter()
            )
            defer { manager.stop() }
            manager.displaySleepMinutes = { 10 }
            manager.followLead = { 10 }
            manager.screenUnavailable = { false }
            manager.sessionIdleSecondsProvider = { idle.value }
            manager.externalHold = { _ in false }
            manager.onFollowDeadlineApproaching = { _ in starts.value += 1 }
            manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: true)
            // Idle time keeps growing with the wall clock, as it does when nobody touches the Mac.
            let base: TimeInterval = 589.2
            idle.value = base
            manager.checkIdleTime()
            XCTAssertEqual(starts.value, 0)
            for _ in 0 ..< 20 where starts.value == 0 {
                try await Task.sleep(for: .milliseconds(100))
                let elapsed = began.duration(to: ContinuousClock.now)
                idle.value = base + Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18
            }
            XCTAssertEqual(starts.value, 1, "The scheduled wake-up started the attempt on its own")
        }

        func testDisplayReconfigurationEndsOnlyThePendingAttempt() async throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            let entry = try XCTUnwrap(rig.entry.value)
            XCTAssertTrue(entry.readyToLock(.beforeLock, 42))
            rig.center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42), "Reconfigured before the lock")
            XCTAssertTrue(entry.authorized(), "An established locked session is left to the coordinator")
            tick(rig, idle: 592)
            XCTAssertEqual(rig.starts.value, 1, "No input happened, so no second attempt either")
        }

        func testWakeLatchClearsOnNewInputEvenFromNearZeroIdle() async throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.uptime.value = 1000
            tick(rig, idle: 0.1)
            rig.center.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await Task.sleep(for: .milliseconds(100))
            // The Mac idles on: the last-input time stays where it was, so the latch holds.
            rig.uptime.value = 1589.9
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 0, "Idle time alone never rearms after a wake")
            // New input a long time after the latch was set, itself at a near-zero idle reading.
            rig.uptime.value = 1700
            tick(rig, idle: 0.05)
            rig.uptime.value = 1700 + 589.95
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testLockDispatchResolvesFirstThenChecksTheWindowAndCancellation() async {
            typealias Lock = @Sendable () -> Int32
            let clock = ContinuousClock()
            let slow: @Sendable () -> Lock? = {
                Thread.sleep(forTimeInterval: 0.2)
                return { 0 }
            }
            let guardOK: @MainActor @Sendable () -> Bool = { true }

            let missed = await DisplayStandbySystem.dispatchLock(
                resolve: slow, automaticGuard: guardOK, deadline: clock.now + .milliseconds(60), clock: clock
            )
            XCTAssertNil(missed, "The slow symbol load used up the window, so nothing is invoked")

            let manualMissed = await DisplayStandbySystem.dispatchLock(
                resolve: slow, automaticGuard: nil, deadline: clock.now + .milliseconds(60), clock: clock
            )
            XCTAssertNil(manualMissed, "The final window check also protects the invoking task itself")

            let task = Task {
                await DisplayStandbySystem.dispatchLock(
                    resolve: { Thread.sleep(forTimeInterval: 0.2); return { 0 } },
                    automaticGuard: guardOK, deadline: clock.now + .seconds(5), clock: clock
                )
            }
            try? await Task.sleep(for: .milliseconds(50))
            task.cancel()
            let cancelled = await task.value
            XCTAssertNil(cancelled, "Cancelled while resolving: nothing is invoked")

            let fine = await DisplayStandbySystem.dispatchLock(
                resolve: { { 7 } }, automaticGuard: guardOK, deadline: clock.now + .seconds(5), clock: clock
            )
            XCTAssertEqual(fine, 7)
            let noSymbol = await DisplayStandbySystem.dispatchLock(
                resolve: { nil }, automaticGuard: nil, deadline: clock.now + .seconds(5), clock: clock
            )
            XCTAssertEqual(noSymbol, -1, "A missing symbol reports failure for the existing handling")
        }

        func testDispatchGuardChecksDeadlineAndCancellationAfterTheActorHop() async {
            let clock = ContinuousClock()
            let later = clock.now + .seconds(5)
            let past = clock.now - .seconds(1)
            let allow: @MainActor @Sendable () -> Bool = { true }
            let deny: @MainActor @Sendable () -> Bool = { false }
            let manual = await DisplayStandbySystem.authorizeDispatch(nil, deadline: past, clock: clock)
            XCTAssertTrue(manual, "The manual action has no guard and no extra window check")
            let open = await DisplayStandbySystem.authorizeDispatch(allow, deadline: later, clock: clock)
            XCTAssertTrue(open)
            let vetoed = await DisplayStandbySystem.authorizeDispatch(deny, deadline: later, clock: clock)
            XCTAssertFalse(vetoed)
            let expired = await DisplayStandbySystem.authorizeDispatch(allow, deadline: past, clock: clock)
            XCTAssertFalse(expired, "A request that outlived its window must not dispatch")
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await DisplayStandbySystem.authorizeDispatch(allow, deadline: later, clock: clock)
            }.value
            XCTAssertFalse(cancelled)
        }

        func testSleepWakeAndSessionChangesRevokeAnAttemptAndNeedFreshInput() async throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            let entry = try XCTUnwrap(rig.entry.value)
            rig.center.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42))
            tick(rig, idle: 591)
            XCTAssertEqual(rig.starts.value, 1, "The stale idle reading must not start a second attempt after wake")
            tick(rig, idle: 5)
            tick(rig, idle: 590)
            XCTAssertEqual(rig.starts.value, 2, "Fresh input rearms it")
        }

        func testNearDeadlineWakeIsScheduledAndStoppingCancelsIt() {
            let rig = makeRig()
            tick(rig, idle: 585)
            XCTAssertTrue(rig.manager.followCheckScheduled)
            rig.manager.stop()
            XCTAssertFalse(rig.manager.followCheckScheduled)
            let far = makeRig()
            defer { far.manager.stop() }
            tick(far, idle: 100)
            XCTAssertFalse(far.manager.followCheckScheduled, "Far from the deadline the 10 s poll is enough")
        }

        func testFixedMinuteTimerIsUnchangedWhenFollowIsOff() {
            let rig = makeRig(follow: false)
            defer { rig.manager.stop() }
            tick(rig, idle: 299)
            tick(rig, idle: 300)
            tick(rig, idle: 300)
            XCTAssertEqual(rig.fixedFires.value, 1)
            XCTAssertEqual(rig.starts.value, 0)
        }

        func testSwitchingFollowModeOffRestoresTheFixedTimer() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: false)
            tick(rig, idle: 300)
            XCTAssertEqual(rig.fixedFires.value, 1)
            XCTAssertEqual(rig.starts.value, 0)
        }

        func testPolicyDecisionBoundaries() {
            typealias Policy = FollowStandbyPolicy
            XCTAssertEqual(Policy.decision(idle: 0, timeoutMinutes: 10, lead: 10), .wait(590))
            XCTAssertEqual(Policy.decision(idle: 590, timeoutMinutes: 10, lead: 10), .start)
            XCTAssertEqual(Policy.decision(idle: 593, timeoutMinutes: 10, lead: 10), .start)
            XCTAssertEqual(Policy.decision(idle: 593.01, timeoutMinutes: 10, lead: 10), .skipIdlePeriod)
            XCTAssertEqual(Policy.decision(idle: 5, timeoutMinutes: 0, lead: 10), .skipIdlePeriod)
            XCTAssertEqual(Policy.decision(idle: .nan, timeoutMinutes: 10, lead: 10), .skipIdlePeriod)
            XCTAssertEqual(Policy.decision(idle: -1, timeoutMinutes: 10, lead: 10), .skipIdlePeriod)
        }

        func testExternalHoldIgnoresOnlyTheAttemptsOwnAssertion() {
            let type = "PreventUserIdleDisplaySleep"
            func entry(id: UInt32, level: Int = 255, kind: String = type) -> [String: Any] {
                ["AssertType": kind, "AssertionTrueType": kind, "AssertLevel": level, "AssertionId": id]
            }
            typealias Holds = FollowAssertions
            let pid: pid_t = 100
            let own: [NSNumber: [[String: Any]]] = [NSNumber(value: pid): [entry(id: 42)]]
            XCTAssertEqual(Holds.externalHold(in: own, excluding: 42, ownPID: pid), false)
            XCTAssertEqual(Holds.externalHold(in: own, excluding: nil, ownPID: pid), true)
            let foreign: [NSNumber: [[String: Any]]] = [NSNumber(value: pid): [entry(id: 42)], 7: [entry(id: 42)]]
            XCTAssertEqual(Holds.externalHold(in: foreign, excluding: 42, ownPID: pid), true,
                           "Same id in another process is not ours")
            let released: [NSNumber: [[String: Any]]] = [7: [entry(id: 9, level: 0)]]
            XCTAssertEqual(Holds.externalHold(in: released, excluding: nil, ownPID: pid), false)
            let other: [NSNumber: [[String: Any]]] = [7: [entry(id: 9, kind: "PreventUserIdleSystemSleep")]]
            XCTAssertEqual(Holds.externalHold(in: other, excluding: nil, ownPID: pid), false)
            let internalHold: [NSNumber: [[String: Any]]] = [
                7: [entry(id: 9, kind: "InternalPreventDisplaySleep")], NSNumber(value: pid): [entry(id: 42)],
            ]
            XCTAssertEqual(Holds.externalHold(in: internalHold, excluding: 42, ownPID: pid), true,
                           "Internal display-sleep holds have the same effect")
            XCTAssertNil(Holds.externalHold(in: foreign, excluding: 99, ownPID: pid),
                         "The attempt's own hold must be positively found")
            let malformed: [NSNumber: [[String: Any]]] = [7: [["AssertionId": 9]]]
            XCTAssertNil(Holds.externalHold(in: malformed, excluding: nil, ownPID: pid), "Unreadable is a veto")
        }

        func testLiveAssertionShapeIdentifiesTheProcessesOwnHold() {
            var assertion = IOPMAssertionID(0)
            XCTAssertEqual(
                IOPMAssertionCreateWithName(
                    kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "DimmerlyTests live shape probe" as CFString, &assertion
                ), kIOReturnSuccess
            )
            defer { IOPMAssertionRelease(assertion) }
            XCTAssertNotNil(FollowAssertions.externalDisplaySleepHold(excluding: assertion), "Own hold found")
            XCTAssertEqual(FollowAssertions.externalDisplaySleepHold(excluding: nil), true)
            XCTAssertNil(FollowAssertions.externalDisplaySleepHold(excluding: assertion &+ 1_000_000))
        }

        func testTheActiveTimeoutIsReadableAndUnchangedByAHeldAssertion() {
            let before = DisplaySleepTimeout.activeMinutes()
            XCTAssertNotNil(before)
            XCTAssertTrue((0 ... 24 * 60).contains(before ?? -1))
            var assertion = IOPMAssertionID(0)
            XCTAssertEqual(
                IOPMAssertionCreateWithName(
                    kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "DimmerlyTests aggressiveness probe" as CFString, &assertion
                ), kIOReturnSuccess
            )
            defer { IOPMAssertionRelease(assertion) }
            XCTAssertEqual(DisplaySleepTimeout.activeMinutes(), before)
        }
    }
#endif
