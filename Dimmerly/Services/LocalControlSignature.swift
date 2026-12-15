//
//  LocalControlSignature.swift
//  Dimmerly
//
//  Tells which program a process runs from its code signature, for Local Control.
//

#if !APPSTORE
    import Foundation
    import Security

    /// What the code signature of a running program says about it.
    enum LocalControlSignature: Equatable {
        /// The program satisfies `requirement`, which only this program of this developer can, and
        /// other software can't run inside it.
        case signed(requirement: String)
        /// The signature doesn't tell this program from others: there is none, it names no
        /// developer, it is Apple's, or the program lets other software in.
        case unidentified
        /// macOS couldn't check it, for example because the program on disk was deleted or updated
        /// while it runs. Says nothing either way, so it is never enough for access.
        case unknown
    }

    extension LocalControlSignature {
        /// The program run by the process with this audit token. The token names one run of one
        /// program, so an answer can't be about another process that got the same number, or about
        /// a program the process changed to. Takes about 2 ms; don't call it on the main actor.
        ///
        /// Only code that other software can't get into counts as signed, because the identity
        /// would otherwise say nothing about who uses the connection. It must be valid now, not be
        /// debugged, and have the hardened runtime, which keeps out injected libraries and
        /// debuggers, without an entitlement that lets them back in. Access is refused, not
        /// reduced to the key, if a later version of an approved app drops any of this.
        static func check(token: Data) -> Self {
            var found: SecCode?
            let attributes = [kSecGuestAttributeAudit: token] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &found) == errSecSuccess, let code = found else {
                return .unknown
            }
            // Compares what runs with the file and with what the kernel holds.
            switch SecCodeCheckValidity(code, [], nil) {
            case errSecSuccess: break
            case errSecCSUnsigned: return .unidentified
            default: return .unknown
            }
            guard let information = Information(code) else { return .unknown }
            guard information.keepsOtherCodeOut, !information.runsAnyonesCode else { return .unidentified }
            for text in requirements(identifier: information.identifier, team: information.team) {
                var requirement: SecRequirement?
                guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
                    return .unknown
                }
                switch SecCodeCheckValidity(code, [], requirement) {
                case errSecSuccess: return .signed(requirement: text)
                case errSecCSReqFailed: continue
                default: return .unknown
                }
            }
            return .unidentified
        }

        /// The requirements that can identify a program, for the two ways a developer's app
        /// reaches a Mac. Built here and not taken from the program's own designated requirement,
        /// which its developer can make as loose as they like. They hold for every version and
        /// place of the app that this developer signs, and for no other app: Developer ID needs both the team and the
        /// identifier, and the App Store gives an identifier to one app only. Apple's own programs
        /// and development builds satisfy neither.
        static func requirements(identifier: String?, team: String?) -> [String] {
            // Both go into the requirement's text, so nothing that could end its quotes.
            guard let identifier, identifier.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil else { return [] }
            let app = "identifier \"\(identifier)\" and anchor apple generic"
            var all = ["\(app) and certificate leaf[field.1.2.840.113635.100.6.1.9] exists"]
            if let team, team.wholeMatch(of: /[A-Z0-9]+/) != nil {
                all.insert(
                    "\(app) and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
                        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                        + " and certificate leaf[subject.OU] = \"\(team)\"",
                    at: 0
                )
            }
            return all
        }

        /// The parts of a program's signing information that matter here.
        struct Information {
            var identifier: String?
            var team: String?
            var executable: String?
            /// `SecCodeSignatureFlags`, set when it was signed.
            var flags: UInt32 = 0
            /// `SecCodeStatus`, as it is now.
            var status: UInt32 = 0
            var entitlements: [String: Any] = [:]
        }
    }

    extension LocalControlSignature.Information {
        init?(_ code: SecCode) {
            // The function takes either kind of code object, but Swift only sees the one it
            // declares. A static one would leave out the status.
            let either = unsafeBitCast(code, to: SecStaticCode.self)
            let parts = kSecCSSigningInformation | kSecCSDynamicInformation
            var copied: CFDictionary?
            guard SecCodeCopySigningInformation(either, SecCSFlags(rawValue: parts), &copied) == errSecSuccess,
                  let all = copied as? [CFString: Any],
                  let flags = all[kSecCodeInfoFlags] as? UInt32, let status = all[kSecCodeInfoStatus] as? UInt32
            else { return nil }
            identifier = all[kSecCodeInfoIdentifier] as? String
            team = all[kSecCodeInfoTeamIdentifier] as? String
            executable = (all[kSecCodeInfoMainExecutable] as? URL)?.lastPathComponent
            self.flags = flags
            self.status = status
            entitlements = all[kSecCodeInfoEntitlementsDict] as? [String: Any] ?? [:]
        }

        /// Each lets other software put code into the program or read and change its memory.
        private static let openings = [
            "com.apple.security.get-task-allow",
            "com.apple.security.cs.allow-dyld-environment-variables",
            "com.apple.security.cs.disable-executable-page-protection",
            "com.apple.security.cs.disable-library-validation",
        ]

        var keepsOtherCodeOut: Bool {
            let flags = SecCodeSignatureFlags(rawValue: flags)
            let status = SecCodeStatus(rawValue: status)
            return flags.contains(.runtime) && !flags.contains(.adhoc)
                && status.contains(.valid) && !status.contains(.debugged)
                && !Self.openings.contains { entitlements[$0] != nil && entitlements[$0] as? Bool != false }
        }

        /// Shells, interpreters and network tools. Whoever signed one, it does what its arguments
        /// say, so its identity says nothing about who uses it. Most are caught by the checks
        /// above already; these are for a build that isn't.
        private static let tools: Set = [
            "bash", "bun", "curl", "dash", "deno", "fish", "java", "ksh", "lua", "luajit", "luau", "nc", "ncat",
            "node", "nu", "osascript", "perl", "php", "pwsh", "pypy", "python", "pythonw", "ruby", "sh", "socat",
            "swift", "tclsh", "tcsh", "wget", "wish", "zsh",
        ]

        var runsAnyonesCode: Bool {
            [executable, identifier?.split(separator: ".").last { $0.contains(where: \.isLetter) }.map(String.init)]
                .compactMap(\.self)
                .contains { name in
                    // "python3.14" is Python too.
                    let version = name.reversed().prefix { $0.isNumber || $0 == "." || $0 == "-" }.count
                    return Self.tools.contains(name.dropLast(version).lowercased())
                }
        }
    }

    /// What a program needs besides the key. Decided when the user approves the app; Dimmerly never
    /// changes it after that.
    enum LocalControlProtection: Codable, Equatable {
        /// The key works, and can be collected, only for a program that satisfies this requirement.
        case signature(requirement: String)
        /// The key works for any program of this user that has it.
        case keyOnly

        /// Nil when the signature couldn't be checked: then there is nothing to approve.
        init?(_ signature: LocalControlSignature) {
            switch signature {
            case let .signed(requirement): self = .signature(requirement: requirement)
            case .unidentified: self = .keyOnly
            case .unknown: return nil
            }
        }

        enum Verdict: Equatable {
            case accepted
            case refused
            /// The signature couldn't be checked. Refused too, but the app may be the right one.
            case uncertain
        }

        func verdict(for signature: LocalControlSignature) -> Verdict {
            guard case let .signature(approved) = self else { return .accepted }
            switch signature {
            // `signature` satisfies its requirement, so the same text is the same program.
            case let .signed(requirement): return requirement == approved ? .accepted : .refused
            case .unidentified: return .refused
            case .unknown: return .uncertain
            }
        }
    }
#endif
