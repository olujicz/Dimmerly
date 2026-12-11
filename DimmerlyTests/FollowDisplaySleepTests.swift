//
//  FollowDisplaySleepTests.swift
//  DimmerlyTests
//
//  Follow mode: start monitor standby shortly before the macOS display-sleep deadline.
//

@testable import Dimmerly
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
            let idle: Box<TimeInterval>
            let minutes: Box<Int?>
            let prevented: Box<Bool>
            let eligible: Box<Bool>
            let unavailable: Box<Bool>
            let busy: Box<Bool>
            let starts: Box<Int>
            let gate: Box<(() -> Bool)?>
            let fixedFires: Box<Int>
        }

        private func makeRig(minutes: Int? = 10, follow: Bool = true) -> Rig {
            let idle = Box<TimeInterval>(0)
            let prevented = Box(false)
            let rig = Rig(
                manager: IdleTimerManager(
                    idleSecondsProvider: { idle.value }, displaySleepPreventedProvider: { prevented.value }
                ),
                idle: idle, minutes: Box(minutes), prevented: prevented, eligible: Box(true),
                unavailable: Box(false), busy: Box(false), starts: Box(0), gate: Box(nil), fixedFires: Box(0)
            )
            rig.manager.displaySleepMinutes = { rig.minutes.value }
            rig.manager.followLead = { 10 }
            rig.manager.followEligible = { rig.eligible.value }
            rig.manager.screenUnavailable = { rig.unavailable.value }
            rig.manager.mayFireIdleAction = { !rig.busy.value }
            rig.manager.onFollowDeadlineApproaching = { gate in
                rig.starts.value += 1
                rig.gate.value = gate
            }
            rig.manager.onIdleThresholdReached = { rig.fixedFires.value += 1 }
            rig.manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: follow)
            return rig
        }

        func testStartsOnceAtTheLeadBeforeTheDeadline() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            for idle in [0, 100, 580, 589.5] as [TimeInterval] {
                rig.idle.value = idle
                rig.manager.checkIdleTime()
            }
            XCTAssertEqual(rig.starts.value, 0)
            rig.idle.value = 590
            rig.manager.checkIdleTime()
            rig.idle.value = 592
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 1)
            XCTAssertEqual(rig.fixedFires.value, 0, "No competing fixed-minute timer in follow mode")
        }

        func testMissedDeadlineIsSkippedUntilInputResets() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.idle.value = 594
            rig.manager.checkIdleTime()
            rig.idle.value = 595
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 0, "Too late: enabled mid-idle, delayed timer or wake")
            rig.idle.value = 3
            rig.manager.checkIdleTime()
            rig.idle.value = 590
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testDisabledMissingOrTooShortTimeoutNeverStarts() {
            let rig = makeRig(minutes: 0)
            defer { rig.manager.stop() }
            for value in [0, nil, 1] as [Int?] {
                rig.minutes.value = value
                rig.idle.value = value == 1 ? 51 : 590
                rig.manager.checkIdleTime()
            }
            XCTAssertEqual(rig.starts.value, 1, "Only the one-minute timeout has a usable deadline")
        }

        func testWaitsWhileDisplaySleepIsPreventedAndStartsInsideTheWindow() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.prevented.value = true
            rig.idle.value = 590
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 0)
            rig.prevented.value = false
            rig.idle.value = 591
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testIneligibleBusyOrUnavailableScreenNeverStarts() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.idle.value = 590
            rig.eligible.value = false
            rig.manager.checkIdleTime()
            rig.eligible.value = true
            rig.busy.value = true
            rig.manager.checkIdleTime()
            rig.busy.value = false
            rig.unavailable.value = true
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 0)
            rig.unavailable.value = false
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.starts.value, 1)
        }

        func testFinalCheckRejectsReturnChangedTimeoutAssertionAndLateStart() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.idle.value = 590
            rig.manager.checkIdleTime()
            let gate = try? XCTUnwrap(rig.gate.value)
            rig.idle.value = 591
            XCTAssertEqual(gate?(), true)

            rig.idle.value = 2
            XCTAssertEqual(gate?(), false, "Person returned before the lock")

            rig.idle.value = 592
            rig.minutes.value = 15
            XCTAssertEqual(gate?(), false, "Power profile or timeout changed")
            rig.minutes.value = 10

            rig.prevented.value = true
            XCTAssertEqual(gate?(), false, "Video or presentation started")
            rig.prevented.value = false

            rig.unavailable.value = true
            XCTAssertEqual(gate?(), false, "Screen locked or asleep during the preflight")
            rig.unavailable.value = false

            rig.eligible.value = false
            XCTAssertEqual(gate?(), false)
            rig.eligible.value = true

            rig.idle.value = 599.5
            XCTAssertEqual(gate?(), false, "A slow preflight left too little time before macOS acts")
        }

        func testFixedMinuteTimerIsUnchangedWhenFollowIsOff() {
            let rig = makeRig(follow: false)
            defer { rig.manager.stop() }
            rig.idle.value = 299
            rig.manager.checkIdleTime()
            rig.idle.value = 300
            rig.manager.checkIdleTime()
            rig.manager.checkIdleTime()
            XCTAssertEqual(rig.fixedFires.value, 1)
            XCTAssertEqual(rig.starts.value, 0)
        }

        func testSwitchingFollowModeOffRestoresTheFixedTimer() {
            let rig = makeRig()
            defer { rig.manager.stop() }
            rig.manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: false)
            rig.idle.value = 300
            rig.manager.checkIdleTime()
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

        func testTheActiveTimeoutIsReadableWithoutPrivileges() {
            let minutes = DisplaySleepTimeout.activeMinutes()
            XCTAssertNotNil(minutes)
            XCTAssertTrue((0 ... 24 * 60).contains(minutes ?? -1))
        }
    }
#endif
