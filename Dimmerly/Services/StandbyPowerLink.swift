//
//  StandbyPowerLink.swift
//  Dimmerly
//
//  The D6 exchange with one monitor, apart from how the monitor is found and reached, so tests can
//  check exactly what is sent.
//

#if !APPSTORE
    import OSLog

    struct StandbyPowerLink {
        /// Sends one DDC packet. False when the driver reports an error.
        let send: (inout [UInt8]) -> Bool
        /// Reads a reply of this many bytes from a register.
        let receive: (_ register: UInt32, _ length: Int) -> [UInt8]?
        let pause: (_ milliseconds: UInt32) -> Void

        private static let log = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
        static let readRegisters: [UInt32] = [0, 0, 0]
        static let readLength = 11

        /// The one D6 Get shape, the same one the ordinary brightness reads use: two requests, a 50 ms
        /// settle, then 11 bytes from offset 0, up to three attempts inside 700 ms. Every desk pass on
        /// the Philips PHL 276E8V and the ANMITE used it. The 12-byte read at 0x51 that darkdesk uses was
        /// never run through this code on either monitor, so it is not here as a fallback.
        func readMode(_ ticket: StandbyIOTicket) -> UInt16? {
            let clock = ContinuousClock()
            let deadline = clock.now + .milliseconds(700)
            for (attempt, register) in Self.readRegisters.enumerated() {
                guard clock.now < deadline else { break }
                var request = DDCPacketCodec.getRequest(for: .powerMode, includeHostAddress: false)
                var sent = false
                for cycle in 0 ..< 2 {
                    // No pause before the first request of an attempt, as the desk-tested shape.
                    if cycle > 0 {
                        pause(10)
                    }
                    guard ticket.claim() else { return nil }
                    sent = send(&request) || sent
                }
                if sent {
                    pause(50)
                    guard ticket.claim() else { return nil }
                    if let bytes = receive(register, Self.readLength),
                       let reply = DDCPacketCodec.parseGetReply(bytes, expectedVCP: .powerMode)
                    {
                        Self.log.info("Verified D6 Get at register \(register), attempt \(attempt + 1)")
                        return reply.currentValue
                    }
                }
                if attempt < Self.readRegisters.count - 1 {
                    pause(50)
                }
            }
            return nil
        }

        /// `permitted` is asked directly before each of the two writes.
        func enterStandby(_ ticket: StandbyIOTicket, permitted: () -> Bool) -> StandbySetResult {
            let sent = setMode(4) {
                permitted() && ticket.claim(standby: true)
            }
            guard ticket.sentStandby else { return .aborted }
            return .readback(sent ? readMode(ticket) : nil)
        }

        /// Verified only by a 01 readback. Any other mode, or none, gets a wake and another read.
        func wake(_ ticket: StandbyIOTicket) -> StandbyWakeResult {
            var mode = readMode(ticket)
            if mode == 1 {
                return .verified
            }
            if setMode(1, permitted: { ticket.claim() }) {
                mode = readMode(ticket)
            }
            return mode == 1 ? .verified : .unverified(mode: mode)
        }

        private func setMode(_ mode: UInt16, permitted: () -> Bool) -> Bool {
            var packet = DDCPacketCodec.setRequest(for: .powerMode, value: mode, includeHostAddress: false)
            var sent = false
            for _ in 0 ..< 2 {
                pause(10)
                guard permitted() else { break }
                Self.log.info("Dispatching D6 Set \(mode)")
                sent = send(&packet) || sent
            }
            if sent {
                pause(50)
            }
            return sent
        }
    }

    /// Which endpoint belongs to a record. Two matches, or a connection shared with another display,
    /// leave it open whose readback would come back.
    enum StandbyEndpointMatch<Link> {
        case found(StandbyTarget, Link)
        case missing
        case ambiguous

        static func find(_ route: StandbyRoute, in endpoints: [(target: StandbyTarget, link: Link)]) -> Self {
            let matches = endpoints.filter { $0.target.route == route }
            guard let match = matches.first else { return .missing }
            guard matches.count == 1, endpoints.count(where: { $0.target.proxy == match.target.proxy }) == 1 else {
                return .ambiguous
            }
            return .found(match.target, match.link)
        }
    }
#endif
