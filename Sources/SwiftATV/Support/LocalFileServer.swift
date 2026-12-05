import Foundation
import NIOCore
import NIOPosix

/// Serves one local file over HTTP so an Apple TV can fetch it, like pyatv's `StaticFileWebServer`.
internal final class LocalFileServer: @unchecked Sendable {
    static let chunkSize = 64 * 1024

    let fileURL: URL
    private let host: String
    private let group: EventLoopGroup
    private let lock = NSLock()
    private var channel: Channel?

    init(fileURL: URL, host: String, group: EventLoopGroup) {
        self.fileURL = fileURL
        self.host = host
        self.group = group
    }

    var path: String {
        "/" + (fileURL.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file")
    }

    var fileAddress: String {
        let port = lock.withLock { channel?.localAddress?.port ?? 0 }
        let hostPart = host.contains(":") ? "[\(host)]" : host
        return "http://\(hostPart):\(port)\(path)"
    }

    func start() async throws(ATVError) {
        let fileURL = self.fileURL
        let path = self.path
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        LocalFileHandler(fileURL: fileURL, path: path)
                    )
                }
            }
        do {
            let bound = try await bootstrap.bind(host: host, port: 0).get()
            lock.withLock { channel = bound }
        } catch {
            throw ATVError.wrap(error)
        }
    }

    func close() async {
        let bound = lock.withLock {
            defer { channel = nil }
            return channel
        }
        try? await bound?.close()
    }

    /// Parses `bytes=a-b`, `bytes=a-` and `bytes=-n` against a file of `size` bytes.
    static func byteRange(_ header: String?, size: Int) -> ClosedRange<Int>? {
        guard let header, header.hasPrefix("bytes="), size > 0 else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let start: Int
        let end: Int
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            start = max(0, size - suffix)
            end = size - 1
        } else {
            guard let first = Int(parts[0]) else { return nil }
            start = first
            end = parts[1].isEmpty ? size - 1 : min(Int(parts[1]) ?? size - 1, size - 1)
        }
        guard start <= end, start < size else { return nil }
        return start...end
    }

    static func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "mp3": return "audio/mpeg"
        case "m4a", "aac": return "audio/mp4"
        case "wav": return "audio/wav"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        default: return "application/octet-stream"
        }
    }
}

private final class LocalFileHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let fileURL: URL
    private let path: String
    private var buffer = Data()

    init(fileURL: URL, path: String) {
        self.fileURL = fileURL
        self.path = path
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        if let bytes = incoming.readBytes(length: incoming.readableBytes) {
            buffer.append(contentsOf: bytes)
        }
        guard let request = try? AirPlayHTTPParser.parseRequest(from: &buffer) else { return }
        let channel = context.channel
        let fileURL = self.fileURL
        let target = request.target.split(separator: "?").first.map(String.init) ?? request.target
        let isAllowed = target == path && (request.method == "GET" || request.method == "HEAD")
        Task {
            await Self.respond(
                channel: channel,
                fileURL: fileURL,
                allowed: isAllowed,
                head: request.method == "HEAD",
                range: request.headers["range"]
            )
        }
    }

    private static func respond(channel: Channel, fileURL: URL, allowed: Bool, head: Bool, range: String?) async {
        guard allowed, let handle = try? FileHandle(forReadingFrom: fileURL) else {
            try? await write(
                channel, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            try? await channel.close()
            return
        }
        defer { try? handle.close() }
        let size = Int(handle.seekToEndOfFile())
        let selected = LocalFileServer.byteRange(range, size: size)
        let bounds = selected ?? 0...max(size - 1, 0)
        let length = size == 0 ? 0 : bounds.count
        var header = selected == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\n"
        header += "Content-Type: \(LocalFileServer.contentType(for: fileURL))\r\n"
        header += "Content-Length: \(length)\r\nAccept-Ranges: bytes\r\n"
        if selected != nil {
            header += "Content-Range: bytes \(bounds.lowerBound)-\(bounds.upperBound)/\(size)\r\n"
        }
        header += "\r\n"
        do {
            try await write(channel, Data(header.utf8))
            guard !head, length > 0 else { return }
            handle.seek(toFileOffset: UInt64(bounds.lowerBound))
            var remaining = length
            while remaining > 0, channel.isActive {
                let chunk = handle.readData(ofLength: min(LocalFileServer.chunkSize, remaining))
                guard !chunk.isEmpty else { break }
                try await write(channel, chunk)
                remaining -= chunk.count
            }
        } catch {
            try? await channel.close()
        }
    }

    private static func write(_ channel: Channel, _ data: Data) async throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        try await channel.writeAndFlush(buffer)
    }
}
