import Foundation
import NIOCore
import NIOPosix

/// A bound UDP socket used for RAOP timing, control and audio traffic.
internal final class RAOPUDPSocket: @unchecked Sendable {
    typealias Receive = @Sendable (Data, SocketAddress) -> Void

    private let channel: Channel

    private init(channel: Channel) {
        self.channel = channel
    }

    static func bind(
        host: String,
        port: Int,
        group: EventLoopGroup,
        onReceive: Receive? = nil
    ) async throws(ATVError) -> RAOPUDPSocket {
        let bootstrap = DatagramBootstrap(group: group)
            .channelOption(.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(RAOPUDPHandler(onReceive: onReceive))
                }
            }
        do {
            return RAOPUDPSocket(channel: try await bootstrap.bind(host: host, port: port).get())
        } catch {
            throw ATVError.wrap(error)
        }
    }

    var port: Int { channel.localAddress?.port ?? 0 }

    func send(_ data: Data, to address: SocketAddress) {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        channel.writeAndFlush(AddressedEnvelope(remoteAddress: address, data: buffer), promise: nil)
    }

    func close() async {
        try? await channel.close()
    }
}

private final class RAOPUDPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>

    private let onReceive: RAOPUDPSocket.Receive?

    init(onReceive: RAOPUDPSocket.Receive?) {
        self.onReceive = onReceive
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        onReceive?(Data(envelope.data.readableBytesView), envelope.remoteAddress)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // ICMP port-unreachable surfaces here while the receiver sets up; UDP keeps going.
    }
}

/// Answers the receiver's NTP-style timing requests.
internal final class RAOPTimingServer: @unchecked Sendable {
    private let socket: RAOPUDPSocket

    private init(socket: RAOPUDPSocket) {
        self.socket = socket
    }

    static func start(host: String, port: Int, group: EventLoopGroup) async throws(ATVError) -> RAOPTimingServer {
        let holder = SocketHolder()
        let socket = try await RAOPUDPSocket.bind(host: host, port: port, group: group) { data, address in
            guard let request = RAOPPacket.decodeTimingRequest(data) else { return }
            holder.socket?.send(RAOPPacket.timingResponse(to: request, receivedAt: RAOPTiming.ntpNow()), to: address)
        }
        holder.socket = socket
        return RAOPTimingServer(socket: socket)
    }

    var port: Int { socket.port }

    func close() async {
        await socket.close()
    }
}

/// Sends periodic sync packets and answers retransmit requests from the packet backlog.
internal final class RAOPControlClient: @unchecked Sendable {
    private let socket: RAOPUDPSocket
    private let context: RAOPStreamContext
    private let backlog: RAOPPacketBacklog
    private let lock = NSLock()
    private var syncTask: Task<Void, Never>?

    private init(socket: RAOPUDPSocket, context: RAOPStreamContext, backlog: RAOPPacketBacklog) {
        self.socket = socket
        self.context = context
        self.backlog = backlog
    }

    static func start(
        host: String,
        port: Int,
        group: EventLoopGroup,
        context: RAOPStreamContext,
        backlog: RAOPPacketBacklog
    ) async throws(ATVError) -> RAOPControlClient {
        let holder = SocketHolder()
        let socket = try await RAOPUDPSocket.bind(host: host, port: port, group: group) { data, address in
            guard let request = RAOPPacket.decodeRetransmitRequest(data) else { return }
            for offset in 0..<request.lostPackets {
                if let packet = backlog[request.lostSequence &+ offset] {
                    holder.socket?.send(RAOPPacket.retransmitReply(for: packet), to: address)
                }
            }
        }
        holder.socket = socket
        return RAOPControlClient(socket: socket, context: context, backlog: backlog)
    }

    var port: Int { socket.port }

    func startSync(to address: SocketAddress) {
        let task = Task { [socket, context] in
            var first = true
            while !Task.isCancelled {
                let ntp = RAOPTiming.ntp(fromTimestamp: context.headTimestamp, rate: context.format.sampleRate)
                socket.send(
                    RAOPPacket.sync(
                        first: first,
                        rtpTime: context.rtpTime,
                        latency: UInt32(truncatingIfNeeded: context.latency),
                        ntp: ntp
                    ),
                    to: address
                )
                first = false
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        lock.withLock {
            syncTask?.cancel()
            syncTask = task
        }
    }

    func close() async {
        lock.withLock {
            syncTask?.cancel()
            syncTask = nil
        }
        await socket.close()
    }
}

/// Thread-safe wrapper around the retransmit backlog.
internal final class RAOPPacketBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private var fifo: RAOPPacketFIFO

    init(limit: Int = 1000) {
        fifo = RAOPPacketFIFO(limit: limit)
    }

    subscript(sequence: UInt16) -> Data? {
        lock.withLock { fifo[sequence] }
    }

    func insert(_ packet: Data, for sequence: UInt16) {
        lock.withLock { fifo.insert(packet, for: sequence) }
    }

    func removeAll() {
        lock.withLock { fifo.removeAll() }
    }
}

private final class SocketHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _socket: RAOPUDPSocket?

    var socket: RAOPUDPSocket? {
        get { lock.withLock { _socket } }
        set { lock.withLock { _socket = newValue } }
    }
}
