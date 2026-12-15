//
//  LocalControlPeer.swift
//  Dimmerly
//
//  Finds the process at the other end of a Local Control connection.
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
    struct LocalControlPeer: Equatable {
        /// Where its program is, or nil if macOS doesn't say, for example because it was deleted.
        /// The process still held the connection then.
        let programPath: String?

        /// The process that has `address` open, looked for only among this user's processes. Nil
        /// means the connection belongs to another account, or to no running process.
        ///
        /// Compares both addresses and both ports, which at any moment belong to one connection
        /// only. Takes about a millisecond when nothing matches, so call it off the main actor.
        static func find(_ address: LocalControlConnectionAddress) -> LocalControlPeer? {
            var files: [proc_fdinfo] = []
            return find(
                among: processesOfThisUser(),
                holds: { holds(address, pid: $0, files: &files) },
                programPath: programPath(of:)
            )
        }

        /// The search itself, apart from the system calls. A process counts only if it holds the
        /// connection both before and after its path is read: it may have closed the connection or
        /// ended in between, and its number may have been used again. Otherwise the search goes on.
        static func find(
            among processes: [pid_t], holds: (pid_t) -> Bool, programPath: (pid_t) -> String?
        ) -> LocalControlPeer? {
            for pid in processes where holds(pid) {
                let path = programPath(pid)
                if holds(pid) {
                    return LocalControlPeer(programPath: path)
                }
            }
            return nil
        }

        private static func processesOfThisUser() -> [pid_t] {
            let size = Int32(MemoryLayout<pid_t>.stride)
            let needed = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), nil, 0)
            guard needed > 0 else { return [] }
            // Room for processes that start between the two calls.
            var pids = [pid_t](repeating: 0, count: Int(needed / size) + 64)
            let used = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), &pids, Int32(pids.count) * size)
            return pids.prefix(Int(max(0, used) / size)).filter { $0 > 0 }
        }

        /// `files` is only a buffer, kept between calls to save allocations.
        private static func holds(
            _ address: LocalControlConnectionAddress, pid: pid_t, files: inout [proc_fdinfo]
        ) -> Bool {
            let size = Int32(MemoryLayout<proc_fdinfo>.stride)
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { return false }
            let count = Int(needed / size) + 32
            if files.count < count {
                files = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
            }
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count) * size)
            return files.prefix(Int(max(0, used) / size)).contains { file in
                file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) && connection(of: file.proc_fd, pid: pid) == address
            }
        }

        /// The connection a socket holds, if it is TCP over IPv4.
        private static func connection(of file: Int32, pid: pid_t) -> LocalControlConnectionAddress? {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP)
            else { return nil }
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

        private static func programPath(of pid: pid_t) -> String? {
            var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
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
