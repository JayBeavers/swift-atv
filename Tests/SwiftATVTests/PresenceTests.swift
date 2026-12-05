#if canImport(Network)
    import Foundation
    import Testing

    @testable import SwiftATV

    @Suite("PresenceTracker")
    struct PresenceTrackerTests {
        private func mrp(_ txt: [String: String] = ["UniqueIdentifier": "atv-1"], host: String = "192.168.1.10")
            -> DiscoveredService
        {
            DiscoveredService(serviceType: .mrp, name: "Living Room", host: host, port: 49152, txtRecord: txt)
        }

        private func companion(host: String = "192.168.1.10") -> DiscoveredService {
            DiscoveredService(
                serviceType: .companion,
                name: "Living Room",
                host: host,
                port: 49153,
                txtRecord: ["rpMRtID": "atv-1"]
            )
        }

        @Test func firstResolveAppears() throws {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            let events = tracker.update(key: "mrp", service: mrp(), now: 0)
            #expect(events.count == 1)
            let event = try #require(events.first)
            guard case .appeared(let config) = event else {
                Issue.record("expected appeared, got \(event)")
                return
            }
            #expect(config.mainIdentifier == "atv-1")
        }

        @Test func identicalResolveIsSilentAndTXTChangeUpdates() throws {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            #expect(tracker.update(key: "mrp", service: mrp(), now: 1).isEmpty)

            let events = tracker.update(
                key: "mrp",
                service: mrp(["UniqueIdentifier": "atv-1", "AllowPairing": "YES"]),
                now: 2
            )
            let event = try #require(events.first)
            guard case .updated(let current, let previous) = event else {
                Issue.record("expected updated, got \(event)")
                return
            }
            #expect(current.service(for: .mrp)?.pairingRequirement == .optional)
            #expect(previous.service(for: .mrp)?.pairingRequirement == .disabled)
        }

        @Test func addressChangeUpdates() throws {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            let events = tracker.update(key: "mrp", service: mrp(host: "192.168.1.20"), now: 1)
            guard case .updated(let current, _) = try #require(events.first) else {
                Issue.record("expected updated")
                return
            }
            #expect(current.address == "192.168.1.20")
        }

        @Test func removalIsDebouncedAndFlapIsSilent() {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            #expect(tracker.remove(key: "mrp", now: 1).isEmpty)
            #expect(tracker.nextDeadline == 11)
            #expect(tracker.expire(now: 5).isEmpty)
            #expect(tracker.update(key: "mrp", service: mrp(), now: 6).isEmpty)
            #expect(tracker.nextDeadline == nil)
            #expect(tracker.expire(now: 20).isEmpty)
            #expect(tracker.devices.count == 1)
        }

        @Test func removalPastDelayDisappears() throws {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            _ = tracker.remove(key: "mrp", now: 1)
            #expect(tracker.expire(now: 10.9).isEmpty)
            let events = tracker.expire(now: 11)
            guard case .disappeared(let config) = try #require(events.first) else {
                Issue.record("expected disappeared")
                return
            }
            #expect(config.mainIdentifier == "atv-1")
            #expect(tracker.devices.isEmpty)
        }

        @Test func zeroDelayDisappearsImmediately() {
            var tracker = PresenceTracker(disappearanceDelay: 0)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            #expect(tracker.remove(key: "mrp", now: 1).count == 1)
        }

        @Test func losingOneOfTwoServicesUpdatesInsteadOfDisappearing() throws {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            #expect(tracker.update(key: "companion", service: companion(), now: 0).count == 1)
            _ = tracker.remove(key: "companion", now: 1)
            let events = tracker.expire(now: 11)
            guard case .updated(let current, let previous) = try #require(events.first) else {
                Issue.record("expected updated")
                return
            }
            #expect(current.service(for: .companion) == nil)
            #expect(previous.service(for: .companion) != nil)
        }

        @Test func portZeroResolveMarksDeepSleep() throws {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            let asleep = DiscoveredService(
                serviceType: .mrp, name: "Living Room", host: "192.168.1.10", port: 0,
                txtRecord: ["UniqueIdentifier": "atv-1"])
            let events = tracker.update(key: "mrp", service: asleep, now: 1)
            guard case .updated(let current, let previous) = try #require(events.first) else {
                Issue.record("expected updated")
                return
            }
            #expect(current.deepSleep)
            #expect(!previous.deepSleep)
        }

        @Test func sleepProxyRecordAloneChangesNothing() {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            _ = tracker.update(key: "mrp", service: mrp(), now: 0)
            let sleepProxy = DiscoveredService(
                serviceType: .sleepProxy, name: "70-35-60-63.1 Living Room", host: "192.168.1.10", port: 0,
                txtRecord: [:])
            #expect(tracker.update(key: "sleep", service: sleepProxy, now: 1).isEmpty)
        }

        @Test func servicesOnDifferentAddressFamiliesStayOneDevice() {
            var tracker = PresenceTracker(disappearanceDelay: 10)
            let mrpService = DiscoveredService(
                serviceType: .mrp,
                name: "Living Room",
                addresses: ["fe80::1%en0"],
                port: 49152,
                txtRecord: [:]
            )
            let airPlay = DiscoveredService(
                serviceType: .airPlay,
                name: "Living Room",
                addresses: ["192.168.1.10", "fe80::1%en0"],
                port: 7000,
                txtRecord: [:]
            )
            #expect(tracker.update(key: "mrp", service: mrpService, now: 0).count == 1)
            let events = tracker.update(key: "airplay", service: airPlay, now: 0)
            #expect(events.count == 1)
            guard case .updated = events.first else {
                Issue.record("expected updated, got \(events)")
                return
            }
            #expect(tracker.devices.count == 1)
        }

        @Test func identifierFilterHidesOtherDevices() {
            var tracker = PresenceTracker(disappearanceDelay: 10, identifiers: ["atv-2"])
            #expect(tracker.update(key: "mrp", service: mrp(), now: 0).isEmpty)
            let other = mrp(["UniqueIdentifier": "atv-2"], host: "192.168.1.11")
            #expect(tracker.update(key: "mrp-2", service: other, now: 0).count == 1)
        }

        @Test func diffReportsEachDeviceSeparately() {
            let a = ATVScanner.mergedDevices(from: [mrp()])
            let b = ATVScanner.mergedDevices(from: [mrp(["UniqueIdentifier": "atv-2"], host: "192.168.1.11")])
            let events = PresenceTracker.diff(old: a, new: b)
            #expect(events.count == 2)
            #expect(events.contains(.appeared(b[0].configuration)))
            #expect(events.contains(.disappeared(a[0].configuration)))
        }
    }

    @Suite("PresenceWatcher")
    struct PresenceWatcherTests {
        private let endpoint = ATVScanner.BonjourServiceEndpoint(
            name: "Living Room",
            type: "_mediaremotetv._tcp",
            domain: "local."
        )

        private func makeWatcher(
            delay: TimeInterval = 10
        ) -> (PresenceWatcher, ResolverPool, EventLog, TestClock) {
            let pool = ResolverPool()
            let log = EventLog()
            let clock = TestClock()
            let watcher = PresenceWatcher(
                tracker: PresenceTracker(disappearanceDelay: delay),
                resolverFactory: { pool.make($0) },
                now: { clock.now },
                emit: { log.append($0) }
            )
            return (watcher, pool, log, clock)
        }

        private func resolved(_ txt: [String: String]) -> ATVScanner.ResolvedBonjourService {
            ATVScanner.ResolvedBonjourService(host: "192.168.1.10", port: 49152, txtRecord: txt)
        }

        @Test func addedEndpointResolvesOnceAndAppears() {
            let (watcher, pool, log, _) = makeWatcher()
            watcher.handle(.added(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            #expect(pool.resolvers.count == 1)
            pool.resolvers[0].complete(.success(resolved(["UniqueIdentifier": "atv-1"])))
            #expect(log.events.count == 1)
            guard case .appeared = log.events.first else {
                Issue.record("expected appeared, got \(log.events)")
                return
            }
            watcher.stop()
        }

        @Test func metadataChangeReResolvesAndUpdates() {
            let (watcher, pool, log, _) = makeWatcher()
            watcher.handle(.added(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            pool.resolvers[0].complete(.success(resolved(["UniqueIdentifier": "atv-1"])))
            watcher.handle(
                .changed(key: "k", endpoint: endpoint, txtRecord: ["AllowPairing": "YES"]),
                serviceType: .mrp
            )
            #expect(pool.resolvers.count == 2)
            pool.resolvers[1].complete(.success(resolved(["UniqueIdentifier": "atv-1"])))
            #expect(log.events.count == 2)
            guard case .updated(let current, _) = log.events.last else {
                Issue.record("expected updated, got \(log.events)")
                return
            }
            #expect(current.service(for: .mrp)?.properties["AllowPairing"] == "YES")
            watcher.stop()
        }

        @Test func supersededResolveIsCancelledAndIgnored() {
            let (watcher, pool, log, _) = makeWatcher()
            watcher.handle(.added(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            watcher.handle(.changed(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            #expect(pool.resolvers[0].cancelled)
            pool.resolvers[0].complete(.success(resolved(["UniqueIdentifier": "stale"])))
            #expect(log.events.isEmpty)
            pool.resolvers[1].complete(.success(resolved(["UniqueIdentifier": "atv-1"])))
            #expect(log.events.first?.configuration?.mainIdentifier == "atv-1")
            watcher.stop()
        }

        @Test func removalCancelsInFlightResolveAndDebounces() {
            let (watcher, pool, log, clock) = makeWatcher()
            watcher.handle(.added(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            pool.resolvers[0].complete(.success(resolved(["UniqueIdentifier": "atv-1"])))
            watcher.handle(.changed(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            watcher.handle(.removed(key: "k"), serviceType: .mrp)
            #expect(pool.resolvers[1].cancelled)
            #expect(log.events.count == 1)

            clock.now = 5
            watcher.expireDue()
            #expect(log.events.count == 1)
            clock.now = 10
            watcher.expireDue()
            guard case .disappeared = log.events.last else {
                Issue.record("expected disappeared, got \(log.events)")
                return
            }
            watcher.stop()
        }

        @Test func resolveFailureReportsDiagnostic() {
            let (watcher, pool, log, _) = makeWatcher()
            watcher.handle(.added(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            pool.resolvers[0].complete(.failure(ResolveFailure()))
            guard case .diagnostic(let diagnostic) = log.events.first else {
                Issue.record("expected diagnostic, got \(log.events)")
                return
            }
            #expect(diagnostic.kind == .resolverFailed)
            watcher.stop()
        }

        @Test func stopCancelsResolversAndSilencesEvents() {
            let (watcher, pool, log, _) = makeWatcher()
            watcher.handle(.added(key: "k", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            watcher.stop()
            #expect(pool.resolvers[0].cancelled)
            pool.resolvers[0].complete(.success(resolved(["UniqueIdentifier": "atv-1"])))
            watcher.handle(.added(key: "k2", endpoint: endpoint, txtRecord: [:]), serviceType: .mrp)
            #expect(log.events.isEmpty)
            #expect(pool.resolvers.count == 2)
        }
    }

    private struct ResolveFailure: Error {}

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 0
        var now: TimeInterval {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [PresenceEvent] = []
        var events: [PresenceEvent] { lock.withLock { stored } }
        func append(_ event: PresenceEvent) { lock.withLock { stored.append(event) } }
    }

    private final class ResolverPool: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [ManualResolver] = []
        var resolvers: [ManualResolver] { lock.withLock { stored } }

        func make(_ endpoint: ATVScanner.BonjourServiceEndpoint) -> any ATVScanner.BonjourServiceResolving {
            let resolver = ManualResolver()
            lock.withLock { stored.append(resolver) }
            return resolver
        }
    }

    private final class ManualResolver: ATVScanner.BonjourServiceResolving, @unchecked Sendable {
        typealias Completion = @Sendable (Result<ATVScanner.ResolvedBonjourService, Error>) -> Void
        private let lock = NSLock()
        private var completion: Completion?
        private var isCancelled = false
        var cancelled: Bool { lock.withLock { isCancelled } }

        func resolve(completion: @escaping Completion) {
            lock.withLock { self.completion = completion }
        }

        func cancel() {
            lock.withLock { isCancelled = true }
        }

        /// Delivers a result even after cancel, to model a late NetService callback.
        func complete(_ result: Result<ATVScanner.ResolvedBonjourService, Error>) {
            let completion = lock.withLock { self.completion }
            completion?(result)
        }
    }
#endif
