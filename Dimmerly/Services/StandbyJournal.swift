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

    enum StandbyJournal {
        private static let logger = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
        private struct Contents: Codable {
            let revision: Int
            let records: [StandbyRecord]
        }

        /// Passed by the helper when it relaunches the app after a crash.
        static let recoveryArgument = "--recover-monitor-standby"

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

        static func read(from url: URL = url) -> [StandbyRecord]? {
            do {
                let contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: url))
                return contents.revision == 1 ? contents.records : nil
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return []
            } catch {
                return nil
            }
        }

        static func loadForApp(from url: URL = url) -> [StandbyRecord]? {
            if let records = read(from: url) {
                return records
            }
            let quarantine = url.deletingLastPathComponent()
                .appending(path: "pending-wake-invalid-\(UUID().uuidString).json")
            do {
                try FileManager.default.moveItem(at: url, to: quarantine)
                logger.error("Quarantined unreadable monitor wake journal; using native display sleep")
            } catch {
                logger.error("Using native display sleep after monitor wake journal quarantine failed: \(error)")
            }
            return nil
        }

        static func remove(at url: URL = url) throws {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
        }

        static func write(_ records: [StandbyRecord], to url: URL = url) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(Contents(revision: 1, records: records)).write(to: url, options: .atomic)
        }

        /// What is on disk, without treating a missing or damaged file as an empty list.
        enum Presence: Equatable {
            case missing
            case unreadable
            case readable([StandbyRecord])
        }

        static func inspect(at url: URL = url) -> Presence {
            guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
            return read(from: url).map(Presence.readable) ?? .unreadable
        }

        /// Whether a journal on disk asks for recovery: damaged, or with records still pending.
        /// A missing or empty one asks for nothing.
        static func needsRecovery(at url: URL = url) -> Bool {
            switch inspect(at: url) {
            case .missing: false
            case .unreadable: true
            case let .readable(records): !records.isEmpty
            }
        }

        /// An armed helper relaunches the app unless the journal shows this session is finished. A
        /// journal that is gone or unreadable shows nothing of the kind, and the monitor may still
        /// be in standby, so it counts as unfinished.
        static func shouldRelaunch(
            session: UUID, journal: Presence, disarmed: Bool, consoleSessionActive: Bool
        ) -> Bool {
            guard !disarmed, consoleSessionActive else { return false }
            switch journal {
            case .missing, .unreadable: return true
            case let .readable(records): return records.contains { $0.session == session }
            }
        }
    }
#endif
