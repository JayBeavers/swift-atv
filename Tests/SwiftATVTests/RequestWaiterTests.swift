import Foundation
import Testing

@testable import SwiftATV

private final class CountingMRPDelegate: MRPConnectionDelegate, @unchecked Sendable {
    let lock = NSLock()
    private var _receiveCount = 0
    var receiveCount: Int { lock.withLock { _receiveCount } }

    func connectionDidReceiveMessage(_ message: ProtocolMessageMessage) async {
        lock.withLock { _receiveCount += 1 }
    }

    func connectionDidClose(error: Error?) async {}
}

private final class OrderRecordingMRPDelegate: MRPConnectionDelegate, @unchecked Sendable {
    let lock = NSLock()
    private var _identifiers: [String] = []
    var identifiers: [String] { lock.withLock { _identifiers } }

    func connectionDidReceiveMessage(_ message: ProtocolMessageMessage) async {
        if message.identifier == "slow" {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        lock.withLock { _identifiers.append(message.identifier) }
    }

    func connectionDidClose(error: Error?) async {}
}

/// Fails the first `failures` generic exchanges with a timeout, then answers.
private final class FlakyHeartbeatTransport: MRPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var remainingFailures: Int
    private var _attempts = 0
    weak var delegate: MRPConnectionDelegate?
    var attempts: Int { lock.withLock { _attempts } }
    var messageStream: AsyncStream<ProtocolMessageMessage> { AsyncStream { $0.finish() } }

    init(failures: Int) { remainingFailures = failures }

    func connect() async throws(ATVError) {}
    func enableEncryption(outputKey: Data, inputKey: Data) {}
    func send(_ message: ProtocolMessageMessage) async throws(ATVError) {}
    func close() async {}

    func sendAndReceive(
        _ message: ProtocolMessageMessage,
        responseType: ProtocolMessageMessage.TypeEnum?,
        timeout: TimeInterval
    ) async throws(ATVError) -> ProtocolMessageMessage {
        let fail = lock.withLock {
            _attempts += 1
            guard remainingFailures > 0 else { return false }
            remainingFailures -= 1
            return true
        }
        if fail {
            throw ATVError.operationTimeout(
                TimeoutContext(protocol: .mrp, operation: "request", requestID: "hb", duration: timeout)
            )
        }
        return message
    }
}

@Suite("Request waiters")
struct RequestWaiterTests {
    private func waitForInstall() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    private func protocolMessage(
        type: ProtocolMessageMessage.TypeEnum,
        identifier: String? = nil
    ) -> ProtocolMessageMessage {
        var message = ProtocolMessageMessage()
        message.type = type
        if let identifier {
            message.identifier = identifier
        }
        return message
    }

    private func frame(_ message: ProtocolMessageMessage) throws -> Data {
        let payload = try message.serializedData()
        return MRPVarint.encode(payload.count) + payload
    }

    private func expectOperationCancelled<T>(
        _ task: Task<T, any Error>
    ) async {
        do {
            _ = try await task.value
            Issue.record("Expected operationCancelled")
        } catch let error as ATVError {
            guard case .operationCancelled = error else {
                Issue.record("Expected operationCancelled, got \(error)")
                return
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("direct MRP waiter matches by identifier whatever the reply type")
    func directMRPWaiterMatchesIdentifierOnly() async throws {
        let connection = MRPConnection(host: "127.0.0.1", port: 0)
        let task = Task {
            try await connection._testWaitForResponse(
                identifier: "same-id",
                type: .getKeyboardSessionMessage,
                timeout: 5
            )
        }
        await waitForInstall()

        connection.handleReceivedData(
            try frame(protocolMessage(type: .sendCommandResultMessage, identifier: "other-id"))
        )
        await waitForInstall()
        #expect(connection._testPendingWaiterCount == 1)

        connection.handleReceivedData(
            try frame(protocolMessage(type: .keyboardMessage, identifier: "same-id"))
        )
        let response = try await task.value
        #expect(response.type == .keyboardMessage)
        #expect(connection._testPendingWaiterCount == 0)
    }

    @Test("direct MRP waiter matches an identified reply without a type")
    func directMRPWaiterMatchesUntypedIdentifiedReply() async throws {
        let connection = MRPConnection(host: "127.0.0.1", port: 0)
        let task = Task {
            try await connection._testWaitForResponse(
                identifier: "same-id",
                type: .genericMessage,
                timeout: 5
            )
        }
        await waitForInstall()

        connection.handleReceivedData(
            try frame(protocolMessage(type: .unknownMessage, identifier: "other-id"))
        )
        await waitForInstall()
        #expect(connection._testPendingWaiterCount == 1)

        connection.handleReceivedData(
            try frame(protocolMessage(type: .unknownMessage, identifier: "same-id"))
        )
        let response = try await task.value
        #expect(response.identifier == "same-id")
        #expect(connection._testPendingWaiterCount == 0)
    }

    @Test("MRP crypto-pairing requests omit identifiers")
    func mrpCryptoPairingRequestsOmitIdentifiers() {
        let request = MRPMessages.cryptoPairing(Data([0x06, 0x01, 0x01]))
        let prepared = prepareMRPRequestForResponse(request, responseType: nil)
        let crypto = request.cryptoPairingMessage

        #expect(request.type == .cryptoPairingMessage)
        #expect(!request.hasIdentifier)
        #expect(request.hasUniqueIdentifier)
        #expect(crypto.hasIsRetrying)
        #expect(!crypto.isRetrying)
        #expect(crypto.hasIsUsingSystemPairing)
        #expect(!crypto.isUsingSystemPairing)
        #expect(crypto.hasState)
        #expect(crypto.state == 0)
        #expect(prepared.responseIdentifier == nil)
        #expect(prepared.responseType == .cryptoPairingMessage)
        #expect(!prepared.message.hasIdentifier)
        #expect(prepared.message.hasUniqueIdentifier)
    }

    @Test("MRP response preparation adds identifiers without dropping unique identifiers")
    func mrpResponsePreparationAddsIdentifiersWithoutDroppingUniqueIdentifiers() {
        let request = MRPMessages.generic()
        let prepared = prepareMRPRequestForResponse(request, responseType: nil)

        #expect(!request.hasIdentifier)
        #expect(request.hasUniqueIdentifier)
        #expect(prepared.message.hasIdentifier)
        #expect(prepared.responseIdentifier == prepared.message.identifier)
        #expect(prepared.message.uniqueIdentifier == request.uniqueIdentifier)
        #expect(prepared.responseType == .genericMessage)
    }

    @Test("MRP pair-setup start request uses pairing state")
    func mrpPairSetupStartRequestUsesPairingState() {
        let request = MRPMessages.cryptoPairing(Data([0x06, 0x01, 0x01]), isPairing: true)

        #expect(request.cryptoPairingMessage.hasState)
        #expect(request.cryptoPairingMessage.state == 2)
    }

    @Test("direct MRP type-only waiter matches identifierless crypto pairing response")
    func directMRPTypeOnlyWaiterMatchesIdentifierlessCryptoPairingResponse() async throws {
        let connection = MRPConnection(host: "127.0.0.1", port: 0)
        let task = Task {
            try await connection._testWaitForTypeResponse(
                type: .cryptoPairingMessage,
                timeout: 5
            )
        }
        await waitForInstall()

        connection.handleReceivedData(
            try frame(protocolMessage(type: .cryptoPairingMessage, identifier: "unexpected-id"))
        )
        await waitForInstall()
        #expect(connection._testPendingWaiterCount == 1)

        connection.handleReceivedData(
            try frame(protocolMessage(type: .cryptoPairingMessage))
        )
        let response = try await task.value
        #expect(response.type == .cryptoPairingMessage)
        #expect(!response.hasIdentifier)
        #expect(connection._testPendingWaiterCount == 0)
    }

    @Test("direct MRP ignores messages delivered after close")
    func directMRPIgnoresMessagesDeliveredAfterClose() async throws {
        let delegate = CountingMRPDelegate()
        let connection = MRPConnection(host: "127.0.0.1", port: 0)
        connection.delegate = delegate

        connection.handleConnectionClosed(error: nil)
        connection.handleReceivedData(try frame(protocolMessage(type: .genericMessage)))

        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(delegate.receiveCount == 0)
    }

    @Test("AirPlay MRP tunnel waiter matches by identifier whatever the reply type")
    func airPlayMRPWaiterMatchesIdentifierOnly() async throws {
        let transport = AirPlayMRPTunnelTransport(
            host: "127.0.0.1",
            port: 7000,
            credentialCandidates: [],
            settings: ATVSettings()
        )
        let task = Task {
            try await transport._testWaitForResponse(
                identifier: "same-id",
                type: .getKeyboardSessionMessage,
                timeout: 5
            )
        }
        await waitForInstall()

        transport._testHandleReceivedMessage(
            protocolMessage(type: .sendCommandResultMessage, identifier: "other-id")
        )
        await waitForInstall()
        #expect(transport._testPendingWaiterCount == 1)

        transport._testHandleReceivedMessage(
            protocolMessage(type: .keyboardMessage, identifier: "same-id")
        )
        let response = try await task.value
        #expect(response.type == .keyboardMessage)
        #expect(transport._testPendingWaiterCount == 0)
    }

    @Test("AirPlay MRP tunnel waiter matches an identified reply without a type")
    func airPlayMRPWaiterMatchesUntypedIdentifiedReply() async throws {
        let transport = AirPlayMRPTunnelTransport(
            host: "127.0.0.1",
            port: 7000,
            credentialCandidates: [],
            settings: ATVSettings()
        )
        let task = Task {
            try await transport._testWaitForResponse(
                identifier: "same-id",
                type: .genericMessage,
                timeout: 5
            )
        }
        await waitForInstall()

        transport._testHandleReceivedMessage(
            protocolMessage(type: .unknownMessage, identifier: "other-id")
        )
        await waitForInstall()
        #expect(transport._testPendingWaiterCount == 1)

        transport._testHandleReceivedMessage(
            protocolMessage(type: .unknownMessage, identifier: "same-id")
        )
        let response = try await task.value
        #expect(response.identifier == "same-id")
        #expect(transport._testPendingWaiterCount == 0)
    }

    @Test("AirPlay MRP tunnel type-only waiter matches identifierless crypto pairing response")
    func airPlayMRPTypeOnlyWaiterMatchesIdentifierlessCryptoPairingResponse() async throws {
        let transport = AirPlayMRPTunnelTransport(
            host: "127.0.0.1",
            port: 7000,
            credentialCandidates: [],
            settings: ATVSettings()
        )
        let task = Task {
            try await transport._testWaitForTypeResponse(
                type: .cryptoPairingMessage,
                timeout: 5
            )
        }
        await waitForInstall()

        transport._testHandleReceivedMessage(
            protocolMessage(type: .cryptoPairingMessage, identifier: "unexpected-id")
        )
        await waitForInstall()
        #expect(transport._testPendingWaiterCount == 1)

        transport._testHandleReceivedMessage(
            protocolMessage(type: .cryptoPairingMessage)
        )
        let response = try await task.value
        #expect(response.type == .cryptoPairingMessage)
        #expect(!response.hasIdentifier)
        #expect(transport._testPendingWaiterCount == 0)
    }

    @Test("AirPlay MRP tunnel ignores messages delivered after close")
    func airPlayMRPTunnelIgnoresMessagesDeliveredAfterClose() async throws {
        let delegate = CountingMRPDelegate()
        let transport = AirPlayMRPTunnelTransport(
            host: "127.0.0.1",
            port: 7000,
            credentialCandidates: [],
            settings: ATVSettings()
        )
        transport.delegate = delegate

        await transport.close()
        transport._testHandleReceivedMessage(protocolMessage(type: .genericMessage))

        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(delegate.receiveCount == 0)
    }

    @Test("direct MRP waiter is cancellation-aware")
    func directMRPWaiterCancellationRemovesWaiter() async {
        let connection = MRPConnection(host: "127.0.0.1", port: 0)
        let task = Task {
            try await connection._testWaitForResponse(
                identifier: "cancel-id",
                type: .genericMessage,
                timeout: 60
            )
        }
        await waitForInstall()
        #expect(connection._testPendingWaiterCount == 1)

        task.cancel()
        await expectOperationCancelled(task)
        #expect(connection._testPendingWaiterCount == 0)
    }

    @Test("AirPlay MRP tunnel waiter is cancellation-aware")
    func airPlayMRPWaiterCancellationRemovesWaiter() async {
        let transport = AirPlayMRPTunnelTransport(
            host: "127.0.0.1",
            port: 7000,
            credentialCandidates: [],
            settings: ATVSettings()
        )
        let task = Task {
            try await transport._testWaitForResponse(
                identifier: "cancel-id",
                type: .genericMessage,
                timeout: 60
            )
        }
        await waitForInstall()
        #expect(transport._testPendingWaiterCount == 1)

        task.cancel()
        await expectOperationCancelled(task)
        #expect(transport._testPendingWaiterCount == 0)
    }

    @Test("AirPlay TCP receive waiter is cancellation-aware")
    func airPlayTCPReceiveCancellationRemovesWaiter() async {
        let connection = AirPlayTCPConnection(host: "127.0.0.1", port: 0)
        let task = Task { try await connection.receive(timeout: 60) }
        await waitForInstall()
        #expect(connection._testHasDataWaiter)

        task.cancel()
        await expectOperationCancelled(task)
        #expect(!connection._testHasDataWaiter)
    }

    @Test("Companion request waiter is cancellation-aware")
    func companionRequestCancellationRemovesWaiter() async {
        let connection = CompanionConnection(host: "127.0.0.1", port: 0)
        let handler = CompanionProtocolHandler(connection: connection)
        let task = Task { try await handler._testInstallPendingRequest(xid: 42) }
        await waitForInstall()
        #expect(await handler._testPendingRequestCount() == 1)

        task.cancel()
        await expectOperationCancelled(task)
        #expect(await handler._testPendingRequestCount() == 0)
    }

    @Test("Companion frame waiter is cancellation-aware")
    func companionFrameWaiterCancellationRemovesWaiter() async {
        let connection = CompanionConnection(host: "127.0.0.1", port: 0)
        let task = Task { try await connection.waitForFrame(type: .psNext, timeout: 60) }
        await waitForInstall()
        #expect(connection._testPendingFrameWaiterCount == 1)

        task.cancel()
        await expectOperationCancelled(task)
        #expect(connection._testPendingFrameWaiterCount == 0)
    }

    @Test("direct MRP hands a reply to its waiter only, and other messages to the delegate in order")
    func directMRPDeliversUnclaimedMessagesInOrder() async throws {
        let delegate = OrderRecordingMRPDelegate()
        let connection = MRPConnection(host: "127.0.0.1", port: 0)
        connection.delegate = delegate
        let task = Task {
            try await connection._testWaitForResponse(identifier: "reply", type: .genericMessage, timeout: 5)
        }
        await waitForInstall()

        var data = Data()
        for identifier in ["slow", "reply", "a", "b", "c"] {
            data += try frame(protocolMessage(type: .setStateMessage, identifier: identifier))
        }
        connection.handleReceivedData(data)
        _ = try await task.value

        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(delegate.identifiers == ["slow", "a", "b", "c"])
    }

    @Test("MRP heartbeat retries once before giving up")
    func mrpHeartbeatRetriesOnce() async {
        let once = FlakyHeartbeatTransport(failures: 1)
        let handler = MRPProtocolHandler(
            connection: once,
            playerState: MRPPlayerState(),
            stateStore: MRPStateStore(),
            authenticationMode: .alreadySecure,
            heartbeatMode: .disabled
        )
        #expect(await handler.heartbeat(retries: 1))
        #expect(once.attempts == 2)

        let twice = FlakyHeartbeatTransport(failures: 2)
        let failing = MRPProtocolHandler(
            connection: twice,
            playerState: MRPPlayerState(),
            stateStore: MRPStateStore(),
            authenticationMode: .alreadySecure,
            heartbeatMode: .disabled
        )
        #expect(await failing.heartbeat(retries: 1) == false)
        #expect(twice.attempts == 2)
    }

    @Test("Companion drops an empty frame once encryption is on")
    func companionDropsEmptyEncryptedFrame() async throws {
        let connection = CompanionConnection(host: "127.0.0.1", port: 0)
        connection.enableEncryption(outputKey: Data(repeating: 1, count: 32), inputKey: Data(repeating: 2, count: 32))
        let task = Task { try await connection.waitForFrame(type: .pvNext, timeout: 0.3) }
        await waitForInstall()

        connection.handleReceivedData(Data([CompanionFrameType.pvNext.rawValue, 0, 0, 0]))
        await waitForInstall()
        #expect(connection._testPendingFrameWaiterCount == 1)
        task.cancel()
        _ = try? await task.value
    }

}
