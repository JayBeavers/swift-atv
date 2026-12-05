#if canImport(Network)
    import Darwin
    import Foundation
    import Network

    /// Wire encodings for the packets that wake a sleeping Apple TV.
    internal enum WakePackets {
        static let mdnsPort: UInt16 = 5353
        static let mdnsMulticastAddress = "224.0.0.251"
        static let wakeOnLANPort: UInt16 = 9
        static let broadcastAddress = "255.255.255.255"
        /// pyatv's knock ports (DAAP, AirPlay, MRP, Companion legacy) plus each advertised service port.
        static let knockPorts: [UInt16] = [3689, 7000, 49152, 32498]
        static let servicesPerQuery = 3
        static let queryMessageID: UInt16 = 0x35FF
        /// pyatv's `DnsMessage` default header flags, kept for byte parity with its unicast queries.
        static let queryFlags: UInt16 = 0x0120
        static let queryTypeAny: UInt16 = 0xFF
        /// Class IN with the unicast-response (QU) bit, as pyatv sends to sleeping devices.
        static let queryClassUnicastIN: UInt16 = 0x8001
        static let sleepProxyLabels = ["_sleep-proxy", "_udp", "local"]

        /// mDNS ANY queries for a device's service instances, three per message plus the sleep-proxy type.
        static func mdnsQueries(instanceName: String, serviceTypes: [BonjourServiceType]) -> [Data] {
            let names = serviceTypes.map {
                [instanceName] + $0.rawValue.split(separator: ".").map(String.init) + ["local"]
            }
            return stride(from: 0, to: names.count, by: servicesPerQuery).compactMap { start in
                let chunk = names[start..<min(start + servicesPerQuery, names.count)]
                return mdnsQuery(names: Array(chunk) + [sleepProxyLabels])
            }
        }

        static func mdnsQuery(names: [[String]]) -> Data? {
            var data = Data()
            for field in [queryMessageID, queryFlags, UInt16(names.count), 0, 0, 0] {
                append(field, to: &data)
            }
            for labels in names {
                guard let name = encodeName(labels) else { return nil }
                data.append(name)
                append(queryTypeAny, to: &data)
                append(queryClassUnicastIN, to: &data)
            }
            return data
        }

        /// Uncompressed DNS name; each element is one label, so instance names keep their dots.
        static func encodeName(_ labels: [String]) -> Data? {
            var data = Data()
            for label in labels {
                let bytes = Data(label.precomposedStringWithCanonicalMapping.utf8)
                guard !bytes.isEmpty, bytes.count <= 63 else { return nil }
                data.append(UInt8(bytes.count))
                data.append(bytes)
            }
            data.append(0)
            return data
        }

        /// Wake-on-LAN magic packet: six 0xFF bytes, then the MAC sixteen times.
        static func magicPacket(macAddress: String) -> Data? {
            guard let mac = macBytes(macAddress) else { return nil }
            var data = Data(repeating: 0xFF, count: 6)
            for _ in 0..<16 {
                data.append(contentsOf: mac)
            }
            return data
        }

        /// Parses `aa:bb:cc:dd:ee:ff`, `aa-bb-…` or twelve bare hex digits.
        static func macBytes(_ macAddress: String) -> [UInt8]? {
            let hex = macAddress.trimmingCharacters(in: .whitespaces).filter { $0 != ":" && $0 != "-" }
            guard hex.count == 12, hex.allSatisfy(\.isHexDigit) else { return nil }
            var bytes: [UInt8] = []
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
                bytes.append(byte)
                index = next
            }
            return bytes
        }

        static func serviceTypes(for configuration: AppleTVConfiguration) -> [BonjourServiceType] {
            let advertised = BonjourServiceType.allCases.filter { type in
                configuration.services.contains { $0.protocol == type.atvProtocol }
            }
            return advertised.isEmpty ? [.mrp, .companion, .airPlay] : advertised
        }

        static func knockPorts(for configuration: AppleTVConfiguration) -> [UInt16] {
            var seen = Set<UInt16>()
            let advertised = configuration.services.compactMap { UInt16(exactly: $0.port) }.filter { $0 != 0 }
            return (advertised + knockPorts).filter { seen.insert($0).inserted }
        }

        private static func append(_ value: UInt16, to data: inout Data) {
            data.append(UInt8(value >> 8))
            data.append(UInt8(value & 0xFF))
        }
    }

    /// Sends wake datagrams and probes TCP ports. Injected so tests never touch the LAN.
    internal protocol WakeTransport: Sendable {
        func send(_ datagram: Data, to host: String, port: UInt16, broadcast: Bool) async
        /// True when a TCP connection to the port completes, i.e. the device is awake.
        func knock(host: String, port: UInt16, timeout: TimeInterval) async -> Bool
    }

    /// Latest known configuration of the device being woken.
    private final class WakeTarget: @unchecked Sendable {
        private let lock = NSLock()
        private var value: AppleTVConfiguration
        private let identifiers: Set<String>
        private let originalAddress: String

        init(_ configuration: AppleTVConfiguration) {
            value = configuration
            identifiers = configuration.allIdentifiers
            originalAddress = configuration.address
        }

        var configuration: AppleTVConfiguration { lock.withLock { value } }

        func observe(_ candidate: AppleTVConfiguration) {
            let matches =
                !identifiers.isDisjoint(with: candidate.allIdentifiers)
                || (!originalAddress.isEmpty && candidate.address == originalAddress)
            guard matches else { return }
            lock.withLock {
                var merged = candidate
                if merged.deviceInfo.macAddress == nil {
                    merged.deviceInfo.macAddress = value.deviceInfo.macAddress
                }
                value = merged
            }
        }
    }

    /// Wakes a device by repeating mDNS, Wake-on-LAN and TCP knock rounds until a knock connects.
    internal struct DeviceWaker: Sendable {
        let transport: any WakeTransport
        let presence: @Sendable () -> AsyncStream<PresenceEvent>
        var interval: TimeInterval = 2

        func wake(
            _ configuration: AppleTVConfiguration,
            timeout: TimeInterval
        ) async throws(ATVError) -> AppleTVConfiguration {
            let timeoutNs = try timeoutNanoseconds(from: timeout, parameterName: "timeout")
            guard !configuration.address.isEmpty || configuration.deviceInfo.macAddress != nil else {
                throw ATVError.invalidConfig("wake needs an address or a MAC address")
            }
            let context = TimeoutContext(
                operation: "wake",
                requestID: configuration.mainIdentifier ?? configuration.address,
                duration: timeout
            )
            let target = WakeTarget(configuration)

            do {
                return try await withThrowingTaskGroup(of: AppleTVConfiguration?.self) { group in
                    group.addTask {
                        for await event in presence() {
                            if let candidate = event.configuration { target.observe(candidate) }
                        }
                        return nil
                    }
                    group.addTask { try await signalUntilAwake(target) }
                    group.addTask {
                        try await Task.sleep(nanoseconds: timeoutNs)
                        throw ATVError.operationTimeout(context)
                    }
                    defer { group.cancelAll() }
                    while let result = try await group.next() {
                        if let result { return result }
                    }
                    throw ATVError.operationTimeout(context)
                }
            } catch let error as ATVError {
                throw error
            } catch {
                throw ATVError.operationCancelled(context)
            }
        }

        private func signalUntilAwake(_ target: WakeTarget) async throws -> AppleTVConfiguration {
            while true {
                try Task.checkCancellation()
                let configuration = target.configuration
                await sendSignals(for: configuration)
                if await knock(configuration) {
                    var awake = target.configuration
                    awake.deepSleep = false
                    return awake
                }
            }
        }

        private func sendSignals(for configuration: AppleTVConfiguration) async {
            let queries = WakePackets.mdnsQueries(
                instanceName: configuration.name,
                serviceTypes: WakePackets.serviceTypes(for: configuration)
            )
            for query in queries {
                if !configuration.address.isEmpty {
                    await transport.send(query, to: configuration.address, port: WakePackets.mdnsPort, broadcast: false)
                }
                await transport.send(
                    query,
                    to: WakePackets.mdnsMulticastAddress,
                    port: WakePackets.mdnsPort,
                    broadcast: false
                )
            }
            guard let mac = configuration.deviceInfo.macAddress,
                let packet = WakePackets.magicPacket(macAddress: mac)
            else { return }
            await transport.send(
                packet,
                to: WakePackets.broadcastAddress,
                port: WakePackets.wakeOnLANPort,
                broadcast: true
            )
            if !configuration.address.isEmpty {
                await transport.send(
                    packet, to: configuration.address, port: WakePackets.wakeOnLANPort, broadcast: false)
            }
        }

        /// Knocks every port at once for one interval; a SYN to a proxied port makes the sleep proxy wake the device.
        private func knock(_ configuration: AppleTVConfiguration) async -> Bool {
            guard !configuration.address.isEmpty else {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                return false
            }
            let ports = WakePackets.knockPorts(for: configuration)
            let started = ProcessInfo.processInfo.systemUptime
            let connected = await withTaskGroup(of: Bool.self) { group in
                for port in ports {
                    group.addTask {
                        await transport.knock(host: configuration.address, port: port, timeout: interval)
                    }
                }
                for await success in group where success {
                    group.cancelAll()
                    return true
                }
                return false
            }
            if !connected {
                let remaining = interval - (ProcessInfo.processInfo.systemUptime - started)
                if remaining > 0 { try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
            }
            return connected
        }
    }

    /// BSD-socket datagrams and NWConnection knocks on the local network.
    internal struct SocketWakeTransport: WakeTransport {
        func send(_ datagram: Data, to host: String, port: UInt16, broadcast: Bool) async {
            var hints = addrinfo()
            hints.ai_flags = AI_NUMERICHOST
            hints.ai_socktype = SOCK_DGRAM
            var info: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(port), &hints, &info) == 0, let info else { return }
            defer { freeaddrinfo(info) }

            let fd = socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var on: Int32 = 1
            if broadcast {
                setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
            }
            if info.pointee.ai_family == AF_INET {
                var ttl: UInt8 = 255
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
            }
            // Tolerated: a failed send is one lost wake signal; the next round resends it.
            _ = datagram.withUnsafeBytes { buffer in
                sendto(fd, buffer.baseAddress, buffer.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
            }
        }

        func knock(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let once = KnockResult()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    once.set(continuation)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: once.finish(true)
                        case .failed, .cancelled: once.finish(false)
                        default: break
                        }
                    }
                    connection.start(queue: .global())
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.finish(false) }
                }
                connection.cancel()
                return once.value
            } onCancel: {
                once.finish(false)
                connection.cancel()
            }
        }
    }

    private final class KnockResult: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var finished = false
        private var connected = false
        var value: Bool { lock.withLock { connected } }

        func set(_ continuation: CheckedContinuation<Void, Never>) {
            let resumeNow = lock.withLock {
                if finished { return true }
                self.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }

        func finish(_ connected: Bool) {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                self.connected = connected
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume()
        }
    }
#endif
