// OWNER: W1 (Core)
import Foundation

// Forward- and backward-compatible project decoding.
//
// Saved projects must keep opening as the model grows. Every model type decodes with these helpers:
// a key that is missing (a file saved before the field existed) takes the field's default, a key the
// decoder doesn't know (a file saved by a newer version) is ignored, and a closed set of named values
// (blend modes, label colors) falls back to its default when it meets a name it doesn't know. Encoding
// stays synthesized, so the coding keys are the property names and never change.

extension KeyedDecodingContainer {
    /// The value at `key`, or `fallback` when the key is missing or null.
    func value<T: Decodable>(_ key: Key, or fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }

    /// The value at `key`, or `fallback` when the key is missing, null or holds something this version
    /// can't read (an enum case added later). Use for leaf values whose loss doesn't change the edit.
    func lenient<T: Decodable>(_ key: Key, or fallback: @autoclosure () -> T) -> T {
        guard let value = try? decodeIfPresent(T.self, forKey: key) else { return fallback() }
        return value
    }

    /// An optional value at `key`: nil when missing, null or unreadable.
    func lenientOptional<T: Decodable>(_ key: Key) -> T? {
        (try? decodeIfPresent(T.self, forKey: key)) ?? nil
    }

    /// An array at `key` that skips elements this version can't read instead of failing the whole file.
    func lenientArray<T: Decodable>(_ key: Key) throws -> [T] {
        guard contains(key), try !decodeNil(forKey: key) else { return [] }
        var container = try nestedUnkeyedContainer(forKey: key)
        var result: [T] = []
        if let count = container.count { result.reserveCapacity(count) }
        while !container.isAtEnd {
            if let element = try? container.decode(T.self) { result.append(element) }
            else if (try? container.decode(SkippedValue.self)) == nil { break }
        }
        return result
    }
}

extension KeyedDecodingContainer {
    /// A string-keyed dictionary at `key` that drops entries this version can't read.
    func lenientDictionary<T: Decodable>(_ key: Key) -> [String: T] {
        guard let container = try? nestedContainer(keyedBy: AnyCodingKey.self, forKey: key) else { return [:] }
        var result: [String: T] = [:]
        for entry in container.allKeys {
            if let value = try? container.decode(T.self, forKey: entry) { result[entry.stringValue] = value }
        }
        return result
    }
}

struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

/// Consumes one value of any shape, so an unreadable array element can be stepped over.
private struct SkippedValue: Decodable {
    init(from decoder: any Decoder) throws {}
}
