//
//  DisplayStandbyTests.swift
//  DimmerlyTests
//

import CoreGraphics
@testable import Dimmerly
import Foundation
import Testing

#if !APPSTORE
    @MainActor
    struct DisplayStandbyTests {
        @Test(arguments: [UInt16(2), 4], [0, 1, 2, 3, 4])
        func lockBeforeStandbyAndWakeBeforeRelease(reply: UInt16, inputIndex: Int) async {
            let fixture = StandbyFixture(reply: reply, inputIndex: inputIndex)
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == [
                "read", "assert", "lock", "helper", "journal", "off", "activity", "wake", "clear", "release", "disarm",
            ])
        }

        @Test func lockScreenDisplaySleepWakesWithoutAQuartzKeySample() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.coordinator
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
            await fixture.coordinator.perform(enabled: true)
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
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(try #require(fixture.standbyAt) >= #require(inputAt) + .seconds(60))
            #expect(fixture.events == [
                "read", "assert", "lock", "helper",
                "journal", "off", "activity", "wake", "clear",
                "journal", "off", "activity", "wake", "clear", "release", "disarm",
            ])
            #expect(coordinator.pending.isEmpty)
            #expect(!coordinator.blocksSleep)
        }

        @Test func lockScreenCancellingAgainDuringGraceRestoresDisplayActivity() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.coordinator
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
            let coordinator = fixture.coordinator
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
            let deadline = Duration.seconds(8 * 3600 - 30)
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil, fixture.retryInputs == 0 {
                    fixture.elapsed = deadline - .seconds(1)
                    fixture.retryInputs = 1
                }
            }
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(fixture.locked)
            #expect(fixture.wakeTimes == [deadline - .seconds(1)])
            #expect(fixture.elapsed >= deadline && fixture.elapsed < .seconds(8 * 3600))
            #expect(fixture.events.count(where: { $0 == "off" }) == 1)
            #expect(fixture.events.suffix(2) == ["release", "disarm"])
            #expect(coordinator.pending.isEmpty)
        }

        @Test func unqualifiedSetupUsesNativeSleep() async {
            let fixture = StandbyFixture(qualified: false)
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == ["native"])
        }

        @Test func badReplyRecoversWithoutNativeSleep() async {
            let fixture = StandbyFixture(reply: 3)
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(!fixture.events.contains("native"))
        }

        @Test func launchRecoversPendingWake() async {
            let fixture = StandbyFixture(pending: true)
            let coordinator = fixture.coordinator
            await coordinator.recoverPending()
            #expect(fixture.events == ["wake", "clear"])
            #expect(coordinator.pending.isEmpty)
        }

        @Test func failedHelperPreventsWrites() async {
            let fixture = StandbyFixture(helperReady: false)
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "release"])
        }

        @Test func failedJournalPreventsWrites() async {
            let fixture = StandbyFixture()
            fixture.failJournal = true
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "journal", "release", "disarm"])
        }

        @Test func inputBeforeFirstWriteStopsEntry() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = 2
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func unlockWithoutInputWakesAndKeepsQualification() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil { fixture.locked = false }
            }
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func missingInputSampleWakesAndKeepsQualification() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil { fixture.inputReadable = false }
            }
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func modifierReleaseAndGracePrecedeTheInputBaseline() async throws {
            let fixture = StandbyFixture()
            fixture.releaseAfter = .milliseconds(400)
            fixture.samplesBeforeInput = 5
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(try #require(fixture.standbyAt) >= .milliseconds(700))
            #expect(fixture.events.contains("off"))
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func heldInvocationTimesOutWithoutStandbyOrDisqualification() async {
            let fixture = StandbyFixture()
            fixture.releaseAfter = .seconds(2)
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "release"])
            #expect(coordinator.qualifications.count == 1)
        }

        @Test func topologyChangeDuringHoldWakesAndKeepsQualification() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.elapsed >= .seconds(1), fixture.standbyAt != nil { fixture.targetsAvailable = false }
            }
            let coordinator = fixture.coordinator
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
            let coordinator = fixture.coordinator
            fixture.afterSleep = { fixture in
                if fixture.elapsed >= .milliseconds(1350), fixture.standbyAt != nil {
                    fixture.targetActive = false
                    if reason == "unlock" { fixture.locked = false }
                    if reason == "abort" { coordinator.interrupt() }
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
            fixture.wakeResult = { $0.elapsed >= .seconds(17) ? .verified : .unverified }
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(!coordinator.pending.isEmpty)
            #expect(fixture.events.last == "release")
            await fixture.waitUntil { coordinator.pending.isEmpty }
            #expect(coordinator.pending.isEmpty)
            #expect(try #require(fixture.wakeTimes.last) >= .seconds(17))
            #expect(fixture.events.last == "disarm")
            await coordinator.prepareToQuit()
        }

        @Test func frequentInputRetriesWakeWithAtLeastTwoSecondsBetweenAttempts() async {
            let fixture = StandbyFixture()
            fixture.wakeResult = { $0.retryInputs >= 2 ? .verified : .unverified }
            let coordinator = fixture.coordinator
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
            await fixture.waitUntil { coordinator.pending.isEmpty }
            #expect(coordinator.pending.isEmpty)
            #expect(fixture.wakeTimes.count == foregroundAttempts + 2)
            let wakeTimes = fixture.wakeTimes.suffix(3)
            for (previous, next) in zip(wakeTimes, wakeTimes.dropFirst()) {
                #expect(next - previous >= .seconds(2))
                #expect(next - previous < .milliseconds(2200))
            }
            await coordinator.prepareToQuit()
        }

        @Test func absentPendingMonitorIsForgottenAndActionUsesNativeSleep() async {
            let fixture = StandbyFixture(pending: true)
            fixture.wakeResult = { _ in .absent }
            let coordinator = fixture.coordinator
            await coordinator.perform(enabled: true)
            #expect(fixture.wakeTimes.last == .seconds(15))
            #expect(fixture.events.suffix(2) == ["clear", "native"])
            #expect(coordinator.pending.isEmpty)
            #expect(!coordinator.blocksSleep)
            #expect(fixture.holds.last?.routes.isEmpty == true)
        }

        @Test(arguments: [false, true])
        func recoveryRetainsRecordsWhileDisplaysSleep(earlierBoot: Bool) async {
            let fixture = StandbyFixture(pending: true)
            fixture.recordBoot = earlierBoot ? "earlier" : "current"
            fixture.bootSession = "current"
            fixture.afterSleep = { fixture in
                fixture.canAgeRecovery = fixture.elapsed < .seconds(3) || fixture.elapsed >= .seconds(18)
            }
            fixture.wakeResult = { fixture in
                if fixture.elapsed >= .seconds(24) { return .verified }
                return earlierBoot ? .unverified : .absent
            }
            let coordinator = fixture.coordinator
            await coordinator.recoverPending()
            #expect(coordinator.pending.count == 1)
            await fixture.waitUntil { coordinator.pending.isEmpty }
            #expect(fixture.wakeTimes.last.map { $0 >= .seconds(24) } == true)
            #expect(coordinator.pending.isEmpty)
            await coordinator.prepareToQuit()
        }

        @Test(arguments: [false, true])
        func earlierBootRecordRetriesUntilWakeOrBudgetExpiry(recovers: Bool) async {
            let fixture = StandbyFixture(pending: true)
            fixture.recordBoot = "earlier"
            fixture.bootSession = "current"
            fixture.wakeResult = { recovers && $0.elapsed >= .seconds(3) ? .verified : .unverified }
            let coordinator = fixture.coordinator
            await coordinator.recoverPending()
            #expect(fixture.wakeTimes.last == .seconds(recovers ? 3 : 15))
            #expect(fixture.events.last == "clear")
            #expect(!coordinator.blocksSleep)
        }

        @Test func resolvedWakeDoesNotBlockSleepWhenJournalClearFails() async {
            let fixture = StandbyFixture(pending: true)
            fixture.failJournal = true
            let coordinator = fixture.coordinator
            await coordinator.recoverPending()
            #expect(!coordinator.blocksSleep)
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["wake", "clear", "native"])
            #expect(fixture.holds.last?.routes.isEmpty == true)
        }

        @Test func standbyWakesBeforeAssertionExpires() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.afterSleep = { fixture in
                if fixture.standbyAt != nil { fixture.sleepMultiplier = 100 }
            }
            await fixture.coordinator.perform(enabled: true)
            let wake = fixture.wakeTimes.first
            #expect(wake.map { $0 >= .seconds(8 * 3600 - 30) && $0 < .seconds(8 * 3600) } == true)
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
        }

        @Test func quitDuringHoldWakesAndDisarmsHelper() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.coordinator
            let run = Task { await coordinator.perform(enabled: true) }
            await fixture.waitUntil { fixture.standbyAt != nil }
            await coordinator.prepareToQuit()
            await run.value
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
            #expect(coordinator.qualifications.count == 1)
            #expect(!coordinator.blocksSleep)
        }

        @Test(arguments: [false, true])
        func enrollmentWakesAtEightSecondsOrAbortsOnInput(input: Bool) async throws {
            let fixture = StandbyFixture(qualified: false)
            if !input { fixture.samplesBeforeInput = .max }
            let result = await fixture.coordinator.enroll(fixture.target)
            let standby = try #require(fixture.standbyAt)
            let wake = try #require(fixture.wakeTimes.first)
            if input {
                #expect(result == nil)
                #expect(wake - standby < .seconds(8))
            } else {
                #expect(result?.route == fixture.target.route)
                #expect(wake - standby >= .seconds(8))
                #expect(wake - standby < .milliseconds(8150))
            }
            #expect(fixture.events.suffix(4) == ["wake", "clear", "release", "disarm"])
        }

        @Test func busyCoordinatorDefersIdleCallbackUntilNextPoll() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            let coordinator = fixture.coordinator
            let idle = IdleTimerManager(idleSecondsProvider: { 400 }, displaySleepPreventedProvider: { false })
            var callbacks = 0
            idle.mayFireIdleAction = { !coordinator.blocksSleep }
            idle.onIdleThresholdReached = { callbacks += 1 }
            let run = Task { await coordinator.perform(enabled: true) }
            await fixture.waitUntil { fixture.standbyAt != nil }
            idle.checkIdleTime()
            #expect(callbacks == 0)
            coordinator.interrupt()
            await run.value
            idle.checkIdleTime()
            idle.checkIdleTime()
            #expect(callbacks == 1)
        }

        @Test(arguments: ["broken JSON", #"{"revision":2,"records":[]}"#])
        func unreadableLaunchJournalIsQuarantinedAndUsesNativeSleep(contents: String) async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "pending-wake.json")
            let bytes = Data(contents.utf8)
            try bytes.write(to: url)
            let fixture = StandbyFixture()
            fixture.journalReadable = StandbyJournal.loadForApp(from: url) != nil
            let coordinator = fixture.coordinator
            #expect(!coordinator.blocksSleep)
            #expect(coordinator.needsLaunchRecovery)
            await coordinator.recoverPending()
            #expect(!coordinator.needsLaunchRecovery)
            await coordinator.recoverPending()
            await coordinator.perform(enabled: true)
            #expect(fixture.events == ["quarantine probe", "native"])
            #expect(fixture.holds.last?.routes.isEmpty == true)
            #expect(!FileManager.default.fileExists(atPath: url.path()))
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let quarantined = try #require(files.first)
            #expect(quarantined.lastPathComponent.hasPrefix("pending-wake-invalid-"))
            #expect(try Data(contentsOf: quarantined) == bytes)
            #expect(StandbyJournal.loadForApp(from: url) == [])
        }

        #if arch(arm64)
            @Test(arguments: [nil, UInt16(1), 2, 3, 4, 5] as [UInt16?])
            func quarantineProbeReadsOnceAndWakesOnlyStandby(mode: UInt16?) {
                var events: [String] = []
                DDCController.wakeQuarantinedMonitor(
                    read: { events.append("read"); return mode },
                    wake: { events.append("wake") }
                )
                #expect(events == (mode == 2 || mode == 4 ? ["read", "wake"] : ["read"]))
            }

            @Test func alternateReadRegisterIsTriedBeforeFinalRetries() {
                #expect(DDCController.standbyReadRegisters(legacy: false) == [0x51, 0x51, 0, 0x51, 0x51])
                #expect(DDCController.standbyReadRegisters(legacy: true) == [0, 0, 0])
            }
        #endif

        @Test func existingInvocationInputDoesNotWake() {
            #expect(!DisplayStandbyCoordinator.newInput(since: [10, 0, 8, 0, 0], in: [10.001, 0, 8.002, 0, 0]))
        }

        @Test(arguments: [
            CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ], [CGEventSourceStateID.hidSystemState, .combinedSessionState])
        func lockedInputPollRecognizesKeyAndClickEvents(event: CGEventType, state: CGEventSourceStateID) throws {
            let baseline = try #require(DisplayStandbySystem.input(uptime: 100) { _, _ in 5 })
            let current = try #require(DisplayStandbySystem.input(uptime: 101) {
                $0 == state && $1 == event ? 0 : 6
            })
            #expect(DisplayStandbyCoordinator.newInput(since: baseline, in: current))
        }

        @Test(arguments: [
            CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
        ])
        func lockedInputPollIgnoresPointerMotion(event: CGEventType) throws {
            let baseline = try #require(DisplayStandbySystem.input(uptime: 100) { _, _ in 5 })
            let current = try #require(DisplayStandbySystem.input(uptime: 101) { _, type in type == event ? 0 : 6 })
            #expect(!DisplayStandbyCoordinator.newInput(since: baseline, in: current))
        }

        @Test func helperRequiresItsOwnPendingRecordAndAnActiveSession() {
            let session = UUID()
            let pending = [StandbyRecord(session: session, route: StandbyFixture().target.route)]
            #expect(StandbyJournal.shouldRelaunch(
                session: session, records: pending, disarmed: false, consoleSessionActive: true
            ))
            #expect(!StandbyJournal.shouldRelaunch(
                session: UUID(), records: pending, disarmed: false, consoleSessionActive: true
            ))
            #expect(!StandbyJournal.shouldRelaunch(
                session: session, records: [], disarmed: false, consoleSessionActive: true
            ))
            #expect(!StandbyJournal.shouldRelaunch(
                session: session, records: pending, disarmed: true, consoleSessionActive: true
            ))
            #expect(!StandbyJournal.shouldRelaunch(
                session: session, records: pending, disarmed: false, consoleSessionActive: false
            ))
        }

        #if DEBUG
            @Test(arguments: [false, true])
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
                try StandbyJournal.write(hasPendingRecord ? [record] : [], to: journal)
                let parent = Process()
                let control = Pipe()
                let reply = Pipe()
                let response = reply.fileHandleForReading.fileDescriptor
                try #require(fcntl(response, F_SETFL, O_NONBLOCK) != -1)
                parent.executableURL = URL(fileURLWithPath: "/bin/sh")
                parent.arguments = [
                    "-c", #"trap 'exit 0' USR1; exec 3<&0; "$1" "$$" "$2" "$3" <&3 3<&- & wait"#, "parent",
                    executable.path(), String(consoleSession), session.uuidString,
                ]
                parent.environment = ProcessInfo.processInfo.environment.merging([
                    "DIMMERLY_STANDBY_NO_RELAUNCH": "1",
                    "DIMMERLY_STANDBY_TEST_JOURNAL": journal.path(),
                ]) { _, value in value }
                parent.standardInput = control
                parent.standardOutput = reply
                try parent.run()
                defer {
                    if parent.isRunning { parent.terminate() }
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

        @Test func pendingJournalSurvivesReadingFromANewInstance() throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "wake.json")
            let record = StandbyRecord(
                session: UUID(), route: StandbyFixture().target.route, readLegacyShape: true,
                proxy: 55, bootSession: UUID().uuidString
            )
            #expect(StandbyJournal.read(from: url) == [])
            try StandbyJournal.write([record], to: url)
            #expect(StandbyJournal.read(from: url) == [record])
            try StandbyJournal.write([], to: url)
            #expect(StandbyJournal.read(from: url) == [])
        }
    }

    @MainActor
    private final class StandbyFixture {
        let target = StandbyTarget(route: StandbyRoute(path: "path", vendor: 1, product: 2, serial: 3, address: 0x37),
                                   id: 1, proxy: 2, x: 0, y: 0)
        var events: [String] = []
        let reply: UInt16
        let locks: Bool
        let qualified: Bool
        let pending: Bool
        let helperReady: Bool
        let inputIndex: Int
        var samples = 0
        var samplesBeforeInput = 4
        var failJournal = false
        var locked = true
        var inputReadable = true
        var targetsAvailable = true
        var targetActive = true
        var otherTarget: StandbyTarget?
        var reenumeratedTarget: StandbyTarget?
        var canAgeRecovery = true
        var journalReadable = true
        var holds: [StandbyDDCHold] = []
        var standbyAt: Duration?
        var wakeTimes: [Duration] = []
        var retryInputs = 0
        var releaseAfter: Duration = .zero
        var bootSession: String?
        var recordBoot: String?
        let start = ContinuousClock.now
        var elapsed: Duration = .zero
        var sleepMultiplier = 1
        var afterSleep: (StandbyFixture) -> Void = { fixture in
            if fixture.events.last == "clear" { fixture.locked = false }
        }

        var afterStandby: (StandbyFixture) -> Void = { _ in }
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

        var coordinator: DisplayStandbyCoordinator {
            let setup = Set(([target] + [otherTarget].compactMap(\.self)).map(\.route))
            let qualifications = Set(setup.map { StandbyQualification(route: $0, setup: setup) })
            return DisplayStandbyCoordinator(
                operations: .init(
                    targets: {
                        guard self.targetsAvailable else { return nil }
                        let first = self.targetActive ? self.target : self.reenumeratedTarget
                        return [first, self.otherTarget].compactMap(\.self)
                    },
                    read: { _ in self.events.append("read"); return 1 },
                    standby: { _, _, _, _ in
                        self.events.append("off")
                        self.standbyAt = self.elapsed
                        self.afterStandby(self)
                        return .readback(self.reply)
                    },
                    wake: { _ in
                        self.events.append("wake")
                        self.wakeTimes.append(self.elapsed)
                        return self.wakeResult(self)
                    },
                    targetIsActive: { $0 != self.target || self.targetActive },
                    canAgeRecovery: { self.canAgeRecovery },
                    recoverQuarantinedJournal: { self.events.append("quarantine probe") },
                    assertDisplaySleep: {
                        self.events.append("assert")
                        return StandbyDisplayPower(
                            declareUserActivity: { self.events.append("activity") },
                            release: { self.events.append("release") }
                        )
                    },
                    confirmLock: { self.events.append("lock"); return self.locks },
                    isLocked: { self.locked },
                    keysReleased: { self.elapsed >= self.releaseAfter },
                    input: {
                        guard self.inputReadable else { return nil }
                        self.samples += 1
                        var timestamps = [Double](repeating: 0, count: 5)
                        if self.elapsed >= self.releaseAfter { timestamps[1] = 1 }
                        if self.samples >= self.samplesBeforeInput { timestamps[self.inputIndex] += 1 }
                        timestamps[4] += Double(self.retryInputs)
                        return timestamps
                    },
                    startHelper: { _ in
                        self.events.append("helper")
                        guard self.helperReady else { return nil }
                        return StandbyHelper(isRunning: { true }, disarm: { self.events.append("disarm") })
                    },
                    persist: {
                        self.events.append($0.isEmpty ? "clear" : "journal")
                        if self.failJournal { throw CocoaError(.fileWriteUnknown) }
                    },
                    holdDDC: { self.holds.append($0) },
                    native: { self.events.append("native") },
                    bootSession: bootSession,
                    now: { self.start + self.elapsed },
                    sleep: {
                        self.elapsed += $0 * self.sleepMultiplier
                        self.afterSleep(self)
                        await Task.yield()
                    }
                ),
                pending: journalReadable
                    ? (pending ? [StandbyRecord(session: UUID(), route: target.route, bootSession: recordBoot)] : [])
                    : nil,
                qualifications: qualified ? qualifications : [],
                saveQualifications: { _ in }
            )
        }

        func waitUntil(_ condition: () -> Bool) async {
            for _ in 0 ..< 1000 {
                if condition() { return }
                await Task.yield()
            }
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
