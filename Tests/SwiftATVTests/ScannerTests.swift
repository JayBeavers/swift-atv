#if canImport(Network)
    import XCTest

    @testable import SwiftATV

    final class ScannerTests: XCTestCase {
        func testCompanionPairingRequirementUsesRpflMask() {
            XCTAssertEqual(
                ATVScanner.pairingRequirement(
                    from: ["rpfl": "0x36782"],
                    for: .companion
                ),
                .mandatory
            )
            XCTAssertEqual(
                ATVScanner.pairingRequirement(
                    from: ["rpfl": "4000"],
                    for: .companion
                ),
                .mandatory
            )
            XCTAssertEqual(
                ATVScanner.pairingRequirement(
                    from: ["rpFl": "0x627B6"],
                    for: .companion
                ),
                .disabled
            )
            XCTAssertEqual(
                ATVScanner.pairingRequirement(
                    from: ["flags": "512"],
                    for: .companion
                ),
                .unsupported
            )
        }

        func testMRPPairingRequirementUsesAllowPairing() {
            XCTAssertEqual(
                ATVScanner.pairingRequirement(
                    from: ["AllowPairing": "YES"],
                    for: .mrp
                ),
                .optional
            )
            XCTAssertEqual(
                ATVScanner.pairingRequirement(
                    from: ["allowpairing": "no"],
                    for: .mrp
                ),
                .disabled
            )
        }

        func testScanRejectsNegativeTimeout() async {
            do {
                _ = try await ATVClient.scan(timeout: -1)
                XCTFail("Expected scan to throw")
            } catch let error {
                guard case ATVError.invalidConfig = error else {
                    XCTFail("Expected invalidConfig, got \(error)")
                    return
                }
            }
        }

        func testFilteredScanStillIncludesDeviceInfoAndSleepProxy() {
            XCTAssertEqual(
                ATVScanner.serviceTypes(for: [.companion]),
                [.companion, .deviceInfo, .sleepProxy]
            )
            XCTAssertEqual(
                ATVScanner.serviceTypes(for: nil),
                [.mrp, .companion, .airPlay, .raop, .deviceInfo, .sleepProxy]
            )
        }

        func testRAOPServiceMergesWithAirPlayByMACPrefix() {
            let services = [
                DiscoveredService(
                    serviceType: .airPlay,
                    name: "Kitchen",
                    host: "192.168.1.20",
                    port: 7000,
                    txtRecord: ["deviceid": "AA:BB:CC:DD:EE:FF"]
                ),
                DiscoveredService(
                    serviceType: .raop,
                    name: "AABBCCDDEEFF@Kitchen",
                    host: "192.168.1.21",
                    port: 7000,
                    txtRecord: ["md": "0,1,2", "et": "0,4"]
                ),
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(configs[0].service(for: .raop)?.identifier, "AA:BB:CC:DD:EE:FF")
            XCTAssertEqual(configs[0].service(for: .raop)?.pairingRequirement, .notNeeded)
            XCTAssertNotNil(configs[0].service(for: .airPlay))
        }

        func testRAOPOnlyDeviceUsesNameAfterAt() {
            let services = [
                DiscoveredService(
                    serviceType: .raop,
                    name: "001122334455@AirPort Express",
                    host: "192.168.1.30",
                    port: 5000,
                    txtRecord: ["am": "AirPort10,115"]
                )
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(configs[0].name, "AirPort Express")
            XCTAssertEqual(configs[0].identifier, "00:11:22:33:44:55")
            XCTAssertEqual(configs[0].service(for: .raop)?.port, 5000)
        }

        func testCompanionOnlyRpMRtIDProducesMainIdentifier() {
            let services = [
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49153,
                    txtRecord: ["rpMRtID": "AE83CCCA-18A3-46E0-A0FF-19734889F37B"]
                )
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(
                configs[0].identifier,
                "AE83CCCA-18A3-46E0-A0FF-19734889F37B"
            )
            XCTAssertEqual(
                configs[0].mainIdentifier,
                "AE83CCCA-18A3-46E0-A0FF-19734889F37B"
            )
            XCTAssertEqual(
                configs[0].service(for: .companion)?.identifier,
                "AE83CCCA-18A3-46E0-A0FF-19734889F37B"
            )
            XCTAssertEqual(
                configs[0].allIdentifiers,
                ["AE83CCCA-18A3-46E0-A0FF-19734889F37B"]
            )
        }

        func testCompanionOnlyIdentifiersFallBackToRpADOrRpHN() throws {
            let rpADServices = [
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49153,
                    txtRecord: [
                        "rpMRtID": "",
                        "rpAD": "8df5532cf728",
                        "rpHN": "158599555ae3",
                    ]
                )
            ]
            let rpHNServices = [
                DiscoveredService(
                    serviceType: .companion,
                    name: "Master Bedroom",
                    host: "192.168.1.11",
                    port: 49153,
                    txtRecord: [
                        "rpAD": " ",
                        "rpHN": "158599555ae3",
                    ]
                )
            ]

            let rpADConfig = try XCTUnwrap(ATVScanner.configurations(from: rpADServices).first)
            let rpHNConfig = try XCTUnwrap(ATVScanner.configurations(from: rpHNServices).first)

            XCTAssertEqual(rpADConfig.mainIdentifier, "8df5532cf728")
            XCTAssertEqual(rpADConfig.service(for: .companion)?.identifier, "8df5532cf728")
            XCTAssertEqual(rpADConfig.allIdentifiers, ["8df5532cf728", "158599555ae3"])
            XCTAssertEqual(rpHNConfig.mainIdentifier, "158599555ae3")
            XCTAssertEqual(rpHNConfig.service(for: .companion)?.identifier, "158599555ae3")
        }

        func testCompanionIdentifierLookupIsCaseInsensitive() throws {
            let services = [
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49153,
                    txtRecord: ["rpmrtid": "AE83CCCA-18A3-46E0-A0FF-19734889F37B"]
                )
            ]

            let config = try XCTUnwrap(ATVScanner.configurations(from: services).first)

            XCTAssertEqual(
                config.mainIdentifier,
                "AE83CCCA-18A3-46E0-A0FF-19734889F37B"
            )
        }

        func testConfigurationsMergeBySharedServiceIdentifierAcrossAddresses() {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49152,
                    txtRecord: ["UniqueIdentifier": "device-1", "model": "AppleTV6,2"]
                ),
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "fe80::1",
                    port: 49153,
                    txtRecord: ["UniqueIdentifier": "device-1", "rpfl": "0x4000"]
                ),
                DiscoveredService(
                    serviceType: .deviceInfo,
                    name: "Living Room",
                    host: "fe80::2",
                    port: 0,
                    txtRecord: ["deviceid": "device-1", "model": "AppleTV6,2"]
                ),
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(Set(configs[0].services.map(\.protocol)), [.mrp, .companion])
            XCTAssertEqual(configs[0].allIdentifiers, ["device-1"])
            XCTAssertEqual(configs[0].deviceInfo.model, .gen4K)
        }

        func testDevicesSharingAirPlayGroupIDStaySeparate() {
            let services = [
                DiscoveredService(
                    serviceType: .airPlay,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 7000,
                    txtRecord: ["deviceid": "AA:AA:AA:AA:AA:AA", "gid": "SHARED-GROUP", "hg": "SHARED-HOME"]
                ),
                DiscoveredService(
                    serviceType: .airPlay,
                    name: "Bedroom",
                    host: "192.168.1.11",
                    port: 7000,
                    txtRecord: ["deviceid": "BB:BB:BB:BB:BB:BB", "gid": "SHARED-GROUP", "hg": "SHARED-HOME"]
                ),
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 2)
            XCTAssertEqual(Set(configs.map(\.name)), ["Living Room", "Bedroom"])
            XCTAssertFalse(configs[0].allIdentifiers.contains("SHARED-GROUP"))
        }

        func testBrowseStateResolvesEachEndpointOnceAndRetriesFailures() {
            let state = ATVScanner.BrowseState()

            XCTAssertTrue(state.beginResolve("Living Room", serviceType: .companion))
            XCTAssertFalse(state.beginResolve("Living Room", serviceType: .companion))

            state.endResolve("Living Room", succeeded: false)
            XCTAssertTrue(state.beginResolve("Living Room", serviceType: .companion))

            state.endResolve("Living Room", succeeded: true)
            XCTAssertFalse(state.beginResolve("Living Room", serviceType: .companion))
        }

        func testSparseDeviceInfoDoesNotEraseProtocolDeviceInfo() {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49152,
                    txtRecord: ["UniqueIdentifier": "device-1", "model": "AppleTV6,2"]
                ),
                DiscoveredService(
                    serviceType: .deviceInfo,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 0,
                    txtRecord: [:]
                ),
            ]

            let config = ATVScanner.configurations(from: services)[0]

            XCTAssertEqual(config.deviceInfo.model, .gen4K)
            XCTAssertEqual(config.deviceInfo.modelString, "AppleTV6,2")
        }

        func testPartialDeviceInfoMergesWithoutErasingExistingFields() {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49152,
                    txtRecord: ["UniqueIdentifier": "device-1", "model": "AppleTV6,2"]
                ),
                DiscoveredService(
                    serviceType: .deviceInfo,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 0,
                    txtRecord: ["OSVersion": "17.4", "OSName": "tvOS"]
                ),
            ]

            let config = ATVScanner.configurations(from: services)[0]

            XCTAssertEqual(config.deviceInfo.model, .gen4K)
            XCTAssertEqual(config.deviceInfo.modelString, "AppleTV6,2")
            XCTAssertEqual(config.deviceInfo.version, "17.4")
            XCTAssertEqual(config.deviceInfo.operatingSystem, .tvOS)
        }

        func testConfigurationsMergeBySharedCompanionIdentifierAcrossAddresses() {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49152,
                    txtRecord: ["UniqueIdentifier": "8df5532cf728"]
                ),
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "fe80::1",
                    port: 49153,
                    txtRecord: [
                        "rpMRtID": "AE83CCCA-18A3-46E0-A0FF-19734889F37B",
                        "rpAD": "8df5532cf728",
                    ]
                ),
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(Set(configs[0].services.map(\.protocol)), [.mrp, .companion])
            XCTAssertEqual(
                configs[0].allIdentifiers,
                ["8df5532cf728", "AE83CCCA-18A3-46E0-A0FF-19734889F37B"]
            )
        }

        func testSleepProxyAloneIsNotADeviceAndRaisesNoDiagnostic() {
            let service = DiscoveredService(
                serviceType: .sleepProxy,
                name: "70-35-60-63.1 Living Room",
                host: "192.168.1.10",
                port: 0,
                txtRecord: [:]
            )

            let result = ATVScanner.scanResult(from: [service], diagnostics: [])

            XCTAssertTrue(result.devices.isEmpty)
            XCTAssertTrue(result.diagnostics.isEmpty)
        }

        func testAdvertisingASleepProxyDoesNotMeanDeepSleep() throws {
            let services = [
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "192.168.6.115",
                    port: 52369,
                    txtRecord: ["rpMRtID": "LIVING", "rpMd": "AppleTV11,1"]
                ),
                DiscoveredService(
                    serviceType: .sleepProxy,
                    name: "70-35-60-63.1 Living Room",
                    host: "192.168.6.115",
                    port: 61234,
                    txtRecord: [:]
                ),
            ]

            let config = try XCTUnwrap(ATVScanner.configurations(from: services).first)

            XCTAssertEqual(ATVScanner.configurations(from: services).count, 1)
            XCTAssertFalse(config.deepSleep)
            XCTAssertEqual(config.identifier, "LIVING")
            XCTAssertEqual(config.allIdentifiers, ["LIVING"])
        }

        func testSleepProxiesWithTheSameMetricsKeepDevicesApart() throws {
            let services = [
                DiscoveredService(
                    serviceType: .sleepProxy,
                    name: "70-35-60-63.1 Master Bedroom",
                    host: "192.168.6.95",
                    port: 61235,
                    txtRecord: [:]
                ),
                DiscoveredService(
                    serviceType: .sleepProxy,
                    name: "70-35-60-63.1 Living Room",
                    host: "192.168.6.115",
                    port: 61234,
                    txtRecord: [:]
                ),
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "192.168.6.115",
                    port: 52369,
                    txtRecord: ["rpMRtID": "LIVING", "rpMd": "AppleTV11,1"]
                ),
                DiscoveredService(
                    serviceType: .companion,
                    name: "Master Bedroom",
                    host: "192.168.6.95",
                    port: 49153,
                    txtRecord: ["rpMRtID": "BEDROOM", "rpMd": "AppleTV14,1"]
                ),
            ]

            let configs = ATVScanner.configurations(from: services).sorted { $0.name < $1.name }

            XCTAssertEqual(configs.map(\.name), ["Living Room", "Master Bedroom"])
            XCTAssertEqual(configs.map { $0.service(for: .companion)?.port }, [52369, 49153])
            XCTAssertEqual(configs.map(\.deviceInfo.model), [.gen4K2, .gen4K3])
        }

        func testDeepSleepWhenEveryProtocolServiceHasPortZero() throws {
            func companion(port: Int) -> DiscoveredService {
                DiscoveredService(
                    serviceType: .companion, name: "Den", host: "192.168.1.20", port: port,
                    txtRecord: ["rpMRtID": "DEN"])
            }
            func airPlay(port: Int) -> DiscoveredService {
                DiscoveredService(
                    serviceType: .airPlay, name: "Den", host: "192.168.1.20", port: port, txtRecord: ["deviceid": "DEN"]
                )
            }

            XCTAssertTrue(
                try XCTUnwrap(ATVScanner.configurations(from: [companion(port: 0), airPlay(port: 0)]).first).deepSleep)
            XCTAssertFalse(
                try XCTUnwrap(ATVScanner.configurations(from: [companion(port: 0), airPlay(port: 7000)]).first)
                    .deepSleep)
        }

        func testExistingMRPAndAirPlayIdentifierBehaviorDoesNotRegress() throws {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49152,
                    txtRecord: ["UniqueIdentifier": "mrp-id"]
                ),
                DiscoveredService(
                    serviceType: .airPlay,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 7000,
                    txtRecord: ["deviceid": "AA:BB:CC:DD:EE:FF"]
                ),
            ]

            let config = try XCTUnwrap(ATVScanner.configurations(from: services).first)

            XCTAssertEqual(config.service(for: .mrp)?.identifier, "mrp-id")
            XCTAssertEqual(config.service(for: .airPlay)?.identifier, "AA:BB:CC:DD:EE:FF")
            XCTAssertEqual(config.mainIdentifier, "mrp-id")
            XCTAssertEqual(config.allIdentifiers, ["mrp-id", "AA:BB:CC:DD:EE:FF"])
        }

        func testScanResultPreservesDiagnosticsWhenNoDevicesWereFound() {
            let diagnostic = ATVScanDiagnostic(
                serviceType: .companion,
                kind: .browserFailed,
                message: "NoAuth"
            )

            let result = ATVScanner.scanResult(
                from: [],
                diagnostics: [diagnostic]
            )

            XCTAssertTrue(result.devices.isEmpty)
            XCTAssertEqual(result.diagnostics, [diagnostic])
        }

        func testBonjourResolverSuppliesTXTWhenBrowserMetadataIsEmpty() async throws {
            let output = await resolveBonjourEndpoint(
                result: .success(
                    ATVScanner.ResolvedBonjourService(
                        host: "fe80::1234%en0",
                        port: 54872,
                        txtRecord: [
                            "rpMRtID": "AE83CCCA-18A3-46E0-A0FF-19734889F37B",
                            "rpAD": "8df5532cf728",
                            "rpFl": "0x36782",
                            "rpMd": "AppleTV11,1",
                            "rpVr": "715.2",
                        ]
                    )
                )
            )

            let service = try XCTUnwrap(output.service)
            let config = try XCTUnwrap(ATVScanner.configurations(from: [service]).first)

            XCTAssertEqual(output.diagnostics, [])
            XCTAssertEqual(service.txtRecord["rpMRtID"], "AE83CCCA-18A3-46E0-A0FF-19734889F37B")
            XCTAssertEqual(service.txtRecord["rpFl"], "0x36782")
            XCTAssertEqual(config.mainIdentifier, "AE83CCCA-18A3-46E0-A0FF-19734889F37B")
            XCTAssertEqual(config.service(for: .companion)?.pairingRequirement, .mandatory)
            XCTAssertEqual(config.deviceInfo.model, .gen4K2)
            XCTAssertEqual(config.deviceInfo.operatingSystem, .tvOS)
            XCTAssertNil(config.deviceInfo.version)
        }

        func testBonjourResolverMergesMetadataTXTWithResolvedTXT() async throws {
            let output = await resolveBonjourEndpoint(
                metadataTXTRecord: ["UniqueIdentifier": "metadata-id"],
                result: .success(
                    ATVScanner.ResolvedBonjourService(
                        host: "192.168.1.10",
                        port: 49153,
                        txtRecord: ["rpHN": "158599555ae3"]
                    )
                )
            )

            let service = try XCTUnwrap(output.service)

            XCTAssertEqual(service.txtRecord["UniqueIdentifier"], "metadata-id")
            XCTAssertEqual(service.txtRecord["rpHN"], "158599555ae3")
        }

        func testBonjourResolverReportsEmptyTXTRecordWithServiceContext() async throws {
            let output = await resolveBonjourEndpoint(
                result: .success(
                    ATVScanner.ResolvedBonjourService(
                        host: "fe80::1234%en0",
                        port: 54872,
                        txtRecord: [:]
                    )
                )
            )

            let service = try XCTUnwrap(output.service)
            let diagnostic = try XCTUnwrap(output.diagnostics.first)

            XCTAssertTrue(service.txtRecord.isEmpty)
            XCTAssertEqual(output.diagnostics.count, 1)
            XCTAssertEqual(diagnostic.serviceType, .companion)
            XCTAssertEqual(diagnostic.kind, .emptyTXTRecord)
            XCTAssertTrue(diagnostic.message.contains("Living Room"))
            XCTAssertTrue(diagnostic.message.contains("_companion-link._tcp"))
        }

        func testBonjourResolverFailureReportsServiceContext() async throws {
            let output = await resolveBonjourEndpoint(
                result: .failure(FakeBonjourError())
            )

            let diagnostic = try XCTUnwrap(output.diagnostics.first)

            XCTAssertNil(output.service)
            XCTAssertEqual(output.diagnostics.count, 1)
            XCTAssertEqual(diagnostic.serviceType, .companion)
            XCTAssertEqual(diagnostic.kind, .resolverFailed)
            XCTAssertTrue(diagnostic.message.contains("Living Room"))
            XCTAssertTrue(diagnostic.message.contains("_companion-link._tcp"))
            XCTAssertTrue(diagnostic.message.contains("fake resolver failure"))
        }

        func testConfigurationsMergeByAddressWhenIdentifiersAreMissing() {
            let services = [
                DiscoveredService(
                    serviceType: .airPlay,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 7000,
                    txtRecord: [:]
                ),
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    host: "192.168.1.10",
                    port: 49153,
                    txtRecord: [:]
                ),
            ]

            let configs = ATVScanner.configurations(from: services)

            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(Set(configs[0].services.map(\.protocol)), [.airPlay, .companion])
        }

        func testConfigurationsMergeOnAnySharedAddressAcrossFamilies() {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    addresses: ["fe80::1%en0"],
                    port: 49152,
                    txtRecord: [:]
                ),
                DiscoveredService(
                    serviceType: .airPlay,
                    name: "Living Room",
                    addresses: ["192.168.1.10"],
                    port: 7000,
                    txtRecord: [:]
                ),
                DiscoveredService(
                    serviceType: .companion,
                    name: "Living Room",
                    addresses: ["192.168.1.10", "fe80::1%en0"],
                    port: 49153,
                    txtRecord: [:]
                ),
            ]

            let devices = ATVScanner.mergedDevices(from: services)

            XCTAssertEqual(devices.count, 1)
            XCTAssertEqual(devices[0].addresses, ["192.168.1.10", "fe80::1%en0"])
            XCTAssertEqual(
                Set(devices[0].configuration.services.map(\.protocol)),
                [.mrp, .airPlay, .companion]
            )
        }

        func testConfigurationsKeepDevicesWithDisjointAddressesApart() {
            let services = [
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Living Room",
                    addresses: ["192.168.1.10", "fe80::1%en0"],
                    port: 49152,
                    txtRecord: [:]
                ),
                DiscoveredService(
                    serviceType: .mrp,
                    name: "Bedroom",
                    addresses: ["192.168.1.11", "fe80::2%en0"],
                    port: 49152,
                    txtRecord: [:]
                ),
            ]

            XCTAssertEqual(ATVScanner.configurations(from: services).count, 2)
        }

        func testOrderedAddressesPutsIPv4FirstAndDeduplicates() {
            XCTAssertEqual(
                ATVScanner.orderedAddresses(["fe80::1%en0", "192.168.1.10", "fe80::1%en0", ""]),
                ["192.168.1.10", "fe80::1%en0"]
            )
        }

        func testBonjourResolverCarriesEveryAddress() async throws {
            let output = await resolveBonjourEndpoint(
                result: .success(
                    ATVScanner.ResolvedBonjourService(
                        addresses: ["192.168.1.10", "fe80::1%en0"],
                        port: 49153,
                        txtRecord: ["rpMRtID": "id"]
                    )
                )
            )

            XCTAssertEqual(output.service?.addresses, ["192.168.1.10", "fe80::1%en0"])
            XCTAssertEqual(output.service?.host, "192.168.1.10")
        }

        private func resolveBonjourEndpoint(
            metadataTXTRecord: [String: String] = [:],
            result: Result<ATVScanner.ResolvedBonjourService, Error>
        ) async -> ATVScanner.BonjourResolutionOutput {
            await withCheckedContinuation { continuation in
                ATVScanner.resolveBonjourEndpoint(
                    ATVScanner.BonjourServiceEndpoint(
                        name: "Living Room",
                        type: "_companion-link._tcp",
                        domain: "local."
                    ),
                    serviceType: .companion,
                    metadataTXTRecord: metadataTXTRecord,
                    resolver: FakeBonjourResolver(result: result)
                ) { output in
                    continuation.resume(returning: output)
                }
            }
        }
    }

    private final class FakeBonjourResolver: ATVScanner.BonjourServiceResolving, @unchecked Sendable {
        typealias Completion =
            @Sendable (Result<ATVScanner.ResolvedBonjourService, Error>) -> Void

        let result: Result<ATVScanner.ResolvedBonjourService, Error>

        init(result: Result<ATVScanner.ResolvedBonjourService, Error>) {
            self.result = result
        }

        func resolve(completion: @escaping Completion) {
            completion(result)
        }

        func cancel() {}
    }

    private struct FakeBonjourError: Error, CustomStringConvertible {
        let description = "fake resolver failure"
    }
#endif
