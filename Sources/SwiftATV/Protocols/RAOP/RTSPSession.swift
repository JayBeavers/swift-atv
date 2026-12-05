import Foundation
import NIOCore

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// Body of an RTSP or HTTP request.
internal enum RTSPBody: Sendable {
    case data(Data)
    case text(String)
    /// Encoded as a binary property list with the matching content type.
    case plist([String: any Sendable])

    func encoded() throws(ATVError) -> Data {
        switch self {
        case .data(let data):
            return data
        case .text(let text):
            return Data(text.utf8)
        case .plist(let dictionary):
            return try RTSPSession.binaryPlist(dictionary)
        }
    }
}

/// Credentials for a password-protected receiver's HTTP digest challenge.
internal struct RTSPDigestInfo: Sendable, Equatable {
    let username: String
    let realm: String
    let password: String
    let nonce: String

    func authorization(method: String, uri: String) -> String {
        let ha1 = RTSPSession.md5Hex("\(username):\(realm):\(password)")
        let ha2 = RTSPSession.md5Hex("\(method):\(uri)")
        let response = RTSPSession.md5Hex("\(ha1):\(nonce):\(ha2)")
        return "Digest username=\"\(username)\", realm=\"\(realm)\", nonce=\"\(nonce)\", "
            + "uri=\"\(uri)\", response=\"\(response)\""
    }

    /// Parses `Digest realm="…", nonce="…"` as pyatv does, by splitting on quotes.
    static func parse(wwwAuthenticate: String, password: String) -> RTSPDigestInfo? {
        let parts = wwwAuthenticate.split(separator: "\"", omittingEmptySubsequences: false)
        guard parts.count >= 5 else { return nil }
        return RTSPDigestInfo(
            username: "SwiftATV",
            realm: String(parts[1]),
            password: password,
            nonce: String(parts[3])
        )
    }
}

/// RTSP/HTTP session over one TCP connection, after pyatv's `support/rtsp.py`.
///
/// Requests are serialized: each waits for its own response before the next is sent.
internal final class RTSPSession: @unchecked Sendable {
    static let userAgent = "AirPlay/550.10"
    static let bplistContentType = "application/x-apple-binary-plist"
    /// Asks the receiver to proceed unencrypted, followed by a static Curve25519 key it never verifies.
    static let authSetupBody =
        Data([0x01])
        + Data([
            0x59, 0x02, 0xED, 0xE9, 0x0D, 0x4E, 0xF2, 0xBD, 0x4C, 0xB6, 0x8A, 0x63, 0x30, 0x03, 0x82, 0x07,
            0xA9, 0x4D, 0xBD, 0x50, 0xD8, 0xAA, 0x46, 0x5B, 0x5D, 0x8C, 0x01, 0x2A, 0x0C, 0x7E, 0x1D, 0x4E,
        ])

    let socket: AirPlayTCPConnection
    let requestTimeout: TimeInterval
    let sessionID: UInt32
    let dacpID: String
    let activeRemote: UInt32

    private let lock = NSLock()
    private let serial = AsyncSerialLock()
    private var buffer = Data()
    private var cSeq = 0
    private var digest: RTSPDigestInfo?

    init(
        host: String,
        port: Int,
        requestTimeout: TimeInterval = defaultProtocolRequestTimeout,
        group: EventLoopGroup? = nil,
        sessionID: UInt32 = .random(in: 0...UInt32.max),
        dacpID: String = String(format: "%016llX", UInt64.random(in: 0...UInt64.max)),
        activeRemote: UInt32 = .random(in: 0...UInt32.max)
    ) {
        self.socket = AirPlayTCPConnection(host: host, port: port, group: group)
        self.requestTimeout = requestTimeout
        self.sessionID = sessionID
        self.dacpID = dacpID
        self.activeRemote = activeRemote
    }

    var localIP: String { socket.localIPAddress ?? "0.0.0.0" }
    var remoteIP: String { socket.remoteIPAddress ?? "0.0.0.0" }
    var uri: String { "rtsp://\(localIP)/\(sessionID)" }

    func connect() async throws(ATVError) {
        try await socket.connect(
            timeout: requestTimeout,
            timeoutContext: TimeoutContext(
                protocol: .airPlay, operation: "connect", requestID: "rtsp", duration: requestTimeout)
        )
    }

    func close() async {
        await socket.close()
    }

    func enableEncryption(outputKey: Data, inputKey: Data) {
        socket.enableEncryption(outputKey: outputKey, inputKey: inputKey)
    }

    // MARK: - RTSP methods

    func info() async throws(ATVError) -> [String: Any] {
        let response = try await exchange("GET", uri: "/info", allowError: true)
        guard response.statusCode == 200 else { return [:] }
        return Self.decodePlist(response.body) ?? [:]
    }

    func authSetup() async throws(ATVError) {
        _ = try await exchange(
            "POST",
            uri: "/auth-setup",
            contentType: "application/octet-stream",
            body: .data(Self.authSetupBody),
            protocolVersion: "HTTP/1.1"
        )
    }

    func announce(_ sdp: String, password: String?) async throws(ATVError) {
        let response = try await exchange(
            "ANNOUNCE",
            contentType: "application/sdp",
            body: .text(sdp),
            allowError: password != nil
        )
        guard response.statusCode == 401, let password else {
            try Self.validate(response)
            return
        }
        guard let challenge = response.headers["www-authenticate"],
            let info = RTSPDigestInfo.parse(wwwAuthenticate: challenge, password: password)
        else {
            throw ATVError.authenticationFailed("RAOP receiver requires a password but sent no digest challenge")
        }
        lock.withLock { digest = info }
        _ = try await exchange("ANNOUNCE", contentType: "application/sdp", body: .text(sdp))
    }

    func setup(headers: [String: String] = [:], body: RTSPBody? = nil) async throws(ATVError) -> AirPlayHTTPResponse {
        try await exchange("SETUP", headers: headers, body: body)
    }

    func record(headers: [String: String] = [:]) async throws(ATVError) {
        _ = try await exchange("RECORD", headers: headers)
    }

    func flush(headers: [String: String]) async throws(ATVError) {
        _ = try await exchange("FLUSH", headers: headers)
    }

    func setParameter(_ name: String, value: String) async throws(ATVError) {
        _ = try await exchange("SET_PARAMETER", contentType: "text/parameters", body: .text("\(name): \(value)"))
    }

    func setMetadata(rtspSession: Int, sequence: UInt16, rtpTime: UInt32, metadata: MediaMetadata)
        async throws(ATVError)
    {
        _ = try await exchange(
            "SET_PARAMETER",
            contentType: "application/x-dmap-tagged",
            headers: Self.rtpInfoHeaders(rtspSession: rtspSession, sequence: sequence, rtpTime: rtpTime),
            body: .data(DMAPTag.metadata(metadata))
        )
    }

    func setArtwork(rtspSession: Int, sequence: UInt16, rtpTime: UInt32, artwork: Data) async throws(ATVError) {
        _ = try await exchange(
            "SET_PARAMETER",
            contentType: Self.imageContentType(artwork),
            headers: Self.rtpInfoHeaders(rtspSession: rtspSession, sequence: sequence, rtpTime: rtpTime),
            body: .data(artwork)
        )
    }

    func feedback(allowError: Bool = false) async throws(ATVError) -> AirPlayHTTPResponse {
        try await exchange("POST", uri: "/feedback", allowError: allowError)
    }

    func teardown(rtspSession: Int) async throws(ATVError) {
        _ = try await exchange("TEARDOWN", headers: ["Session": "\(rtspSession)"], allowError: true)
    }

    /// Plain HTTP request on the same connection, without RTSP session headers.
    func http(
        _ method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        allowError: Bool = false
    ) async throws(ATVError) -> AirPlayHTTPResponse {
        let request = Self.buildRequest(
            method: method,
            uri: path,
            protocolVersion: "HTTP/1.1",
            headers: headers.merging(["User-Agent": Self.userAgent]) { current, _ in current },
            body: body
        )
        let response = try await send(request, requestID: "\(method) \(path)")
        if !allowError { try Self.validate(response) }
        return response
    }

    func exchange(
        _ method: String,
        uri: String? = nil,
        contentType: String? = nil,
        headers: [String: String] = [:],
        body: RTSPBody? = nil,
        allowError: Bool = false,
        protocolVersion: String = "RTSP/1.0"
    ) async throws(ATVError) -> AirPlayHTTPResponse {
        let target = uri ?? self.uri
        let (sequence, digest) = lock.withLock {
            defer { cSeq += 1 }
            return (cSeq, self.digest)
        }
        var allHeaders = sessionHeaders(cSeq: sequence)
        if let digest {
            allHeaders["Authorization"] = digest.authorization(method: method, uri: target)
        }
        if let contentType { allHeaders["Content-Type"] = contentType }
        if case .plist = body { allHeaders["Content-Type"] = Self.bplistContentType }
        allHeaders.merge(headers) { _, new in new }
        allHeaders["User-Agent"] = Self.userAgent

        let request = Self.buildRequest(
            method: method,
            uri: target,
            protocolVersion: protocolVersion,
            headers: allHeaders,
            body: try body?.encoded()
        )
        let response = try await send(request, requestID: "\(method) \(target)")
        if let echoed = response.headers["cseq"], Int(echoed) != sequence {
            throw ATVError.invalidResponse("RTSP response CSeq \(echoed) does not match request \(sequence)")
        }
        if !allowError { try Self.validate(response) }
        return response
    }

    func sessionHeaders(cSeq: Int) -> [String: String] {
        [
            "CSeq": "\(cSeq)",
            "DACP-ID": dacpID,
            "Active-Remote": "\(activeRemote)",
            "Client-Instance": dacpID,
        ]
    }

    // MARK: - Wire format

    static func buildRequest(
        method: String,
        uri: String,
        protocolVersion: String,
        headers: [String: String],
        body: Data?
    ) -> Data {
        var head = "\(method) \(uri) \(protocolVersion)\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        head += "Content-Length: \(body?.count ?? 0)\r\n\r\n"
        return Data(head.utf8) + (body ?? Data())
    }

    static func rtpInfoHeaders(rtspSession: Int, sequence: UInt16, rtpTime: UInt32) -> [String: String] {
        ["Session": "\(rtspSession)", "RTP-Info": "seq=\(sequence);rtptime=\(rtpTime)"]
    }

    static func imageContentType(_ data: Data) -> String {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
    }

    static func validate(_ response: AirPlayHTTPResponse) throws(ATVError) {
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 470 {
                throw ATVError.authenticationFailed(
                    "Receiver rejected request: \(response.statusCode) \(response.reason)")
            }
            throw ATVError.http(statusCode: response.statusCode, message: response.reason)
        }
    }

    static func md5Hex(_ string: String) -> String {
        Insecure.MD5.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func binaryPlist(_ value: Any) throws(ATVError) -> Data {
        do {
            return try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        } catch {
            throw ATVError.wrap(error)
        }
    }

    static func decodePlist(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    // MARK: - Transport

    private func send(_ request: Data, requestID: String) async throws(ATVError) -> AirPlayHTTPResponse {
        await serial.acquire()
        do {
            try await socket.send(request)
            let response = try await receiveResponse(requestID: requestID)
            await serial.release()
            return response
        } catch {
            await serial.release()
            throw error
        }
    }

    private func receiveResponse(requestID: String) async throws(ATVError) -> AirPlayHTTPResponse {
        let timeoutNs = try timeoutNanoseconds(from: requestTimeout, parameterName: "requestTimeout")
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let context = TimeoutContext(
            protocol: .airPlay,
            operation: "rtsp",
            requestID: requestID,
            duration: requestTimeout
        )
        while true {
            let parsed: Result<AirPlayHTTPResponse?, ATVError> = lock.withLock {
                do {
                    return .success(try AirPlayHTTPParser.parseResponse(from: &buffer))
                } catch let error as ATVError {
                    return .failure(error)
                } catch {
                    return .failure(ATVError.wrap(error))
                }
            }
            if let response = try parsed.get() {
                return response
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
            guard elapsed < timeoutNs else { throw ATVError.operationTimeout(context) }
            let data = try await socket.receive(
                timeout: TimeInterval(timeoutNs - elapsed) / 1_000_000_000,
                timeoutContext: context
            )
            lock.withLock { buffer.append(data) }
        }
    }
}

/// FIFO async mutex for serializing request/response exchanges.
internal actor AsyncSerialLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard isLocked else {
            isLocked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
