import Foundation

/// Plays a URL on an AirPlay receiver and waits until playback ends, after pyatv's `airplay/player.py`.
internal struct AirPlayPlayer: Sendable {
    static let playRetries = 3
    static let waitRetries = 5

    let rtsp: RTSPSession
    let streamProtocol: any RAOPStreamProtocol
    var retryDelay: UInt64 = 1_000_000_000
    var pollInterval: UInt64 = 1_000_000_000
    var startTimeout: UInt64 = 30_000_000_000

    func play(url: String, position: Double, timingPort: Int) async throws(ATVError) {
        if streamProtocol.supportsPlayQueue {
            try await playQueued(url: url, position: position, timingPort: timingPort)
            return
        }
        var retry = 0
        while retry < Self.playRetries {
            let response = try await streamProtocol.playURL(timingPort: timingPort, url: url, position: position)
            switch Self.classify(response.statusCode) {
            case .retry:
                retry += 1
                try? await Task.sleep(nanoseconds: retryDelay)
                continue
            case .failure:
                throw ATVError.authenticationFailed("AirPlay /play failed with status code \(response.statusCode)")
            case .success:
                try await waitForMediaToEnd()
                return
            }
        }
        throw ATVError.protocolError("AirPlay /play failed after \(Self.playRetries) retries")
    }

    private func playQueued(url: String, position: Double, timingPort: Int) async throws(ATVError) {
        let (events, continuation) = AsyncStream.makeStream(of: AirPlayPlaybackEvent.self)
        let timer = Task { [startTimeout] in
            try? await Task.sleep(nanoseconds: startTimeout)
            continuation.yield(.startTimedOut)
        }
        defer {
            timer.cancel()
            continuation.finish()
        }
        try await streamProtocol.queueURL(timingPort: timingPort, url: url, position: position, events: continuation)
        try await Self.waitForQueuedMedia(events)
    }

    /// Returns when started media stops or the receiver closes; throws if it never starts.
    static func waitForQueuedMedia(_ events: AsyncStream<AirPlayPlaybackEvent>) async throws(ATVError) {
        var started = false
        for await event in events {
            switch event {
            case .state("playing"), .state("paused"):
                started = true
            case .state("stopped"):
                guard started else { throw ATVError.protocolError("AirPlay receiver stopped before the media played") }
                return
            case .state:
                continue
            case .closed:
                guard started else { throw ATVError.connectionLost("AirPlay event channel closed before playback") }
                return
            case .startTimedOut:
                guard started else { throw ATVError.protocolError("AirPlay media did not start playing") }
            }
        }
    }

    enum PlayOutcome: Equatable {
        case success
        case retry
        case failure
    }

    /// AirPlay sometimes answers 500 and then works on a retry; other 4xx/5xx are final.
    static func classify(_ statusCode: Int) -> PlayOutcome {
        if statusCode == 500 { return .retry }
        if (400..<600).contains(statusCode) { return .failure }
        return .success
    }

    /// Outcome of one `/playback-info` poll.
    enum PollState: Equatable {
        case playing
        case notPlaying
        case failed(String)
    }

    static func pollState(_ body: Data) -> PollState {
        let parsed = RTSPSession.decodePlist(body) ?? [:]
        if let error = parsed["error"] as? [String: Any] {
            let code = error["code"].map { "\($0)" } ?? "unknown"
            let domain = error["domain"].map { "\($0)" } ?? "unknown domain"
            return .failed("got error \(code) (\(domain)) when playing video")
        }
        return parsed["duration"] != nil ? .playing : .notPlaying
    }

    private func waitForMediaToEnd() async throws(ATVError) {
        var attempts = Self.waitRetries
        while true {
            let response: AirPlayHTTPResponse
            do {
                response = try await rtsp.http("GET", path: "/playback-info", allowError: true)
            } catch {
                switch error {
                case .connectionLost, .connectionFailed: return
                default: throw error
                }
            }
            switch Self.pollState(response.body) {
            case .failed(let message):
                throw ATVError.protocolError(message)
            case .playing:
                attempts = -1
            case .notPlaying:
                if attempts < 0 { return }
                attempts -= 1
                if attempts < 0 { return }
            }
            do {
                try await Task.sleep(nanoseconds: pollInterval)
            } catch {
                return
            }
        }
    }
}
