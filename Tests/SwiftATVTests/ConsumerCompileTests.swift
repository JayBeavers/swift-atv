import Foundation
import SwiftATV
import XCTest

final class ConsumerCompileTests: XCTestCase {
    func testModuleQualifiedTypesCompileAlongsideFacadeName() {
        let protocolName: SwiftATV.ATVProtocol = .mrp
        let service = SwiftATV.ServiceInfo(
            protocol: protocolName,
            port: SwiftATV.ServiceInfo.defaultMRPPort
        )
        let config = SwiftATV.AppleTVConfiguration(
            address: "127.0.0.1",
            name: "Living Room",
            services: [service]
        )
        let identity = SwiftATV.ClientIdentitySettings(name: "Clicker")
        let settings = SwiftATV.ATVSettings(clientIdentity: identity)

        XCTAssertFalse(ATVClient.version.isEmpty)
        XCTAssertNotNil(
            ATVClient.version.range(
                of: #"^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$"#,
                options: .regularExpression
            )
        )
        XCTAssertEqual(config.service(for: protocolName)?.port, SwiftATV.ServiceInfo.defaultMRPPort)
        XCTAssertNil(settings.credentials(for: protocolName))
        XCTAssertEqual(settings.clientIdentity.name, "Clicker")
    }

    func testCapabilityTypesCompileForConsumers() {
        let capability: SwiftATV.Capability = .mediaCommand(.play)
        let info = SwiftATV.CapabilityInfo(state: .available)
        let options = SwiftATV.MediaCommandOptions(skipInterval: 15)
        let commandInfo = SwiftATV.MediaCommandInfo(
            state: .available,
            preferredIntervals: [15, 30],
            localizedTitle: "Skip"
        )

        XCTAssertEqual(capability.identifier, "mediaCommand.play")
        XCTAssertEqual(info.state, .available)
        XCTAssertEqual(options.skipInterval, 15)
        XCTAssertEqual(commandInfo.preferredIntervals, [15, 30])
    }

    func testFacadeFunctionReferencesCompileForConsumers() {
        let connect:
            (
                SwiftATV.AppleTVConfiguration,
                SwiftATV.ConnectOptions,
                SwiftATV.ATVSettings?
            ) async throws(SwiftATV.ATVError) -> SwiftATV.ConnectResult = ATVClient.connect
        let pair:
            (
                SwiftATV.AppleTVConfiguration,
                SwiftATV.ATVProtocol
            ) async throws(SwiftATV.ATVError) -> any SwiftATV.PairingHandler = ATVClient.pair

        _ = connect
        _ = pair
    }

    func testConnectMetadataAndSettingsVaultTypesCompileForConsumers() {
        let options = SwiftATV.ConnectOptions(
            protocols: [.companion, .mrp],
            strategy: .allAllowed,
            requestTimeout: 3,
            runtimeRequestTimeout: 8
        )
        let credentialSource: SwiftATV.ConnectCredentialSource = .settings(.companion)
        let attempt = SwiftATV.ConnectAttempt(
            protocol: .airPlay,
            port: SwiftATV.ServiceInfo.defaultAirPlayPort,
            serviceIdentifier: "service-id",
            isDerivedAirPlayTunnel: true,
            credentialSource: credentialSource,
            preflightStatus: .connectable,
            preflightDiagnostic: nil
        )
        let attemptError = SwiftATV.ConnectionAttemptError(
            protocol: .airPlay,
            port: SwiftATV.ServiceInfo.defaultAirPlayPort,
            serviceIdentifier: attempt.serviceIdentifier,
            isDerivedAirPlayTunnel: attempt.isDerivedAirPlayTunnel,
            credentialSource: attempt.credentialSource,
            preflightStatus: attempt.preflightStatus,
            preflightDiagnostic: attempt.preflightDiagnostic,
            error: .notSupported("example")
        )
        let settings = SwiftATV.ATVSettings()
        var vault = SwiftATV.ATVSettingsVault(
            records: [
                SwiftATV.ATVSettingsVaultRecord(
                    identifiers: ["service-id"],
                    settings: settings
                )
            ]
        )
        let cancelled: SwiftATV.ATVError = .operationCancelled(
            SwiftATV.TimeoutContext(protocol: .companion, operation: "request", duration: 1)
        )

        vault.saveSettings(settings, for: AppleTVConfiguration(address: "127.0.0.1", name: "Living Room"))

        XCTAssertEqual(options.protocols, [.companion, .mrp])
        XCTAssertEqual(options.runtimeRequestTimeout, 8)
        XCTAssertEqual(attempt.credentialSource, .settings(.companion))
        XCTAssertEqual(attemptError.serviceIdentifier, "service-id")
        XCTAssertEqual(vault.records.first?.identifiers, ["service-id"])
        XCTAssertNotNil(cancelled.errorDescription)
    }

    #if canImport(Network)
        func testScanFunctionReferenceCompilesForConsumers() {
            let scan:
                (
                    TimeInterval,
                    Set<String>?,
                    Set<SwiftATV.ATVProtocol>?
                ) async throws(SwiftATV.ATVError) -> [SwiftATV.AppleTVConfiguration] = ATVClient.scan
            let scanWithDiagnostics:
                (
                    TimeInterval,
                    Set<String>?,
                    Set<SwiftATV.ATVProtocol>?
                ) async throws(SwiftATV.ATVError) -> SwiftATV.ATVScanResult =
                    ATVClient.scanWithDiagnostics
            let diagnostic = SwiftATV.ATVScanDiagnostic(
                serviceType: .companion,
                kind: .browserFailed,
                message: "example"
            )
            let result = SwiftATV.ATVScanResult(devices: [], diagnostics: [diagnostic])

            _ = scan
            _ = scanWithDiagnostics
            XCTAssertEqual(result.diagnostics.first?.kind, .browserFailed)
        }

        func testWatchFunctionReferenceCompilesForConsumers() {
            let watch:
                (
                    Set<String>?,
                    Set<SwiftATV.ATVProtocol>?,
                    TimeInterval
                ) -> AsyncStream<SwiftATV.PresenceEvent> = ATVClient.watch
            let device = SwiftATV.AppleTVConfiguration(address: "192.168.1.10", name: "Living Room")
            let event = SwiftATV.PresenceEvent.updated(device, previous: device)

            let wake:
                (SwiftATV.AppleTVConfiguration, TimeInterval) async throws(SwiftATV.ATVError) ->
                    SwiftATV.AppleTVConfiguration = ATVClient.wake

            _ = watch
            _ = wake
            XCTAssertEqual(event.configuration, device)
        }
    #endif
}
