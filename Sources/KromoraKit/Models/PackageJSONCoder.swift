import Foundation

/// The durable JSON configuration shared by every portable-package record and sidecar.
enum PackageJSONCoder {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder().decode(type, from: data)
    }
}

/// A JSON key that can be any member name, so a record's hand-written `Codable` conformance can
/// decode and re-encode members it does not know (P2-03 unknown-field preservation). Known keys
/// are addressed by the same key type, which keeps one keyed container for both.
struct PortablePackageDynamicKey: CodingKey, Hashable, Sendable {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) { self.stringValue = stringValue }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

extension PortablePackageDynamicKey: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self.stringValue = value }
}

/// A JSON value retained verbatim (semantically) from a record member this build does not
/// interpret. Re-encoding a record emits these members again, so an older writer that rewrites a
/// record written by a newer build does not silently delete the newer build's additive fields.
/// The manifest, membership shard and asset record keep their raw member bytes at the top level
/// (see `PortablePackageJSON` in PortableLibraryPackage.swift); nested records use this value.
enum PortablePackageRawJSONValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case unsigned(UInt64)
    case signed(Int64)
    case double(Double)
    case string(String)
    case array([PortablePackageRawJSONValue])
    case object([String: PortablePackageRawJSONValue])
}

extension PortablePackageRawJSONValue: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .unsigned(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .signed(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([PortablePackageRawJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(
                try container.decode([String: PortablePackageRawJSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .unsigned(let value): try container.encode(value)
        case .signed(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let values): try container.encode(values)
        case .object(let members): try container.encode(members)
        }
    }
}

extension KeyedDecodingContainer where Key == PortablePackageDynamicKey {
    /// Every member whose key is not one of `knownKeys`, decoded as a retained raw value.
    func decodeUnknownJSONValues(
        excludingKnownKeys knownKeys: Set<String>
    ) throws -> [String: PortablePackageRawJSONValue] {
        var unknown: [String: PortablePackageRawJSONValue] = [:]
        for key in allKeys where !knownKeys.contains(key.stringValue) {
            unknown[key.stringValue] = try decode(
                PortablePackageRawJSONValue.self, forKey: key)
        }
        return unknown
    }
}

extension KeyedEncodingContainer where Key == PortablePackageDynamicKey {
    /// Writes retained unknown members beside the known members a record already encoded.
    mutating func encodeUnknownJSONValues(
        _ unknown: [String: PortablePackageRawJSONValue]
    ) throws {
        for (key, value) in unknown {
            try encode(value, forKey: PortablePackageDynamicKey(key))
        }
    }
}

