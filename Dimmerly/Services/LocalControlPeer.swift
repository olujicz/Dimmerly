//
//  LocalControlPeer.swift
//  Dimmerly
//
//  Finds and checks the process at the other end of a Local Control connection.
//

#if !APPSTORE
    import Darwin
    import Foundation
    import Network

    /// The four numbers that identify a TCP connection, seen from the client.
    struct LocalControlConnectionAddress: Equatable {
        /// IPv4 addresses, in network byte order.
        let clientAddress: UInt32
        let clientPort: UInt16
        let serverAddress: UInt32
        let serverPort: UInt16
    }

    extension LocalControlConnectionAddress {
        /// An accepted connection's, or nil if it isn't from an IPv4 address.
        init?(client: NWEndpoint, serverPort: UInt16) {
            guard case let .hostPort(.ipv4(address), port) = client else { return nil }
            self.init(
                clientAddress: address.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) },
                clientPort: port.rawValue,
                serverAddress: in_addr_t(INADDR_LOOPBACK).bigEndian,
                serverPort: serverPort
            )
        }
    }

    /// A process of the user running Dimmerly that holds the client end of a connection.
    struct LocalControlProcess: Equatable {
        let pid: pid_t
        /// The process's audit token. macOS gives each process, and each program a process
        /// changes to, a token of its own.
        let token: Data
        /// Where its program is, or nil if macOS doesn't say, for example because it was deleted.
        let programPath: String?
    }

    /// The program that sent a request, checked after the whole request arrived.
    struct LocalControlPeer: Equatable {
        let programPath: String?
        let signature: LocalControlSignature
        /// The audit token of the process, which no other process or program shares.
        var token: Data?
        /// Whether no other process of this user holds the client end of the connection: nil when
        /// that wasn't looked into, or couldn't be found out.
        var exclusiveSocket: Bool?
    }

    /// Finds and checks the process behind a connection. The stored closures are the system calls,
    /// so tests can stand in for them.
    ///
    /// A connection is looked at twice. `find` runs before anything is read from it, and `check`
    /// once the request is complete. Both see the same audit token, so one program held the
    /// connection all along, from before the first byte was read. Anything else is refused, with
    /// no second try. Nothing is cached, so no answer can be about an earlier program.
    struct LocalControlLookup: Sendable {
        /// How a process holds a connection.
        struct Socket: Equatable {
            /// Whether the socket closes when the process changes to another program. One that
            /// doesn't may have been opened, and written to, by the program before this one or by
            /// the process that started it.
            let closesOnExec: Bool
        }

        var processes: @Sendable () -> [pid_t]
        /// The process's end of the connection, or nil if it doesn't hold it.
        var socket: @Sendable (pid_t, LocalControlConnectionAddress) -> Socket?
        var token: @Sendable (pid_t) -> Data?
        var programPath: @Sendable (_ token: Data) -> String?
        var signature: @Sendable (_ token: Data) -> LocalControlSignature

        /// The process that has `address` open, looked for only among this user's processes. Nil
        /// means the connection belongs to another account, or to no running process.
        ///
        /// Compares both addresses and both ports, which at any moment belong to one connection
        /// only. A process counts only if it holds the connection and has the same token both
        /// before and after its path is read: it may have closed the connection, changed its
        /// program or ended in between, and its number may have been used again. Otherwise the
        /// search goes on. Takes a few milliseconds at most, so call it off the main actor.
        func find(_ address: LocalControlConnectionAddress) -> LocalControlProcess? {
            for pid in processes() where socket(pid, address) != nil {
                guard let token = token(pid) else { continue }
                let path = programPath(token)
                if socket(pid, address) != nil, self.token(pid) == token {
                    return LocalControlProcess(pid: pid, token: token, programPath: path)
                }
            }
            return nil
        }

        /// Checks the program's signature, or returns nil if `process` no longer holds the
        /// connection or no longer runs the program that `find` saw. Takes about 2 ms.
        ///
        /// With `checkingHolders`, also looks through the user's processes for another one that
        /// holds the connection, which takes a search like `find`'s.
        func check(
            _ process: LocalControlProcess, _ address: LocalControlConnectionAddress, checkingHolders: Bool = false
        ) -> LocalControlPeer? {
            var signature = signature(process.token)
            guard let socket = socket(process.pid, address), token(process.pid) == process.token else { return nil }
            if case .signed = signature, !socket.closesOnExec {
                // The request may have come from whoever started this program.
                signature = .unidentified
            }
            return LocalControlPeer(
                programPath: process.programPath, signature: signature, token: process.token,
                exclusiveSocket: checkingHolders ? holdsAlone(process, address) : nil
            )
        }

        private func holdsAlone(_ process: LocalControlProcess, _ address: LocalControlConnectionAddress) -> Bool? {
            let all = processes()
            guard all.contains(process.pid) else { return nil }
            return !all.contains { $0 != process.pid && socket($0, address) != nil }
        }
    }

    extension LocalControlLookup {
        static let system = LocalControlLookup(
            processes: processesOfThisUser,
            socket: socket(of:holding:),
            token: auditToken(of:),
            programPath: programPath(token:),
            signature: LocalControlSignature.check(token:)
        )

        private static func processesOfThisUser() -> [pid_t] {
            let size = Int32(MemoryLayout<pid_t>.stride)
            let needed = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), nil, 0)
            guard needed > 0 else { return [] }
            // Room for processes that start between the two calls.
            var pids = [pid_t](repeating: 0, count: Int(needed / size) + 64)
            let used = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), &pids, Int32(pids.count) * size)
            return pids.prefix(Int(max(0, used) / size)).filter { $0 > 0 }
        }

        private static func socket(of pid: pid_t, holding address: LocalControlConnectionAddress) -> Socket? {
            let size = Int32(MemoryLayout<proc_fdinfo>.stride)
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { return nil }
            var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed / size) + 32)
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count) * size)
            // A process can hold the same connection more than once.
            var closesOnExec: [Bool] = []
            for file in files.prefix(Int(max(0, used) / size)) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      connection(of: info) == address
                else { continue }
                closesOnExec.append(info.pfi.fi_status & UInt32(PROC_FP_CLEXEC) != 0)
            }
            return closesOnExec.isEmpty ? nil : Socket(closesOnExec: closesOnExec.allSatisfy(\.self))
        }

        /// The connection a socket holds, if it is TCP over IPv4.
        private static func connection(of info: socket_fdinfo) -> LocalControlConnectionAddress? {
            guard info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
            let socket = info.psi.soi_proto.pri_tcp.tcpsi_ini
            // An IPv6 socket connected to an IPv4 address has this flag too.
            guard Int32(socket.insi_vflag) & INI_IPV4 != 0 else { return nil }
            // The ports are 16 bits in network byte order, in the low half of an Int32.
            return LocalControlConnectionAddress(
                clientAddress: socket.insi_laddr.ina_46.i46a_addr4.s_addr,
                clientPort: UInt16(bigEndian: UInt16(truncatingIfNeeded: socket.insi_lport)),
                serverAddress: socket.insi_faddr.ina_46.i46a_addr4.s_addr,
                serverPort: UInt16(bigEndian: UInt16(truncatingIfNeeded: socket.insi_fport))
            )
        }

        /// The task name port allows no more than reading facts like this one, and macOS gives it
        /// out for any process of the same user.
        private static func auditToken(of pid: pid_t) -> Data? {
            var name = mach_port_name_t(MACH_PORT_NULL)
            guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
            defer { mach_port_deallocate(mach_task_self_, name) }
            var token = audit_token_t()
            let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
            var count = mach_msg_type_number_t(words)
            let result = withUnsafeMutablePointer(to: &token) {
                $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                    task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            return withUnsafeBytes(of: token) { Data($0) }
        }

        private static func programPath(token: Data) -> String? {
            guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
            var token = token.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
            var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = proc_pidpath_audittoken(&token, &buffer, UInt32(buffer.count))
            guard length > 0 else { return nil }
            return String(bytes: buffer.prefix(Int(length)), encoding: .utf8)
        }
    }

    /// Names a program from its path: the app it belongs to, or the file itself for a
    /// command-line tool. Whoever installed a program chose its name, so it is cleaned like any
    /// other untrusted text, and the prompt shows the path next to it.
    struct LocalControlProgram: Equatable {
        let name: String
        let path: String

        init?(path programPath: String?) {
            guard let programPath, programPath.hasPrefix("/") else { return nil }
            let parts = programPath.split(separator: "/").map(String.init)
            var shown = parts
            // The outermost app, so a helper inside an app counts as that app.
            if let app = parts.dropLast().firstIndex(where: { $0.hasSuffix(".app") }) {
                shown = Array(parts[...app])
            }
            guard let file = shown.last else { return nil }
            let title = shown.count < parts.count ? String(file.dropLast(4)) : file
            guard let name = LocalControlAppName.cleaned(title),
                  let path = LocalControlAppName.cleaned("/" + shown.joined(separator: "/"), limit: 1024)
            else { return nil }
            self.name = name
            self.path = path
        }
    }
#endif
