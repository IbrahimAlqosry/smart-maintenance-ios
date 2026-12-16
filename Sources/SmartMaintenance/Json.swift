// A small JSON value, reader and writer, so the SDK has no dependencies on Apple platforms. The writer produces exactly
// what JavaScript's JSON.stringify produces for the same values: the command signature covers such a string.
import Foundation

public enum JSON: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    public subscript(key: String) -> JSON? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var int: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d) where d == d.rounded() && abs(d) < 9e15: return Int(d)
        default: return nil
        }
    }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var number: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }
    public var array: [JSON]? { if case .array(let a) = self { return a }; return nil }
    public var object: [String: JSON]? { if case .object(let o) = self { return o }; return nil }
    public var isNull: Bool { if case .null = self { return true }; return false }

    /// From plain Swift values: String, Bool, integers, Double, arrays, [String: Any], nil, JSON.
    public init(_ any: Any?) {
        // Checked by exact type first: on Apple platforms 1 as Any can be cast to Bool (and true to Int)
        if let a = any, type(of: a) == Bool.self, let b = a as? Bool { self = .bool(b); return }
        switch any {
        case nil: self = .null
        case is NSNull: self = .null
        case let j as JSON: self = j
        case let s as String: self = .string(s)
        case let i as Int: self = .int(Int64(i))
        case let i as Int64: self = .int(i)
        case let i as Int32: self = .int(Int64(i))
        case let d as Double: self = .double(d)
        case let f as Float: self = .double(Double(f))
        case let a as [Any?]: self = .array(a.map { JSON($0) })
        case let o as [String: Any?]: self = .object(o.mapValues { JSON($0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSON($0) })
        case let a as [Any]: self = .array(a.map { JSON($0) })
        case let d as Date: self = .string(isoString(d))
        case let .some(other): self = .string(String(describing: other))
        }
    }

    // MARK: writing

    public func stringify() -> String {
        var out = ""
        write(&out)
        return out
    }

    private func write(_ out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d):
            if d.isNaN || d.isInfinite { out += "null" } else if d == d.rounded() && abs(d) < 1e15 { out += String(Int64(d)) } else { out += String(d) }
        case .string(let s): JSON.quote(s, into: &out)
        case .array(let a):
            out += "["
            for (i, x) in a.enumerated() {
                if i > 0 { out += "," }
                x.write(&out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            for (i, k) in o.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                JSON.quote(k, into: &out)
                out += ":"
                o[k]!.write(&out)
            }
            out += "}"
        }
    }

    /// As JSON.stringify: escapes ", \ and control characters; everything else stays as it is.
    static func quote(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 {
                    let h = String(u.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - h.count) + h
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        out += "\""
    }

    // MARK: reading

    public static func parse(_ text: String) throws -> JSON {
        var r = Reader(bytes: Array(text.utf8))
        r.space()
        let v = try r.value()
        r.space()
        if r.i != r.bytes.count { throw JSONError.bad("Extra text after JSON at \(r.i)") }
        return v
    }

    public static func parse(_ data: Data) throws -> JSON {
        guard let s = String(data: data, encoding: .utf8) else { throw JSONError.bad("Not UTF-8") }
        return try parse(s)
    }

    private struct Reader {
        let bytes: [UInt8]
        var i = 0

        mutating func space() {
            while i < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[i]) { i += 1 }
        }

        mutating func value() throws -> JSON {
            guard i < bytes.count else { throw JSONError.bad("Unexpected end of JSON") }
            switch bytes[i] {
            case UInt8(ascii: "{"): return try obj()
            case UInt8(ascii: "["): return try arr()
            case UInt8(ascii: "\""): return .string(try str())
            case UInt8(ascii: "t"): try word("true"); return .bool(true)
            case UInt8(ascii: "f"): try word("false"); return .bool(false)
            case UInt8(ascii: "n"): try word("null"); return .null
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try num()
            default: throw JSONError.bad("Bad JSON at \(i)")
            }
        }

        mutating func word(_ w: String) throws {
            let u = Array(w.utf8)
            guard i + u.count <= bytes.count, Array(bytes[i..<i + u.count]) == u else { throw JSONError.bad("Bad JSON at \(i)") }
            i += u.count
        }

        mutating func expect(_ c: Character) throws {
            space()
            guard i < bytes.count, bytes[i] == c.asciiValue! else { throw JSONError.bad("Expected \(c) at \(i)") }
            i += 1
        }

        mutating func obj() throws -> JSON {
            var o: [String: JSON] = [:]
            i += 1
            space()
            if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(o) }
            while true {
                space()
                guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw JSONError.bad("Expected a key at \(i)") }
                let k = try str()
                try expect(":")
                space()
                o[k] = try value()
                space()
                guard i < bytes.count else { throw JSONError.bad("Unexpected end of JSON") }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(o) }
                throw JSONError.bad("Expected , or } at \(i)")
            }
        }

        mutating func arr() throws -> JSON {
            var a: [JSON] = []
            i += 1
            space()
            if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(a) }
            while true {
                space()
                a.append(try value())
                space()
                guard i < bytes.count else { throw JSONError.bad("Unexpected end of JSON") }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(a) }
                throw JSONError.bad("Expected , or ] at \(i)")
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard i + 4 <= bytes.count, let v = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16) else {
                throw JSONError.bad("Bad \\u escape at \(i)")
            }
            i += 4
            return v
        }

        mutating func str() throws -> String {
            i += 1
            var out = [UInt8]()
            while true {
                guard i < bytes.count else { throw JSONError.bad("Unterminated string") }
                let c = bytes[i]
                i += 1
                if c == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
                if c < 0x20 { throw JSONError.bad("Control character in string") }
                if c != UInt8(ascii: "\\") { out.append(c); continue }
                guard i < bytes.count else { throw JSONError.bad("Unterminated string") }
                let e = bytes[i]
                i += 1
                var scalar: UInt32
                switch e {
                case UInt8(ascii: "\""): scalar = 0x22
                case UInt8(ascii: "\\"): scalar = 0x5C
                case UInt8(ascii: "/"): scalar = 0x2F
                case UInt8(ascii: "b"): scalar = 0x08
                case UInt8(ascii: "f"): scalar = 0x0C
                case UInt8(ascii: "n"): scalar = 0x0A
                case UInt8(ascii: "r"): scalar = 0x0D
                case UInt8(ascii: "t"): scalar = 0x09
                case UInt8(ascii: "u"):
                    scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar), i + 6 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                        let save = i
                        i += 2
                        let low = try hex4()
                        if (0xDC00...0xDFFF).contains(low) { scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00) } else { i = save }
                    }
                default: throw JSONError.bad("Bad escape at \(i)")
                }
                let u = Unicode.Scalar(scalar) ?? "\u{FFFD}"
                out.append(contentsOf: Array(String(Character(u)).utf8))
            }
        }

        mutating func num() throws -> JSON {
            let start = i
            var frac = false
            if bytes[i] == UInt8(ascii: "-") { i += 1 }
            while i < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[i]) { i += 1 }
            if i < bytes.count, bytes[i] == UInt8(ascii: ".") {
                frac = true
                i += 1
                while i < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[i]) { i += 1 }
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
                frac = true
                i += 1
                if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
                while i < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[i]) { i += 1 }
            }
            let t = String(decoding: bytes[start..<i], as: UTF8.self)
            if !frac, let n = Int64(t) { return .int(n) }
            guard let d = Double(t) else { throw JSONError.bad("Bad number at \(start)") }
            return .double(d)
        }
    }
}

public enum JSONError: Error, CustomStringConvertible {
    case bad(String)
    public var description: String { if case .bad(let s) = self { return s }; return "JSON error" }
}

private let isoWithMs: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private let isoPlain = ISO8601DateFormatter()

/// `2026-01-01T00:00:00.000Z`, like JavaScript's toISOString.
func isoString(_ d: Date) -> String { isoWithMs.string(from: d) }

/// Accepts with or without fractional seconds.
func parseIso(_ s: String?) -> Date? {
    guard let s = s else { return nil }
    return isoWithMs.date(from: s) ?? isoPlain.date(from: s)
}
