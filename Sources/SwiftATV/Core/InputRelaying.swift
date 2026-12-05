import Foundation

/// Keyboard relaying that prefers the protocol reporting a focused field.
///
/// Focus reads `.focused` if any protocol reports it, else the first known state.
///
/// Mutations fall through to the next protocol on `.notSupported` or `.invalidState`.
struct RelayingKeyboard: KeyboardController {
    let relayer: Relayer<KeyboardController>

    var textFocusState: KeyboardFocusState {
        get async {
            var result = KeyboardFocusState.unknown
            for implementation in relayer.all {
                let state = await implementation.textFocusState
                if state == .focused {
                    return state
                }
                if result == .unknown {
                    result = state
                }
            }
            return result
        }
    }

    var focusStateStream: AsyncStream<KeyboardFocusState> {
        let sources = relayer.all.map(\.focusStateStream)
        return AsyncStream { continuation in
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    for source in sources {
                        group.addTask {
                            for await state in source {
                                continuation.yield(state)
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func textGet() async throws(ATVError) -> String? {
        var result: String?
        try await call { result = try await $0.textGet() }
        return result
    }

    func textClear() async throws(ATVError) { try await call { try await $0.textClear() } }
    func textAppend(_ text: String) async throws(ATVError) { try await call { try await $0.textAppend(text) } }
    func textSet(_ text: String) async throws(ATVError) { try await call { try await $0.textSet(text) } }

    private func ordered() async -> [KeyboardController] {
        var ranked: [(rank: Int, implementation: KeyboardController)] = []
        for implementation in relayer.all {
            let rank: Int
            switch await implementation.textFocusState {
            case .focused: rank = 0
            case .unknown: rank = 1
            case .unfocused: rank = 2
            }
            ranked.append((rank, implementation))
        }
        return ranked.enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element.implementation)
    }

    private func call(_ action: (KeyboardController) async throws -> Void) async throws(ATVError) {
        var lastFallthrough: ATVError?
        for implementation in await ordered() {
            do {
                try await action(implementation)
                return
            } catch let error as ATVError {
                switch error {
                case .notSupported, .invalidState:
                    lastFallthrough = error
                default:
                    throw error
                }
            } catch {
                throw ATVError.wrap(error)
            }
        }
        throw lastFallthrough ?? ATVError.notSupported("Keyboard not available")
    }
}

/// Siri relaying: button presses put Companion last, since tvOS acknowledges its `_hidC`
/// Siri command but ignores it; voice input tries Companion first, as the iPhone remote does.
struct RelayingSiri: SiriController {
    let relayer: Relayer<SiriController>

    func siri(action: InputAction) async throws(ATVError) {
        try await call(buttonOrder) { try await $0.siri(action: action) }
    }

    func setSiriButton(pressed: Bool) async throws(ATVError) {
        try await call(buttonOrder) { try await $0.setSiriButton(pressed: pressed) }
    }

    func startVoiceInput(format: VoiceInputFormat) async throws(ATVError) -> any VoiceInputSession {
        var session: (any VoiceInputSession)?
        try await call(order(companionFirst: true)) { session = try await $0.startVoiceInput(format: format) }
        guard let session else {
            throw ATVError.notSupported("Voice input not available")
        }
        return session
    }

    private var buttonOrder: [SiriController] { order(companionFirst: false) }

    private func order(companionFirst: Bool) -> [SiriController] {
        let protocols = relayer.registeredProtocols
        let companion = protocols.filter { $0 == .companion }
        let others = protocols.filter { $0 != .companion }
        return (companionFirst ? companion + others : others + companion).compactMap { relayer.get(for: $0) }
    }

    private func call(
        _ implementations: [SiriController],
        _ action: (SiriController) async throws -> Void
    ) async throws(ATVError) {
        var lastUnsupported: ATVError?
        for implementation in implementations {
            do {
                try await action(implementation)
                return
            } catch let error as ATVError {
                guard case .notSupported = error else { throw error }
                lastUnsupported = error
            } catch {
                throw ATVError.wrap(error)
            }
        }
        throw lastUnsupported ?? ATVError.notSupported("Siri not available")
    }
}

struct UnsupportedGameControllers: GameControllerInput {
    func register(_ descriptor: GameControllerDescriptor) async throws(ATVError) -> any VirtualGameController {
        throw ATVError.notSupported("Game controllers not available")
    }
}
