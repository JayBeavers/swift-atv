import ArgumentParser
import Foundation
import SwiftATV

/// `push_updates`.
enum PushCommands {
    static let group = CommandGroup(name: "Push updates", subcommands: [PushUpdates.self])

    struct PushUpdates: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "push_updates",
            abstract: "Print playing, power, volume, output-device and focus updates until ENTER is pressed.",
            discussion: "Exits non-zero when the connection closes or is lost."
        )

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let device = connection.device
            reporter.report(.power(await device.power.powerState))
            try await device.pushUpdater.start()
            let end = await Self.watch(device, reporter: reporter)
            await device.pushUpdater.stop()
            reporter.report(end)
            if end.isFailure { throw ExitCode.failure }
        }

        private static func watch(_ device: any AppleTVDevice, reporter: Reporter) async -> PushEvent {
            await withTaskGroup(of: PushEvent?.self) { group in
                group.addTask { await forward(device.pushUpdater.playingStream, PushEvent.playing, reporter) }
                group.addTask { await forward(device.power.powerStateStream, PushEvent.power, reporter) }
                group.addTask { await forward(device.audio.volumeStream, PushEvent.volume, reporter) }
                group.addTask { await forward(device.audio.outputDevicesStream, PushEvent.outputDevices, reporter) }
                group.addTask { await forward(device.keyboard.focusStateStream, PushEvent.focus, reporter) }
                group.addTask {
                    for await event in device.deviceEvents {
                        switch event {
                        case .connectionClosed: return .connectionClosed
                        case .connectionLost(let error): return .connectionLost(Reporter.message(for: error))
                        }
                    }
                    return nil
                }
                group.addTask {
                    for await _ in standardInputLines() { return .finished }
                    return .finished
                }
                for await end in group {
                    guard let end else { continue }
                    group.cancelAll()
                    return end
                }
                return .finished
            }
        }

        private static func forward<Value: Sendable>(
            _ stream: AsyncStream<Value>,
            _ event: (Value) -> PushEvent,
            _ reporter: Reporter
        ) async -> PushEvent? {
            for await value in stream { reporter.report(event(value)) }
            return nil
        }
    }
}

/// One `push_updates` line, shaped like `atvscript`'s.
public enum PushEvent: Sendable {
    case playing(Playing)
    case power(PowerState)
    case volume(Float)
    case outputDevices([OutputDevice])
    case focus(KeyboardFocusState)
    case finished
    case connectionClosed
    case connectionLost(String)

    public var isFailure: Bool {
        switch self {
        case .connectionClosed, .connectionLost: return true
        default: return false
        }
    }

    public var fields: JSONFields {
        switch self {
        case .playing(let playing): return Format.playing(playing)
        case .power(let state): return [("power_state", .string(Format.token(state)))]
        case .volume(let volume): return [("volume", .double(Double(volume)))]
        case .outputDevices(let devices): return [("output_devices", .array(devices.map(Format.outputDevice)))]
        case .focus(let state): return [("focus_state", .string(Format.token(state)))]
        case .finished: return [("push_updates", .string("finished"))]
        case .connectionClosed: return [("connection", .string("closed"))]
        case .connectionLost(let message): return [("exception", .string(message)), ("connection", .string("lost"))]
        }
    }

    public var text: String {
        switch self {
        case .playing(let playing): return Format.playingText(playing) + "\n" + String(repeating: "-", count: 20)
        case .power(let state): return "Power state: \(state)"
        case .volume(let volume): return "Volume: \(volume)"
        case .outputDevices(let devices): return "Output devices: \(devices.map(\.description).joined(separator: ", "))"
        case .focus(let state): return "Focus state: \(state)"
        case .finished: return ""
        case .connectionClosed: return "Connection closed."
        case .connectionLost(let message): return "Connection lost: \(message)"
        }
    }
}

extension Reporter {
    func report(_ event: PushEvent) {
        if event.isFailure && json {
            sink.write(Self.envelope(result: "failure", date: now(), fields: event.fields).description)
        } else {
            success(event.fields, text: event.text)
        }
    }
}

/// Lines from standard input, read on a dedicated thread so the cooperative pool never blocks.
func standardInputLines() -> AsyncStream<String> {
    AsyncStream { continuation in
        Thread {
            while let line = readLine() { continuation.yield(line) }
            continuation.finish()
        }.start()
    }
}
