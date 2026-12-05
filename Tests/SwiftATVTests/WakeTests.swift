#if canImport(Network)
    import Foundation
    import Testing

    @testable import SwiftATV

    @Suite("WakePackets")
    struct WakePacketTests {
        /// Generated with pyatv's `DnsMessage(0x35FF)` holding the same four ANY/0x8001 questions.
        private let pyatvQuery =
            "35ff012000040000000000000b4c6976696e6720526f6f6d0e5f6d6564696172656d6f74657476045f746370056c6f63616c"
            + "0000ff80010b4c6976696e6720526f6f6d0f5f636f6d70616e696f6e2d6c696e6b045f746370056c6f63616c0000ff8001"
            + "0b4c6976696e6720526f6f6d085f616972706c6179045f746370056c6f63616c0000ff80010c5f736c6565702d70726f7879"
            + "045f756470056c6f63616c0000ff8001"

        @Test func mdnsQueryMatchesPyatvBytes() {
            let queries = WakePackets.mdnsQueries(
                instanceName: "Living Room", serviceTypes: [.mrp, .companion, .airPlay])
            #expect(queries.count == 1)
            #expect(queries.first?.hex == pyatvQuery)
        }

        @Test func mdnsQueriesChunkThreeServicesPerMessage() throws {
            let queries = WakePackets.mdnsQueries(
                instanceName: "Den",
                serviceTypes: [.mrp, .companion, .airPlay, .deviceInfo]
            )
            #expect(queries.count == 2)
            let second = try #require(queries.last)
            #expect(second.prefix(6) == Data([0x35, 0xFF, 0x01, 0x20, 0x00, 0x02]))
            #expect(second.hex.hasSuffix("0c5f736c6565702d70726f7879045f756470056c6f63616c0000ff8001"))
        }

        @Test func instanceNameWithDotsStaysOneLabel() throws {
            let name = try #require(WakePackets.encodeName(["Mr. TV", "_tcp", "local"]))
            #expect(name.first == 6)
            #expect(name.hex.hasPrefix("064d722e205456"))
        }

        @Test func oversizedLabelIsRejected() {
            #expect(WakePackets.encodeName([String(repeating: "a", count: 64)]) == nil)
            #expect(
                WakePackets.mdnsQueries(instanceName: String(repeating: "a", count: 64), serviceTypes: [.mrp]).isEmpty)
        }

        @Test func magicPacketRepeatsMACSixteenTimes() throws {
            let packet = try #require(WakePackets.magicPacket(macAddress: "AA:BB:CC:DD:EE:01"))
            #expect(packet.count == 102)
            #expect(packet.prefix(6) == Data(repeating: 0xFF, count: 6))
            let mac = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01])
            for index in 0..<16 {
                let start = 6 + index * 6
                #expect(packet[start..<start + 6] == mac)
            }
        }

        @Test func macParsingAcceptsCommonFormsAndRejectsGarbage() {
            let expected: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01]
            #expect(WakePackets.macBytes("aa-bb-cc-dd-ee-01") == expected)
            #expect(WakePackets.macBytes("AABBCCDDEE01") == expected)
            #expect(WakePackets.macBytes("AA:BB:CC:DD:EE") == nil)
            #expect(WakePackets.macBytes("GG:BB:CC:DD:EE:01") == nil)
            #expect(WakePackets.magicPacket(macAddress: "") == nil)
        }

        @Test func knockPortsPutAdvertisedPortsFirst() {
            let config = AppleTVConfiguration(
                address: "192.168.1.10",
                name: "Living Room",
                services: [ServiceInfo(protocol: .companion, port: 49153)]
            )
            #expect(WakePackets.knockPorts(for: config) == [49153, 3689, 7000, 49152, 32498])
            #expect(WakePackets.serviceTypes(for: config) == [.companion])
            #expect(
                WakePackets.serviceTypes(for: AppleTVConfiguration(address: "", name: "x"))
                    == [.mrp, .companion, .airPlay]
            )
        }
    }

    @Suite("DeviceWaker")
    struct DeviceWakerTests {
        private func sleeping(mac: String? = "AA:BB:CC:DD:EE:01") -> AppleTVConfiguration {
            AppleTVConfiguration(
                address: "192.168.1.10",
                name: "Living Room",
                deepSleep: true,
                services: [ServiceInfo(protocol: .mrp, port: 49152, identifier: "atv-1")],
                deviceInfo: DeviceInfo(macAddress: mac),
                identifier: "atv-1"
            )
        }

        @Test func sendsQueriesMagicPacketAndKnocksUntilConnected() async throws {
            let transport = FakeWakeTransport(connectOnRound: 2)
            let waker = DeviceWaker(transport: transport, presence: { AsyncStream { _ in } }, interval: 0.01)

            let awake = try await waker.wake(sleeping(), timeout: 5)

            #expect(!awake.deepSleep)
            let sends = transport.sends
            #expect(sends.contains { $0.host == "192.168.1.10" && $0.port == 5353 && !$0.broadcast })
            #expect(sends.contains { $0.host == "224.0.0.251" && $0.port == 5353 })
            #expect(
                sends.contains { $0.host == "255.255.255.255" && $0.port == 9 && $0.broadcast && $0.data.count == 102 })
            #expect(sends.contains { $0.host == "192.168.1.10" && $0.port == 9 })
            #expect(transport.knocks.contains { $0.host == "192.168.1.10" && $0.port == 49152 })
            #expect(transport.rounds >= 2)
        }

        @Test func followsDeviceToNewAddressFromPresenceEvents() async throws {
            let transport = FakeWakeTransport(connectHost: "192.168.1.20")
            var moved = sleeping()
            moved.address = "192.168.1.20"
            moved.deepSleep = false
            let event = PresenceEvent.updated(moved, previous: sleeping())
            let waker = DeviceWaker(
                transport: transport,
                presence: { AsyncStream { $0.yield(event) } },
                interval: 0.01
            )

            let awake = try await waker.wake(sleeping(), timeout: 5)

            #expect(awake.address == "192.168.1.20")
            #expect(awake.deviceInfo.macAddress == "AA:BB:CC:DD:EE:01")
        }

        @Test func ignoresPresenceEventsForOtherDevices() async throws {
            let transport = FakeWakeTransport(connectOnRound: 3)
            let other = AppleTVConfiguration(address: "192.168.1.99", name: "Bedroom", identifier: "atv-2")
            let waker = DeviceWaker(
                transport: transport,
                presence: { AsyncStream { $0.yield(.appeared(other)) } },
                interval: 0.01
            )

            let awake = try await waker.wake(sleeping(), timeout: 5)

            #expect(awake.address == "192.168.1.10")
            #expect(!transport.knocks.contains { $0.host == "192.168.1.99" })
        }

        @Test func timesOutWhenDeviceNeverAnswers() async {
            let transport = FakeWakeTransport()
            let waker = DeviceWaker(transport: transport, presence: { AsyncStream { _ in } }, interval: 0.01)

            await #expect {
                _ = try await waker.wake(sleeping(mac: nil), timeout: 0.1)
            } throws: { error in
                guard case ATVError.operationTimeout(let context) = error else { return false }
                return context.operation == "wake" && context.requestID == "atv-1"
            }
            #expect(!transport.sends.contains { $0.port == 9 })
        }

        @Test func rejectsConfigurationWithoutAddressOrMAC() async {
            let waker = DeviceWaker(transport: FakeWakeTransport(), presence: { AsyncStream { _ in } })
            await #expect(throws: ATVError.self) {
                _ = try await waker.wake(AppleTVConfiguration(address: "", name: "x"), timeout: 1)
            }
        }

        @Test func cancellationSurfacesAsOperationCancelled() async {
            let waker = DeviceWaker(transport: FakeWakeTransport(), presence: { AsyncStream { _ in } }, interval: 0.01)
            let config = sleeping()
            let task = Task { try await waker.wake(config, timeout: 30) }
            try? await Task.sleep(nanoseconds: 50_000_000)
            task.cancel()
            let result = await task.result
            guard case .failure(let error) = result, case .operationCancelled = error as? ATVError else {
                Issue.record("expected operationCancelled, got \(result)")
                return
            }
        }
    }

    private final class FakeWakeTransport: WakeTransport, @unchecked Sendable {
        struct Send {
            let data: Data
            let host: String
            let port: UInt16
            let broadcast: Bool
        }

        private let lock = NSLock()
        private var storedSends: [Send] = []
        private var storedKnocks: [(host: String, port: UInt16)] = []
        private var knockRounds = Set<Int>()
        private var round = 0
        private let connectOnRound: Int?
        private let connectHost: String?

        init(connectOnRound: Int? = nil, connectHost: String? = nil) {
            self.connectOnRound = connectOnRound
            self.connectHost = connectHost
        }

        var sends: [Send] { lock.withLock { storedSends } }
        var knocks: [(host: String, port: UInt16)] { lock.withLock { storedKnocks } }
        var rounds: Int { lock.withLock { round } }

        func send(_ datagram: Data, to host: String, port: UInt16, broadcast: Bool) async {
            lock.withLock {
                storedSends.append(Send(data: datagram, host: host, port: port, broadcast: broadcast))
                if port == 5353, host == "224.0.0.251" { round += 1 }
            }
        }

        func knock(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
            let connected = lock.withLock {
                storedKnocks.append((host, port))
                if let connectHost { return host == connectHost }
                if let connectOnRound { return round >= connectOnRound }
                return false
            }
            if !connected { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            return connected
        }
    }
#endif
