//
//  StandbySafetyTests.swift
//  DimmerlyTests
//

import CoreGraphics
@testable import Dimmerly
import Foundation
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
            #expect(fixture.events.contains("alert") == !verified)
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

        @Test func afterAMinuteControlsAreReleasedAndEveryActionDimsInstead() async {
            let (fixture, coordinator) = await stuck()
            #expect(fixture.elapsed >= .seconds(60) && fixture.elapsed < .seconds(62))
            #expect(!coordinator.blocksSleep)
            #expect(fixture.holds.last?.routes == [])
            #expect(fixture.events.count(where: { $0 == "alert" }) == 1)

            await coordinator.perform(enabled: true)
            await coordinator.perform(enabled: false)
            await coordinator.perform(enabled: true, automaticEntry: .stub(true))
            #expect(fixture.events.count(where: { $0 == "dim" }) == 3)
            #expect(!fixture.events.contains("native"))
            #expect(!fixture.events.contains("release"))
            #expect(coordinator.unresolved.records.count == 1)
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
            #expect(fixture.cancels == 1, "nothing may be sent once the app is going away")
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
            #expect(fixture.cancels == 1)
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

        @Test func aStandbyWriteThatGoesOutAfterTheConfirmationIsRecordedAgain() async {
            let fixture = StandbyFixture()
            fixture.samplesBeforeInput = .max
            fixture.replies = [.readback(nil)]
            fixture.wakeResult = { _ in .unverified() }
            let coordinator = fixture.makeCoordinator()
            await coordinator.perform(enabled: true)
            let record = coordinator.unresolved
            #expect(record.records.count == 1)
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)

            fixture.lateStandby()
            #expect(coordinator.unresolved == record)
            #expect(fixture.saved == record)
            fixture.wakeResult = { _ in .verified }
            await fixture.waitUntil(withinSteps: 60) { coordinator.unresolved.isEmpty }
            #expect(fixture.events.suffix(3) == ["wake", "clear", "release"])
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
            await coordinator.perform(enabled: true)
            #expect(fixture.events.last == "alert")
            #expect(!fixture.events.contains("native"))
            #expect(!fixture.events.contains("lock"))
            coordinator.confirmPictureIsBack()
            #expect(coordinator.unresolved.isEmpty)
            #expect(fixture.saved.isEmpty)
        }

        @Test func aLateDeliveryFromTheHelperIsRecovered() async {
            let fixture = StandbyFixture()
            let coordinator = fixture.makeCoordinator()
            let record = StandbyRecord(session: UUID(), route: fixture.target.route)
            coordinator.adopt([record])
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
        private var helper: StandbyUnresolved {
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
        func theHelpersRecordsReplaceALostJournal(contents: String?) throws {
            try withJournal(contents.map { Data($0.utf8) }) { url in
                let loaded = StandbyJournal.loadForApp(from: url, used: true, helper: helper)
                #expect(loaded.unresolved == helper)
                #expect(StandbyJournal.inspect(at: url) == .readable(helper))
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

        @Test func aRelaunchCarriesTheRecordsInItsArguments() throws {
            let copy = try #require(StandbyRelaunch.encode([record]))
            #expect(StandbyRelaunch.unresolved(in: ["app"]) == nil)
            #expect(StandbyRelaunch.unresolved(in: ["app", StandbyJournal.recoveryArgument, copy]) == helper)
            #expect(StandbyRelaunch.unresolved(in: ["app", StandbyJournal.recoveryArgument])?.unidentified == true)
            #expect(StandbyRelaunch.unresolved(in: ["app", StandbyJournal.recoveryArgument, "{"])?.unidentified == true)
        }

        private func relaunch(
            running: @escaping (Int) -> Bool, opens: @escaping (Int) -> Bool
        ) async -> (result: Bool, opened: Int, delivered: Int) {
            var opened = 0
            var delivered = 0
            let result = await StandbyRelaunch(
                isRunning: { running(opened) },
                deliver: { delivered += 1 },
                open: {
                    opened += 1
                    return opens(opened)
                },
                sleep: { _ in }
            ).run()
            return (result, opened, delivered)
        }

        @Test func theHelperTellsARunningAppRetriesAFailedOpenAndGivesUp() async {
            #expect(await relaunch(running: { _ in true }, opens: { _ in true }) == (true, 0, 1))
            #expect(await relaunch(running: { _ in false }, opens: { _ in true }) == (true, 1, 0))
            #expect(await relaunch(running: { _ in false }, opens: { $0 == 3 }) == (true, 3, 0))
            #expect(await relaunch(running: { $0 == 1 }, opens: { _ in false }) == (true, 1, 1))
            #expect(await relaunch(running: { _ in false }, opens: { _ in false }) == (false, 5, 0))
        }
    }

    // MARK: - What is sent

    /// Records every packet. `reply` answers each read with a mode, or nil for silence.
    private final nonisolated class Wire: Sendable {
        private let packets = Mutex<[[UInt8]]>([])
        let onSend: @Sendable (Int) -> Void
        let reply: @Sendable (Int) -> UInt16?
        private let reads = Mutex(0)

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
                case let .found(link): link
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

    // MARK: - The queue

    @MainActor
    struct StandbyBusTests {
        /// A queue and a clock that move only when the test says so.
        @MainActor
        private final class Rig {
            var queue: [@Sendable () -> Void] = []
            var clocks: [CheckedContinuation<Void, Never>] = []
            var stalls: [(routes: Set<StandbyRoute>, abandoned: Bool)] = []
            lazy var bus = StandbyBus(
                limit: .seconds(5),
                sleep: { _ in
                    await withCheckedContinuation { self.clocks.append($0) }
                },
                submit: { self.queue.append($0) },
                stallChanged: { self.stalls.append(($0, $1)) }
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

        private func route(_ path: String) -> StandbyRoute {
            StandbyRoute(path: path, vendor: 1, product: 2, serial: 3, address: 0x37)
        }

        @Test func aCallThatIsStillQueuedAtTheLimitNeverStarts() async throws {
            let rig = Rig()
            let wire = Wire { _ in 4 }
            let ticket = StandbyIOTicket()
            let call = Task {
                await rig.bus.run(.monitor(route("a")), ticket: ticket) { wire.link.enterStandby($0) { true } }
            }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            rig.passLimit()
            #expect(await call.value == nil)
            #expect(!ticket.sentStandby)

            rig.queue.removeFirst()()
            try await Task.sleep(for: .milliseconds(20))
            #expect(wire.sent.isEmpty, "the queue moved on with the Mac still locked")
            #expect(rig.stalls.isEmpty, "waiting in line is not a stall")
        }

        @Test func aStandbyWriteStuckInTheDriverIsReportedWhenItReturnsAndSendsNothingMore() async throws {
            let rig = Rig()
            let release = DispatchSemaphore(value: 0)
            let wire = Wire(onSend: { _ in release.wait() }, reply: { _ in 4 })
            let ticket = StandbyIOTicket()
            var late = 0
            let countLate: @MainActor @Sendable () -> Void = {
                late += 1
            }
            let call = Task {
                await rig.bus.run(.monitor(route("a")), ticket: ticket, lateStandby: countLate) {
                    wire.link.enterStandby($0) { true }
                }
            }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            DispatchQueue.global().async(execute: rig.queue.removeFirst())
            try await rig.until { wire.sent.count == 1 }
            rig.passLimit()
            #expect(await call.value == nil)
            #expect(ticket.sentStandby, "the record must stay")

            // Another request for this monitor is refused, one for another monitor waits in line.
            #expect(await rig.bus.run(.monitor(route("a"))) { _ in true } == nil)
            let other = Task { await rig.bus.run(.monitor(route("b"))) { _ in true } }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 2 }

            rig.passLimit()
            try await rig.until { rig.stalls.count == 1 }
            #expect(rig.stalls.first?.routes == [route("a")])
            #expect(rig.stalls.first?.abandoned == true)
            #expect(await other.value == nil)
            // The new queue serves the other monitor at once.
            let stranded = rig.queue.removeFirst()
            let retry = Task { await rig.bus.run(.monitor(route("b"))) { _ in true } }
            try await rig.until { rig.queue.count == 1 }
            rig.queue.removeFirst()()
            #expect(await retry.value == true)

            release.signal()
            try await rig.until { late == 1 }
            #expect(wire.sent == [Wire.set(4)], "the second write and the read were fenced off")
            #expect(rig.stalls.last?.routes == [])
            #expect(rig.stalls.last?.abandoned == false)
            stranded()
            let again = Task { await rig.bus.run(.monitor(route("a"))) { _ in true } }
            try await rig.until { rig.queue.count == 1 }
            rig.queue.removeFirst()()
            #expect(await again.value == true)
            rig.passLimit()
        }

        @Test func requestsForAStuckMonitorDoNotPileUp() async throws {
            let rig = Rig()
            let first = Task { await rig.bus.run(.monitor(route("a"))) { _ in true } }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            for _ in 0 ..< 50 {
                #expect(await rig.bus.run(.monitor(route("a"))) { _ in true } == nil)
            }
            #expect(rig.queue.count == 1)
            rig.passLimit()
            #expect(await first.value == nil)
            for _ in 0 ..< 50 {
                #expect(await rig.bus.run(.monitor(route("a"))) { _ in true } == nil)
            }
            #expect(rig.queue.count == 1)
        }

        @Test func cancellingEverythingStopsWhatIsQueued() async throws {
            let rig = Rig()
            let wire = Wire { _ in 4 }
            let call = Task { await rig.bus.run(.monitor(route("a"))) { wire.link.wake($0) } }
            try await rig.until { rig.queue.count == 1 && rig.clocks.count == 1 }
            rig.bus.cancelAll()
            rig.queue.removeFirst()()
            #expect(await call.value == nil)
            #expect(wire.sent.isEmpty)
            rig.passLimit()
        }

        /// The real queue: a standby call that never returns must not keep brightness on another monitor.
        @Test func brightnessOnAnotherMonitorMovesOnWhileAStandbyCallIsStuck() async throws {
            let display: CGDirectDisplayID = 990_001
            let ddc = MockDDCInterface()
            let manager = HardwareBrightnessManager(
                forTesting: true, ddcInterface: ddc, connectedExternalDisplayIDsProvider: { [display] },
                displayRefreshHandler: {}, hardwareBrightnessReadHandler: { _, _ in }
            )
            manager.standbyIOLimit = .milliseconds(100)
            manager.enable()
            let release = DispatchSemaphore(value: 0)
            let stuck = Task {
                await manager.standbyBus.run(.monitor(route("a"))) { _ in
                    release.wait()
                    return true
                }
            }
            try await Task.sleep(for: .milliseconds(20))
            manager.probeAllDisplays()
            #expect(await stuck.value == nil)
            for _ in 0 ..< 400 where manager.capabilities[display] == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(manager.capabilities[display] != nil)
            release.signal()
            await manager.disable()
        }
    }

#endif
