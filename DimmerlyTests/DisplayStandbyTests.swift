//
//  DisplayStandbyTests.swift
//  DimmerlyTests
//

@testable import Dimmerly
import Foundation
import Testing

#if !APPSTORE
    @MainActor
    struct DisplayStandbyTests {
        @Test(arguments: [UInt16(2), 4], [0, 2, 3, 4])
        func lockBeforeStandbyAndWakeBeforeRelease(reply: UInt16, inputIndex: Int) async {
            let fixture = StandbyFixture(reply: reply, inputIndex: inputIndex)
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == [
                "read", "assert", "lock", "helper", "journal", "off", "wake", "clear", "release", "disarm",
            ])
        }

        @Test func lockTimeoutUsesNativeSleep() async {
            let fixture = StandbyFixture(locks: false)
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "release", "native"])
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
            await fixture.coordinator.perform(enabled: true)
            #expect(fixture.events == ["read", "assert", "lock", "helper", "release", "disarm"])
        }

        @Test func existingInvocationInputDoesNotWake() {
            #expect(!DisplayStandbyCoordinator.newInput(since: [10, 0, 8, 0, 0], in: [10.001, 0, 8.002, 0, 0]))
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
        var samplesBeforeInput = 3
        var failJournal = false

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
            DisplayStandbyCoordinator(
                operations: .init(
                    targets: { [self.target] },
                    read: { _ in self.events.append("read"); return 1 },
                    standby: { _, _, _, _ in self.events.append("off"); return self.reply },
                    wake: { _ in self.events.append("wake"); return true },
                    assertDisplaySleep: {
                        self.events.append("assert")
                        return { self.events.append("release") }
                    },
                    confirmLock: { self.events.append("lock"); return self.locks },
                    isLocked: { true },
                    input: {
                        self.samples += 1
                        var timestamps = [Double](repeating: 0, count: 5)
                        if self.samples >= self.samplesBeforeInput { timestamps[self.inputIndex] = 1 }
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
                    holdDDC: { _ in },
                    native: { self.events.append("native") }
                ),
                pending: pending ? [StandbyRecord(session: UUID(), route: target.route)] : [],
                qualifications: qualified ? [StandbyQualification(route: target.route, setup: [target.route])] : [],
                saveQualifications: { _ in }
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
