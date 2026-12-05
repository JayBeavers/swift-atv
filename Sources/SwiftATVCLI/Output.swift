import Foundation

/// An ordered JSON field list; order is preserved in the rendered output.
public typealias JSONFields = [(String, JSONValue)]

/// A JSON value whose object keys keep their insertion order when rendered.
public indirect enum JSONValue: Sendable, CustomStringConvertible {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object(JSONFields)

    /// Wrap an optional string, rendering `nil` as `null`.
    public static func optional(_ value: String?) -> JSONValue {
        value.map(JSONValue.string) ?? .null
    }

    /// Wrap an optional integer, rendering `nil` as `null`.
    public static func optional(_ value: Int?) -> JSONValue {
        value.map(JSONValue.int) ?? .null
    }

    /// Single-line JSON using `", "` and `": "` separators, as pyatv's `atvscript` prints.
    public var description: String {
        var out = ""
        render(into: &out)
        return out
    }

    private func render(into out: inout String) {
        switch self {
        case .string(let value):
            Self.renderString(value, into: &out)
        case .int(let value):
            out += String(value)
        case .double(let value):
            out += value.isFinite ? String(value) : "null"
        case .bool(let value):
            out += value ? "true" : "false"
        case .null:
            out += "null"
        case .array(let values):
            out += "["
            for (index, value) in values.enumerated() {
                if index > 0 { out += ", " }
                value.render(into: &out)
            }
            out += "]"
        case .object(let fields):
            out += "{"
            for (index, field) in fields.enumerated() {
                if index > 0 { out += ", " }
                Self.renderString(field.0, into: &out)
                out += ": "
                field.1.render(into: &out)
            }
            out += "}"
        }
    }

    private static func renderString(_ value: String, into out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case let control where control.value < 0x20:
                out += String(format: "\\u%04x", control.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }
}

/// Serialized line output shared by concurrent tasks such as `push_updates`.
public final class OutputSink: @unchecked Sendable {
    private let lock = NSLock()
    private let writeLine: @Sendable (String) -> Void

    public init(writeLine: @escaping @Sendable (String) -> Void) {
        self.writeLine = writeLine
    }

    /// Standard output, flushed after every line so pipes see each result immediately.
    public static let standardOutput = OutputSink { line in
        print(line)
        fflush(stdout)
    }

    public func write(_ line: String) {
        lock.withLock { writeLine(line) }
    }
}

/// Prints command results either as text or as `atvscript`-style JSON lines.
public struct Reporter: Sendable {
    public let json: Bool
    public let sink: OutputSink
    public let now: @Sendable () -> Date

    public init(json: Bool, sink: OutputSink = .standardOutput, now: @escaping @Sendable () -> Date = { Date() }) {
        self.json = json
        self.sink = sink
        self.now = now
    }

    /// Report a successful result: one JSON object in JSON mode, `text` otherwise.
    public func success(_ fields: JSONFields, text: @autoclosure () -> String) {
        if json {
            sink.write(Self.envelope(result: "success", date: now(), fields: fields).description)
        } else {
            let line = text()
            if !line.isEmpty { sink.write(line) }
        }
    }

    /// Report a failure. Text mode writes to standard error.
    public func failure(_ error: any Error, extra: JSONFields = []) {
        if json {
            var fields: JSONFields = []
            if let code = CLIErrorCode(error) {
                fields.append(("error", .string(code.rawValue)))
            }
            fields.append(("exception", .string(Self.message(for: error))))
            sink.write(Self.envelope(result: "failure", date: now(), fields: fields + extra).description)
        } else {
            FileHandle.standardError.write(Data("Error: \(Self.message(for: error))\n".utf8))
        }
    }

    /// The `atvscript` result envelope: `result`, `datetime`, then the command's fields.
    public static func envelope(result: String, date: Date, fields: JSONFields) -> JSONValue {
        .object([("result", .string(result)), ("datetime", .string(timestamp(date)))] + fields)
    }

    /// ISO 8601 with fractional seconds and the local UTC offset.
    public static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    static func message(for error: any Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }
}
