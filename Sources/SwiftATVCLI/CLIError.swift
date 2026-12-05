import Foundation
import SwiftATV

/// Errors raised by the command-line tool itself rather than by SwiftATV.
public enum CLIError: Error, LocalizedError, Equatable {
    case deviceNotFound(String)
    case ambiguousDevice([String])
    case unsupportedPlatform(String)
    case invalidArgument(String)
    case settings(String)
    case nothingToPair(String)

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let detail):
            return "Device not found: \(detail)"
        case .ambiguousDevice(let names):
            return "Several devices found (\(names.joined(separator: ", "))); select one with --id, --name or --address"
        case .unsupportedPlatform(let detail):
            return "Not supported on this platform: \(detail)"
        case .invalidArgument(let detail):
            return "Invalid argument: \(detail)"
        case .settings(let detail):
            return "Settings error: \(detail)"
        case .nothingToPair(let detail):
            return "Nothing to pair: \(detail)"
        }
    }
}

/// Well-defined `error` values in JSON failure output, matching `atvscript`.
public enum CLIErrorCode: String, Sendable {
    case deviceNotFound = "device_not_found"
    case unsupportedCommand = "unsupported_command"

    init?(_ error: any Error) {
        switch error {
        case CLIError.deviceNotFound, CLIError.ambiguousDevice:
            self = .deviceNotFound
        case ATVError.notSupported, ATVError.noService:
            self = .unsupportedCommand
        default:
            return nil
        }
    }
}
