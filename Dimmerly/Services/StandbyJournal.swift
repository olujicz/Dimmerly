//
//  StandbyJournal.swift
//  Dimmerly
//

#if !APPSTORE
    import CoreGraphics
    import Foundation
    import OSLog
    import Security

    struct StandbyRoute: Codable, Hashable, Sendable {
        let path: String
        let vendor: UInt32
        let product: UInt32
        let serial: UInt32
        let address: UInt32

        func identifiesSameUnit(as other: StandbyRoute) -> Bool {
            serial != 0 && serial != .max
                && vendor == other.vendor && product == other.product && serial == other.serial
        }

        func matches(vendor: UInt32, product: UInt32, serial: UInt32) -> Bool {
            self.vendor == vendor && self.product == product
                && (self.serial == 0 || self.serial == .max || serial == 0 || serial == .max || self.serial == serial)
        }
    }

    struct StandbyRecord: Codable, Equatable, Sendable {
        let session: UUID
        let route: StandbyRoute
        var proxy: UInt64?
        var bootSession: String?
    }

    /// Everything that may still be in standby. Empty only when no standby write was made, a 01 readback
    /// followed it, or the person confirmed the picture is back.
    struct StandbyUnresolved: Codable, Equatable, Sendable {
        var records: [StandbyRecord] = []
        /// A journal was lost, so some monitor may be in standby and nothing says which. No readback can
        /// settle this; only the person can.
        var unidentified = false

        var isEmpty: Bool {
            records.isEmpty && !unidentified
        }

        mutating func add(_ more: [StandbyRecord]) {
            records += more.filter { !records.contains($0) }
        }
    }

    enum StandbyJournal {
        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
        private struct Contents: Codable {
            let revision: Int
            let records: [StandbyRecord]
            /// Absent in journals from earlier builds.
            var unidentified: Bool?
        }

        /// Passed by the helper, followed by its records, when it relaunches the app after a crash.
        static let recoveryArgument = "--recover-monitor-standby"
        /// Posted by the helper with its records when the app is already running again.
        static let recoveryNotification = Notification.Name("rs.in.olujic.dimmerly.recover-monitor-standby")

        static var consoleSessionID: UInt32? {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            guard session?["kCGSSessionOnConsoleKey"] as? Bool == true,
                  session?["kCGSessionLoginDoneKey"] as? Bool == true else { return nil }
            var id: SecuritySessionId = 0
            return SessionGetInfo(SecuritySessionId.max, &id, nil) == errSecSuccess ? id : nil
        }

        static var bootSession: String? {
            var size = 0
            guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, (1 ... 64).contains(size) else {
                return nil
            }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
            return String(bytes: bytes.prefix(while: { $0 != 0 }), encoding: .utf8)
        }

        static var url: URL {
            URL.applicationSupportDirectory.appending(path: "Dimmerly/Standby/pending-wake.json")
        }

        /// What is on disk, without treating a missing or damaged file as an empty list.
        enum Presence: Equatable {
            case missing
            case unreadable
            case readable(StandbyUnresolved)
        }

        static func inspect(at url: URL = url) -> Presence {
            do {
                let contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: url))
                guard contents.revision == 1 else { return .unreadable }
                return .readable(.init(records: contents.records, unidentified: contents.unidentified == true))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return .missing
            } catch {
                return .unreadable
            }
        }

        /// What launch must treat as unresolved, and whether the journal can be used.
        ///
        /// The journal is written before the first lock, so on a Mac with a tested monitor a missing file
        /// was lost. A lost or damaged journal is unresolved unless the helper supplied the records, and
        /// that is written back before anything else so the next launch knows it too.
        static func loadForApp(
            from url: URL = url, used: Bool, helper: StandbyUnresolved? = nil
        ) -> (unresolved: StandbyUnresolved, available: Bool) {
            var unresolved = StandbyUnresolved()
            let presence = inspect(at: url)
            switch presence {
            case let .readable(saved):
                unresolved = saved
            case .missing:
                unresolved.unidentified = used && helper == nil
            case .unreadable:
                unresolved.unidentified = helper == nil
                let copy = url.deletingLastPathComponent()
                    .appending(path: "pending-wake-invalid-\(UUID().uuidString).json")
                logger.error("The monitor wake journal is unreadable; keeping a copy")
                try? FileManager.default.copyItem(at: url, to: copy)
            }
            if let helper {
                unresolved.add(helper.records)
                unresolved.unidentified = unresolved.unidentified || helper.unidentified
            }
            guard presence != .readable(unresolved), presence != .missing || !unresolved.isEmpty else {
                return (unresolved, true)
            }
            do {
                try write(unresolved, to: url)
                return (unresolved, true)
            } catch {
                logger.error("Could not save the monitor wake journal: \(error)")
                return (unresolved, false)
            }
        }

        static func write(_ unresolved: StandbyUnresolved, to url: URL = url) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let contents = Contents(
                revision: 1, records: unresolved.records, unidentified: unresolved.unidentified ? true : nil
            )
            try JSONEncoder().encode(contents).write(to: url, options: .atomic)
        }

        /// Whether a journal on disk asks for recovery: damaged, or with something unresolved.
        static func needsRecovery(at url: URL = url) -> Bool {
            switch inspect(at: url) {
            case .missing: false
            case .unreadable: true
            case let .readable(unresolved): !unresolved.isEmpty
            }
        }
    }

    /// What the helper does once the app is gone without having disarmed it.
    @MainActor
    struct StandbyRelaunch {
        static let attempts = 5
        static let retryInterval = Duration.seconds(2)

        /// Whether the app is already running again.
        var isRunning: () -> Bool
        /// Hands the records to the running app.
        var deliver: () async -> Void
        /// Opens the app with the records. False when it did not open.
        var open: () async -> Bool
        var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }

        /// The records the app still has to recover; empty means it is not reopened. The helper holds a
        /// copy of every record its session can write, so a lost journal loses nothing.
        nonisolated static func unfinished(
            _ records: [StandbyRecord], journal: StandbyJournal.Presence, consoleSessionActive: Bool
        ) -> [StandbyRecord] {
            guard consoleSessionActive else { return [] }
            switch journal {
            case .missing, .unreadable: return records
            case let .readable(unresolved): return records.filter(unresolved.records.contains)
            }
        }

        func run() async -> Bool {
            for attempt in 0 ..< Self.attempts {
                if attempt > 0 {
                    await sleep(Self.retryInterval)
                }
                if isRunning() {
                    await deliver()
                    return true
                }
                if await open() {
                    return true
                }
            }
            return false
        }

        nonisolated static func encode(_ records: [StandbyRecord]) -> String? {
            (try? JSONEncoder().encode(records)).flatMap { String(bytes: $0, encoding: .utf8) }
        }

        nonisolated static func decode(_ text: String) -> [StandbyRecord]? {
            try? JSONDecoder().decode([StandbyRecord].self, from: Data(text.utf8))
        }

        /// The helper's records in a launch command line. Nil for an ordinary launch. Records that
        /// cannot be read still mean that something was in standby.
        nonisolated static func unresolved(in arguments: [String]) -> StandbyUnresolved? {
            guard let index = arguments.firstIndex(of: StandbyJournal.recoveryArgument) else { return nil }
            let records = arguments.dropFirst(index + 1).first.flatMap(decode)
            return .init(records: records ?? [], unidentified: records == nil)
        }
    }
#endif
