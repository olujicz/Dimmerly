//
//  DisplayStandbyTests.swift
//  DimmerlyTests
//

import AppKit
import CoreGraphics
@testable import Dimmerly
import Foundation
import SwiftUI
import Testing

#if !APPSTORE
    @MainActor
    struct DisplayStandbyTests {
        @Test(arguments: [UInt16(2), 3, 4], [0, 1, 2, 3, 4])
        func lockBeforeStandbyAndWakeBeforeRelease(reply: UInt16, inputIndex: Int) async {
            let fixture = StandbyFixture(reply: reply, inputIndex: inputIndex)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == [
                "read", "assert", "lock", "helper", "journal", "off", "activity", "wake", "clear", "release", "disarm",
            ])
        }

        @Test func lockScreenDisplaySleepWakesWithoutAQuartzKeySample() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            fixture.afterSleep = { fixture in
                guard fixture.standbyAt != nil, fixture.locked else { return }
                if fixture.wakeTimes.isEmpty {
                    coordinator.handleDisplaysDidSleep()
                } else {
                    fixture.locked = false
                }
            }
            await coordinator.perform(enabled: true)
            fixture.afterSleep = { _ in }
            #expect(fixture.events.suffix(5) == ["activity", "wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func lockTimeoutUsesNativeSleep() async {
            let fixture = StandbyFixture(locks: false)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "release", "native"])
        }

        @Test func lockedWakeRepeatsStandbyAndKeepsAssertionUntilUnlock() async throws {
            let fixture = StandbyFixture()
            var inputAt: Duration?
            fixture.afterSleep = { fixture in
                if fixture.wakeTimes.count == 1, inputAt == nil, fixture.elapsed >= .seconds(45) {
                    inputAt = fixture.elapsed
                    fixture.retryInputs += 1
                }
                if fixture.events.count(where: { $0 == "off" }) == 2, fixture.wakeTimes.count == 1 {
                    fixture.retryInputs = 2
                }
                if fixture.wakeTimes.count == 2 {
                    fixture.locked = false
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(try #require(fixture.standbyAt) >= #require(inputAt) + .seconds(60))
            #expect(fixture.events == [
                "read", "assert", "lock", "helper",
                "journal", "off", "activity", "wake", "clear",
                "journal", "off", "activity", "wake", "clear", "release", "disarm",
            ])
            #expect(fixture.events.count(where: { $0 == "read" }) == 1)
            #expect(coordinator.unresolved.isEmpty)
            #expect(!coordinator.blocksSleep)
        }

        @Test func lockScreenCancellingAgainDuringGraceRestoresDisplayActivity() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            fixture.afterSleep = { fixture in
                if fixture.events.last == "clear" {
                    coordinator.handleDisplaysDidSleep()
                } else if fixture.events.last == "activity" {
                    fixture.locked = false
                }
            }
            await coordinator.perform(enabled: true)
            fixture.afterSleep = { _ in }
            #expect(fixture.events.suffix(6) == ["activity", "wake", "clear", "activity", "release", "disarm"])
        }

        @Test func displaySleepDuringDDCWakeRestoresSignalBeforeRecoveryCompletes() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            fixture.wakeResult = { _ in
                coordinator.handleDisplaysDidSleep()
                return .verified
            }
            await coordinator.perform(enabled: true)
            fixture.wakeResult = { _ in .verified }
            #expect(fixture.events.suffix(6) == ["activity", "wake", "activity", "clear", "release", "disarm"])
        }

        @Test func graceDoesNotExtendTheOriginalAssertionDeadline() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let deadline = StandbyPolicy.assertionHoldLimit
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil, fixture.retryInputs == 0 {
                    fixture.elapsed = deadline - .seconds(1)
                    fixture.retryInputs = 1
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.locked)
            #expect(fixture.wakeTimes == [deadline - .seconds(1)])
            #expect(fixture.elapsed >= deadline && fixture.elapsed < .seconds(StandbyPolicy.maximumAwakeSeconds))
            #expect(fixture.events.count(where: { $0 == "off" }) == 1)
            #expect(fixture.events.suffix(2) == ["release", "disarm"])
            #expect(coordinator.unresolved.isEmpty)
        }

        @Test func unqualifiedSetupUsesNativeSleep() async {
            let fixture = StandbyFixture(qualified: false)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["native"])
        }

        @Test(arguments: [UInt16(0), 5])
        func badReplyRecoversWithoutNativeSleep(reply: UInt16) async {
            let fixture = StandbyFixture(reply: reply)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(!fixture.events.contains("native"))
            #expect(coordinator.qualifications.isEmpty)
        }

        @Test(arguments: [false, true])
        func verifiedPendingWakeContinuesRequestedAction(enabled: Bool) async {
            let fixture = StandbyFixture(pending: true)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: enabled)
            #expect(fixture.events.prefix(5) == ["assert", "wake", "clear", "release", enabled ? "read" : "native"])
            #expect(fixture.events.contains("off") == enabled)
            #expect(coordinator.unresolved.isEmpty)
        }

        @Test func unresolvedPendingWakeLocksAndDimsWithoutSleeping() async {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            fixture.locked = false
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(2) == ["lock", "dim"])
            #expect(!fixture.events.contains("native"))
            #expect(!fixture.events.contains("off"))
            #expect(coordinator.unresolved.records.count == 1)
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test func requestDuringBackgroundRetryContinuesAfterWake() async {
            let fixture = StandbyFixture()
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)

            var backgroundWake: CheckedContinuation<Void, Never>?
            fixture.beforeWakeReturns = {
                await withCheckedContinuation {
                    backgroundWake = $0
                    fixture.signalProgress()
                }
            }
            await fixture.waitUntil(withinSteps: 30) { backgroundWake != nil }
            fixture.afterSleep = { _ in
                backgroundWake?.resume()
                backgroundWake = nil
            }
            fixture.wakeResult = { _ in .verified }
            await coordinator.perform(enabled: false)
            fixture.afterSleep = { _ in }
            fixture.beforeWakeReturns = {}
            #expect(fixture.events.suffix(5) == ["wake", "clear", "release", "disarm", "native"])
            #expect(coordinator.unresolved.isEmpty)
        }

        @Test func launchRecoversPendingWake() async {
            let fixture = StandbyFixture(pending: true)
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(fixture.events == ["assert", "wake", "clear", "release"])
            #expect(coordinator.unresolved.isEmpty)
        }

        @Test func failedHelperPreventsWrites() async {
            let fixture = StandbyFixture(helperReady: false)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "native", "release"])
            #expect(coordinator.helperUnavailable)
        }

        @Test func failedJournalPreventsWrites() async {
            let fixture = StandbyFixture()
            fixture.failsToSave = { !$0.isEmpty }
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "journal", "native", "release", "disarm"])
            #expect(!coordinator.journalAvailable)
        }

        @Test func inputBeforeFirstWriteStopsEntry() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = 2
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func unlockWithoutInputWakesAndKeepsQualification() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil {
                    fixture.locked = false
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func missingInputSampleWakesAndKeepsQualification() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil {
                    fixture.inputReadable = false
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func modifierReleaseAndGracePrecedeTheInputBaseline() async throws {
            let fixture = StandbyFixture()
            fixture.releaseAfter = .milliseconds(400)
            fixture.samplesBeforeInput = 5
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(try #require(fixture.standbyAt) >= .milliseconds(700))
            #expect(fixture.events.contains("off"))
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func heldInvocationTimesOutWithoutStandbyOrDisqualification() async {
            let fixture = StandbyFixture()
            fixture.releaseAfter = .seconds(2)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "release"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func topologyChangeDuringHoldWakesAndKeepsQualification() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.elapsed >= .seconds(1), fixture.standbyAt != nil {
                    fixture.targetsAvailable = false
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test(arguments: ["hold", "entry", "unlock", "abort", "new ID"])
        func targetDropoutRevokesOnlyTheDroppedMonitor(reason: String) async {
            let fixture = StandbyFixture()
            let other = StandbyTarget(
                route: StandbyRoute(path: "other", vendor: 1, product: 2, serial: 4, address: 0x37),
                id: 2, proxy: 3, x: 100, y: 0
            )
            fixture.otherTarget = other
            fixture.samplesBeforeInput = .max
            if reason == "entry" {
                fixture.afterStandby = { $0.targetActive = false }
            }
            let coordinator = fixture.makeCoordinator()
            fixture.afterSleep = { fixture in
                if fixture.elapsed >= .milliseconds(1350), fixture.standbyAt != nil {
                    fixture.targetActive = false
                    if reason == "unlock" {
                        fixture.locked = false
                    }
                    if reason == "abort" {
                        coordinator.interrupt()
                    }
                    if reason == "new ID" {
                        fixture.reenumeratedTarget = StandbyTarget(
                            route: fixture.target.route, id: 3, proxy: fixture.target.proxy, x: 0, y: 0
                        )
                    }
                }
            }
            await coordinator.perform(enabled: true)
            fixture.afterSleep = { _ in }
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            let expected = reason == "hold" || reason == "entry"
                ? Set([other.route]) : Set([fixture.target.route, other.route])
            #expect(Set(coordinator.qualifications.map(\.route)) == expected)
        }

        @Test func pendingWakeRetriesAfterForegroundBudget() async throws {
            let fixture = StandbyFixture()
            fixture.wakeResult = { $0.elapsed >= .seconds(17) ? .verified : .unverified() }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            #expect(!coordinator.unresolved.isEmpty)
            #expect(!fixture.events.contains("release"), "the signal is held until the wake is verified")
            await fixture.waitUntil(withinSteps: 120) { coordinator.unresolved.isEmpty }
            #expect(coordinator.unresolved.isEmpty)
            #expect(try #require(fixture.wakeTimes.last) >= .seconds(17))
            #expect(fixture.events.last == "disarm")
            await coordinator.prepareToQuit()
        }

        @Test func frequentInputRetriesWakeWithAtLeastTwoSecondsBetweenAttempts() async {
            let fixture = StandbyFixture()
            fixture.wakeResult = { $0.retryInputs >= 2 ? .verified : .unverified() }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            let start = fixture.elapsed
            let foregroundAttempts = fixture.wakeTimes.count
            // Produce another click shortly after each attempted wake.
            fixture.afterSleep = { fixture in
                if fixture.elapsed >= start + .milliseconds(300), fixture.retryInputs < 2,
                   fixture.wakeTimes.count >= foregroundAttempts + fixture.retryInputs
                {
                    fixture.retryInputs += 1
                }
            }
            await fixture.waitUntil(withinSteps: 120) { coordinator.unresolved.isEmpty }
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.wakeTimes.count == foregroundAttempts + 2)
            let wakeTimes = fixture.wakeTimes.suffix(3)
            for (previous, next) in zip(wakeTimes, wakeTimes.dropFirst()) {
                #expect(next - previous >= .seconds(2))
                #expect(next - previous < .milliseconds(2200))
            }
            await coordinator.prepareToQuit()
        }

        @Test(arguments: ["earlier", "current"])
        func onlyAVerifiedWakeEndsARecordHoweverOldItIs(boot: String) async {
            let fixture = StandbyFixture(pending: true)
            fixture.recordBoot = boot
            fixture.bootSession = "current"
            fixture.wakeResult = { $0.elapsed >= .seconds(200) ? .verified : .unverified() }
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(coordinator.unresolved.records.count == 1)
            await fixture.waitUntil(withinSteps: 2000) { coordinator.unresolved.isEmpty }
            #expect(fixture.wakeTimes.last.map { $0 >= .seconds(200) } == true)
            #expect(!fixture.events.contains("native"))
            #expect(fixture.events.suffix(3) == ["wake", "clear", "release"])
        }

        @Test func resolvedWakeDoesNotBlockSleepWhenJournalClearFails() async {
            let fixture = StandbyFixture(pending: true)
            fixture.failsToSave = { _ in true }
            let coordinator = fixture.makeCoordinator()
            await coordinator.recoverPending()
            #expect(!coordinator.blocksSleep)
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["assert", "wake", "clear", "release", "native"])
            #expect(fixture.holds.last?.routes.isEmpty == true)
        }

        @Test func standbyWakesBeforeAssertionExpires() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil {
                    fixture.sleepMultiplier = 100
                }
            }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            let expectedWindow = StandbyPolicy.assertionHoldLimit ..< .seconds(StandbyPolicy.maximumAwakeSeconds)
            #expect(fixture.wakeTimes.first.map(expectedWindow.contains) == true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
        }

        @Test func quitDuringHoldWakesAndDisarmsHelper() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            let run = Task { await coordinator.perform(enabled: true) }
            await fixture.waitUntil(withinSteps: 20) { fixture.standbyAt != nil }
            await coordinator.prepareToQuit()
            await run.value
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
            #expect(!coordinator.blocksSleep)
        }

        @Test(arguments: [false, true])
        func quitDuringBackgroundRetry(verifyOnQuit: Bool) async {
            let fixture = StandbyFixture()
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            let foregroundAttempts = fixture.wakeTimes.count
            var backgroundWake: CheckedContinuation<Void, Never>?
            fixture.beforeWakeReturns = {
                if fixture.wakeTimes.count == foregroundAttempts + 1 {
                    await withCheckedContinuation {
                        backgroundWake = $0
                        fixture.signalProgress()
                    }
                }
            }
            await fixture.waitUntil(withinSteps: 30) { backgroundWake != nil }
            let started = fixture.elapsed
            fixture.afterSleep = { _ in
                // Release the in-flight background I/O during the quit wait.
                backgroundWake?.resume()
                backgroundWake = nil
            }
            fixture.wakeResult = { fixture in
                verifyOnQuit && fixture.wakeTimes.count > foregroundAttempts + 1 ? .verified : .unverified(mode: 4)
            }
            await coordinator.prepareToQuit()
            fixture.beforeWakeReturns = {}
            fixture.afterSleep = { _ in }
            #expect(fixture.wakeTimes.count >= foregroundAttempts + 2)
            #expect(fixture.elapsed - started <= StandbyPolicy.quitBudget)
            #expect(coordinator.unresolved.isEmpty == verifyOnQuit)
            if verifyOnQuit {
                #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            } else {
                #expect(!fixture.events.contains("disarm"))
            }
        }

        @Test func quitTimesOutWhileWakeIOIsStalled() async {
            let fixture = StandbyFixture()
            fixture.wakeResult = { _ in .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            let foregroundAttempts = fixture.wakeTimes.count
            var stalledWake: CheckedContinuation<Void, Never>?
            fixture.beforeWakeReturns = {
                await withCheckedContinuation { stalledWake = $0 }
            }
            let started = fixture.elapsed
            await coordinator.prepareToQuit()
            #expect(fixture.elapsed - started == StandbyPolicy.quitBudget)
            #expect(fixture.wakeTimes.count == foregroundAttempts + 1)
            #expect(coordinator.unresolved.records.count == 1)
            #expect(!fixture.events.contains("disarm"))
            #expect(stalledWake != nil)
            // Once the in-flight wake verifies, it can safely clear the journal and disarm.
            fixture.wakeResult = { _ in .verified }
            stalledWake?.resume()
            await fixture.waitUntil(withinSteps: 10) { coordinator.unresolved.isEmpty }
            fixture.beforeWakeReturns = {}
            #expect(fixture.events.suffix(3) == ["clear", "release", "disarm"])
        }

        @Test(arguments: [false, true])
        func escapeDuringEnrollmentPreventsQualification(duringRecovery: Bool) async {
            let fixture = StandbyFixture(qualified: false)
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            if duringRecovery {
                fixture.wakeResult = { _ in
                    coordinator.handleDisplaysDidSleep()
                    return .verified
                }
            } else {
                fixture.afterSleep = { fixture in
                    if fixture.standbyAt != nil {
                        coordinator.handleDisplaysDidSleep()
                    }
                }
            }
            let result = await coordinator.enroll(fixture.candidate)
            fixture.afterSleep = { _ in }
            fixture.wakeResult = { _ in .verified }
            #expect(result == .interrupted)
            #expect(coordinator.qualifications.isEmpty)
            #expect(fixture.events.suffix(5) == ["activity", "wake", "clear", "release", "disarm"]
                || fixture.events.suffix(5) == ["wake", "activity", "clear", "release", "disarm"])
        }

        @Test(arguments: [false, true])
        func enrollmentStartFailureDoesNotReportFailedWake(lockConfirmed: Bool) async {
            let fixture = StandbyFixture(locks: lockConfirmed, qualified: false, helperReady: false)
            let coordinator = fixture.makeCoordinator()
            let result = await coordinator.enroll(fixture.candidate)
            #expect(result == .couldNotStart)
            #expect(fixture.events == (lockConfirmed
                    ? ["read", "assert", "lock", "helper", "release"]
                    : ["read", "assert", "lock", "release"]))
        }

        @Test(arguments: [false, true])
        func enrollmentReportsFailedWakeOnlyWhenRecoveryIsUnverified(wakeVerified: Bool) async {
            let fixture = StandbyFixture(reply: 0, qualified: false)
            fixture.wakeResult = { _ in wakeVerified ? .verified : .unverified(mode: 4) }
            let coordinator = fixture.makeCoordinator()
            let result = await coordinator.enroll(fixture.candidate)
            #expect(result == (wakeVerified ? .couldNotStart : .failed))
            #expect(fixture.standbyAt != nil)
            #expect(!fixture.wakeTimes.isEmpty)
            fixture.wakeResult = { _ in .verified }
            await coordinator.prepareToQuit()
        }

        @Test(arguments: [false, true])
        func enrollmentWakesAtEightSecondsOrAbortsOnInput(input: Bool) async throws {
            let fixture = StandbyFixture(qualified: false)
            if !input {
                fixture.samplesBeforeInput = .max
            }
            let coordinator = fixture.makeCoordinator()
            let result = await coordinator.enroll(fixture.candidate)
            let standby = try #require(fixture.standbyAt)
            let wake = try #require(fixture.wakeTimes.first)
            if input {
                #expect(result == .interrupted)
                #expect(wake - standby < .seconds(8))
            } else {
                #expect(result == .passed(.init(route: fixture.target.route, setup: [fixture.target.route])))
                #expect(wake - standby >= .seconds(8))
                #expect(wake - standby < .milliseconds(8150))
            }
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
        }

        @Test func busyCoordinatorDefersIdleCallbackUntilNextPoll() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.makeCoordinator()
            let idle = IdleTimerManager(idleSecondsProvider: { 400 }, displaySleepPreventedProvider: { false })
            var callbacks = 0
            idle.mayFireIdleAction = { !coordinator.blocksSleep }
            idle.onIdleThresholdReached = { callbacks += 1 }
            let run = Task { await coordinator.perform(enabled: true) }
            await fixture.waitUntil(withinSteps: 20) { fixture.standbyAt != nil }
            idle.checkIdleTime()
            #expect(callbacks == 0)
            coordinator.interrupt()
            await run.value
            idle.checkIdleTime()
            idle.checkIdleTime()
            #expect(callbacks == 1)
        }

        @Test func existingInvocationInputDoesNotWake() {
            #expect(!StandbyPolicy.newInput(since: [10, 0, 8, 0, 0], in: [10.001, 0, 8.002, 0, 0]))
        }

        @Test(arguments: [
            CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ], [CGEventSourceStateID.hidSystemState, .combinedSessionState])
        func lockedInputPollRecognizesKeyAndClickEvents(event: CGEventType, state: CGEventSourceStateID) throws {
            let baseline = try #require(DisplayStandbySystem.input(uptime: 100) { _, _ in 5 })
            let current = try #require(DisplayStandbySystem.input(uptime: 101) {
                $0 == state && $1 == event ? 0 : 6
            })
            #expect(StandbyPolicy.newInput(since: baseline, in: current))
        }

        @Test(arguments: [
            CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
        ])
        func lockedInputPollIgnoresPointerMotion(event: CGEventType) throws {
            let baseline = try #require(DisplayStandbySystem.input(uptime: 100) { _, _ in 5 })
            let current = try #require(DisplayStandbySystem.input(uptime: 101) { _, type in type == event ? 0 : 6 })
            #expect(!StandbyPolicy.newInput(since: baseline, in: current))
        }

        #if DEBUG
            @Test(.enabled(if: StandbyJournal.consoleSessionID != nil), arguments: [false, true])
            func realHelperEvaluatesParentEOFWithoutRelaunch(hasPendingRecord: Bool) async throws {
                let app = try #require(Bundle(identifier: "rs.in.olujic.dimmerly"))
                let executable = try #require(app.executableURL).deletingLastPathComponent()
                    .appending(path: "DimmerlyStandbyHelper")
                let consoleSession = try #require(StandbyJournal.consoleSessionID)
                let session = UUID()
                let directory = FileManager.default.temporaryDirectory.appending(path: session.uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let journal = directory.appending(path: "pending-wake.json")
                let record = StandbyRecord(session: session, route: StandbyFixture().target.route)
                try StandbyJournal.write(.init(records: hasPendingRecord ? [record] : []), to: journal)
                let copy = try #require(StandbyRelaunch.encode([record]))
                let parent = Process()
                let control = Pipe()
                let reply = Pipe()
                let response = reply.fileHandleForReading.fileDescriptor
                try #require(fcntl(response, F_SETFL, O_NONBLOCK) != -1)
                parent.executableURL = URL(fileURLWithPath: "/bin/sh")
                parent.arguments = [
                    "-c", #"trap 'exit 0' USR1; exec 3<&0; "$1" "$$" "$2" "$3" <&3 3<&- & wait"#, "parent",
                    executable.path(), String(consoleSession), copy,
                ]
                parent.environment = ProcessInfo.processInfo.environment.merging([
                    "DIMMERLY_STANDBY_NO_RELAUNCH": "1",
                    "DIMMERLY_STANDBY_TEST_JOURNAL": journal.path(),
                ]) { _, value in value }
                parent.standardInput = control
                parent.standardOutput = reply
                try parent.run()
                defer {
                    if parent.isRunning {
                        parent.terminate()
                    }
                    try? control.fileHandleForWriting.close()
                }
                try #require(try await helperSignal(response) == 1)
                // Exit just the shell. Process.terminate() would signal the helper too.
                try #require(Darwin.kill(parent.processIdentifier, SIGUSR1) == 0)
                let deadline = ContinuousClock.now + .seconds(3)
                while parent.isRunning, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(!parent.isRunning)
                try control.fileHandleForWriting.close()
                if hasPendingRecord {
                    #expect(try await helperSignal(response) == 2)
                }
                #expect(StandbyJournal.helperCopy(besides: journal)?.records == (hasPendingRecord ? [record] : nil))
                #expect(try await helperSignal(response) == nil)
            }

            private func helperSignal(_ descriptor: Int32) async throws -> UInt8? {
                let deadline = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < deadline {
                    var byte: UInt8 = 0
                    switch Darwin.read(descriptor, &byte, 1) {
                    case 1: return byte
                    case 0: return nil
                    default: try await Task.sleep(for: .milliseconds(10))
                    }
                }
                throw CocoaError(.fileReadUnknown)
            }
        #endif
    }

    @MainActor
    extension DisplayStandbyTests {
        @Test func automaticEntryLocksBeforeStandbyLikeTheManualAction() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true, automaticEntry: .stub(true))
            #expect(fixture.events == [
                "read", "assert", "lock", "helper", "journal", "off", "activity", "wake", "clear",
                "release", "disarm",
            ])
        }

        @Test func automaticEntryStopsBeforeTheLockWhenTheFinalCheckFails() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true, automaticEntry: .stub(false))
            #expect(fixture.events == ["read"])
            #expect(coordinator.qualifications.count == 1)
            #expect(!coordinator.blocksSleep)
        }

        @Test func automaticEntryLeavesNativeSleepToMacOSWhenLockIsNotConfirmed() async {
            let fixture = StandbyFixture(locks: false)
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true, automaticEntry: .stub(true))
            #expect(fixture.events == ["read", "assert", "lock", "release"])
        }

        @Test func automaticEntryNeverRunsNativeSleepOrRecoversWhenItCannotStart() async {
            let unqualified = StandbyFixture(qualified: false)
            await unqualified.makeCoordinator().perform(enabled: true, automaticEntry: .stub(true))
            #expect(unqualified.events.isEmpty)

            let disabled = StandbyFixture()
            await disabled.makeCoordinator().perform(enabled: false, automaticEntry: .stub(true))
            #expect(disabled.events.isEmpty)

            let pending = StandbyFixture(pending: true)
            let coordinator = pending.makeCoordinator()
            await coordinator.perform(enabled: true, automaticEntry: .stub(true))
            #expect(pending.events.isEmpty)
            #expect(!coordinator.unresolved.isEmpty)
        }

        @Test func manualActionStillFallsBackToNativeSleepWhenLockIsNotConfirmed() async {
            let fixture = StandbyFixture(locks: false)
            await fixture.makeCoordinator().perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "release", "native"])
        }
    }

    @MainActor
    final class StandbyFixture {
        let target = StandbyTarget(route: StandbyRoute(path: "path", vendor: 1, product: 2, serial: 3, address: 0x37),
                                   id: 1, proxy: 2, x: 0, y: 0)
        var candidate: StandbyCandidate {
            StandbyCandidate(id: target.id, identity: .init(target.route))
        }

        var events: [String] = []
        let reply: UInt16
        let locks: Bool
        let qualified: Bool
        let pending: Bool
        let helperReady: Bool
        let inputIndex: Int
        /// How often the standby driver was asked what is connected, and how often macOS was.
        var targetCalls = 0
        var candidateCalls = 0
        var nativeSucceeds = true
        var dims = true
        var samples = 0
        var samplesBeforeInput = 4
        /// Which states cannot be written to the journal.
        var failsToSave: (StandbyUnresolved) -> Bool = { _ in false }
        private(set) var saved = StandbyUnresolved()
        var locked = true
        var inputReadable = true
        var targetsAvailable = true
        var targetActive = true
        var otherTarget: StandbyTarget?
        var reenumeratedTarget: StandbyTarget?
        /// The journal was lost: something may be in standby and nothing says which.
        var journalLost = false
        var helperInstalled = true
        /// What each monitor answers to a standby write, in the order they are asked.
        var replies: [StandbySetResult] = []
        var offRoutes: [StandbyRoute] = []
        /// Keeps standby calls inside the driver until `driverReturns` is called.
        var driverHoldsWrites = false
        var driverReturns: () -> Void = {}
        var driverStalled = false
        var consoleActive = true
        var setupQualifies = true
        var pictureQuestions = 0
        var helperRecords: [StandbyRecord] = []
        var holds: [StandbyDDCHold] = []
        var standbyAt: Duration?
        var wakeTimes: [Duration] = []
        var retryInputs = 0
        var releaseAfter: Duration = .zero
        var bootSession: String?
        var recordBoot: String?
        private var onProgress: (() -> Void)?
        private var sleepSteps = 0
        let start = ContinuousClock.now
        var elapsed: Duration = .zero
        var sleepMultiplier = 1
        var afterSleep: (StandbyFixture) -> Void = { fixture in
            if fixture.events.last == "clear" {
                fixture.locked = false
            }
        }

        var afterStandby: (StandbyFixture) -> Void = { _ in }
        var layout: [UInt32: CGRect]? = [
            1: CGRect(x: 0, y: 0, width: 100, height: 100), 2: CGRect(x: 100, y: 0, width: 100, height: 100),
        ]
        var onRead: () -> Void = {}
        var afterAssert: () -> Void = {}
        var beforeLockDispatch: () -> Void = {}
        var beforeWakeReturns: () async -> Void = {}
        var wakeResult: (StandbyFixture) -> StandbyWakeResult = { _ in .verified }

        init(
            reply: UInt16 = 4,
            locks: Bool = true,
            qualified: Bool = true,
            pending: Bool = false,
            helperReady: Bool = true,
            inputIndex: Int = 0
        ) {
            self.reply = reply
            self.locks = locks
            self.qualified = qualified
            self.pending = pending
            self.helperReady = helperReady
            self.inputIndex = inputIndex
        }

        private func recordRead() -> UInt16 {
            events.append("read")
            onRead()
            return 1
        }

        private func confirmLock(automaticGuard: (@MainActor @Sendable () -> Bool)?) -> Bool {
            beforeLockDispatch()
            guard automaticGuard?() ?? true else {
                events.append("lock vetoed")
                return false
            }
            events.append("lock")
            locked = locked || locks
            return locks
        }

        private func readInput() -> [Double]? {
            guard inputReadable else { return nil }
            samples += 1
            var timestamps = [Double](repeating: 0, count: 5)
            if elapsed >= releaseAfter {
                timestamps[1] = 1
            }
            if samples >= samplesBeforeInput {
                timestamps[inputIndex] += 1
            }
            timestamps[4] += Double(retryInputs)
            return timestamps
        }

        private func persist(_ next: StandbyUnresolved) throws {
            if next != saved {
                events.append(next.isEmpty ? "clear" : "journal")
            }
            if failsToSave(next) {
                throw CocoaError(.fileWriteUnknown)
            }
            saved = next
        }

        private func countQuestion() -> Bool {
            pictureQuestions += 1
            return true
        }

        private func assertDisplaySleep() -> StandbyDisplayPower {
            events.append("assert")
            afterAssert()
            return StandbyDisplayPower(
                declareUserActivity: { self.events.append("activity") },
                release: { self.events.append("release") },
                assertionID: 42
            )
        }

        private func listCandidates() -> [StandbyCandidate] {
            candidateCalls += 1
            return [candidate]
        }

        private func listTargets() -> [StandbyTarget]? {
            targetCalls += 1
            guard targetsAvailable else { return nil }
            return [targetActive ? target : reenumeratedTarget, otherTarget].compactMap(\.self)
        }

        private func record(_ event: String, succeeds: Bool) -> Bool {
            events.append(event)
            return succeeds
        }

        func makeCoordinator() -> DisplayStandbyCoordinator {
            let initial = StandbyUnresolved(
                records: pending
                    ? [StandbyRecord(session: UUID(), route: target.route, bootSession: recordBoot)] : [],
                unidentified: journalLost
            )
            saved = initial
            let setup = Set(([target] + [otherTarget].compactMap(\.self)).map(\.route))
            let qualifications = Set(setup.map { StandbyQualification(route: $0, setup: setup) })
            return DisplayStandbyCoordinator(
                operations: .init(
                    candidates: { self.listCandidates() },
                    targets: { self.listTargets() },
                    read: { _ in self.recordRead() },
                    standby: { target, _, _, _, returned in
                        self.events.append("off")
                        self.offRoutes.append(target.route)
                        self.driverReturns = returned
                        self.standbyAt = self.elapsed
                        self.afterStandby(self)
                        self.onProgress?()
                        if !self.driverHoldsWrites {
                            returned()
                        }
                        return self.replies.isEmpty ? .readback(self.reply) : self.replies.removeFirst()
                    },
                    wake: { _ in
                        self.events.append("wake")
                        self.wakeTimes.append(self.elapsed)
                        await self.beforeWakeReturns()
                        return self.wakeResult(self)
                    },
                    wakeAll: { self.events.append("wake all") },
                    driverStalled: { self.driverStalled },
                    consoleActive: { self.consoleActive },
                    setupQualifies: { _ in self.setupQualifies },
                    targetIsActive: { $0 != self.target || self.targetActive },
                    helperAvailable: { self.helperInstalled },
                    assertDisplaySleep: { self.assertDisplaySleep() },
                    confirmLock: { self.confirmLock(automaticGuard: $0) },
                    isLocked: { self.locked },
                    keysReleased: { self.elapsed >= self.releaseAfter },
                    input: { self.readInput() },
                    startHelper: {
                        self.events.append("helper")
                        self.helperRecords = $0
                        guard self.helperReady else { return nil }
                        return StandbyHelper(isRunning: { true }, disarm: { self.events.append("disarm") })
                    },
                    persist: { try self.persist($0) },
                    holdDDC: {
                        self.holds.append($0)
                        self.onProgress?()
                    },
                    native: { self.record("native", succeeds: self.nativeSucceeds) },
                    dim: { self.record("dim", succeeds: self.dims) },
                    undim: { self.events.append("undim") },
                    showPendingWakeAlert: { self.events.append("alert") },
                    showLockFailedAlert: { self.events.append("lock alert") },
                    askForPicture: { self.countQuestion() },
                    bootSession: bootSession,
                    now: { self.start + self.elapsed },
                    sleep: {
                        self.elapsed += $0 * self.sleepMultiplier
                        self.sleepSteps += 1
                        self.afterSleep(self)
                        self.onProgress?()
                        await Task.yield()
                    },
                    displayLayout: { self.layout }
                ),
                unresolved: initial,
                qualifications: qualified ? qualifications : [],
                saveQualifications: { _ in }
            )
        }

        func waitUntil(withinSteps steps: Int, _ condition: @escaping () -> Bool) async {
            if condition() {
                return
            }
            let limit = sleepSteps + steps
            // Fail even if a regression stops the work before it can advance the fake clock.
            var onTimeout: (() -> Void)?
            let watchdog = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                onTimeout?()
            }
            await withCheckedContinuation { continuation in
                let resume = {
                    self.onProgress = nil
                    onTimeout = nil
                    continuation.resume()
                }
                onTimeout = resume
                onProgress = { [unowned self] in
                    if condition() || sleepSteps >= limit {
                        resume()
                    }
                }
            }
            watchdog.cancel()
            #expect(condition(), "Condition was not reached within the fake clock step budget")
        }

        func signalProgress() {
            onProgress?()
        }
    }

    /// Until this Mac has used monitor standby, the feature does not exist: Release behaves as 1.5.1.
    @MainActor
    struct StandbyDisabledTests {
        private func scratchJournal(_ contents: Data?) throws -> (dir: URL, journal: URL) {
            let dir = FileManager.default.temporaryDirectory.appending(path: "standby-off-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let journal = dir.appending(path: "pending-wake.json")
            if let contents {
                try contents.write(to: journal)
            }
            return (dir, journal)
        }

        private func names(in dir: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        }

        private func scratchDefaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: "StandbyUseTests-\(UUID().uuidString)"))
        }

        @Test func aMacThatNeverRanTestStandbyHasNotUsedIt() throws {
            let (dir, journal) = try scratchJournal(nil)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(try !DisplayStandbyCoordinator.hasUsedStandby(defaults: scratchDefaults(), journal: journal))
        }

        @Test func aPassedMonitorTestCountsAsUse() throws {
            let (dir, journal) = try scratchJournal(nil)
            defer { try? FileManager.default.removeItem(at: dir) }
            let defaults = try scratchDefaults()
            let route = StandbyFixture().target.route
            let saved = try JSONEncoder().encode(Set([StandbyQualification(route: route, setup: [route])]))
            defaults.set(saved, forKey: DisplayStandbyCoordinator.qualificationsKey)
            #expect(DisplayStandbyCoordinator.hasUsedStandby(defaults: defaults, journal: journal))
        }

        @Test func emptyOrUnreadableQualificationsDoNotCountAsUse() throws {
            let (dir, journal) = try scratchJournal(nil)
            defer { try? FileManager.default.removeItem(at: dir) }
            let defaults = try scratchDefaults()
            let key = DisplayStandbyCoordinator.qualificationsKey
            try defaults.set(JSONEncoder().encode(Set<StandbyQualification>()), forKey: key)
            #expect(!DisplayStandbyCoordinator.hasUsedStandby(defaults: defaults, journal: journal))
            defaults.set(Data("nonsense".utf8), forKey: key)
            #expect(!DisplayStandbyCoordinator.hasUsedStandby(defaults: defaults, journal: journal))
        }

        @Test func anEmptyJournalEnablesNothing() throws {
            let (dir, journal) = try scratchJournal(nil)
            defer { try? FileManager.default.removeItem(at: dir) }
            try StandbyJournal.write(.init(), to: journal)
            #expect(try !DisplayStandbyCoordinator.hasUsedStandby(defaults: scratchDefaults(), journal: journal))
        }

        @Test func aDamagedOrPendingJournalIsKeptForRecovery() throws {
            let record = StandbyRecord(session: UUID(), route: StandbyFixture().target.route)
            let (dir, journal) = try scratchJournal(Data("not a journal".utf8))
            defer { try? FileManager.default.removeItem(at: dir) }
            let defaults = try scratchDefaults()
            #expect(DisplayStandbyCoordinator.hasUsedStandby(defaults: defaults, journal: journal))
            try StandbyJournal.write(.init(records: [record]), to: journal)
            #expect(DisplayStandbyCoordinator.hasUsedStandby(defaults: defaults, journal: journal))
        }

        private func qualificationJSON(_ extra: String) -> Data {
            let route = #"{"path":"p","vendor":1,"product":2,"serial":3,"address":55}"#
            return Data(#"[{"route":\#(route),"setup":[\#(route)]\#(extra)}]"#.utf8)
        }

        @Test(arguments: [
            ("", false), (#","readLegacyShape":false"#, false), (#","readLegacyShape":true"#, true),
            (#","readShape":1"#, true), (#","readShape":2"#, false),
        ])
        func onlyQualificationsThatUsedTheShippedReadCount(extra: String, current: Bool) throws {
            let (dir, journal) = try scratchJournal(nil)
            defer { try? FileManager.default.removeItem(at: dir) }
            let defaults = try scratchDefaults()
            defaults.set(qualificationJSON(extra), forKey: DisplayStandbyCoordinator.qualificationsKey)
            #expect(DisplayStandbyCoordinator.savedQualifications(in: defaults).count == (current ? 1 : 0))
            #expect(DisplayStandbyCoordinator.hasUsedStandby(defaults: defaults, journal: journal) == current)
        }

        @Test func aFollowPreferenceFromADevelopmentBuildDoesNotCarryOver() throws {
            let defaults = try scratchDefaults()
            defaults.set(true, forKey: "dimmerlyIdleTimerFollowsDisplaySleep")
            #expect(!AppSettings(defaults: defaults).idleTimerFollowsDisplaySleep)
            let settings = AppSettings(defaults: defaults)
            settings.idleTimerFollowsDisplaySleep = true
            #expect(AppSettings(defaults: defaults).idleTimerFollowsDisplaySleep)
        }

        @Test func aUnitTestHostNeverEnablesStandby() {
            #expect(!DisplayStandbySystem.isAvailable)
            #expect(DisplayStandbyCoordinator.ifEnabled == nil)
        }

        @Test func releaseHasNoDeskTestHooks() {
            // The hooks that force a lock timeout or post the lock chord exist only in Debug builds.
            #if DEBUG
                #expect(!DisplayStandbySystem.testHooks, "run without DIMMERLY_STANDBY_DESK_TEST")
            #else
                #expect(!DisplayStandbySystem.testHooks)
            #endif
        }

        @Test func offStateNeverBuildsTheCoordinator() {
            var built = 0
            let coordinator = DisplayStandbyCoordinator.resolve(enabled: false) {
                built += 1
                return StandbyFixture().makeCoordinator()
            }
            #expect(coordinator == nil)
            #expect(built == 0)
            #expect(DisplayStandbyCoordinator.resolve(enabled: true) { StandbyFixture().makeCoordinator() } != nil)
        }

        @Test func offStateLeavesAValidJournalAlone() throws {
            let record = StandbyRecord(session: UUID(), route: StandbyFixture().target.route)
            let (dir, journal) = try scratchJournal(nil)
            defer { try? FileManager.default.removeItem(at: dir) }
            try StandbyJournal.write(.init(records: [record]), to: journal)
            let before = try Data(contentsOf: journal)

            let coordinator = DisplayStandbyCoordinator.resolve(enabled: false) { .live(journal: journal) }

            #expect(coordinator == nil)
            #expect(try Data(contentsOf: journal) == before)
            #expect(try names(in: dir) == ["pending-wake.json"])
        }

        @Test func offStateLeavesAnUnreadableJournalAlone() throws {
            let garbage = Data("not a journal".utf8)
            let (dir, journal) = try scratchJournal(garbage)
            defer { try? FileManager.default.removeItem(at: dir) }

            let coordinator = DisplayStandbyCoordinator.resolve(enabled: false) { .live(journal: journal) }

            #expect(coordinator == nil)
            #expect(try Data(contentsOf: journal) == garbage)
            #expect(try names(in: dir) == ["pending-wake.json"])
        }

        @Test func enabledStateKeepsACopyOfAnUnreadableJournalAndStaysUnresolved() throws {
            // The same setup as above, so the two tests above would fail if the gate let it through.
            let garbage = Data("not a journal".utf8)
            let (dir, journal) = try scratchJournal(garbage)
            defer { try? FileManager.default.removeItem(at: dir) }

            let coordinator = DisplayStandbyCoordinator.resolve(enabled: true) { .live(journal: journal) }

            #expect(coordinator?.unresolved == .init(unidentified: true))
            #expect(StandbyJournal.inspect(at: journal) == .readable(.init(unidentified: true)))
            let copy = try #require(names(in: dir).first { $0.hasPrefix("pending-wake-invalid-") })
            #expect(try Data(contentsOf: dir.appending(path: copy)) == garbage)
        }

        @Test func turnDisplaysOffUsesPlainDisplaySleepBeforeStandbyIsUsed() async throws {
            let defaults = try #require(UserDefaults(suiteName: "StandbyDisabledTests-\(UUID().uuidString)"))
            let settings = AppSettings(defaults: defaults)
            settings.preventScreenLock = false
            settings.ddcEnabled = true
            settings.monitorStandbyEnabled = true

            // The sleep action is passed in, so the shared `DisplayController.processRunner` is never touched.
            var slept = false
            DisplayAction.performSleep(settings: settings) {
                slept = true
                return .success(())
            }
            for _ in 0 ..< 200 where !slept {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(slept, "Turn Displays Off did not reach display sleep within 5 seconds")
        }
    }

    /// The Displays settings in English, German and French, rendered to PNG files for a visual check
    /// that nothing is cut off. Runs only when `STANDBY_RENDER_DIR` names an existing directory, so it
    /// writes nothing in CI. It builds its own settings and coordinator and never reads a real journal.
    @MainActor
    struct StandbySettingsRenderTests {
        private func render(_ view: some View, locale: String, name: String, into dir: URL) throws {
            let styled = view
                .formStyle(.grouped)
                .environment(\.locale, Locale(identifier: locale))
                .frame(width: SettingsView.paneWidth)
            let host = NSHostingView(rootView: styled)
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.paneWidth, height: 10)
            let height = max(host.fittingSize.height, 10)
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.paneWidth, height: height)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: dir.appending(path: "\(name)-\(locale).png"))
        }

        @Test(arguments: ["en", "de", "fr"])
        func rendersTheStandbySettings(locale: String) async throws {
            guard let path = ProcessInfo.processInfo.environment["STANDBY_RENDER_DIR"],
                  FileManager.default.fileExists(atPath: path) else { return }
            let dir = URL(fileURLWithPath: path)
            let defaults = try #require(UserDefaults(suiteName: "StandbyRender-\(UUID().uuidString)"))
            let settings = AppSettings(defaults: defaults)
            settings.preventScreenLock = false
            settings.ddcEnabled = true
            settings.idleTimerEnabled = true
            settings.idleTimerFollowsDisplaySleep = true

            let ready = StandbyFixture().makeCoordinator()
            try render(
                Form { DisplayStandbySettings(coordinator: ready).environment(settings) },
                locale: locale, name: "ready", into: dir
            )
            let waiting = StandbyFixture(pending: true)
            waiting.wakeResult = { _ in .unverified(mode: 4) }
            try render(
                Form { DisplayStandbySettings(coordinator: waiting.makeCoordinator()).environment(settings) },
                locale: locale, name: "waiting", into: dir
            )
            let expired = StandbyFixture(pending: true)
            expired.wakeResult = { _ in .unverified(mode: 4) }
            let stuck = expired.makeCoordinator()
            await stuck.recoverPending()
            await expired.waitUntil(withinSteps: 600) { stuck.waitingExpired }
            try render(
                Form { DisplayStandbySettings(coordinator: stuck).environment(settings) },
                locale: locale, name: "expired", into: dir
            )
            stuck.confirmPictureIsBack()
            try render(
                DisplaySettingsTab()
                    .environment(settings)
                    .environment(BrightnessManager.shared)
                    .environment(ColorTemperatureManager.shared)
                    .environment(HardwareBrightnessManager.shared),
                locale: locale, name: "displays-tab", into: dir
            )
        }
    }

#else
    struct DisplayStandbyTests {
        @Test func appStoreBundleExcludesTheStandbyHelper() throws {
            let app = try #require(Bundle(identifier: "rs.in.olujic.dimmerly"))
            let executable = try #require(app.executableURL)
            let helper = executable.deletingLastPathComponent().appending(path: "DimmerlyStandbyHelper")
            #expect(!FileManager.default.fileExists(atPath: helper.path))
        }
    }
#endif
