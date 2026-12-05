import Foundation
import NIOCore
import NIOPosix

private final class PendingAirPlayDataWaiter: @unchecked Sendable {
    let id: UUID
    let continuation: CheckedContinuation<Data, Error>
    var timeoutTask: Task<Void, Never>?

    init(id: UUID = UUID(), _ continuation: CheckedContinuation<Data, Error>) {
        self.id = id
        self.continuation = continuation
    }
}

/// Raw TCP connection used by AirPlay control, event, and data channels.
///
/// The connection can switch to HAP transport encryption after pair-verify.
/// Received data is exposed as decrypted chunks via `receive()`.
internal final class AirPlayTCPConnection: @unchecked Sendable {
    private let host: String
    private let port: Int
    private let group: EventLoopGroup
    private let ownsGroup: Bool
    private let lock = NSLock()
    /// Serializes encrypt-and-write so frames reach the wire in nonce order.
    private let sendLock = NSLock()

    private var channel: Channel?
    private var hapSession: HAPSession?
    private var pendingData: [Data] = []
    private var dataWaiter: PendingAirPlayDataWaiter?
    private var isClosed = false
    private var didShutdownGroup = false

    init(host: String, port: Int, group: EventLoopGroup? = nil) {
        self.host = host
        self.port = port
        if let group {
            self.group = group
            self.ownsGroup = false
        } else {
            self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            self.ownsGroup = true
        }
    }

    func connect(
        timeout: TimeInterval = defaultProtocolRequestTimeout,
        timeoutContext: TimeoutContext? = nil
    ) async throws(ATVError) {
        let alreadyClosed = lock.withLock { isClosed }
        guard !alreadyClosed else {
            throw ATVError.connectionLost("Connection has been closed")
        }
        let timeoutNs = try timeoutNanoseconds(from: timeout, parameterName: "timeout")
        let timeoutMs = Int64(timeoutNs / 1_000_000)

        let bootstrap = ClientBootstrap(group: group)
            .channelOption(.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.connectTimeout, value: .milliseconds(timeoutMs))
            .channelInitializer { [self] channel in
                channel.pipeline.addHandler(AirPlayTCPHandler(connection: self))
            }

        let connected: Channel
        do {
            connected = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            if isLikelyTimeoutError(error) {
                throw ATVError.operationTimeout(
                    timeoutContext
                        ?? TimeoutContext(
                            protocol: .airPlay,
                            operation: "connect",
                            duration: timeout
                        )
                )
            }
            throw ATVError.wrap(error)
        }

        lock.withLock {
            if isClosed {
                _ = connected.close(mode: .all)
                return
            }
            channel = connected
        }

        let stillOpen = lock.withLock { !isClosed && channel != nil }
        guard stillOpen else {
            throw ATVError.connectionLost("Connection has been closed")
        }
    }

    /// Local IP address of the connected socket.
    var localIPAddress: String? {
        lock.withLock { channel?.localAddress?.ipAddress }
    }

    /// Remote IP address of the connected socket.
    var remoteIPAddress: String? {
        lock.withLock { channel?.remoteAddress?.ipAddress }
    }

    func enableEncryption(outputKey: Data, inputKey: Data) {
        lock.withLock {
            hapSession = HAPSession(outputKey: outputKey, inputKey: inputKey)
        }
    }

    func send(_ data: Data) async throws(ATVError) {
        let write: Result<EventLoopFuture<Void>, ATVError> = sendLock.withLock {
            let prepared: Result<(Channel, Data), ATVError> = lock.withLock {
                guard !isClosed else {
                    return .failure(ATVError.connectionLost("Connection has been closed"))
                }
                guard let channel = self.channel else {
                    return .failure(ATVError.connectionFailed(message: "Not connected"))
                }
                if let hapSession {
                    do {
                        return .success((channel, try hapSession.encrypt(data)))
                    } catch let err as ATVError {
                        return .failure(err)
                    } catch {
                        return .failure(ATVError.wrap(error))
                    }
                }
                return .success((channel, data))
            }
            return prepared.map { channel, wireData in
                var buffer = channel.allocator.buffer(capacity: wireData.count)
                buffer.writeBytes(wireData)
                return channel.writeAndFlush(buffer)
            }
        }
        do {
            try await write.get().get()
        } catch let err as ATVError {
            throw err
        } catch {
            let closed = lock.withLock { isClosed }
            if closed {
                throw ATVError.connectionLost("Connection closed during send")
            }
            throw ATVError.wrap(error)
        }
    }

    func receive(
        timeout: TimeInterval? = nil,
        timeoutContext: TimeoutContext? = nil
    ) async throws(ATVError) -> Data {
        if let data = lock.withLock({ pendingData.isEmpty ? nil : pendingData.removeFirst() }) {
            return data
        }
        let timeoutNs =
            if let timeout {
                try timeoutNanoseconds(from: timeout, parameterName: "timeout")
            } else {
                Optional<UInt64>.none
            }

        let waiterID = UUID()
        let cancellationContext =
            timeoutContext
            ?? TimeoutContext(
                protocol: .airPlay,
                operation: "receive",
                duration: timeout ?? 0
            )

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: ATVError.operationCancelled(cancellationContext))
                        return
                    }

                    let waiter = PendingAirPlayDataWaiter(id: waiterID, continuation)
                    lock.lock()
                    if isClosed {
                        lock.unlock()
                        continuation.resume(throwing: ATVError.connectionLost("Connection has been closed"))
                        return
                    }
                    if let data = pendingData.isEmpty ? nil : pendingData.removeFirst() {
                        lock.unlock()
                        continuation.resume(returning: data)
                        return
                    }
                    if dataWaiter != nil {
                        lock.unlock()
                        continuation.resume(
                            throwing: ATVError.invalidState("AirPlay receive already has a waiter")
                        )
                        return
                    }
                    dataWaiter = waiter
                    lock.unlock()

                    if let timeoutNs {
                        let task = Task { [weak self] in
                            do {
                                try await Task.sleep(nanoseconds: timeoutNs)
                            } catch {
                                return
                            }
                            guard let self else { return }
                            if let removed = self.removeDataWaiterIfOwned(id: waiterID) {
                                removed.continuation.resume(
                                    throwing: ATVError.operationTimeout(
                                        timeoutContext
                                            ?? TimeoutContext(
                                                protocol: .airPlay,
                                                operation: "receive",
                                                duration: timeout ?? 0
                                            )
                                    )
                                )
                            }
                        }
                        lock.withLock {
                            if dataWaiter?.id == waiterID {
                                waiter.timeoutTask = task
                            } else {
                                task.cancel()
                            }
                        }
                    }
                }
            } onCancel: { [weak self] in
                guard let removed = self?.removeDataWaiterIfOwned(id: waiterID) else {
                    return
                }
                removed.timeoutTask?.cancel()
                removed.continuation.resume(throwing: ATVError.operationCancelled(cancellationContext))
            }
        } catch let err as ATVError {
            throw err
        } catch {
            throw ATVError.wrap(error)
        }
    }

    func close() async {
        let drained = lock.withLock {
            let ch = channel
            let waiter = dataWaiter
            channel = nil
            dataWaiter = nil
            pendingData.removeAll()
            isClosed = true
            hapSession = nil
            return (ch, waiter)
        }
        drained.1?.timeoutTask?.cancel()
        drained.1?.continuation.resume(throwing: ATVError.connectionLost("Connection closed"))
        try? await drained.0?.close()
        await shutdownOwnedGroupIfNeeded()
    }

    internal func handleReceivedData(_ data: Data) {
        let delivery: (PendingAirPlayDataWaiter, Data)?
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }

        let decrypted: Data
        if let hapSession {
            do {
                decrypted = try hapSession.decrypt(data)
            } catch {
                lock.unlock()
                handleConnectionClosed(error: error)
                return
            }
        } else {
            decrypted = data
        }

        guard !decrypted.isEmpty else {
            lock.unlock()
            return
        }

        if let waiter = dataWaiter {
            dataWaiter = nil
            delivery = (waiter, decrypted)
        } else {
            pendingData.append(decrypted)
            delivery = nil
        }
        lock.unlock()

        delivery?.0.timeoutTask?.cancel()
        delivery?.0.continuation.resume(returning: delivery?.1 ?? Data())
    }

    internal func handleConnectionClosed(error: Error?) {
        let drained = lock.withLock {
            if isClosed { return nil as (PendingAirPlayDataWaiter?, Channel?)? }
            let waiter = dataWaiter
            let ch = channel
            dataWaiter = nil
            pendingData.removeAll()
            channel = nil
            isClosed = true
            hapSession = nil
            return (waiter, ch)
        }
        guard let drained else { return }
        let closeError =
            error.map { ATVError.connectionLost("Connection closed: \(String(describing: $0))") }
            ?? ATVError.connectionLost("Connection closed")
        drained.0?.timeoutTask?.cancel()
        drained.0?.continuation.resume(throwing: closeError)
        Task { [weak self] in
            try? await drained.1?.close()
            await self?.shutdownOwnedGroupIfNeeded()
        }
    }

    private func shutdownOwnedGroupIfNeeded() async {
        let shouldShutdown = lock.withLock {
            guard ownsGroup, !didShutdownGroup else { return false }
            didShutdownGroup = true
            return true
        }
        if shouldShutdown {
            try? await group.shutdownGracefully()
        }
    }

    private func removeDataWaiterIfOwned(id: UUID) -> PendingAirPlayDataWaiter? {
        lock.withLock {
            guard let waiter = dataWaiter, waiter.id == id else {
                return nil
            }
            dataWaiter = nil
            return waiter
        }
    }

    internal var _testHasDataWaiter: Bool {
        lock.withLock { dataWaiter != nil }
    }
}

private final class AirPlayTCPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let connection: AirPlayTCPConnection

    init(connection: AirPlayTCPConnection) {
        self.connection = connection
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) {
            connection.handleReceivedData(Data(bytes))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        connection.handleConnectionClosed(error: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        connection.handleConnectionClosed(error: nil)
    }
}
