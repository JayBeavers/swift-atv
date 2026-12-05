import Foundation

/// Siri button over Companion `_hidC`. Companion has no voice-input channel.
public struct CompanionSiri: SiriController, Sendable {
    private let handler: CompanionProtocolHandler

    public init(protocol handler: CompanionProtocolHandler) {
        self.handler = handler
    }

    public func siri(action: InputAction) async throws(ATVError) {
        let pressCount = action == .doubleTap ? 2 : 1
        for press in 0..<pressCount {
            try await setSiriButton(pressed: true)
            try? await Task.sleep(nanoseconds: action == .hold ? 1_000_000_000 : 20_000_000)
            try await setSiriButton(pressed: false)
            if press + 1 < pressCount {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    public func setSiriButton(pressed: Bool) async throws(ATVError) {
        _ = try await handler.sendRequest("_hidC", content: Self.buttonContent(pressed: pressed))
    }

    public func startVoiceInput(format: VoiceInputFormat) async throws(ATVError) -> any VoiceInputSession {
        throw ATVError.notSupported("Companion has no voice input channel")
    }

    internal static func buttonContent(pressed: Bool) -> OPACK.Value {
        .dictionary([
            ("_hBtS", .uint(pressed ? 1 : 2)),
            ("_hidC", .uint(UInt64(HIDCommand.siri.rawValue))),
        ])
    }
}
