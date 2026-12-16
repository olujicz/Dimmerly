//
//  AutomaticStandbyTests.swift
//  DimmerlyTests
//
//  Automatic standby entry driven by a real idle timer manager and the coordinator together.
//

import CoreGraphics
@testable import Dimmerly
import Foundation
import Testing

#if !APPSTORE
    @MainActor
    struct AutomaticStandbyTests {
        // MARK: Automatic start through the real idle timer manager

        @Test func automaticEntryIsNotVetoedByItsOwnHoldButIsByAnExternalOne() async {
            let own = FollowRig()
            defer { own.manager.stop() }
            let ownFixture = StandbyFixture()
            ownFixture.afterAssert = { own.held = [42] }
            let ownCoordinator = ownFixture.makeCoordinator()
            await ownCoordinator.perform(enabled: true, automaticEntry: own.startEntry())
            #expect(ownFixture.events.contains("off"), "Dimmerly's own hold must not stop the lock")
            let lockIndex = ownFixture.events.firstIndex(of: "lock") ?? .max
            let offIndex = ownFixture.events.firstIndex(of: "off") ?? 0
            #expect(lockIndex < offIndex)

            let foreign = FollowRig()
            defer { foreign.manager.stop() }
            let foreignFixture = StandbyFixture()
            foreignFixture.afterAssert = { foreign.held = [42, 7] }
            await foreignFixture.makeCoordinator().perform(enabled: true, automaticEntry: foreign.startEntry())
            #expect(foreignFixture.events == ["read", "assert", "release"])
        }

        @Test func aHoldForAnUnresolvedMonitorDoesNotKeepFollowModeFromStarting() {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            rig.held = [42]
            rig.manager.ownHold = { 42 }
            #expect(rig.startEntry().authorized())
        }

        @Test func unreadableHoldStateBlocksTheLock() async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            let entry = rig.startEntry()
            rig.manager.externalHold = { _ in nil }
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: entry)
            #expect(fixture.events == ["read"])
        }

        @Test func turningTheModeOffDuringPreflightOrAfterTheHoldStopsBeforeTheLock() async {
            for stage in ["preflight", "hold"] {
                let rig = FollowRig()
                defer { rig.manager.stop() }
                let fixture = StandbyFixture()
                let off = { rig.turnOff() }
                if stage == "preflight" {
                    fixture.onRead = off
                } else {
                    fixture.afterAssert = off
                }
                await fixture.makeCoordinator().perform(enabled: true, automaticEntry: rig.startEntry())
                #expect(fixture.events == (stage == "preflight" ? ["read"] : ["read", "assert", "release"]))
            }
        }

        @Test func switchingFollowOffWhileHoldingRestoresTheDisplaysAndStopsReentry() async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            rig.manager.onFollowAuthorizationChanged = { coordinator.automaticAuthorizationChanged() }
            fixture.afterStandby = { _ in
                rig.turnOff()
            }
            await coordinator.perform(enabled: true, automaticEntry: rig.startEntry())
            #expect(fixture.events.filter { $0 == "off" }.count == 1)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(!coordinator.blocksSleep)
        }

        @Test(arguments: [false, true])
        func inputArrivingWhileTheLockIsQueuedCancelsIt(remote: Bool) async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            fixture.beforeLockDispatch = {
                if remote {
                    rig.session = 1
                } else {
                    rig.idle = 1
                }
            }
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: rig.startEntry())
            #expect(fixture.events == ["read", "assert", "lock vetoed", "release"])
        }

        @Test func aTopologyChangeAfterPreflightStopsBeforeTheLock() async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            fixture.afterAssert = {
                fixture.otherTarget = StandbyTarget(
                    route: StandbyRoute(path: "other", vendor: 1, product: 9, serial: 4, address: 0x37),
                    id: 2, proxy: 3, x: 0, y: 0
                )
            }
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: rig.startEntry())
            #expect(fixture.events == ["read", "assert", "release"])
        }

        @Test(arguments: ["new screen", "moved origin"])
        func aReconfigurationAfterTheFullComparisonStopsTheDispatch(change: String) async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            // Runs after the post-hold comparison, with the original display id still active.
            fixture.beforeLockDispatch = {
                if change == "new screen" {
                    fixture.layout?[5] = CGRect(x: 200, y: 0, width: 100, height: 100)
                } else {
                    fixture.layout?[1] = CGRect(x: 50, y: 0, width: 100, height: 100)
                }
            }
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: rig.startEntry())
            #expect(fixture.events == ["read", "assert", "lock vetoed", "release"])
        }

        @Test(arguments: [0, 1])
        func manualActionUsesNativeSleepWhenTheLayoutIsUnreadableOrMissingATarget(kind: Int) async {
            let fixture = StandbyFixture()
            fixture.layout = kind == 0 ? nil : [9: CGRect(x: 0, y: 0, width: 10, height: 10)]
            await fixture.makeCoordinator().perform(enabled: true)
            #expect(fixture.events == ["native"])
            let empty = StandbyFixture()
            empty.layout = [:]
            await empty.makeCoordinator().perform(enabled: true)
            #expect(empty.events == ["native"])
        }

        @Test(arguments: ["before the hold", "after the hold", "at dispatch"],
              ["unreadable", "empty", "missing target"])
        func anUnreadableOrIncompleteLayoutVetoesTheLock(when: String, failure: String) async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            let bad: [UInt32: CGRect]? = switch failure {
            case "unreadable": nil
            case "empty": [:]
            default: [9: CGRect(x: 0, y: 0, width: 10, height: 10)]
            }
            switch when {
            case "before the hold": fixture.layout = bad
            case "after the hold": fixture.afterAssert = { fixture.layout = bad }
            default: fixture.beforeLockDispatch = { fixture.layout = bad }
            }
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: rig.startEntry())
            let expected: [String] = switch when {
            case "before the hold": []
            case "after the hold": ["read", "assert", "release"]
            default: ["read", "assert", "lock vetoed", "release"]
            }
            #expect(fixture.events == expected, "No native sleep: macOS keeps its own timer")
        }

        @Test func aLayoutCoveringOnlyOneOfTwoSelectedMonitorsVetoesTheLock() async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            fixture.otherTarget = StandbyTarget(
                route: StandbyRoute(path: "other", vendor: 1, product: 2, serial: 4, address: 0x37),
                id: 2, proxy: 3, x: 100, y: 0
            )
            fixture.layout = [1: CGRect(x: 0, y: 0, width: 100, height: 100)]
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: rig.startEntry())
            #expect(fixture.events.isEmpty)
        }

        @Test func aStartThatRanPastTheDeadlineDoesNotTakeTheHold() async {
            let rig = FollowRig()
            defer { rig.manager.stop() }
            let fixture = StandbyFixture()
            let entry = rig.startEntry()
            fixture.onRead = { rig.idle = 599.5; rig.session = 599.5 }
            await fixture.makeCoordinator().perform(enabled: true, automaticEntry: entry)
            #expect(fixture.events == ["read"])
        }
    }

    extension AutomaticStandbyEntry {
        static func stub(_ ready: Bool) -> AutomaticStandbyEntry {
            AutomaticStandbyEntry(authorized: { true }, readyToLock: { _, _ in ready })
        }
    }

    /// A real idle timer manager with controllable inputs, to start an automatic attempt.
    @MainActor
    private final class FollowRig {
        private final class State {
            var idle: TimeInterval = 0
            var session: TimeInterval = 0
            var held: [UInt32] = []
            var enabled = true
            var entry: AutomaticStandbyEntry?
        }

        private let state = State()
        let manager: IdleTimerManager
        var idle: TimeInterval {
            get { state.idle } set { state.idle = newValue }
        }

        var session: TimeInterval {
            get { state.session } set { state.session = newValue }
        }

        var held: [UInt32] {
            get { state.held } set { state.held = newValue }
        }

        init() {
            let state = state
            manager = IdleTimerManager(
                idleSecondsProvider: { state.idle }, displaySleepPreventedProvider: { false },
                workspaceCenter: NotificationCenter()
            )
            manager.displaySleepMinutes = { 10 }
            manager.followLead = { 10 }
            manager.screenUnavailable = { false }
            manager.followEligible = { state.enabled }
            manager.sessionIdleSecondsProvider = { state.session }
            manager.externalHold = { own in state.held.contains { $0 != own } }
            manager.onFollowDeadlineApproaching = { state.entry = $0 }
            manager.apply(enabled: true, thresholdMinutes: 5, followsDisplaySleep: true)
        }

        func turnOff() {
            state.enabled = false
            manager.apply(enabled: false, thresholdMinutes: 5, followsDisplaySleep: false)
        }

        /// Reaches the start window and returns the entry the manager hands to the coordinator.
        func startEntry() -> AutomaticStandbyEntry {
            idle = 590
            session = 590
            manager.checkIdleTime()
            return state.entry!
        }
    }
#endif
