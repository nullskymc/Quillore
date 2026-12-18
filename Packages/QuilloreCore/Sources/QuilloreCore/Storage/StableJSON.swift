import Foundation

public enum StableJSON {
    public static func data(from object: Any, pretty: Bool) throws -> Data {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty {
            options.insert(.prettyPrinted)
        }
        var data = try JSONSerialization.data(withJSONObject: object, options: options)
        if pretty, data.last != 0x0A {
            data.append(0x0A)
        }
        return data
    }

    public static func string(from object: Any, pretty: Bool) throws -> String {
        String(decoding: try data(from: object, pretty: pretty), as: UTF8.self)
    }

    public static func object(from text: String) throws -> Any {
        guard let data = text.data(using: .utf8) else {
            throw LibraryError.invalidArgument("JSON is not valid UTF-8")
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    public static func value(_ text: String?) -> Any {
        if let text { return text }
        return NSNull()
    }

    static func value(_ number: Int?) -> Any {
        if let number { return number }
        return NSNull()
    }

    static func value(_ number: Int64?) -> Any {
        if let number { return number }
        return NSNull()
    }

    static func value(_ number: Double?) -> Any {
        if let number { return number }
        return NSNull()
    }

    static func value(_ flag: Bool?) -> Any {
        if let flag { return flag }
        return NSNull()
    }
}

enum WriteToken {
    static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for _ in 0..<16 {
            bytes.append(UInt8.random(in: .min ... .max, using: &generator))
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
