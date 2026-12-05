#if canImport(Network)
    import Foundation
    import Network

    /// A change in the set of Apple TV devices visible on the local network.
    public enum PresenceEvent: Sendable, Hashable {
        /// A device was seen for the first time, or again after it disappeared.
        case appeared(AppleTVConfiguration)
        /// A known device changed: TXT record, address, services or deep-sleep state.
        case updated(AppleTVConfiguration, previous: AppleTVConfiguration)
        /// Every service of a device stayed gone for the disappearance delay.
        case disappeared(AppleTVConfiguration)
        /// A non-fatal browse or resolve problem; watching continues.
        case diagnostic(ATVScanDiagnostic)

        /// The device the event describes, or `nil` for a diagnostic.
        public var configuration: AppleTVConfiguration? {
            switch self {
            case .appeared(let config), .updated(let config, _), .disappeared(let config):
                return config
            case .diagnostic:
                return nil
            }
        }
    }

    /// Resolved services keyed by browse endpoint, merged and diffed into presence events.
    internal struct PresenceTracker: Sendable {
        private struct Entry: Sendable {
            var service: DiscoveredService
            var order: Int
            var removedAt: TimeInterval?
        }

        let disappearanceDelay: TimeInterval
        let identifiers: Set<String>?
        private var entries: [String: Entry] = [:]
        private var nextOrder = 0
        private(set) var devices: [MergedDevice] = []

        init(disappearanceDelay: TimeInterval, identifiers: Set<String>? = nil) {
            self.disappearanceDelay = disappearanceDelay
            self.identifiers = identifiers
        }

        /// The earliest time a pending removal becomes final.
        var nextDeadline: TimeInterval? {
            entries.values.compactMap(\.removedAt).min().map { $0 + disappearanceDelay }
        }

        mutating func update(key: String, service: DiscoveredService, now: TimeInterval) -> [PresenceEvent] {
            if var entry = entries[key] {
                entry.service = service
                entry.removedAt = nil
                entries[key] = entry
            } else {
                entries[key] = Entry(service: service, order: nextOrder, removedAt: nil)
                nextOrder += 1
            }
            return expire(now: now)
        }

        /// Marks an endpoint gone; it still counts until the disappearance delay passes.
        mutating func remove(key: String, now: TimeInterval) -> [PresenceEvent] {
            guard var entry = entries[key], entry.removedAt == nil else { return [] }
            entry.removedAt = now
            entries[key] = entry
            return expire(now: now)
        }

        mutating func expire(now: TimeInterval) -> [PresenceEvent] {
            entries = entries.filter { _, entry in
                guard let removedAt = entry.removedAt else { return true }
                return now < removedAt + disappearanceDelay
            }
            let live = entries.values.sorted { $0.order < $1.order }.map(\.service)
            var current = ATVScanner.mergedDevices(from: live)
            if let identifiers {
                current = current.filter { !$0.configuration.allIdentifiers.isDisjoint(with: identifiers) }
            }
            let events = Self.diff(old: devices, new: current)
            devices = current
            return events
        }

        static func diff(old: [MergedDevice], new: [MergedDevice]) -> [PresenceEvent] {
            var unmatched = old
            var events: [PresenceEvent] = []
            for device in new {
                guard let index = matchIndex(for: device, in: unmatched) else {
                    events.append(.appeared(device.configuration))
                    continue
                }
                let previous = unmatched.remove(at: index)
                if previous != device {
                    events.append(.updated(device.configuration, previous: previous.configuration))
                }
            }
            events += unmatched.map { .disappeared($0.configuration) }
            return events
        }

        private static func matchIndex(for device: MergedDevice, in candidates: [MergedDevice]) -> Int? {
            let identifiers = device.configuration.allIdentifiers
            if !identifiers.isEmpty,
                let index = candidates.firstIndex(where: {
                    !$0.configuration.allIdentifiers.isDisjoint(with: identifiers)
                })
            {
                return index
            }
            return candidates.firstIndex { !$0.addresses.isDisjoint(with: device.addresses) }
        }
    }

    /// Turns browse changes into resolves and presence events. Thread-safe.
    internal final class PresenceWatcher: @unchecked Sendable {
        enum BrowseChange: Sendable {
            case added(key: String, endpoint: ATVScanner.BonjourServiceEndpoint, txtRecord: [String: String])
            case changed(key: String, endpoint: ATVScanner.BonjourServiceEndpoint, txtRecord: [String: String])
            case removed(key: String)
        }

        typealias ResolverFactory =
            @Sendable (ATVScanner.BonjourServiceEndpoint) -> any ATVScanner.BonjourServiceResolving

        static let maxResolveAttempts = 3
        static let resolveRetryDelay: TimeInterval = 2

        private struct Resolve {
            let generation: Int
            let resolver: any ATVScanner.BonjourServiceResolving
        }

        private let lock = NSLock()
        private var tracker: PresenceTracker
        private var resolves: [String: Resolve] = [:]
        private var generation = 0
        private var expiryTask: Task<Void, Never>?
        private var stopped = false
        private let resolverFactory: ResolverFactory
        private let now: @Sendable () -> TimeInterval
        private let emit: @Sendable (PresenceEvent) -> Void

        init(
            tracker: PresenceTracker,
            resolverFactory: @escaping ResolverFactory,
            now: @escaping @Sendable () -> TimeInterval,
            emit: @escaping @Sendable (PresenceEvent) -> Void
        ) {
            self.tracker = tracker
            self.resolverFactory = resolverFactory
            self.now = now
            self.emit = emit
        }

        func handle(_ change: BrowseChange, serviceType: BonjourServiceType) {
            switch change {
            case .added(let key, let endpoint, let txtRecord), .changed(let key, let endpoint, let txtRecord):
                resolve(
                    key: key,
                    endpoint: endpoint,
                    serviceType: serviceType,
                    txtRecord: txtRecord,
                    attempt: 1,
                    retrying: nil
                )
            case .removed(let key):
                let cancelled: (any ATVScanner.BonjourServiceResolving)? = lock.withLock {
                    guard !stopped else { return nil }
                    let resolve = resolves.removeValue(forKey: key)
                    publish(tracker.remove(key: key, now: now()))
                    return resolve?.resolver
                }
                cancelled?.cancel()
            }
        }

        func report(_ diagnostic: ATVScanDiagnostic) {
            lock.withLock {
                guard !stopped else { return }
                emit(.diagnostic(diagnostic))
            }
        }

        /// Finalizes removals whose disappearance delay has passed.
        func expireDue() {
            lock.withLock {
                guard !stopped else { return }
                publish(tracker.expire(now: now()))
            }
        }

        func stop() {
            let snapshot: ([any ATVScanner.BonjourServiceResolving], Task<Void, Never>?) = lock.withLock {
                stopped = true
                let resolvers = resolves.values.map(\.resolver)
                resolves.removeAll()
                let task = expiryTask
                expiryTask = nil
                return (resolvers, task)
            }
            snapshot.0.forEach { $0.cancel() }
            snapshot.1?.cancel()
        }

        private func resolve(
            key: String,
            endpoint: ATVScanner.BonjourServiceEndpoint,
            serviceType: BonjourServiceType,
            txtRecord: [String: String],
            attempt: Int,
            retrying: Int?
        ) {
            let resolver = resolverFactory(endpoint)
            let claim: (Int, (any ATVScanner.BonjourServiceResolving)?)? = lock.withLock {
                guard !stopped else { return nil }
                if let retrying, resolves[key]?.generation != retrying {
                    return nil
                }
                generation += 1
                let previous = resolves[key]?.resolver
                resolves[key] = Resolve(generation: generation, resolver: resolver)
                return (generation, previous)
            }
            guard let (token, previous) = claim else { return }
            previous?.cancel()

            ATVScanner.resolveBonjourEndpoint(
                endpoint,
                serviceType: serviceType,
                metadataTXTRecord: txtRecord,
                resolver: resolver
            ) { [weak self] output in
                self?.finishResolve(
                    key: key,
                    token: token,
                    output: output,
                    retry: { [weak self] in
                        self?.resolve(
                            key: key,
                            endpoint: endpoint,
                            serviceType: serviceType,
                            txtRecord: txtRecord,
                            attempt: attempt + 1,
                            retrying: token
                        )
                    },
                    canRetry: attempt < Self.maxResolveAttempts
                )
            }
        }

        private func finishResolve(
            key: String,
            token: Int,
            output: ATVScanner.BonjourResolutionOutput,
            retry: @escaping @Sendable () -> Void,
            canRetry: Bool
        ) {
            let shouldRetry: Bool = lock.withLock {
                guard !stopped, resolves[key]?.generation == token else { return false }
                output.diagnostics.forEach { emit(.diagnostic($0)) }
                guard let service = output.service else {
                    // A pending retry keeps the entry so a removal can cancel it.
                    if !canRetry { resolves.removeValue(forKey: key) }
                    return canRetry
                }
                resolves.removeValue(forKey: key)
                publish(tracker.update(key: key, service: service, now: now()))
                return false
            }
            guard shouldRetry else { return }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(Self.resolveRetryDelay * 1_000_000_000))
                retry()
            }
        }

        /// Emits events and re-arms the expiry timer. Caller holds `lock`.
        private func publish(_ events: [PresenceEvent]) {
            events.forEach(emit)
            expiryTask?.cancel()
            expiryTask = nil
            guard let deadline = tracker.nextDeadline else { return }
            let delay = max(0, deadline - now())
            expiryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000) + 1_000_000)
                guard !Task.isCancelled else { return }
                self?.expireDue()
            }
        }
    }

    /// Runs one NWBrowser per service type and feeds its changes to a ``PresenceWatcher``.
    internal final class PresenceBrowser: @unchecked Sendable {
        static let restartDelay: TimeInterval = 2

        private let lock = NSLock()
        private var browsers: [BonjourServiceType: NWBrowser] = [:]
        private var stopped = false
        private let watcher: PresenceWatcher
        private let serviceTypes: [BonjourServiceType]

        init(watcher: PresenceWatcher, serviceTypes: [BonjourServiceType]) {
            self.watcher = watcher
            self.serviceTypes = serviceTypes
        }

        func start() {
            serviceTypes.forEach(startBrowser)
        }

        func stop() {
            let active = lock.withLock {
                stopped = true
                defer { browsers.removeAll() }
                return Array(browsers.values)
            }
            active.forEach { $0.cancel() }
            watcher.stop()
        }

        private func startBrowser(_ serviceType: BonjourServiceType) {
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: serviceType.rawValue, domain: "local."), using: params)
            let started = lock.withLock {
                guard !stopped else { return false }
                browsers[serviceType] = browser
                return true
            }
            guard started else { return }

            browser.stateUpdateHandler = { [weak self] state in
                self?.handleState(state, serviceType: serviceType, browser: browser)
            }
            browser.browseResultsChangedHandler = { [weak self] _, changes in
                guard let self else { return }
                for change in changes {
                    if let browseChange = Self.browseChange(from: change) {
                        self.watcher.handle(browseChange, serviceType: serviceType)
                    }
                }
            }
            browser.start(queue: .global())
        }

        private func handleState(_ state: NWBrowser.State, serviceType: BonjourServiceType, browser: NWBrowser) {
            switch state {
            case .waiting(let error):
                watcher.report(
                    ATVScanDiagnostic(serviceType: serviceType, kind: .browserWaiting, message: "\(error)")
                )
            case .failed(let error):
                watcher.report(
                    ATVScanDiagnostic(serviceType: serviceType, kind: .browserFailed, message: "\(error)")
                )
                browser.cancel()
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.restartDelay * 1_000_000_000))
                    self?.startBrowser(serviceType)
                }
            default:
                break
            }
        }

        static func browseChange(from change: NWBrowser.Result.Change) -> PresenceWatcher.BrowseChange? {
            switch change {
            case .added(let result):
                guard let endpoint = serviceEndpoint(result.endpoint) else { return nil }
                return .added(
                    key: key(result.endpoint),
                    endpoint: endpoint,
                    txtRecord: ATVScanner.txtRecord(from: result.metadata)
                )
            case .removed(let result):
                return .removed(key: key(result.endpoint))
            case .changed(_, let new, let flags) where flags.contains(.metadataChanged):
                guard let endpoint = serviceEndpoint(new.endpoint) else { return nil }
                return .changed(
                    key: key(new.endpoint),
                    endpoint: endpoint,
                    txtRecord: ATVScanner.txtRecord(from: new.metadata)
                )
            default:
                return nil
            }
        }

        private static func key(_ endpoint: NWEndpoint) -> String {
            String(describing: endpoint)
        }

        private static func serviceEndpoint(_ endpoint: NWEndpoint) -> ATVScanner.BonjourServiceEndpoint? {
            guard case .service(let name, let type, let domain, _) = endpoint else { return nil }
            return ATVScanner.BonjourServiceEndpoint(name: name, type: type, domain: domain)
        }
    }

    extension ATVScanner {
        /// Default time a device's services must stay gone before it is reported disappeared.
        public static let defaultDisappearanceDelay: TimeInterval = 10

        /// Continuously browse for Apple TV devices and report presence changes.
        ///
        /// Uses the same merge rules as ``scan(timeout:identifiers:protocols:)``. The stream
        /// runs until the consuming task is cancelled or stops iterating.
        /// - Parameters:
        ///   - identifiers: Optional set of device identifiers to filter by.
        ///   - protocols: Optional set of protocols to browse for.
        ///   - disappearanceDelay: Seconds every service of a device must stay gone before
        ///     `disappeared` is emitted; Bonjour removals flap. Negative or non-finite values
        ///     use ``defaultDisappearanceDelay``.
        public static func watch(
            identifiers: Set<String>? = nil,
            protocols: Set<ATVProtocol>? = nil,
            disappearanceDelay: TimeInterval = defaultDisappearanceDelay
        ) -> AsyncStream<PresenceEvent> {
            let delay =
                disappearanceDelay.isFinite && disappearanceDelay >= 0
                ? min(disappearanceDelay, 86_400) : defaultDisappearanceDelay
            let (stream, continuation) = AsyncStream.makeStream(of: PresenceEvent.self)
            let watcher = PresenceWatcher(
                tracker: PresenceTracker(disappearanceDelay: delay, identifiers: identifiers),
                resolverFactory: { NetServiceBonjourResolver(endpoint: $0, timeout: 3) },
                now: { ProcessInfo.processInfo.systemUptime },
                emit: { continuation.yield($0) }
            )
            let browser = PresenceBrowser(watcher: watcher, serviceTypes: serviceTypes(for: protocols))
            continuation.onTermination = { _ in browser.stop() }
            browser.start()
            return stream
        }
    }
#endif
