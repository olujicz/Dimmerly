//
//  DDCStandbyTransport.swift
//  Dimmerly
//

#if !APPSTORE && arch(arm64)
    import CoreGraphics
    import Foundation
    import IOKit
    import OSLog

    extension DDCController {
        private static let standbyLog = Logger(subsystem: "rs.in.olujic.dimmerly", category: "DisplayStandby")
        private typealias DisplayProperties = @convention(c) (UInt32) -> Unmanaged<CFDictionary>?

        private static let standbyDisplayProperties: DisplayProperties? = {
            let framework = "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"
            guard let handle = dlopen(framework, RTLD_LAZY),
                  let symbol = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary")
            else { return nil }
            return unsafeBitCast(symbol, to: DisplayProperties.self)
        }()

        static func standbyTargets(_ ticket: StandbyIOTicket) -> [StandbyTarget]? {
            guard let ids = standbyOnlineDisplays(), (1 ... 2).contains(ids.count) else { return nil }
            let targets = ids.compactMap {
                standbyEndpoint(for: $0, online: ids, requireActive: true, ticket: ticket)?.target
            }
            guard targets.count == ids.count, Set(targets.map(\.proxy)).count == ids.count,
                  targets.allSatisfy({ isDeskCandidate($0.route) }) else { return nil }
            return targets
        }

        private static func isDeskCandidate(_ route: StandbyRoute) -> Bool {
            // The desk build admits only the two reference displays. All other models,
            // including the known hazardous power-control profiles, are excluded.
            route.address == 0x37 && isReferenceMonitor(vendor: route.vendor, product: route.product)
        }

        private static func isReferenceMonitor(vendor: UInt32, product: UInt32) -> Bool {
            (vendor == 0x410C && product == 0xC18F) || (vendor == 0x4A8B && product == 0x2555)
        }

        /// Wakes every reference monitor that can be told apart. For a lost journal: nothing says which
        /// monitor was in standby, so there is no result that would prove it is back.
        static func wakeReferenceMonitors(_ ticket: StandbyIOTicket) {
            let online = standbyOnlineDisplays() ?? []
            let endpoints = standbyWakeEndpoints(online: online, ticket: ticket)
            for endpoint in endpoints where isDeskCandidate(endpoint.target.route) {
                if case let .found(_, link) = StandbyEndpointMatch.find(endpoint.target.route, in: endpoints) {
                    _ = link.wake(ticket)
                }
            }
        }

        static func standbyRead(_ target: StandbyTarget, ticket: StandbyIOTicket) -> UInt16? {
            guard let endpoint = standbyEndpoint(matching: target, ticket: ticket) else { return nil }
            let clock = ContinuousClock()
            let started = clock.now
            let mode = endpoint.link.readMode(ticket)
            let duration = (clock.now - started).components
            let elapsed = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
            let modeText = mode.map { String($0) } ?? "unavailable"
            standbyLog.notice("Preflight D6 Get: mode=\(modeText, privacy: .public), ms=\(elapsed)")
            return mode
        }

        static func standbyOff(
            _ target: StandbyTarget, topology: [StandbyTarget], baseline: [Double],
            permission: StandbyEntryPermission, ticket: StandbyIOTicket
        ) -> StandbySetResult {
            guard standbyTargets(ticket) == topology,
                  let endpoint = standbyEndpoint(matching: target, ticket: ticket)
            else { return .aborted }
            return endpoint.link.enterStandby(ticket) {
                permission.allowsWrite && DisplayStandbySystem.isLocked()
                    && StandbyPolicy.inputUnchanged(since: baseline, in: DisplayStandbySystem.input())
            }
        }

        static func standbyWake(_ record: StandbyRecord, ticket: StandbyIOTicket) -> StandbyWakeResult {
            guard isDeskCandidate(record.route) else { return .unverified() }
            let endpoints = standbyWakeEndpoints(online: standbyOnlineDisplays() ?? [], ticket: ticket)
            switch StandbyEndpointMatch.find(record.route, in: endpoints) {
            case let .found(target, link):
                // A wake never hurts, but a 01 from what may be another monitor says nothing about this one.
                let result = link.wake(ticket)
                let certain = record.isSurelySameMonitor(
                    as: target, among: endpoints.map(\.target), bootSession: StandbyJournal.bootSession
                )
                return certain || result != .verified ? result : .unverified(mode: 1)
            case .ambiguous:
                return .unverified()
            case .missing:
                // A monitor can keep its connection while macOS no longer lists it as a display.
                return standbyWakeTransportWithoutDisplayID(record, ticket: ticket).map { link(for: $0).wake(ticket) }
                    ?? .unverified()
            }
        }

        private static func link(for transport: AppleSiliconDDCTransport) -> StandbyPowerLink {
            StandbyPowerLink(
                send: { packet in
                    IOAVServiceWriteI2C(
                        transport.service, transport.chipAddress, 0x51, &packet, UInt32(packet.count)
                    ) == KERN_SUCCESS
                },
                receive: { register, length in
                    var bytes = [UInt8](repeating: 0, count: length)
                    return IOAVServiceReadI2C(
                        transport.service, transport.chipAddress, register, &bytes, UInt32(length)
                    ) == KERN_SUCCESS ? bytes : nil
                },
                pause: { busSleep($0) }
            )
        }

        private static func standbyWakeEndpoints(online: [UInt32], ticket: StandbyIOTicket) -> [StandbyEndpoint] {
            online.compactMap { standbyEndpoint(for: $0, online: online, requireActive: false, ticket: ticket) }
        }

        private static func standbyWakeTransportWithoutDisplayID(
            _ record: StandbyRecord, ticket: StandbyIOTicket
        ) -> AppleSiliconDDCTransport? {
            let route = record.route
            guard let bootSession = record.bootSession, bootSession == StandbyJournal.bootSession,
                  let expectedProxy = record.proxy, route.hasUnitSerial, ticket.claim(),
                  let proxy = standbyProxy(path: route.path)
            else { return nil }
            defer { IOObjectRelease(proxy) }
            let expected = DDCDisplayIdentity(
                vendorID: route.vendor, modelID: route.product, serialNumber: route.serial
            )
            guard standbyRegistryID(proxy) == expectedProxy, ddcChipAddress(for: proxy) == route.address,
                  let service = IOAVServiceCreateWithService(nil, proxy)?.takeRetainedValue(),
                  displayIdentity(fromEDIDOn: service) == expected
            else { return nil }
            return AppleSiliconDDCTransport(service: service, chipAddress: route.address)
        }

        private typealias StandbyEndpoint = (target: StandbyTarget, link: StandbyPowerLink)

        private static func standbyEndpoint(
            matching target: StandbyTarget, ticket: StandbyIOTicket
        ) -> StandbyEndpoint? {
            guard let ids = standbyOnlineDisplays(), ids.contains(target.id),
                  let endpoint = standbyEndpoint(for: target.id, online: ids, requireActive: true, ticket: ticket),
                  endpoint.target == target
            else { return nil }
            return endpoint
        }

        private static func standbyOnlineDisplays() -> [UInt32]? {
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(0, nil, &count) == .success, count <= 32 else { return nil }
            if count == 0 {
                return []
            }
            var ids = [UInt32](repeating: 0, count: Int(count))
            guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count == ids.count else { return nil }
            return ids.sorted()
        }

        private static func standbyEndpoint(
            for id: UInt32, online: [UInt32], requireActive: Bool, ticket: StandbyIOTicket
        ) -> StandbyEndpoint? {
            guard ticket.claim(), CGDisplayIsBuiltin(id) == 0, CGDisplayIsInMirrorSet(id) == 0,
                  CGDisplayVendorNumber(id) != 0xDD0D,
                  !requireActive || CGDisplayIsActive(id) != 0,
                  let properties = standbyDisplayProperties?(id)?.takeRetainedValue() as? [String: Any],
                  properties["kCGDisplayIsVirtualDevice"] as? Bool != true,
                  properties["kCGDisplayIsAirPlay"] as? Bool != true,
                  let path = properties["IODisplayLocation"] as? String,
                  let proxy = standbyProxy(path: path)
            else { return nil }
            defer { IOObjectRelease(proxy) }
            guard let proxyID = standbyRegistryID(proxy),
                  let service = IOAVServiceCreateWithService(nil, proxy)?.takeRetainedValue(),
                  !standbyEDIDConflict(for: id, online: online, proxyID: proxyID, service: service)
            else { return nil }
            let address = ddcChipAddress(for: proxy)
            let route = StandbyRoute(path: path, vendor: CGDisplayVendorNumber(id),
                                     product: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id),
                                     address: address)
            let origin = CGDisplayBounds(id).origin
            let target = StandbyTarget(route: route, id: id, proxy: proxyID, x: Int(origin.x), y: Int(origin.y))
            return (target, link(for: AppleSiliconDDCTransport(service: service, chipAddress: address)))
        }

        private static func standbyProxy(path: String) -> io_service_t? {
            let framebuffer = IORegistryEntryCopyFromPath(kIOMainPortDefault, path as CFString)
            guard framebuffer != 0 else { return nil }
            defer { IOObjectRelease(framebuffer) }
            guard IOObjectConformsTo(framebuffer, "IOMobileFramebuffer") != 0,
                  let framebufferID = standbyRegistryID(framebuffer)
            else { return nil }
            let root = IORegistryGetRootEntry(kIOMainPortDefault)
            guard root != 0 else { return nil }
            defer { IOObjectRelease(root) }
            var iterator: io_iterator_t = 0
            let recursive = IOOptionBits(kIORegistryIterateRecursively)
            guard IORegistryEntryCreateIterator(root, kIOServicePlane, recursive, &iterator) == KERN_SUCCESS else {
                return nil
            }
            defer { IOObjectRelease(iterator) }

            var inSegment = false
            var matches: [UInt64: io_service_t] = [:]
            defer { matches.values.forEach { IOObjectRelease($0) } }
            while case let entry = IOIteratorNext(iterator), entry != 0 {
                defer { IOObjectRelease(entry) }
                if IOObjectConformsTo(entry, "IOMobileFramebuffer") != 0 {
                    if inSegment {
                        break
                    }
                    inSegment = standbyRegistryID(entry) == framebufferID
                } else if inSegment, IOObjectConformsTo(entry, "DCPAVServiceProxy") != 0,
                          standbyProxyIsExternal(entry), let id = standbyRegistryID(entry), matches[id] == nil
                {
                    IOObjectRetain(entry)
                    matches[id] = entry
                }
            }
            guard IOIteratorIsValid(iterator) != 0, matches.count == 1, let proxy = matches.values.first else {
                return nil
            }
            IOObjectRetain(proxy)
            return proxy
        }

        private static func standbyProxyIsExternal(_ service: io_service_t) -> Bool {
            IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, "Location" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively)
            ) as? String == "External"
        }

        private static func standbyRegistryID(_ service: io_service_t) -> UInt64? {
            var id: UInt64 = 0
            return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
        }

        private static func standbyEDIDConflict(
            for id: UInt32, online: [UInt32], proxyID: UInt64, service: CFTypeRef
        ) -> Bool {
            func identity(_ displayID: UInt32) -> DDCDisplayIdentity {
                DDCDisplayIdentity(vendorID: CGDisplayVendorNumber(displayID),
                                   modelID: CGDisplayModelNumber(displayID),
                                   serialNumber: CGDisplaySerialNumber(displayID))
            }
            let expected = identity(id)
            guard online.filter({ identity($0) == expected }) == [id],
                  displayIdentity(fromEDIDOn: service) != expected
            else { return false }
            let proxies = matchingServices(className: "DCPAVServiceProxy")
            defer { proxies.forEach { IOObjectRelease($0) } }
            let matches = Set(proxies.compactMap { proxy -> UInt64? in
                guard standbyProxyIsExternal(proxy),
                      let avService = IOAVServiceCreateWithService(nil, proxy)?.takeRetainedValue(),
                      displayIdentity(fromEDIDOn: avService) == expected else { return nil }
                return standbyRegistryID(proxy)
            })
            return matches.count == 1 && !matches.contains(proxyID)
        }
    }
#elseif !APPSTORE
    extension DDCController {
        static func standbyTargets(_: StandbyIOTicket) -> [StandbyTarget]? {
            nil
        }

        static func standbyRead(_: StandbyTarget, ticket _: StandbyIOTicket) -> UInt16? {
            nil
        }

        static func standbyOff(
            _: StandbyTarget, topology _: [StandbyTarget], baseline _: [Double],
            permission _: StandbyEntryPermission, ticket _: StandbyIOTicket
        ) -> StandbySetResult {
            .aborted
        }

        static func standbyWake(_: StandbyRecord, ticket _: StandbyIOTicket) -> StandbyWakeResult {
            .unverified()
        }

        static func wakeReferenceMonitors(_: StandbyIOTicket) {}
    }
#endif
