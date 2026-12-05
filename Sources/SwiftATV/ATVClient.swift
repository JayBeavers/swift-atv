import Foundation

/// Default timeout for protocol request/response exchanges.
public let defaultProtocolRequestTimeout: TimeInterval = 5.0

/// Connection setup strategy.
public enum ConnectStrategy: Sendable, Hashable {
    /// Return after the first usable protocol connects.
    case firstUsable
    /// Attempt every allowed protocol and return when at least one connects.
    case allAllowed
}

/// Options controlling protocol selection and request deadlines during connection.
public struct ConnectOptions: Sendable, Hashable {
    public static let defaultProtocolOrder: [ATVProtocol] = [.mrp, .airPlay, .companion]

    /// Protocols to attempt and use for facade routing, in preference order.
    public var protocols: [ATVProtocol]
    /// Whether to return after one connection or attach every usable protocol.
    public var strategy: ConnectStrategy
    /// Timeout used by protocol setup TCP connects and setup request/response exchanges.
    public var requestTimeout: TimeInterval
    /// Timeout used by post-connect protocol request/response exchanges.
    public var runtimeRequestTimeout: TimeInterval

    public init(
        protocols: [ATVProtocol] = ConnectOptions.defaultProtocolOrder,
        strategy: ConnectStrategy = .firstUsable,
        requestTimeout: TimeInterval = defaultProtocolRequestTimeout,
        runtimeRequestTimeout: TimeInterval = defaultProtocolRequestTimeout
    ) {
        self.protocols = protocols
        self.strategy = strategy
        self.requestTimeout = requestTimeout
        self.runtimeRequestTimeout = runtimeRequestTimeout
    }
}

/// Source of credentials used for one protocol connection attempt.
public enum ConnectCredentialSource: Sendable, Hashable {
    /// The protocol path did not require credentials.
    case notRequired
    /// No credentials were available.
    case none
    /// Credentials came from saved settings for the associated protocol.
    case settings(ATVProtocol)
    /// Credentials came from the discovered service for the associated protocol.
    case service(ATVProtocol)
}

/// One protocol setup attempt made during connection.
public struct ConnectAttempt: Sendable {
    public let `protocol`: ATVProtocol
    public let port: Int
    public let serviceIdentifier: String?
    public let isDerivedAirPlayTunnel: Bool
    public let credentialSource: ConnectCredentialSource
    public let preflightStatus: ServiceConnectabilityStatus?
    public let preflightDiagnostic: String?
    public let error: ATVError?

    public init(
        protocol: ATVProtocol,
        port: Int,
        serviceIdentifier: String? = nil,
        isDerivedAirPlayTunnel: Bool = false,
        credentialSource: ConnectCredentialSource = .none,
        preflightStatus: ServiceConnectabilityStatus? = nil,
        preflightDiagnostic: String? = nil,
        error: ATVError? = nil
    ) {
        self.protocol = `protocol`
        self.port = port
        self.serviceIdentifier = serviceIdentifier
        self.isDerivedAirPlayTunnel = isDerivedAirPlayTunnel
        self.credentialSource = credentialSource
        self.preflightStatus = preflightStatus
        self.preflightDiagnostic = preflightDiagnostic
        self.error = error
    }

    public var succeeded: Bool { error == nil }
}

/// Optional setup diagnostic associated with a connected protocol.
public struct ProtocolSetupDiagnostic: Sendable, Hashable {
    public let `protocol`: ATVProtocol
    public let capability: Capability
    public let info: CapabilityInfo

    public init(protocol: ATVProtocol, capability: Capability, info: CapabilityInfo) {
        self.protocol = `protocol`
        self.capability = capability
        self.info = info
    }
}

/// Result metadata returned by ``ATVClient/connect(_:options:settings:)``.
public struct ConnectResult: Sendable {
    public let device: any AppleTVDevice
    public let primaryProtocol: ATVProtocol
    public let activeProtocols: [ATVProtocol]
    public let attempts: [ConnectAttempt]
    public let setupDiagnostics: [ProtocolSetupDiagnostic]

    public init(
        device: any AppleTVDevice,
        primaryProtocol: ATVProtocol,
        activeProtocols: [ATVProtocol],
        attempts: [ConnectAttempt],
        setupDiagnostics: [ProtocolSetupDiagnostic] = []
    ) {
        self.device = device
        self.primaryProtocol = primaryProtocol
        self.activeProtocols = activeProtocols
        self.attempts = attempts
        self.setupDiagnostics = setupDiagnostics
    }
}

/// High-level client entry points for discovering, pairing, and connecting to Apple TV devices.
///
/// Port of the Python pyatv library to idiomatic Swift.
/// Supports device discovery, pairing, and remote control via
/// MRP, AirPlay, and Companion protocols.
public enum ATVClient {

    /// Library version.
    public static let version = "0.4.0"

    fileprivate static let connectProtocolPriority = ConnectOptions.defaultProtocolOrder

    internal typealias ProtocolSetupOverride =
        @Sendable (
            FacadeAppleTV,
            ServiceInfo,
            HAPCredentials?
        ) async throws -> Void

    internal struct AirPlayTunnelCredentialResolution: Sendable {
        var candidates: [HAPCredentials]
        var source: ConnectCredentialSource
    }

    internal struct CredentialResolution: Sendable {
        var credentials: HAPCredentials?
        var source: ConnectCredentialSource
    }

    private final class ProtocolSetupOverrideStore: @unchecked Sendable {
        private let lock = NSLock()
        private var override: ProtocolSetupOverride?

        func get() -> ProtocolSetupOverride? {
            lock.withLock { override }
        }

        func set(_ override: ProtocolSetupOverride?) {
            lock.withLock {
                self.override = override
            }
        }
    }

    private static let protocolSetupOverrideStore = ProtocolSetupOverrideStore()

    internal static func withProtocolSetupOverride<T>(
        _ override: @escaping ProtocolSetupOverride,
        operation: () async throws -> T
    ) async rethrows -> T {
        protocolSetupOverrideStore.set(override)
        defer { protocolSetupOverrideStore.set(nil) }
        return try await operation()
    }

    #if canImport(Network)
        /// Scan the local network for Apple TV devices.
        ///
        /// Uses Bonjour/mDNS to discover Apple TV, HomePod, and AirPlay devices
        /// on the local network. Sleep-proxy discovery is included even when a
        /// protocol filter is supplied so sleeping devices can be marked.
        ///
        /// - Parameters:
        ///   - timeout: Maximum time to scan in seconds. Default is 5.
        ///   - identifiers: Optional set of device identifiers to filter by.
        ///   - protocols: Optional set of protocols to scan for.
        /// - Returns: Array of discovered device configurations.
        ///
        /// ```swift
        /// let devices = try await ATVClient.scan()
        /// for device in devices {
        ///     print("\(device.name) at \(device.address)")
        /// }
        /// ```
        public static func scan(
            timeout: TimeInterval = 5.0,
            identifiers: Set<String>? = nil,
            protocols: Set<ATVProtocol>? = nil
        ) async throws(ATVError) -> [AppleTVConfiguration] {
            try await ATVScanner.scan(
                timeout: timeout,
                identifiers: identifiers,
                protocols: protocols
            )
        }

        /// Scan the local network for Apple TV devices and return non-fatal diagnostics.
        ///
        /// This method preserves discovered devices even when one Bonjour
        /// browser or resolver reports a recoverable failure. Use
        /// ``scan(timeout:identifiers:protocols:)`` when you only need device
        /// configurations. Sleep-proxy discovery is included even when a
        /// protocol filter is supplied so sleeping devices can be marked.
        ///
        /// - Parameters:
        ///   - timeout: Maximum time to scan in seconds. Default is 5.
        ///   - identifiers: Optional set of device identifiers to filter by.
        ///   - protocols: Optional set of protocols to scan for.
        /// - Returns: Discovered device configurations plus scan diagnostics.
        public static func scanWithDiagnostics(
            timeout: TimeInterval = 5.0,
            identifiers: Set<String>? = nil,
            protocols: Set<ATVProtocol>? = nil
        ) async throws(ATVError) -> ATVScanResult {
            try await ATVScanner.scanWithDiagnostics(
                timeout: timeout,
                identifiers: identifiers,
                protocols: protocols
            )
        }

        /// Continuously browse for Apple TV devices and report presence changes.
        ///
        /// Emits ``PresenceEvent/appeared(_:)`` when a device is first seen,
        /// ``PresenceEvent/updated(_:previous:)`` when its TXT records, addresses,
        /// services or deep-sleep state change, and ``PresenceEvent/disappeared(_:)``
        /// once all its services stay gone for `disappearanceDelay` seconds.
        /// Devices merge by the same rules as ``scan(timeout:identifiers:protocols:)``.
        /// Each endpoint resolves once, and again when its TXT record changes.
        /// Browsing stops when the consuming task is cancelled.
        ///
        /// ```swift
        /// for await event in ATVClient.watch() {
        ///     if case .appeared(let device) = event {
        ///         print("\(device.name) at \(device.address)")
        ///     }
        /// }
        /// ```
        ///
        /// - Parameters:
        ///   - identifiers: Optional set of device identifiers to filter by.
        ///   - protocols: Optional set of protocols to browse for.
        ///   - disappearanceDelay: Seconds to wait before reporting a device gone.
        /// - Returns: A stream of presence events.
        public static func watch(
            identifiers: Set<String>? = nil,
            protocols: Set<ATVProtocol>? = nil,
            disappearanceDelay: TimeInterval = ATVScanner.defaultDisappearanceDelay
        ) -> AsyncStream<PresenceEvent> {
            ATVScanner.watch(
                identifiers: identifiers,
                protocols: protocols,
                disappearanceDelay: disappearanceDelay
            )
        }

        /// Wake an Apple TV from deep sleep and wait until it accepts connections.
        ///
        /// Each round, about every two seconds, sends unicast and multicast mDNS
        /// ANY queries for the device's service instances (with the unicast-response
        /// bit, as pyatv queries sleeping devices), a Wake-on-LAN magic packet when
        /// ``DeviceInfo/macAddress`` is known, and TCP connection attempts to the
        /// device's service ports. A connection attempt to a port the Bonjour Sleep
        /// Proxy holds for the device makes the proxy wake it, as when an iOS device
        /// reaches a sleeping Apple TV. The call returns once one attempt connects.
        /// A presence watcher runs meanwhile, so a device that comes back on a new
        /// address is followed and its refreshed configuration returned.
        ///
        /// - Parameters:
        ///   - configuration: The device to wake, typically one a scan marked
        ///     ``AppleTVConfiguration/deepSleep``. Needs an address or a MAC address.
        ///   - timeout: Seconds to keep trying. Default is 15.
        /// - Returns: The device's latest configuration, with `deepSleep` cleared.
        /// - Throws: ``ATVError/operationTimeout(_:)`` if the device does not wake in
        ///   time, ``ATVError/operationCancelled(_:)`` on task cancellation, or
        ///   ``ATVError/invalidConfig(_:)`` for an unusable configuration or timeout.
        public static func wake(
            _ configuration: AppleTVConfiguration,
            timeout: TimeInterval = 15
        ) async throws(ATVError) -> AppleTVConfiguration {
            try await DeviceWaker(
                transport: SocketWakeTransport(),
                presence: { ATVScanner.watch() }
            ).wake(configuration, timeout: timeout)
        }
    #endif

    /// Connect to an Apple TV device and return protocol setup metadata.
    ///
    /// Services are attempted in ``ConnectOptions/protocols`` order. With
    /// ``ConnectStrategy/firstUsable`` the method returns after the first
    /// successful protocol. With ``ConnectStrategy/allAllowed`` it continues
    /// attaching lower-priority protocols and returns if at least one protocol
    /// connects. When only Companion is discovered but reusable HAP credentials
    /// exist, the AirPlay MRP tunnel may be attempted on the default AirPlay
    /// port. If all attempts fail, the thrown `.connectionFailed` contains
    /// the failed protocols and their underlying errors. A strict
    /// single-protocol request throws that protocol's underlying setup error
    /// directly.
    ///
    /// - Parameters:
    ///   - config: Device configuration obtained from scanning or manually created.
    ///   - options: Protocol order, setup strategy, and setup/runtime request timeouts.
    ///   - settings: Optional settings containing saved protocol credentials.
    /// - Returns: Connected device plus protocol setup metadata.
    public static func connect(
        _ config: AppleTVConfiguration,
        options: ConnectOptions = ConnectOptions(),
        settings: ATVSettings? = nil
    ) async throws(ATVError) -> ConnectResult {
        let deviceSettings = settings ?? ATVSettings()
        _ = try timeoutNanoseconds(from: options.requestTimeout, parameterName: "options.requestTimeout")
        _ = try timeoutNanoseconds(
            from: options.runtimeRequestTimeout,
            parameterName: "options.runtimeRequestTimeout"
        )
        let requestedProtocols = deduplicated(options.protocols)
        guard !requestedProtocols.isEmpty else {
            throw ATVError.invalidConfig("options.protocols must contain at least one protocol")
        }

        let availableServices = enabledServicesForConnect(
            from: config,
            requestedProtocols: requestedProtocols,
            settings: deviceSettings
        )

        guard !availableServices.isEmpty else {
            throw ATVError.noService("No enabled services in configuration")
        }

        let selectedServices = requestedProtocols.flatMap { requestedProtocol in
            availableServices.filter { service in service.protocol == requestedProtocol }
        }

        guard !selectedServices.isEmpty else {
            let requested = requestedProtocols.map(\.description).joined(separator: ", ")
            throw ATVError.noService("No enabled requested services in configuration: \(requested)")
        }

        try validateClientIdentity(settings: deviceSettings, for: config)

        let prioritizedServices = selectedServices.prioritizedForConnect(order: requestedProtocols)
        let facade = FacadeAppleTV(
            configuration: config,
            settings: deviceSettings,
            protocolPriority: requestedProtocols
        )

        var failedAttempts: [ConnectionAttemptError] = []
        var attempts: [ConnectAttempt] = []
        var connectedAnyProtocol = false

        for service in prioritizedServices {
            let preflight = config.connectability(for: service, settings: deviceSettings)
            var credentialSource = ConnectCredentialSource.none
            do {
                let credentials: HAPCredentials?
                var airPlayCredentialResolution: AirPlayTunnelCredentialResolution?
                if service.protocol == .airPlay {
                    let resolution = try resolvedAirPlayTunnelCredentials(
                        for: service,
                        configuration: config,
                        settings: deviceSettings
                    )
                    let candidates = resolution.candidates
                    let isSupported = AirPlaySupport.supportsRemoteControlTunnel(
                        service: service,
                        credentials: candidates.first,
                        settings: deviceSettings
                    )
                    guard isSupported else {
                        throw ATVError.notSupported("AirPlay MRP tunnel is not supported by this service")
                    }
                    credentials = candidates.first
                    credentialSource = resolution.source
                    airPlayCredentialResolution = resolution
                } else {
                    let resolution = try resolvedCredentialsWithSource(
                        for: service,
                        settings: deviceSettings
                    )
                    credentials = resolution.credentials
                    credentialSource = resolution.source
                    if service.protocol == .companion, credentials == nil {
                        credentialSource = .none
                        throw ATVError.noCredentials("Companion requires pairing credentials")
                    }
                    if service.pairingRequirement == .mandatory, credentials == nil {
                        credentialSource = .none
                        throw ATVError.noCredentials(
                            "\(service.protocol) service requires pairing credentials"
                        )
                    }
                }
                if let airPlayCredentialResolution {
                    try await setupAirPlayProtocol(
                        facade,
                        service: service,
                        credentialCandidates: airPlayCredentialResolution.candidates,
                        requestTimeout: options.requestTimeout,
                        runtimeRequestTimeout: options.runtimeRequestTimeout
                    )
                } else {
                    try await setupProtocol(
                        facade,
                        service: service,
                        credentials: credentials,
                        requestTimeout: options.requestTimeout,
                        runtimeRequestTimeout: options.runtimeRequestTimeout
                    )
                }
                attempts.append(
                    connectAttempt(
                        service: service,
                        credentialSource: credentialSource,
                        preflight: preflight
                    )
                )
                connectedAnyProtocol = true
                if options.strategy == .firstUsable {
                    return try connectResult(facade: facade, attempts: attempts)
                }
            } catch let error as ATVError {
                failedAttempts.append(
                    connectionAttemptError(
                        service: service,
                        credentialSource: credentialSource,
                        preflight: preflight,
                        error: error
                    )
                )
                attempts.append(
                    connectAttempt(
                        service: service,
                        credentialSource: credentialSource,
                        preflight: preflight,
                        error: error
                    )
                )
            } catch {
                let wrapped = ATVError.wrap(error)
                failedAttempts.append(
                    connectionAttemptError(
                        service: service,
                        credentialSource: credentialSource,
                        preflight: preflight,
                        error: wrapped
                    )
                )
                attempts.append(
                    connectAttempt(
                        service: service,
                        credentialSource: credentialSource,
                        preflight: preflight,
                        error: wrapped
                    )
                )
            }
        }

        if connectedAnyProtocol {
            return try connectResult(facade: facade, attempts: attempts)
        }

        await facade.close()
        if requestedProtocols.count == 1, failedAttempts.count == 1 {
            throw failedAttempts[0].error
        }
        throw ATVError.connectionFailed(message: "No usable protocol connected", attempts: failedAttempts)
    }

    /// Pair with an Apple TV device.
    ///
    /// Initiates the pairing process for a specific protocol.
    ///
    /// Pairing is only opened for services whose pairing requirement is
    /// `.optional` or `.mandatory`; disabled, unsupported, and not-needed
    /// services fail before any network connection is opened.
    ///
    /// - Parameters:
    ///   - config: Device configuration.
    ///   - protocol: Protocol to pair with.
    /// - Returns: A pairing handler to complete the pairing process.
    public static func pair(
        _ config: AppleTVConfiguration,
        protocol: ATVProtocol
    ) async throws(ATVError) -> any PairingHandler {
        try await pair(config, protocol: `protocol`, settings: nil)
    }

    /// Pair with an Apple TV device using explicit settings.
    ///
    /// This overload is useful for protocol-specific pairing options, such as
    /// forcing AirPlay 2 pairing for manually constructed configurations, and
    /// for setting the local client identity shown in Apple TV pairing records.
    ///
    /// - Parameters:
    ///   - config: Device configuration.
    ///   - protocol: Protocol to pair with.
    ///   - settings: Optional settings used for protocol-specific pairing options.
    /// - Returns: A pairing handler to complete the pairing process.
    public static func pair(
        _ config: AppleTVConfiguration,
        protocol: ATVProtocol,
        settings: ATVSettings? = nil
    ) async throws(ATVError) -> any PairingHandler {
        let deviceSettings = settings ?? ATVSettings()
        guard let service = config.service(for: `protocol`) else {
            throw ATVError.noService("No \(`protocol`) service found")
        }
        guard service.enabled else {
            throw ATVError.noService("No enabled \(`protocol`) service found")
        }
        try validatePairingService(service)
        try validateClientIdentity(settings: deviceSettings, for: config)

        switch `protocol` {
        case .companion:
            return try await CompanionPairingHandler.create(
                config: config,
                service: service,
                settings: deviceSettings
            )
        case .mrp:
            return try await MRPPairingHandler.create(
                config: config,
                service: service,
                settings: deviceSettings
            )
        case .airPlay, .raop:
            return try await AirPlayPairingHandler.create(
                config: config,
                service: service,
                settings: deviceSettings
            )
        }
    }

    private static func setupProtocol(
        _ facade: FacadeAppleTV,
        service: ServiceInfo,
        credentials: HAPCredentials?,
        requestTimeout: TimeInterval,
        runtimeRequestTimeout: TimeInterval
    ) async throws(ATVError) {
        if let override = protocolSetupOverrideStore.get() {
            do {
                try await override(facade, service, credentials)
            } catch let error as ATVError {
                throw error
            } catch {
                throw ATVError.wrap(error)
            }
            return
        }
        try await facade.setupProtocol(
            service,
            credentials: credentials,
            requestTimeout: requestTimeout,
            runtimeRequestTimeout: runtimeRequestTimeout
        )
    }

    private static func setupAirPlayProtocol(
        _ facade: FacadeAppleTV,
        service: ServiceInfo,
        credentialCandidates: [HAPCredentials],
        requestTimeout: TimeInterval,
        runtimeRequestTimeout: TimeInterval
    ) async throws(ATVError) {
        if let override = protocolSetupOverrideStore.get() {
            do {
                try await override(facade, service, credentialCandidates.first)
            } catch let error as ATVError {
                throw error
            } catch {
                throw ATVError.wrap(error)
            }
            return
        }
        try await facade.setupAirPlayMRPTunnel(
            service,
            credentialCandidates: credentialCandidates,
            requestTimeout: requestTimeout,
            runtimeRequestTimeout: runtimeRequestTimeout
        )
    }

    private static func connectResult(
        facade: FacadeAppleTV,
        attempts: [ConnectAttempt]
    ) throws(ATVError) -> ConnectResult {
        guard let primaryProtocol = facade.connectedPrimaryProtocol else {
            throw ATVError.connectionFailed(message: "Protocol setup completed without active protocols")
        }
        return ConnectResult(
            device: facade,
            primaryProtocol: primaryProtocol,
            activeProtocols: facade.connectedActiveProtocols,
            attempts: attempts,
            setupDiagnostics: facade.protocolSetupDiagnostics
        )
    }

    private static func connectAttempt(
        service: ServiceInfo,
        credentialSource: ConnectCredentialSource,
        preflight: ServiceConnectability,
        error: ATVError? = nil
    ) -> ConnectAttempt {
        ConnectAttempt(
            protocol: service.protocol,
            port: service.port,
            serviceIdentifier: service.identifier,
            isDerivedAirPlayTunnel: AirPlaySupport.isCompanionDerivedService(service),
            credentialSource: credentialSource,
            preflightStatus: preflight.status,
            preflightDiagnostic: preflight.diagnostic,
            error: error
        )
    }

    private static func connectionAttemptError(
        service: ServiceInfo,
        credentialSource: ConnectCredentialSource,
        preflight: ServiceConnectability,
        error: ATVError
    ) -> ConnectionAttemptError {
        ConnectionAttemptError(
            protocol: service.protocol,
            port: service.port,
            serviceIdentifier: service.identifier,
            isDerivedAirPlayTunnel: AirPlaySupport.isCompanionDerivedService(service),
            credentialSource: credentialSource,
            preflightStatus: preflight.status,
            preflightDiagnostic: preflight.diagnostic,
            error: error
        )
    }

    internal static func resolvedCredentials(
        for service: ServiceInfo,
        settings: ATVSettings
    ) throws(ATVError) -> HAPCredentials? {
        try resolvedCredentialsWithSource(for: service, settings: settings).credentials
    }

    internal static func resolvedCredentialsWithSource(
        for service: ServiceInfo,
        settings: ATVSettings
    ) throws(ATVError) -> CredentialResolution {
        let source: ConnectCredentialSource
        let serialized: String?
        if let settingsCredentials = settings.credentials(for: service.protocol) {
            source = .settings(service.protocol)
            serialized = settingsCredentials
        } else if let serviceCredentials = service.credentials {
            source = .service(service.protocol)
            serialized = serviceCredentials
        } else {
            return CredentialResolution(credentials: nil, source: .notRequired)
        }

        guard let serialized else {
            return CredentialResolution(credentials: nil, source: .notRequired)
        }
        guard !serialized.isEmpty else {
            throw ATVError.invalidCredentials("Empty \(service.protocol) credentials")
        }
        do {
            let credentials = try HAPCredentials.parse(serialized)
            guard credentials.authenticationType == .hap else {
                throw ATVError.invalidCredentials("\(service.protocol) requires reusable HAP credentials")
            }
            return CredentialResolution(
                credentials: credentials,
                source: source
            )
        } catch {
            throw ATVError.invalidCredentials(
                "Invalid \(service.protocol) credentials: \(String(describing: error))"
            )
        }
    }

    internal static func resolvedAirPlayTunnelCredentialCandidates(
        for service: ServiceInfo,
        configuration: AppleTVConfiguration,
        settings: ATVSettings
    ) throws(ATVError) -> [HAPCredentials] {
        try resolvedAirPlayTunnelCredentials(
            for: service,
            configuration: configuration,
            settings: settings
        ).candidates
    }

    internal static func resolvedAirPlayTunnelCredentials(
        for service: ServiceInfo,
        configuration: AppleTVConfiguration,
        settings: ATVSettings
    ) throws(ATVError) -> AirPlayTunnelCredentialResolution {
        var serializedValues: [(value: String, source: ConnectCredentialSource)] = []
        func append(_ value: String?, source: ConnectCredentialSource) {
            guard let value,
                !serializedValues.contains(where: { $0.value == value })
            else { return }
            serializedValues.append((value, source))
        }

        let serviceCredentialSource: ConnectCredentialSource =
            AirPlaySupport.isCompanionDerivedService(service) ? .service(.companion) : .service(.airPlay)

        append(settings.protocols.airplay.credentials, source: .settings(.airPlay))
        append(service.credentials, source: serviceCredentialSource)
        append(settings.protocols.companion.credentials, source: .settings(.companion))
        append(configuration.service(for: .companion)?.credentials, source: .service(.companion))

        var candidates: [HAPCredentials] = []
        var firstSource: ConnectCredentialSource?
        var firstParseError: ATVError?
        for item in serializedValues {
            guard !item.value.isEmpty else {
                firstParseError = firstParseError ?? .invalidCredentials("Empty AirPlay tunnel credentials")
                continue
            }
            do {
                let credentials = try HAPCredentials.parse(item.value)
                guard credentials.authenticationType == .hap else {
                    firstParseError =
                        firstParseError
                        ?? .noCredentials("AirPlay MRP tunnel requires reusable HAP credentials")
                    continue
                }
                candidates.append(credentials)
                firstSource = firstSource ?? item.source
            } catch let err as ATVError {
                firstParseError = firstParseError ?? err
            } catch {
                firstParseError = firstParseError ?? ATVError.wrap(error)
            }
        }

        if !candidates.isEmpty {
            return AirPlayTunnelCredentialResolution(
                candidates: candidates,
                source: firstSource ?? .notRequired
            )
        }
        if let firstParseError {
            throw firstParseError
        }
        throw ATVError.noCredentials("AirPlay MRP tunnel requires AirPlay or Companion HAP credentials")
    }

    internal static func enabledServicesForConnect(
        from configuration: AppleTVConfiguration,
        requestedProtocols: [ATVProtocol],
        settings: ATVSettings
    ) -> [ServiceInfo] {
        var services = configuration.services.filter(\.enabled)
        if let derivedAirPlay = companionDerivedAirPlayServiceIfAvailable(
            from: configuration,
            requestedProtocols: requestedProtocols,
            settings: settings
        ) {
            services.append(derivedAirPlay)
        }
        return services
    }

    internal static func companionDerivedAirPlayServiceIfAvailable(
        from configuration: AppleTVConfiguration,
        requestedProtocols: [ATVProtocol],
        settings: ATVSettings
    ) -> ServiceInfo? {
        let enabledServices = configuration.services.filter(\.enabled)
        guard
            requestedProtocols.contains(.airPlay),
            settings.protocols.airplay.mrpTunnelMode != .disable,
            !configuration.services.contains(where: { $0.protocol == .airPlay }),
            let companion = enabledServices.first(where: { $0.protocol == .companion }),
            hasAirPlayTunnelCredentialCandidate(settings: settings, companionService: companion)
        else {
            return nil
        }

        let derivedAirPlay = companionDerivedAirPlayService(
            from: companion,
            configuration: configuration
        )
        guard
            settings.protocols.airplay.mrpTunnelMode == .force
                || AirPlaySupport.isAppleTVService(derivedAirPlay)
        else {
            return nil
        }

        return derivedAirPlay
    }

    private static func companionDerivedAirPlayService(
        from companion: ServiceInfo,
        configuration: AppleTVConfiguration
    ) -> ServiceInfo {
        var properties = companion.properties
        properties[AirPlaySupport.companionDerivedServiceProperty] = "true"

        if AirPlaySupport.property(properties, keys: ["model", "am", "rpMd"]) == nil,
            let model = configuration.deviceInfo.modelString
        {
            properties["model"] = model
        }
        if AirPlaySupport.property(properties, keys: ["osvers", "rpVr"]) == nil,
            let version = configuration.deviceInfo.version
        {
            properties["osvers"] = version
        }

        return ServiceInfo(
            protocol: .airPlay,
            port: ServiceInfo.defaultAirPlayPort,
            identifier: companion.identifier ?? configuration.mainIdentifier,
            credentials: companion.credentials,
            enabled: true,
            properties: properties,
            pairingRequirement: .notNeeded
        )
    }

    private static func hasAirPlayTunnelCredentialCandidate(
        settings: ATVSettings,
        companionService: ServiceInfo
    ) -> Bool {
        [
            settings.protocols.airplay.credentials,
            settings.protocols.companion.credentials,
            companionService.credentials,
        ].contains { candidate in
            guard let candidate else { return false }
            guard !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let credentials = try? HAPCredentials.parse(candidate)
            else {
                return false
            }
            return credentials.authenticationType == .hap
        }
    }

    internal static func validateClientIdentity(
        settings: ATVSettings,
        for configuration: AppleTVConfiguration
    ) throws(ATVError) {
        var targetIdentifiers = configuration.allIdentifiers
        if let macAddress = configuration.deviceInfo.macAddress {
            targetIdentifiers.insert(macAddress)
        }
        guard !targetIdentifiers.isEmpty else { return }

        let identity = settings.clientIdentity
        let clientValues: [(field: String, value: String)] = [
            ("clientIdentity.deviceID", identity.deviceID),
            ("clientIdentity.macAddress", identity.macAddress),
            ("clientIdentity.pairingIdentifier", identity.pairingIdentifier),
            ("clientIdentity.rapportIdentifier", identity.rapportIdentifier),
        ]

        for clientValue in clientValues {
            for targetIdentifier in targetIdentifiers
            where identifiersCollide(clientValue.value, targetIdentifier) {
                throw ATVError.settingsError(
                    "\(clientValue.field) must identify the local controller, but matches target device identifier \(targetIdentifier)"
                )
            }
        }
    }

    internal static func validatePairingService(_ service: ServiceInfo) throws(ATVError) {
        switch service.pairingRequirement {
        case .mandatory, .optional:
            return
        case .notNeeded where service.protocol == .airPlay:
            return
        case .disabled:
            throw ATVError.pairingFailed("Pairing is disabled for \(service.protocol)")
        case .unsupported:
            throw ATVError.notSupported("Pairing is not supported for \(service.protocol)")
        case .notNeeded:
            throw ATVError.notSupported("Pairing is not needed for \(service.protocol)")
        }
    }

    private static func identifiersCollide(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        if let lhsMac = normalizedMAC(lhs), let rhsMac = normalizedMAC(rhs) {
            return lhsMac == rhsMac
        }
        return false
    }

    private static func normalizedMAC(_ value: String) -> String? {
        var hex = ""
        for scalar in value.unicodeScalars {
            if CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains(scalar) {
                hex.unicodeScalars.append(UnicodeScalar(scalar.value)!)
            } else if scalar == ":" || scalar == "-" {
                continue
            } else {
                return nil
            }
        }
        return hex.count == 12 ? hex.lowercased() : nil
    }

    private static func deduplicated(_ protocols: [ATVProtocol]) -> [ATVProtocol] {
        var seen = Set<ATVProtocol>()
        var result: [ATVProtocol] = []
        for `protocol` in protocols where seen.insert(`protocol`).inserted {
            result.append(`protocol`)
        }
        return result
    }
}

extension ATVProtocol {
    fileprivate var connectPriority: Int {
        ATVClient.connectProtocolPriority.firstIndex(of: self) ?? Int.max
    }
}

extension Array where Element == ServiceInfo {
    fileprivate func prioritizedForConnect(order: [ATVProtocol]) -> [ServiceInfo] {
        enumerated()
            .sorted { lhs, rhs in
                let lhsPriority =
                    order.firstIndex(of: lhs.element.protocol)
                    ?? lhs.element.protocol.connectPriority
                let rhsPriority =
                    order.firstIndex(of: rhs.element.protocol)
                    ?? rhs.element.protocol.connectPriority
                if lhsPriority != rhsPriority {
                    return lhsPriority < rhsPriority
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
