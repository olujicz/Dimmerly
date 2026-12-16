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

        /// Whether the serial number tells one unit from another. Some monitors leave it out or ship
        /// every unit with the same placeholder.
        var hasUnitSerial: Bool {
            ![0, 1, 0x0101_0101, .max].contains(serial)
        }

        func identifiesSameUnit(as other: StandbyRoute) -> Bool {
            hasUnitSerial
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

        mutating func merge(_ other: Self) {
            records += other.records.filter { !records.contains($0) }
            unidentified = unidentified || other.unidentified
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
        /// was lost. A lost or damaged journal is unresolved unless the helper left its copy, and that is
        /// written back before anything else so the next launch knows it too.
        static func loadForApp(from url: URL = url, used: Bool) -> (unresolved: StandbyUnresolved, available: Bool) {
            var unresolved = StandbyUnresolved()
            let copy = helperCopy(besides: url)
            let presence = inspect(at: url)
            switch presence {
            case let .readable(saved):
                unresolved = saved
            case .missing:
                unresolved.unidentified = used && copy == nil
            case .unreadable:
                unresolved.unidentified = copy == nil
                let invalid = url.deletingLastPathComponent()
                    .appending(path: "pending-wake-invalid-\(UUID().uuidString).json")
                logger.error("The monitor wake journal is unreadable; keeping a copy")
                try? FileManager.default.copyItem(at: url, to: invalid)
            }
            if let copy {
                unresolved.merge(copy)
            }
            guard presence != .readable(unresolved), presence != .missing || !unresolved.isEmpty else {
                removeHelperCopy(besides: url)
                return (unresolved, true)
            }
            do {
                try write(unresolved, to: url)
                removeHelperCopy(besides: url)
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

        /// Whether anything on disk asks for recovery: a journal that is damaged or has something
        /// unresolved, or a copy from the helper.
        static func needsRecovery(at url: URL = url) -> Bool {
            guard helperCopy(besides: url) == nil else { return true }
            return switch inspect(at: url) {
            case .missing: false
            case .unreadable: true
            case let .readable(unresolved): !unresolved.isEmpty
            }
        }
    }

    // MARK: - The helper's copy

    /// The helper never writes the journal and the app never writes this file, so neither can overwrite
    /// what the other knows. The copy stays until an app that can recover has saved it in its journal.
    extension StandbyJournal {
        private static func helperCopyURL(besides journal: URL) -> URL {
            journal.deletingLastPathComponent().appending(path: "pending-wake-helper.json")
        }

        /// Nil when the helper left nothing. A damaged copy still means that something was in standby.
        static func helperCopy(besides journal: URL = url) -> StandbyUnresolved? {
            switch inspect(at: helperCopyURL(besides: journal)) {
            case .missing: nil
            case .unreadable: .init(unidentified: true)
            case let .readable(copy): copy.isEmpty ? nil : copy
            }
        }

        static func saveHelperCopy(_ records: [StandbyRecord], besides journal: URL = url) throws {
            var copy = helperCopy(besides: journal) ?? .init()
            copy.merge(.init(records: records))
            try write(copy, to: helperCopyURL(besides: journal))
        }

        static func removeHelperCopy(besides journal: URL = url) {
            try? FileManager.default.removeItem(at: helperCopyURL(besides: journal))
        }
    }

    /// What the helper does once the app is gone without having disarmed it. The records are on disk by
    /// then, so this only has to bring back the copy of the app that started the helper.
    @MainActor
    struct StandbyRelaunch {
        enum Running {
            case none
            case thisApp
            /// Another copy of Dimmerly, which may not know how to recover. It would only get in the way
            /// of a second one, and the records wait on disk.
            case otherCopy
        }

        static let attempts = 5
        static let retryInterval = Duration.seconds(2)

        var running: () -> Running
        /// False when it did not open, or something else answered.
        var open: () async -> Bool
        var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }

        /// The records the app still has to recover; empty means it is not reopened. A journal that only
        /// knows that something was in standby was lost and replaced, so it settles nothing.
        nonisolated static func unfinished(
            _ records: [StandbyRecord], journal: StandbyJournal.Presence, consoleSessionActive: Bool
        ) -> [StandbyRecord] {
            guard consoleSessionActive else { return [] }
            switch journal {
            case .missing, .unreadable: return records
            case let .readable(unresolved):
                return unresolved.unidentified ? records : records.filter(unresolved.records.contains)
            }
        }

        func run() async -> Bool {
            for attempt in 0 ..< Self.attempts {
                if attempt > 0 {
                    await sleep(Self.retryInterval)
                }
                switch running() {
                case .thisApp: return true
                case .otherCopy: continue
                case .none:
                    if await open() {
                        return true
                    }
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
    }
#endif
