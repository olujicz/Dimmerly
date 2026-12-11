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
        init(_ value: Value) { self.value = value }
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
        }

        private func makeRig(minutes: Int? = 10, follow: Bool = true, lead: TimeInterval = 10) -> Rig {
            let idle = Box<TimeInterval>(0)
            let center = NotificationCenter()
            let rig = Rig(
                manager: IdleTimerManager(
                    idleSecondsProvider: { idle.value }, displaySleepPreventedProvider: { false },
                    workspaceCenter: center
                ),
                center: center, idle: idle, session: Box(0), minutes: Box(minutes), held: Box(false),
                eligible: Box(true), unavailable: Box(false), busy: Box(false), starts: Box(0),
                entry: Box(nil), fixedFires: Box(0), authorizationChanges: Box(0)
            )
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

        private func tick(_ rig: Rig, idle: TimeInterval) {
            rig.idle.value = idle
            rig.session.value = idle
            rig.manager.checkIdleTime()
        }

        func testStartsOnceAtTheLeadBeforeTheDeadline() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            for idle in [0, 100, 580, 589.5] as [TimeInterval] { tick(rig, idle: idle) }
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
            rig.eligible.value = true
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

        func testStoppingOrChangingTheModeRevokesAnAttempt() throws {
            let rig = makeRig()
            defer { rig.manager.stop() }
            tick(rig, idle: 590)
            let entry = try XCTUnwrap(rig.entry.value)
            XCTAssertTrue(entry.authorized())
            rig.manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: false)
            XCTAssertFalse(entry.authorized())
            XCTAssertFalse(entry.readyToLock(.beforeLock, 42))
            XCTAssertGreaterThan(rig.authorizationChanges.value, 0)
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
            let malformed: [NSNumber: [[String: Any]]] = [7: [["AssertionId": 9]]]
            XCTAssertNil(Holds.externalHold(in: malformed, excluding: nil, ownPID: pid), "Unreadable is a veto")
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
