//
//  DisplayStandbyCoordinator+Recovery.swift
//  Dimmerly
//

#if !APPSTORE
    import Foundation
    import OSLog

    extension DisplayStandbyCoordinator {
        enum RecoveryOutcome {
            case verified
            case forgotten
            case pending
        }

        func prepareToQuit() async {
            guard !terminating else { return }
            terminating = true
            let deadline = operations.now() + StandbyPolicy.quitBudget
            retryTask?.cancel()
            interrupt()
            while isBusy, !Task.isCancelled, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            guard !pending.isEmpty, !isBusy, !Task.isCancelled, operations.now() < deadline else { return }

            begin()
            let recovery = Task {
                defer { finish() }
                guard !Task.isCancelled else { return }
                _ = await recover(until: deadline)
            }
            // Queued I/O may outlive cancellation. Leave the helper armed while recovery is unresolved.
            while isBusy, !Task.isCancelled, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
            recovery.cancel()
        }

        /// Recovery at launch. Returns when it is done or after the launch grace period, whichever is
        /// first, so a monitor that will not answer cannot hold up shortcuts, schedules and the Idle
        /// Timer. Recovery carries on in the background and Settings shows its state.
        func recoverPendingAtLaunch() async {
            var finished = false
            Task {
                await recoverPending()
                finished = true
            }
            let deadline = operations.now() + StandbyPolicy.launchRecoveryGrace
            while !finished, operations.now() < deadline {
                await operations.sleep(StandbyPolicy.shortPoll)
            }
        }

        func recoverPending() async {
            guard !terminating, !isBusy, needsQuarantineProbe || !pending.isEmpty else { return }
            begin()
            defer { finish() }
            if needsQuarantineProbe {
                needsQuarantineProbe = false
                if await limitedProbe() {
                    problem = problem == .wakeUnconfirmed ? nil : problem
                } else {
                    // A monitor may still be in standby and nothing says which: never report this as clean.
                    needsQuarantineProbe = true
                    if problem != .wakeUnconfirmed {
                        problem = .wakeUnconfirmed
                        operations.showPendingWakeAlert()
                    }
                }
            } else {
                _ = await recover()
            }
        }

        func recover(until limit: ContinuousClock.Instant? = nil) async -> RecoveryOutcome {
            guard !pending.isEmpty else { return .verified }
            noteRecoveryStarted()
            let budget = operations.now() + StandbyPolicy.wakeBudget
            let deadline = min(budget, limit ?? budget)
            var forgotRecord = false
            var modes: [String] = []
            repeat {
                let started = operations.now()
                let pass = await recoverOnce(until: limit)
                modes = pass.modes
                forgotRecord = forgotRecord || pass.forgotRecord
                if pending.isEmpty {
                    return forgotRecord ? .forgotten : .verified
                }
                guard started < deadline else { break }
                let next = min(started + StandbyPolicy.recoveryInterval, deadline)
                await operations.sleep(max(.zero, next - operations.now()))
            } while !Task.isCancelled && (limit.map { operations.now() < $0 } ?? true)
            let readbacks = modes.joined(separator: ", ")
            Self.logger.error("Monitor standby wake remains pending; D6 readback: \(readbacks, privacy: .public)")
            return .pending
        }

        private func recoverOnce(
            until limit: ContinuousClock.Instant? = nil
        ) async -> (forgotRecord: Bool, modes: [String]) {
            defer { lastRecoveryEnded = operations.now() }
            var forgotRecord = false
            var modes: [String] = []
            let generation = recoveryGeneration
            for record in pending {
                if let limit, Task.isCancelled || operations.now() >= limit {
                    break
                }
                // Stop Waiting clears the records while a pass runs; the rest of the pass is dropped.
                guard generation == recoveryGeneration, pending.contains(record) else { break }
                if !operations.canAgeRecovery() {
                    recoveryExpiryStarted.removeAll()
                }
                let result = await limitedWake(record)
                guard generation == recoveryGeneration else { break }
                if result == .verified {
                    Self.logger.notice("Verified monitor wake with D6 readback 01")
                } else if recoveryExpired(record, result: result) {
                    Self.logger.notice("Forgetting pending monitor wake after exhausting its recovery budget")
                    forgotRecord = true
                } else {
                    if case let .unverified(mode) = result {
                        modes.append(mode.map { String(format: "%02X", $0) } ?? "unavailable")
                    } else {
                        modes.append("monitor absent")
                    }
                    continue
                }
                clearRecoveredRecord(record)
                recoveryExpiryStarted[record.route] = nil
            }
            return (forgotRecord, modes)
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
            return now >= started + StandbyPolicy.wakeBudget
        }

        func startBackgroundRecovery() {
            guard retryTask == nil else { return }
            let initialInput = operations.input()
            let firstRetry = operations.now() + StandbyPolicy.minimumRetryInterval
            retryTask = Task { [weak self] in
                defer { self?.retryTask = nil }
                var baseline = initialInput
                var delay = StandbyPolicy.minimumRetryInterval
                var nextRetry = firstRetry
                while !Task.isCancelled, let self, !pending.isEmpty, !terminating {
                    if !isBusy {
                        let input = operations.input()
                        let triggered = baseline.flatMap { prior in
                            input.map { StandbyPolicy.newInput(since: prior, in: $0) }
                        } ?? false
                        if baseline == nil {
                            baseline = input
                        }
                        let retryAllowed = lastRecoveryEnded.map {
                            operations.now() >= $0 + StandbyPolicy.minimumRetryInterval
                        } ?? true
                        if retryAllowed, triggered || operations.now() >= nextRetry {
                            baseline = input ?? baseline
                            begin()
                            backgroundRetryInFlight = true
                            _ = await recoverOnce()
                            backgroundRetryInFlight = false
                            finish()
                            delay = triggered
                                ? StandbyPolicy.minimumRetryInterval
                                : min(delay * 2, StandbyPolicy.maximumRetryInterval)
                            nextRetry = operations.now() + delay
                        }
                    }
                    if !pending.isEmpty {
                        await operations.sleep(StandbyPolicy.inputPoll)
                    }
                }
            }
        }
    }
#endif
