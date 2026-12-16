//
//  StandbyBus.swift
//  Dimmerly
//
//  Runs the standby driver calls one at a time with a time limit, and takes away a call's right to
//  touch the monitor when the limit passes.
//

#if !APPSTORE
    import Foundation
    import Synchronization

    /// The right of one standby call to talk to a monitor. Every D6 request asks it first, so after
    /// `cancel()` a call that is still queued never starts and one that is running sends nothing more.
    /// A request already handed to the driver cannot be taken back; `sentStandby` then says so.
    final class StandbyIOTicket: Sendable {
        private struct State {
            var cancelled = false
            var started = false
            var sentStandby = false
        }

        private let state = Mutex(State())

        var isStarted: Bool {
            state.withLock { $0.started }
        }

        /// Whether a standby write was handed to the driver. Final once `cancel()` has returned.
        var sentStandby: Bool {
            state.withLock { $0.sentStandby }
        }

        func start() -> Bool {
            state.withLock { state in
                state.started = !state.cancelled
                return state.started
            }
        }

        /// Asked directly before each D6 request. The claim and `cancel()` share one lock, so a write is
        /// either refused or on record, never unknown.
        func claimSend(standby: Bool = false) -> Bool {
            state.withLock { state in
                guard !state.cancelled else { return false }
                state.sentStandby = state.sentStandby || standby
                return true
            }
        }

        func cancel() {
            state.withLock { $0.cancelled = true }
        }
    }

    /// Standby's share of the serial DDC queue.
    ///
    /// - A monitor has at most one standby call queued or running. Another request for it is refused, so
    ///   a stuck monitor cannot collect work.
    /// - A caller waits at most `limit`.
    /// - A call that is inside the driver past twice the limit has stalled. The driver offers no way to
    ///   cancel it, so its queue is abandoned: `stallChanged` moves all other DDC work to a new queue and
    ///   keeps it away from the stalled monitor until the call returns.
    @MainActor
    final class StandbyBus {
        enum Key: Hashable {
            /// Work that looks at all displays.
            case displays
            case monitor(StandbyRoute)
        }

        private let limit: Duration
        private let sleep: (Duration) async -> Void
        private let submit: (@escaping @Sendable () -> Void) -> Void
        private let stallChanged: (_ stalled: Set<StandbyRoute>, _ abandonQueue: Bool) -> Void
        private var outstanding: [Key: StandbyIOTicket] = [:]
        private var stalled: Set<Key> = []

        init(
            limit: Duration = StandbyPolicy.ioLimit,
            sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
            submit: @escaping (@escaping @Sendable () -> Void) -> Void,
            stallChanged: @escaping (_ stalled: Set<StandbyRoute>, _ abandonQueue: Bool) -> Void
        ) {
            self.limit = limit
            self.sleep = sleep
            self.submit = submit
            self.stallChanged = stallChanged
        }

        /// Returns nil when the call was refused or ran out of time; the ticket is cancelled by then.
        /// `lateStandby` runs if such a call returns after all and had sent a standby write.
        func run<Value: Sendable>(
            _ key: Key, ticket: StandbyIOTicket = StandbyIOTicket(),
            lateStandby: @escaping @MainActor @Sendable () -> Void = {},
            _ work: @escaping @Sendable (StandbyIOTicket) -> Value
        ) async -> Value? {
            guard outstanding[key] == nil else {
                ticket.cancel()
                return nil
            }
            outstanding[key] = ticket
            return await withCheckedContinuation { continuation in
                let reply = FirstReply(continuation)
                let clock = Task {
                    await sleep(limit)
                    guard !Task.isCancelled else { return }
                    ticket.cancel()
                    reply.finish(nil)
                    guard ticket.isStarted else { return }
                    await sleep(limit)
                    guard !Task.isCancelled else { return }
                    abandonQueue(stalledBy: key, ticket)
                }
                submit {
                    let value = ticket.start() ? work(ticket) : nil
                    Task { @MainActor in
                        clock.cancel()
                        self.returned(key, ticket)
                        if !reply.finish(value), ticket.sentStandby {
                            lateStandby()
                        }
                    }
                }
            }
        }

        /// Nothing queued or running may send another D6 request.
        func cancelAll() {
            outstanding.values.forEach { $0.cancel() }
        }

        private func returned(_ key: Key, _ ticket: StandbyIOTicket) {
            guard outstanding[key] === ticket else { return }
            outstanding[key] = nil
            if stalled.remove(key) != nil {
                stallChanged(stalledRoutes, false)
            }
        }

        private func abandonQueue(stalledBy key: Key, _ ticket: StandbyIOTicket) {
            guard outstanding[key] === ticket, stalled.insert(key).inserted else { return }
            // Calls waiting behind the stalled one will not run. Free their monitors for new requests.
            for (other, waiting) in outstanding where !waiting.isStarted {
                waiting.cancel()
                outstanding[other] = nil
            }
            stallChanged(stalledRoutes, true)
        }

        private var stalledRoutes: Set<StandbyRoute> {
            Set(stalled.compactMap { key in
                if case let .monitor(route) = key {
                    return route
                }
                return nil
            })
        }
    }

    /// Resumes a continuation once, whichever of the call and the clock gets there first.
    @MainActor
    private final class FirstReply<Value: Sendable> {
        private var continuation: CheckedContinuation<Value?, Never>?

        init(_ continuation: CheckedContinuation<Value?, Never>) {
            self.continuation = continuation
        }

        @discardableResult
        func finish(_ value: Value?) -> Bool {
            guard let continuation else { return false }
            self.continuation = nil
            continuation.resume(returning: value)
            return true
        }
    }
#endif
