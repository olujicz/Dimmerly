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

        static func standbyTargets() -> [StandbyTarget]? {
            guard let ids = standbyOnlineDisplays(), (1 ... 2).contains(ids.count) else { return nil }
            let targets = ids.compactMap { standbyEndpoint(for: $0, online: ids, requireActive: true)?.target }
            guard targets.count == ids.count, Set(targets.map(\.proxy)).count == ids.count,
                  targets.allSatisfy({ isDeskCandidate($0.route) }) else { return nil }
            return targets
        }

        private static func isDeskCandidate(_ route: StandbyRoute) -> Bool {
            // The desk build admits only the two reference displays. All other models,
            // including the known hazardous power-control profiles, are excluded.
            route.address == 0x37 && (
                (route.vendor == 0x410C && route.product == 0xC18F)
                    || (route.vendor == 0x4A8B && route.product == 0x2555)
            )
        }

        static func standbyRead(_ target: StandbyTarget) -> UInt16? {
            guard let endpoint = standbyEndpoint(matching: target) else { return nil }
            let clock = ContinuousClock()
            let started = clock.now
            let legacy = DisplayStandbySystem.useLegacyRead
            let mode = readStandbyPower(endpoint.transport, legacy: legacy)
            let elapsed = (clock.now - started).components.attoseconds / 1_000_000_000_000_000
            let modeText = mode.map { String($0) } ?? "unavailable"
            standbyLog.notice("Preflight D6 Get: legacy=\(legacy), mode=\(modeText, privacy: .public), ms=\(elapsed)")
            return mode
        }

        static func standbyOff(
            _ target: StandbyTarget, topology: [StandbyTarget], baseline: [Double],
            permission: StandbyEntryPermission
        ) -> UInt16? {
            guard standbyTargets() == topology, let endpoint = standbyEndpoint(matching: target) else { return nil }
            let canWrite = {
                permission.allowsWrite && DisplayStandbySystem.isLocked() && DisplayStandbySystem.input().map {
                    !DisplayStandbyCoordinator.newInput(since: baseline, in: $0)
                } == true
            }
            guard setStandbyPower(4, on: endpoint.transport, permitted: canWrite) else { return nil }
            return readStandbyPower(endpoint.transport, legacy: DisplayStandbySystem.useLegacyRead)
        }

        static func standbyWake(_ record: StandbyRecord) -> Bool {
            let ids = standbyOnlineDisplays() ?? []
            let route = record.route
            guard isDeskCandidate(route) else { return false }
            let matches = ids.compactMap { standbyEndpoint(for: $0, online: ids, requireActive: false) }
                .filter { $0.target.route == route }
            guard matches.count <= 1,
                  let transport = matches.first?.transport ?? standbyWakeTransportWithoutDisplayID(record)
            else { return false }
            if readStandbyPower(transport, legacy: record.readLegacyShape) == 1 { return true }
            return setStandbyPower(1, on: transport) && readStandbyPower(transport, legacy: record.readLegacyShape) == 1
        }

        private static func standbyWakeTransportWithoutDisplayID(
            _ record: StandbyRecord
        ) -> AppleSiliconDDCTransport? {
            let route = record.route
            guard let bootSession = record.bootSession, bootSession == StandbyJournal.bootSession,
                  let expectedProxy = record.proxy, route.serial != 0, route.serial != .max,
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

        private typealias StandbyEndpoint = (target: StandbyTarget, transport: AppleSiliconDDCTransport)

        private static func standbyEndpoint(matching target: StandbyTarget) -> StandbyEndpoint? {
            guard let ids = standbyOnlineDisplays(), ids.contains(target.id),
                  let endpoint = standbyEndpoint(for: target.id, online: ids, requireActive: true),
                  endpoint.target == target
            else { return nil }
            return endpoint
        }

        private static func standbyOnlineDisplays() -> [UInt32]? {
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(0, nil, &count) == .success, (1 ... 32).contains(count) else { return nil }
            var ids = [UInt32](repeating: 0, count: Int(count))
            guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count == ids.count else { return nil }
            return ids.sorted()
        }

        private static func standbyEndpoint(
            for id: UInt32, online: [UInt32], requireActive: Bool
        ) -> StandbyEndpoint? {
            guard CGDisplayIsBuiltin(id) == 0, CGDisplayIsInMirrorSet(id) == 0,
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
            return (target, AppleSiliconDDCTransport(service: service, chipAddress: address))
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
                    if inSegment { break }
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

        private static func readStandbyPower(_ transport: AppleSiliconDDCTransport, legacy: Bool) -> UInt16? {
            let clock = ContinuousClock()
            let deadline = clock.now + .milliseconds(550)
            for attempt in 0 ..< (legacy ? 3 : 5) {
                guard clock.now < deadline else { break }
                var request = DDCPacketCodec.getRequest(for: .powerMode, includeHostAddress: false)
                var sent = false
                for cycle in 0 ..< 2 {
                    if !legacy || cycle > 0 { busSleep(10) }
                    sent = IOAVServiceWriteI2C(
                        transport.service, transport.chipAddress, 0x51, &request, UInt32(request.count)
                    ) == KERN_SUCCESS || sent
                }
                if sent {
                    busSleep(50)
                    let register: UInt32 = legacy || attempt == 4 ? 0 : 0x51
                    var bytes = [UInt8](repeating: 0, count: legacy ? 11 : 12)
                    if IOAVServiceReadI2C(
                           transport.service, transport.chipAddress, register, &bytes, UInt32(bytes.count)
                       ) == KERN_SUCCESS,
                       let reply = DDCPacketCodec.parseGetReply(bytes, expectedVCP: .powerMode)
                    {
                        return reply.currentValue
                    }
                }
                if attempt < (legacy ? 2 : 4) { busSleep(50) }
            }
            return nil
        }

        private static func setStandbyPower(
            _ mode: UInt16, on transport: AppleSiliconDDCTransport, permitted: () -> Bool = { true }
        ) -> Bool {
            var packet = DDCPacketCodec.setRequest(for: .powerMode, value: mode, includeHostAddress: false)
            var sent = false
            for _ in 0 ..< 2 {
                busSleep(10)
                guard permitted() else { break }
                standbyLog.info("Dispatching D6 Set \(mode)")
                sent = IOAVServiceWriteI2C(
                    transport.service, transport.chipAddress, 0x51, &packet, UInt32(packet.count)
                ) == KERN_SUCCESS || sent
            }
            if sent { busSleep(50) }
            return sent
        }
    }
#endif
