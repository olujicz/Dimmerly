//
//  DisplayStandbyCoordinator.swift
//  Dimmerly
//

#if !APPSTORE
    import CoreGraphics
    import Foundation
    import Observation
    import OSLog
    import Synchronization

    struct StandbyTarget: Equatable, Sendable {
        let route: StandbyRoute
        let id: UInt32
        let proxy: UInt64
        let x: Int
        let y: Int
    }

    struct StandbyQualification: Codable, Hashable {
        let route: StandbyRoute
        let setup: Set<StandbyRoute>
        var revision = 1
        var readLegacyShape = false
    }

    struct StandbyHelper {
        let isRunning: @Sendable () -> Bool
        let disarm: () -> Void
    }

    struct StandbyDisplayPower {
        let declareUserActivity: () -> Void
        let release: () -> Void
    }

    struct StandbyDDCHold: Equatable, Sendable {
        let routes: Set<StandbyRoute>

        func contains(displayID: UInt32) -> Bool {
            routes.contains { route in
                route.matches(
                    vendor: CGDisplayVendorNumber(displayID),
                    product: CGDisplayModelNumber(displayID),
                    serial: CGDisplaySerialNumber(displayID)
                )
            }
        }
    }

    enum StandbySetResult {
        case aborted
        case readback(UInt16?)
    }

    enum StandbyWakeResult {
        case verified
        case unverified
        case absent
    }

    final class StandbyEntryPermission: Sendable {
        private let cancelled = Mutex(false)
        let helperRunning: @Sendable () -> Bool

        init(helperRunning: @escaping @Sendable () -> Bool) {
            self.helperRunning = helperRunning
        }

        var allowsWrite: Bool { !cancelled.withLock { $0 } && helperRunning() }

        func cancel() { cancelled.withLock { $0 = true } }
    }

    @MainActor
    @Observable
    final class DisplayStandbyCoordinator {
        struct Operations {
            var targets: () async -> [StandbyTarget]?
            var read: (StandbyTarget) async -> UInt16?
            var standby: (StandbyTarget, [StandbyTarget], [Double], StandbyEntryPermission) async -> StandbySetResult
            var wake: (StandbyRecord) async -> StandbyWakeResult
            var targetIsActive: (StandbyTarget) -> Bool
            var canAgeRecovery: () -> Bool
            var recoverQuarantinedJournal: () async -> Void
            var assertDisplaySleep: () -> StandbyDisplayPower?
            var confirmLock: () async -> Bool
            var isLocked: () -> Bool
            var keysReleased: () -> Bool
            var input: () -> [Double]?
            var startHelper: (UUID) async -> StandbyHelper?
            var persist: ([StandbyRecord]) throws -> Void
            var holdDDC: (StandbyDDCHold) -> Void
            var native: () async -> Void
            var readLegacyShape = false
            var bootSession: String?
            var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
            var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
        }

        private enum HoldOutcome {
            case verified
            case wakeRequested
            case aborted
            case badReadback
        }

        private enum RecoveryOutcome {
            case verified
            case forgotten
            case pending
        }

        private struct LockedSession {
            let id: UUID
            let selected: [StandbyTarget]
            let topology: [StandbyTarget]
            let enrollment: Bool
            let assertionDeadline: ContinuousClock.Instant
            let helper: StandbyHelper
        }

        private let operations: Operations
        private let saveQualifications: (Set<StandbyQualification>) -> Void
        private var journalAvailable: Bool
        private var needsQuarantineProbe: Bool
        private(set) var pending: [StandbyRecord]
        private(set) var qualifications: Set<StandbyQualification>
        private(set) var isBusy = false
        private var stopRequested = false
        private var writePermission: StandbyEntryPermission?
        private var lockedDisplayPower: StandbyDisplayPower?
        private var lockedDisplaySlept = false
        private var recoveryHelper: StandbyHelper?
        private var recoveryExpiryStarted: [StandbyRoute: ContinuousClock.Instant] = [:]
        private var lastRecoveryEnded: ContinuousClock.Instant?
        @ObservationIgnored private var retryTask: Task<Void, Never>?
        var wakeMonitor: WorkspaceWakeMonitor?
        private var terminating = false
        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
        private static let wakeBudget = Duration.seconds(15)
        private static let minimumRetryInterval = Duration.seconds(2)
        private static let lockedIdleGrace = Duration.seconds(60)

        init(
            operations: Operations,
            pending: [StandbyRecord]?,
            qualifications: Set<StandbyQualification>,
            saveQualifications: @escaping (Set<StandbyQualification>) -> Void
        ) {
            self.operations = operations
            self.pending = pending ?? []
            journalAvailable = pending != nil
            needsQuarantineProbe = pending == nil
            self.qualifications = qualifications
            self.saveQualifications = saveQualifications
            updateDDCHold()
        }

        var blocksSleep: Bool { isBusy || !pending.isEmpty }
        var needsLaunchRecovery: Bool { needsQuarantineProbe || blocksSleep }

        func perform(enabled: Bool) async {
            guard !terminating, !isBusy, !Task.isCancelled else { return }
            if !pending.isEmpty {
                begin()
                defer { finish() }
                if await recover() == .forgotten, !terminating, !stopRequested, !Task.isCancelled {
                    await operations.native()
                }
                return
            }
            guard enabled, journalAvailable else {
                await operations.native()
                return
            }
            _ = await run(enrolling: nil)
        }

        func enrollmentTargets() async -> [StandbyTarget] {
            guard !blocksSleep, !terminating, journalAvailable else { return [] }
            return await operations.targets() ?? []
        }

        func enroll(_ target: StandbyTarget) async -> StandbyQualification? {
            guard !blocksSleep, !terminating, journalAvailable, !Task.isCancelled else { return nil }
            return await run(enrolling: target)
        }

        func recordPicture(_ qualification: StandbyQualification, passed: Bool) {
            qualifications.remove(qualification)
            if passed { qualifications.insert(qualification) }
            saveQualifications(qualifications)
        }

        func interrupt() {
            if isBusy { stopRequested = true }
            writePermission?.cancel()
        }

        func handleSleepOrSessionLoss() {
            recoveryExpiryStarted.removeAll()
            interrupt()
        }

        func handleDisplaysDidSleep() {
            recoveryExpiryStarted.removeAll()
            guard let power = lockedDisplayPower, canStayLocked else {
                interrupt()
                return
            }
            // Escape can make loginwindow request display sleep even while we hold the idle assertion.
            Self.logger.notice("macOS put the displays to sleep during locked monitor standby")
            lockedDisplaySlept = true
            writePermission?.cancel()
            // Restore the signal even if a DDC wake is already running.
            power.declareUserActivity()
        }

        func prepareToQuit() async {
            terminating = true
            retryTask?.cancel()
            if isBusy {
                interrupt()
                while isBusy { await operations.sleep(.milliseconds(50)) }
            } else if !pending.isEmpty {
                await recoverPending()
            }
            disarmHelper()
        }

        func recoverPending() async {
            guard !isBusy, needsQuarantineProbe || !pending.isEmpty else { return }
            begin()
            defer { finish() }
            if needsQuarantineProbe {
                needsQuarantineProbe = false
                await operations.recoverQuarantinedJournal()
            } else {
                _ = await recover()
            }
        }

        private func begin() {
            isBusy = true
            stopRequested = false
        }

        private func finish() {
            isBusy = false
            if pending.isEmpty || terminating {
                disarmHelper()
            } else {
                startBackgroundRecovery()
            }
        }

        private func disarmHelper() {
            recoveryHelper?.disarm()
            recoveryHelper = nil
        }

        private func run(enrolling candidate: StandbyTarget?) async -> StandbyQualification? {
            begin()
            defer { finish() }

            guard let targets = await operations.targets(), !targets.isEmpty else {
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            let setup = Set(targets.map(\.route))
            revokeChangedRoutes(in: setup)
            let entries = targets.map { qualification(for: $0.route, setup: setup) }
            let selected = candidate.map { candidate in targets.filter { $0 == candidate } } ?? targets
            guard !selected.isEmpty,
                  candidate != nil || entries.allSatisfy(qualifications.contains)
            else {
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            guard await preflight(selected), !stopRequested, !Task.isCancelled else {
                if !stopRequested, !Task.isCancelled {
                    revoke(selected)
                    await useNativeFallback(enrolling: candidate)
                }
                return nil
            }
            guard let power = operations.assertDisplaySleep() else {
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            let assertionDeadline = operations.now() + .seconds(8 * 3600 - 30)
            guard await operations.confirmLock() else {
                power.release()
                await useNativeFallback(enrolling: candidate)
                return nil
            }
            defer { power.release() }

            let id = UUID()
            guard await waitForInvocationRelease(), let baseline = operations.input(),
                  let helper = await operations.startHelper(id)
            else { return nil }
            recoveryHelper = helper
            lockedDisplayPower = power
            lockedDisplaySlept = false
            defer { lockedDisplayPower = nil }
            let session = LockedSession(
                id: id, selected: selected, topology: targets, enrollment: candidate != nil,
                assertionDeadline: assertionDeadline, helper: helper
            )
            guard await runLocked(session, baseline: baseline, power: power), let candidate else { return nil }
            return qualification(for: candidate.route, setup: setup)
        }

        private func runLocked(
            _ session: LockedSession, baseline: [Double], power: StandbyDisplayPower
        ) async -> Bool {
            var baseline = baseline
            var hasWoken = false
            while canStayLocked, journalAvailable, operations.now() < session.assertionDeadline {
                writePermission = StandbyEntryPermission(helperRunning: session.helper.isRunning)
                var outcome = await enter(
                    session.selected, topology: session.topology, session: session.id, baseline: baseline
                )
                if outcome == .verified {
                    let limit = session.enrollment
                        ? min(operations.now() + .seconds(8), session.assertionDeadline)
                        : session.assertionDeadline
                    outcome = await hold(session.selected, topology: session.topology, baseline: baseline, until: limit)
                }
                writePermission = nil
                let inputDuringEntry = outcome == .aborted && (hasWoken || !pending.isEmpty)
                    && operations.input().map { Self.newInput(since: baseline, in: $0) } == true
                let wantsWake = outcome == .wakeRequested || lockedDisplaySlept || inputDuringEntry
                if wantsWake, !lockedDisplaySlept, canStayLocked {
                    power.declareUserActivity()
                }
                lockedDisplaySlept = false
                let wake = await recover()
                let verifiedStandby = outcome == .verified || outcome == .wakeRequested
                if outcome == .badReadback || (verifiedStandby && wake == .pending) {
                    revoke(session.selected)
                }
                if session.enrollment {
                    return outcome == .verified && !lockedDisplaySlept && wake == .verified && !stopRequested
                }
                guard wantsWake || lockedDisplaySlept, outcome != .badReadback,
                      wake == .verified, journalAvailable, session.helper.isRunning(),
                      let nextBaseline = await waitToReenter(until: session.assertionDeadline)
                else { return false }
                baseline = nextBaseline
                hasWoken = true
            }
            return false
        }

        private func waitToReenter(until limit: ContinuousClock.Instant) async -> [Double]? {
            Self.logger.notice("Holding the display signal while the console is locked")
            var idleDeadline = operations.now() + Self.lockedIdleGrace
            var baseline = operations.input()
            while canStayLocked, operations.now() < limit {
                if lockedDisplaySlept {
                    lockedDisplaySlept = false
                    idleDeadline = operations.now() + Self.lockedIdleGrace
                }
                guard let current = operations.input(), let prior = baseline else { return nil }
                if Self.newInput(since: prior, in: current) {
                    baseline = current
                    idleDeadline = operations.now() + Self.lockedIdleGrace
                }
                if operations.now() >= idleDeadline, operations.keysReleased() {
                    Self.logger.notice("Locked console is idle, re-entering monitor standby")
                    return current
                }
                await operations.sleep(.milliseconds(150))
            }
            return nil
        }

        private func waitForInvocationRelease() async -> Bool {
            let deadline = operations.now() + .milliseconds(1300)
            var releasedAt: ContinuousClock.Instant?
            while !stopRequested, !Task.isCancelled, operations.isLocked(), operations.now() <= deadline {
                let now = operations.now()
                if operations.keysReleased() {
                    if let releasedAt, now >= releasedAt + .milliseconds(300) { return true }
                    releasedAt = releasedAt ?? now
                } else {
                    releasedAt = nil
                }
                await operations.sleep(.milliseconds(50))
            }
            return false
        }

        private func useNativeFallback(enrolling candidate: StandbyTarget?) async {
            guard candidate == nil, !stopRequested, !Task.isCancelled else { return }
            Self.logger.notice("Monitor standby preflight fell back to native display sleep")
            await operations.native()
        }

        private func qualification(for route: StandbyRoute, setup: Set<StandbyRoute>) -> StandbyQualification {
            StandbyQualification(route: route, setup: setup, readLegacyShape: operations.readLegacyShape)
        }

        private func revoke(_ targets: [StandbyTarget]) {
            let routes = Set(targets.map(\.route))
            let retained = qualifications.filter { !routes.contains($0.route) }
            guard retained != qualifications else { return }
            qualifications = retained
            saveQualifications(retained)
        }

        private func revokeChangedRoutes(in setup: Set<StandbyRoute>) {
            let retained = qualifications.filter { qualification in
                !setup.contains {
                    $0 != qualification.route && $0.identifiesSameUnit(as: qualification.route)
                }
            }
            guard retained != qualifications else { return }
            qualifications = retained
            saveQualifications(retained)
        }

        private func preflight(_ targets: [StandbyTarget]) async -> Bool {
            for target in targets {
                guard !stopRequested, !Task.isCancelled, await operations.read(target) == 1 else { return false }
            }
            return true
        }

        private func enter(
            _ targets: [StandbyTarget],
            topology: [StandbyTarget],
            session: UUID,
            baseline: [Double]
        ) async -> HoldOutcome {
            guard let permission = writePermission else { return .aborted }
            var entered: [StandbyTarget] = []
            for target in targets {
                let record = StandbyRecord(
                    session: session, route: target.route, readLegacyShape: operations.readLegacyShape,
                    proxy: target.proxy, bootSession: operations.bootSession
                )
                guard canHold(permission),
                      await checkTopology(topology, entered: entered, baseline: baseline, permission: permission),
                      canHold(permission), unchangedInput(since: baseline), save(pending + [record])
                else { return .aborted }
                let result = await operations.standby(target, topology, baseline, permission)
                if case .readback = result { entered.append(target) }
                guard await checkTopology(topology, entered: entered, baseline: baseline, permission: permission),
                      canHold(permission), unchangedInput(since: baseline)
                else { return .aborted }
                guard case let .readback(value) = result else { return .aborted }
                guard let mode = value, mode == 2 || mode == 4 else { return .badReadback }
                Self.logger.notice("Verified monitor standby with D6 readback \(mode)")
            }
            return .verified
        }

        private func hold(
            _ entered: [StandbyTarget], topology: [StandbyTarget], baseline: [Double],
            until limit: ContinuousClock.Instant
        ) async -> HoldOutcome {
            guard let permission = writePermission else { return .aborted }
            var nextTopologyCheck = operations.now() + .seconds(1)
            while canHold(permission), let current = operations.input() {
                if Self.newInput(since: baseline, in: current) {
                    let key = Self.newInput(since: Array(baseline.prefix(2)), in: Array(current.prefix(2)))
                    let category = key ? "key" : "click"
                    Self.logger.notice("Monitor standby wake input: \(category, privacy: .public)")
                    return .wakeRequested
                }
                if operations.now() >= limit { return .verified }
                await operations.sleep(.milliseconds(150))
                if operations.now() >= nextTopologyCheck {
                    guard await checkTopology(
                        topology, entered: entered, baseline: baseline, permission: permission
                    ) else { return .aborted }
                    nextTopologyCheck = operations.now() + .seconds(1)
                }
            }
            return .aborted
        }

        private func checkTopology(
            _ topology: [StandbyTarget], entered: [StandbyTarget], baseline: [Double],
            permission: StandbyEntryPermission
        ) async -> Bool {
            let current = await operations.targets()
            if current == topology { return true }
            guard !entered.isEmpty, canHold(permission), unchangedInput(since: baseline) else { return false }
            let activeRoutes = Set(current?.map(\.route) ?? [])
            let dropped = entered.filter { !activeRoutes.contains($0.route) && !operations.targetIsActive($0) }
            if !dropped.isEmpty { revoke(dropped) }
            return false
        }

        private func unchangedInput(since baseline: [Double]) -> Bool {
            operations.input().map { !Self.newInput(since: baseline, in: $0) } == true
        }

        private func canHold(_ permission: StandbyEntryPermission) -> Bool {
            canStayLocked && permission.allowsWrite
        }

        private var canStayLocked: Bool {
            !stopRequested && !Task.isCancelled && operations.isLocked()
        }

        nonisolated static func newInput(since baseline: [Double], in current: [Double]) -> Bool {
            current.count != baseline.count || zip(baseline, current).contains { prior, latest in
                latest > prior + 0.03
            }
        }

        private func recover() async -> RecoveryOutcome {
            guard !pending.isEmpty else { return .verified }
            let deadline = operations.now() + Self.wakeBudget
            var forgotRecord = false
            repeat {
                let started = operations.now()
                let forgotThisPass = await recoverOnce()
                forgotRecord = forgotRecord || forgotThisPass
                if pending.isEmpty { return forgotRecord ? .forgotten : .verified }
                guard started < deadline else { break }
                let next = min(started + .seconds(1), deadline)
                await operations.sleep(max(.zero, next - operations.now()))
            } while !Task.isCancelled
            Self.logger.error("Monitor standby wake remains pending")
            return .pending
        }

        private func recoverOnce() async -> Bool {
            defer { lastRecoveryEnded = operations.now() }
            var forgotRecord = false
            for record in pending {
                if !operations.canAgeRecovery() { recoveryExpiryStarted.removeAll() }
                let result = await operations.wake(record)
                if result == .verified {
                    Self.logger.notice("Verified monitor wake with D6 readback 01")
                } else if recoveryExpired(record, result: result) {
                    Self.logger.notice("Forgetting pending monitor wake after exhausting its recovery budget")
                    forgotRecord = true
                } else {
                    continue
                }
                let remaining = pending.filter { $0 != record }
                if !save(remaining) {
                    // Release a resolved hold now. A restart can safely retry the stale copy.
                    journalAvailable = false
                    pending = remaining
                    updateDDCHold()
                }
                recoveryExpiryStarted[record.route] = nil
            }
            return forgotRecord
        }

        private func recoveryExpired(_ record: StandbyRecord, result: StandbyWakeResult) -> Bool {
            guard operations.canAgeRecovery() else {
                recoveryExpiryStarted.removeAll()
                return false
            }
            let earlierBoot = record.bootSession != nil && operations.bootSession != nil
                && record.bootSession != operations.bootSession
            guard result == .absent || earlierBoot else {
                recoveryExpiryStarted[record.route] = nil
                return false
            }
            let now = operations.now()
            let started = recoveryExpiryStarted[record.route] ?? now
            recoveryExpiryStarted[record.route] = started
            return now >= started + Self.wakeBudget
        }

        private func startBackgroundRecovery() {
            guard retryTask == nil else { return }
            let initialInput = operations.input()
            let firstRetry = operations.now() + Self.minimumRetryInterval
            retryTask = Task { [weak self] in
                defer { self?.retryTask = nil }
                var baseline = initialInput
                var delay = Self.minimumRetryInterval
                var nextRetry = firstRetry
                while !Task.isCancelled, let self, !pending.isEmpty, !terminating {
                    if !isBusy {
                        let input = operations.input()
                        let triggered = baseline.flatMap { prior in
                            input.map { Self.newInput(since: prior, in: $0) }
                        } ?? false
                        if baseline == nil { baseline = input }
                        let retryAllowed = lastRecoveryEnded.map {
                            operations.now() >= $0 + Self.minimumRetryInterval
                        } ?? true
                        if retryAllowed, triggered || operations.now() >= nextRetry {
                            baseline = input ?? baseline
                            begin()
                            _ = await recoverOnce()
                            finish()
                            delay = triggered ? Self.minimumRetryInterval : min(delay * 2, .seconds(30))
                            nextRetry = operations.now() + delay
                        }
                    }
                    if !pending.isEmpty {
                        await operations.sleep(.milliseconds(150))
                    }
                }
            }
        }

        private func save(_ records: [StandbyRecord]) -> Bool {
            do {
                try operations.persist(records)
                pending = records
                updateDDCHold()
                return true
            } catch {
                Self.logger.error("Could not save monitor standby recovery journal: \(error)")
                return false
            }
        }

        private func updateDDCHold() {
            operations.holdDDC(StandbyDDCHold(routes: Set(pending.map(\.route))))
        }
    }
#endif
