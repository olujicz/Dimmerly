//
//  DisplayStandbyCoordinator.swift
//  Dimmerly
//

#if !APPSTORE
    import CoreGraphics
    import Foundation
    import Observation
    import OSLog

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
            var confirmLock: (_ automaticGuard: (@MainActor @Sendable () -> Bool)?) async -> Bool
            var isLocked: () -> Bool
            var keysReleased: () -> Bool
            var input: () -> [Double]?
            var startHelper: (UUID) async -> StandbyHelper?
            var persist: ([StandbyRecord]) throws -> Void
            var holdDDC: (StandbyDDCHold) -> Void
            var native: () async -> Void
            var showPendingWakeAlert: () -> Void
            var bootSession: String?
            var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
            var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
            /// Synchronous snapshot of every active display's id and frame, or nil when it cannot be read.
            var displayLayout: () -> [UInt32: CGRect]? = { nil }
        }

        private enum EntryOutcome {
            case entered
            case aborted(writeAttempted: Bool)
            case badReadback

            var writeAttempted: Bool {
                if case let .aborted(attempted) = self {
                    return attempted
                }
                return true
            }
        }

        private enum CycleEnd {
            case deadline
            case wakeInput
            case displaySlept
            case aborted
            case badReadback
        }

        private struct LockedSession {
            let id: UUID
            let selected: [StandbyTarget]
            let topology: [StandbyTarget]
            let assertionDeadline: ContinuousClock.Instant
            let helper: StandbyHelper
        }

        let operations: Operations
        private let saveQualifications: (Set<StandbyQualification>) -> Void
        private(set) var journalAvailable: Bool
        var needsQuarantineProbe: Bool
        private(set) var pending: [StandbyRecord]
        private(set) var qualifications: Set<StandbyQualification>
        private(set) var isBusy = false
        private var stopRequested = false
        private var writePermission: StandbyEntryPermission?
        private var lockedDisplayPower: StandbyDisplayPower?
        private var lockedDisplaySlept = false
        private var recoveryHelper: StandbyHelper?
        var recoveryExpiryStarted: [StandbyRoute: ContinuousClock.Instant] = [:]
        var lastRecoveryEnded: ContinuousClock.Instant?
        @ObservationIgnored var backgroundRetryInFlight = false
        @ObservationIgnored var retryTask: Task<Void, Never>?
        private var activeAutomatic: AutomaticStandbyEntry?
        private var wakeMonitor: WorkspaceWakeMonitor?
        var terminating = false
        static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")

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

        var blocksSleep: Bool {
            isBusy || !pending.isEmpty
        }

        var needsLaunchRecovery: Bool {
            needsQuarantineProbe || blocksSleep
        }

        /// Starts the normal action.
        ///
        /// `automaticEntry` marks an idle-timer start ahead of the macOS display timeout. It is
        /// asked whether the person is still away before the hold and at each lock dispatch, and
        /// whether the mode is still on between cycles. An automatic start never
        /// runs native sleep or recovery prompts: when it cannot do standby, macOS keeps its own
        /// timeout in charge.
        func perform(enabled: Bool, automaticEntry: AutomaticStandbyEntry? = nil) async {
            guard !terminating, !Task.isCancelled else { return }
            if automaticEntry != nil {
                guard enabled, journalAvailable, !isBusy, pending.isEmpty, !backgroundRetryInFlight else { return }
                _ = await run(enrolling: nil, automaticEntry: automaticEntry)
                return
            }
            let deadline = backgroundRetryInFlight ? operations.now() + StandbyPolicy.wakeBudget : nil
            if let deadline {
                while backgroundRetryInFlight, !terminating, !stopRequested, !Task.isCancelled,
                      operations.now() < deadline
                {
                    await operations.sleep(StandbyPolicy.shortPoll)
                }
                guard !terminating, !stopRequested, !Task.isCancelled else { return }
                if backgroundRetryInFlight {
                    operations.showPendingWakeAlert()
                    return
                }
            }
            guard !isBusy else { return }
            if !pending.isEmpty {
                begin()
                let recovery = await recover(until: deadline)
                let mayContinue = !terminating && !stopRequested && !Task.isCancelled
                finish()
                guard mayContinue else { return }
                if recovery == .pending {
                    operations.showPendingWakeAlert()
                    return
                }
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

        func enroll(_ target: StandbyTarget) async -> StandbyEnrollmentResult {
            guard !blocksSleep, !terminating, journalAvailable, !Task.isCancelled else { return .couldNotStart }
            return await run(enrolling: target)
        }

        func recordPicture(_ qualification: StandbyQualification, passed: Bool) {
            qualifications.remove(qualification)
            if passed {
                qualifications.insert(qualification)
            }
            saveQualifications(qualifications)
        }

        /// The person's way out of a wake that cannot be confirmed: they can see the picture is back,
        /// so stop retrying, drop the records and release the DDC hold on those monitors.
        func stopWaitingForWake() async {
            guard !terminating, !pending.isEmpty else { return }
            interrupt()
            retryTask?.cancel()
            let deadline = operations.now() + .seconds(3)
            while isBusy, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            guard !isBusy else { return }
            Self.logger.notice("Forgetting pending monitor wake at the person's request")
            recoveryExpiryStarted.removeAll()
            if !save([]) {
                pending = []
                journalAvailable = false
                updateDDCHold()
            }
            disarmHelper()
        }

        /// Retries the wake now, or, when the recovery record could not be read or saved, tries to
        /// make it usable again so monitor standby resumes without restarting Dimmerly.
        func retryRecovery() async {
            guard !terminating, !isBusy else { return }
            await recoverPending()
            guard pending.isEmpty, !journalAvailable, !isBusy else { return }
            do {
                try operations.persist([])
                journalAvailable = true
                Self.logger.notice("Monitor wake journal is usable again")
            } catch {
                Self.logger.error("Monitor wake journal is still unusable: \(error)")
            }
        }

        func interrupt() {
            if isBusy {
                stopRequested = true
            }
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

        func startObserving() {
            guard wakeMonitor == nil else { return }
            wakeMonitor = observeWorkspace()
        }

        func begin() {
            isBusy = true
            stopRequested = false
        }

        func finish() {
            isBusy = false
            if pending.isEmpty {
                disarmHelper()
            } else if !terminating {
                startBackgroundRecovery()
            }
        }

        private func disarmHelper() {
            recoveryHelper?.disarm()
            recoveryHelper = nil
        }

        /// Called when the Idle Timer or follow mode changed. An automatic session that is no
        /// longer authorized stops holding the displays; the normal recovery wakes them.
        func automaticAuthorizationChanged() {
            guard isBusy, let activeAutomatic, !activeAutomatic.authorized() else { return }
            Self.logger.notice("Automatic monitor standby no longer authorized; restoring the displays")
            interrupt()
        }

        private func run(
            enrolling candidate: StandbyTarget?, automaticEntry: AutomaticStandbyEntry? = nil
        ) async -> StandbyEnrollmentResult {
            let automatic = automaticEntry != nil
            begin()
            activeAutomatic = automaticEntry
            defer {
                activeAutomatic = nil
                finish()
            }

            guard let targets = await operations.targets(), !targets.isEmpty else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            let setup = Set(targets.map(\.route))
            revokeChangedRoutes(in: setup)
            let entries = targets.map { qualification(for: $0.route, setup: setup) }
            let selected = candidate.map { candidate in targets.filter { $0 == candidate } } ?? targets
            guard !selected.isEmpty,
                  candidate != nil || entries.allSatisfy(qualifications.contains)
            else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            guard layoutReadable(for: selected, automatic: automatic) else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            guard await preflight(selected), !stopRequested, !Task.isCancelled else {
                if !stopRequested, !Task.isCancelled {
                    revoke(selected)
                    await useNativeFallback(enrolling: candidate, automatic: automatic)
                }
                return .couldNotStart
            }
            // Backing out costs nothing yet. Check before the hold so a start that ran late is not
            // locked in after macOS would already have acted.
            if let automaticEntry, !automaticEntry.readyToLock(.beforeHold, nil) {
                return .couldNotStart
            }
            guard let power = operations.assertDisplaySleep() else {
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            let assertionDeadline = operations.now() + StandbyPolicy.assertionHoldLimit
            // Last checks before the automatic lock: a person who came back, a changed timeout, a
            // foreign hold, a changed setup or a different monitor topology must not be locked out.
            // The native timeout stays in charge.
            let own = power.assertionID
            var automaticGuard: (@MainActor @Sendable () -> Bool)?
            if let automaticEntry {
                automaticGuard = await automaticLockGuard(
                    automaticEntry, targets: targets, selected: selected, own: own
                )
                guard automaticGuard != nil else {
                    power.release()
                    return .couldNotStart
                }
            }
            guard await operations.confirmLock(automaticGuard) else {
                power.release()
                await useNativeFallback(enrolling: candidate, automatic: automatic)
                return .couldNotStart
            }
            defer { power.release() }

            let id = UUID()
            guard await waitForInvocationRelease(), let baseline = operations.input(),
                  let helper = await operations.startHelper(id)
            else { return .couldNotStart }
            recoveryHelper = helper
            lockedDisplayPower = power
            lockedDisplaySlept = false
            defer { lockedDisplayPower = nil }
            let session = LockedSession(
                id: id, selected: selected, topology: targets,
                assertionDeadline: assertionDeadline, helper: helper
            )
            return await runLocked(
                session, baseline: baseline, power: power,
                enrollment: candidate.map { qualification(for: $0.route, setup: setup) }
            )
        }

        private func runLocked(
            _ session: LockedSession, baseline: [Double], power: StandbyDisplayPower,
            enrollment: StandbyQualification?
        ) async -> StandbyEnrollmentResult {
            var baseline = baseline
            var cycle = 0
            while canStayLocked, journalAvailable, operations.now() < session.assertionDeadline,
                  activeAutomatic?.authorized() ?? true
            {
                writePermission = StandbyEntryPermission(helperRunning: session.helper.isRunning)
                let entry = await enter(
                    session.selected, topology: session.topology, session: session.id, baseline: baseline
                )
                let outcome: CycleEnd
                switch entry {
                case .entered:
                    let limit = enrollment == nil
                        ? session.assertionDeadline
                        : min(operations.now() + StandbyPolicy.enrollmentHold, session.assertionDeadline)
                    outcome = await hold(session.selected, topology: session.topology, baseline: baseline, until: limit)
                case .aborted:
                    outcome = .aborted
                case .badReadback:
                    outcome = .badReadback
                }
                writePermission = nil

                let end = cycleEnd(
                    outcome, baseline: baseline, afterFirstCycle: cycle > 0, enrolling: enrollment != nil
                )
                if end == .wakeInput, cycle > 0 || !pending.isEmpty, canStayLocked {
                    power.declareUserActivity()
                }
                // A second display-sleep notification during recovery must also be observed below.
                lockedDisplaySlept = false
                let wake = await recover()
                let verifiedStandby = outcome == .deadline || outcome == .wakeInput
                if end == .badReadback || (verifiedStandby && wake == .pending) {
                    revoke(session.selected)
                }
                if let enrollment {
                    if entry.writeAttempted, wake != .verified {
                        return .failed
                    }
                    if lockedDisplaySlept || end == .displaySlept || end == .wakeInput {
                        return .interrupted
                    }
                    guard case .entered = entry else { return .couldNotStart }
                    guard end == .deadline, !stopRequested, !Task.isCancelled else { return .interrupted }
                    return .passed(enrollment)
                }
                guard end == .wakeInput || end == .displaySlept || lockedDisplaySlept,
                      end != .badReadback, wake == .verified, journalAvailable, session.helper.isRunning(),
                      let nextBaseline = await waitToReenter(until: session.assertionDeadline)
                else { return .interrupted }
                baseline = nextBaseline
                cycle += 1
            }
            return .couldNotStart
        }

        private func cycleEnd(
            _ outcome: CycleEnd, baseline: [Double], afterFirstCycle: Bool, enrolling: Bool
        ) -> CycleEnd {
            if outcome == .badReadback {
                return .badReadback
            }
            if lockedDisplaySlept {
                return .displaySlept
            }
            if outcome == .aborted, afterFirstCycle || !pending.isEmpty || enrolling,
               let current = operations.input(), StandbyPolicy.newInput(since: baseline, in: current)
            {
                return .wakeInput
            }
            return outcome
        }

        private func waitToReenter(until limit: ContinuousClock.Instant) async -> [Double]? {
            Self.logger.notice("Holding the display signal while the console is locked")
            var idleDeadline = operations.now() + StandbyPolicy.lockedIdleGrace
            var baseline = operations.input()
            while canStayLocked, operations.now() < limit {
                if lockedDisplaySlept {
                    lockedDisplaySlept = false
                    idleDeadline = operations.now() + StandbyPolicy.lockedIdleGrace
                }
                guard let current = operations.input(), let prior = baseline else { return nil }
                if StandbyPolicy.newInput(since: prior, in: current) {
                    baseline = current
                    idleDeadline = operations.now() + StandbyPolicy.lockedIdleGrace
                }
                if operations.now() >= idleDeadline, operations.keysReleased() {
                    Self.logger.notice("Locked console is idle, re-entering monitor standby")
                    return current
                }
                await operations.sleep(StandbyPolicy.inputPoll)
            }
            return nil
        }

        private func waitForInvocationRelease() async -> Bool {
            let deadline = operations.now() + StandbyPolicy.invocationReleaseLimit
            var releasedAt: ContinuousClock.Instant?
            while !stopRequested, !Task.isCancelled, operations.isLocked(), operations.now() <= deadline {
                let now = operations.now()
                if operations.keysReleased() {
                    if let releasedAt, now >= releasedAt + StandbyPolicy.invocationReleaseGrace {
                        return true
                    }
                    releasedAt = releasedAt ?? now
                } else {
                    releasedAt = nil
                }
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            return false
        }

        /// A readable, non-empty layout that contains every selected target. Anything else is a veto.
        private func layoutCovers(_ selected: [StandbyTarget]) -> [UInt32: CGRect]? {
            guard let layout = operations.displayLayout(), !layout.isEmpty,
                  selected.allSatisfy({ layout[$0.id] != nil })
            else { return nil }
            return layout
        }

        /// Final pre-lock validation for an automatic start; nil means stand down and leave sleep to macOS.
        private func automaticLockGuard(
            _ entry: AutomaticStandbyEntry, targets: [StandbyTarget], selected: [StandbyTarget], own: UInt32?
        ) async -> (@MainActor @Sendable () -> Bool)? {
            // Taken before the enumeration so a reconfiguration after it cannot pass: the dispatch
            // compares this snapshot again, covering a new screen or a moved origin with every
            // original display id still active. An unreadable layout is a veto.
            guard let layout = layoutCovers(selected) else {
                Self.logger.notice("Automatic monitor standby cancelled before lock: display layout unreadable")
                return nil
            }
            // The full target list, not only its routes: a changed display id, proxy or origin
            // must also stop the lock.
            guard await operations.targets() == targets, entry.readyToLock(.beforeLock, own) else { return nil }
            Self.logger.notice("Automatic monitor standby requesting lock")
            return { [weak self] in
                guard let self, !stopRequested, !terminating, !Task.isCancelled,
                      selected.allSatisfy(operations.targetIsActive)
                else { return false }
                guard layoutCovers(selected) == layout else {
                    Self.logger.notice("Automatic monitor standby cancelled before lock: display layout changed")
                    return false
                }
                return entry.readyToLock(.beforeLock, own)
            }
        }

        private func layoutReadable(for selected: [StandbyTarget], automatic: Bool) -> Bool {
            guard layoutCovers(selected) == nil else { return true }
            let reason = "display layout unreadable or missing a monitor"
            let prefix = automatic ? "Automatic monitor standby cancelled before the hold" : "Standby unavailable"
            Self.logger.notice("\(prefix, privacy: .public): \(reason, privacy: .public)")
            return false
        }

        private func useNativeFallback(enrolling candidate: StandbyTarget?, automatic: Bool = false) async {
            guard candidate == nil, !automatic, !stopRequested, !Task.isCancelled else { return }
            Self.logger.notice("Monitor standby preflight fell back to native display sleep")
            await operations.native()
        }

        private func qualification(for route: StandbyRoute, setup: Set<StandbyRoute>) -> StandbyQualification {
            StandbyQualification(route: route, setup: setup)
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
        ) async -> EntryOutcome {
            guard let permission = writePermission else { return .aborted(writeAttempted: false) }
            var entered: [StandbyTarget] = []
            for target in targets {
                let record = StandbyRecord(
                    session: session, route: target.route,
                    proxy: target.proxy, bootSession: operations.bootSession
                )
                guard canHold(permission),
                      await checkTopology(topology, entered: entered, baseline: baseline, permission: permission),
                      canHold(permission), StandbyPolicy.inputUnchanged(since: baseline, in: operations.input()),
                      save(pending + [record])
                else { return .aborted(writeAttempted: !entered.isEmpty) }
                let result = await operations.standby(target, topology, baseline, permission)
                if case .readback = result {
                    entered.append(target)
                }
                guard await checkTopology(topology, entered: entered, baseline: baseline, permission: permission),
                      canHold(permission), StandbyPolicy.inputUnchanged(since: baseline, in: operations.input())
                else { return .aborted(writeAttempted: !entered.isEmpty) }
                guard case let .readback(value) = result else { return .aborted(writeAttempted: !entered.isEmpty) }
                guard let mode = value, StandbyPowerMode.isStandby(mode) else { return .badReadback }
                Self.logger.notice("Verified monitor standby with D6 readback \(mode)")
            }
            return .entered
        }

        private func hold(
            _ entered: [StandbyTarget], topology: [StandbyTarget], baseline: [Double],
            until limit: ContinuousClock.Instant
        ) async -> CycleEnd {
            guard let permission = writePermission else { return .aborted }
            var nextTopologyCheck = operations.now() + StandbyPolicy.topologyInterval
            while canHold(permission), let current = operations.input() {
                if StandbyPolicy.newInput(since: baseline, in: current) {
                    let key = StandbyPolicy.newInput(since: Array(baseline.prefix(2)), in: Array(current.prefix(2)))
                    let category = key ? "key" : "click"
                    Self.logger.notice("Monitor standby wake input: \(category, privacy: .public)")
                    return .wakeInput
                }
                if operations.now() >= limit {
                    return .deadline
                }
                await operations.sleep(StandbyPolicy.inputPoll)
                if operations.now() >= nextTopologyCheck {
                    guard await checkTopology(
                        topology, entered: entered, baseline: baseline, permission: permission
                    ) else { return .aborted }
                    nextTopologyCheck = operations.now() + StandbyPolicy.topologyInterval
                }
            }
            return .aborted
        }

        private func checkTopology(
            _ topology: [StandbyTarget], entered: [StandbyTarget], baseline: [Double],
            permission: StandbyEntryPermission
        ) async -> Bool {
            let current = await operations.targets()
            if current == topology {
                return true
            }
            guard !entered.isEmpty, canHold(permission),
                  StandbyPolicy.inputUnchanged(since: baseline, in: operations.input())
            else { return false }
            let activeRoutes = Set(current?.map(\.route) ?? [])
            let dropped = entered.filter { !activeRoutes.contains($0.route) && !operations.targetIsActive($0) }
            if !dropped.isEmpty {
                revoke(dropped)
            }
            return false
        }

        private func canHold(_ permission: StandbyEntryPermission) -> Bool {
            canStayLocked && permission.allowsWrite
        }

        private var canStayLocked: Bool {
            !stopRequested && !Task.isCancelled && operations.isLocked()
        }

        func clearRecoveredRecord(_ record: StandbyRecord) {
            let remaining = pending.filter { $0 != record }
            if !save(remaining) {
                // Release a resolved hold now. A restart can safely retry the stale copy.
                journalAvailable = false
                pending = remaining
                updateDDCHold()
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
