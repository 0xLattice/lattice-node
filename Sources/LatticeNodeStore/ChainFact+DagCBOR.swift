import Foundation
import Lattice
import UInt256
import cashew

// The facts the node journals read and write their own DAG-CBOR. Through
// `Codable` each was parsed into a tree of values, decoded from it, then
// encoded again to check it was canonical: a boot reads every fact of every
// hosted chain, millions of them. The bytes are those `Codable` writes, the
// shape the store already holds (`ChainFactEncodingTests`): `{case: {"_0":
// fields}}`, keys in DAG-CBOR order, an absent optional left out.

extension ChainFact: @retroactive DagCBORCodable {
    public init(dagCBOR reader: inout DagCBORReader) throws {
        guard try reader.readMapCount() == 1 else { throw DagCBORError.invalidCBOR }
        let kind = try reader.readText()
        guard try reader.readMapCount() == 1 else { throw DagCBORError.invalidCBOR }
        try reader.readKey("_0")
        switch kind {
        case "work": self = .work(try Self.work(&reader))
        case "block": self = .block(try Self.block(&reader))
        case "exclusion": self = .exclusion(ChainExclusionFact(blockHash: try Self.blockHash(&reader)))
        case "validation": self = .validation(ChainValidationFact(blockHash: try Self.blockHash(&reader)))
        default: throw DagCBORError.invalidCBOR
        }
    }

    public func writeDagCBOR(to writer: inout DagCBORWriter) throws {
        try writer.writeMapHeader(count: 1)
        switch self {
        case .work(let fact):
            try Self.open("work", &writer)
            try writer.writeMapHeader(count: 2)
            writer.writeText("blockHash")
            writer.writeText(fact.blockHash)
            writer.writeText("contribution")
            try Self.write(fact.contribution, &writer)
        case .block(let fact):
            try Self.open("block", &writer)
            try Self.write(fact, &writer)
        case .exclusion(let fact):
            try Self.open("exclusion", &writer)
            try Self.writeBlockHash(fact.blockHash, &writer)
        case .validation(let fact):
            try Self.open("validation", &writer)
            try Self.writeBlockHash(fact.blockHash, &writer)
        }
    }

    private static func open(_ kind: String, _ writer: inout DagCBORWriter) throws {
        writer.writeText(kind)
        try writer.writeMapHeader(count: 1)
        writer.writeText("_0")
    }

    private static func blockHash(_ reader: inout DagCBORReader) throws -> String {
        guard try reader.readMapCount() == 1 else { throw DagCBORError.invalidCBOR }
        try reader.readKey("blockHash")
        return try reader.readText()
    }

    private static func writeBlockHash(_ hash: String, _ writer: inout DagCBORWriter) throws {
        try writer.writeMapHeader(count: 1)
        writer.writeText("blockHash")
        writer.writeText(hash)
    }

    private static func work(_ reader: inout DagCBORReader) throws -> ChainWorkFact {
        guard try reader.readMapCount() == 2 else { throw DagCBORError.invalidCBOR }
        try reader.readKey("blockHash")
        let blockHash = try reader.readText()
        try reader.readKey("contribution")
        guard try reader.readMapCount() == 2 else { throw DagCBORError.invalidCBOR }
        try reader.readKey("id")
        let id = try reader.readText()
        try reader.readKey("work")
        let work = try UInt256(dagCBOR: &reader)
        // Lattice builds a contribution only through its `Decodable` init,
        // which also makes its id canonical.
        let contribution = try VerifiedWorkContribution(from: ContributionFields(id: id, work: work))
        return ChainWorkFact(blockHash: blockHash, contribution: contribution)
    }

    private static func write(_ contribution: VerifiedWorkContribution, _ writer: inout DagCBORWriter) throws {
        try write(id: contribution.id, work: contribution.work, &writer)
    }

    private static func write(id: String, work: UInt256, _ writer: inout DagCBORWriter) throws {
        try writer.writeMapHeader(count: 2)
        writer.writeText("id")
        writer.writeText(id)
        writer.writeText("work")
        try work.writeDagCBOR(to: &writer)
    }

    // ChainBlockFact's keys in DAG-CBOR order: shorter first, then bytewise.
    private static func block(_ reader: inout DagCBORReader) throws -> ChainBlockFact {
        let count = try reader.readMapCount()
        try reader.readKey("target")
        let target = try reader.readText()
        try reader.readKey("specCID")
        let specCID = try reader.readText()
        try reader.readKey("blockHash")
        let blockHash = try reader.readText()
        try reader.readKey("timestamp")
        let timestamp = try reader.readInt64()
        try reader.readKey("nextTarget")
        let nextTarget = try reader.readText()
        try reader.readKey("blockHeight")
        let blockHeight = try reader.readUInt64()
        try reader.readKey("postStateCID")
        let postStateCID = try reader.readText()
        try reader.readKey("prevStateCID")
        let prevStateCID = try reader.readText()
        var read = 8
        let parentStateCID = reader.consumeKey("parentStateCID") ? try reader.readText() : nil
        let parentBlockHash = reader.consumeKey("parentBlockHash") ? try reader.readText() : nil
        var childCommitments: [String: String]?
        if reader.consumeKey("childCommitments") {
            var commitments: [String: String] = [:]
            for _ in 0..<(try reader.readMapCount()) {
                let directory = try reader.readText()
                commitments[directory] = try reader.readText()
            }
            childCommitments = commitments
        }
        read += [parentStateCID != nil, parentBlockHash != nil, childCommitments != nil].filter { $0 }.count
        guard count == read else { throw DagCBORError.invalidCBOR }
        return ChainBlockFact(
            blockHash: blockHash, parentBlockHash: parentBlockHash, blockHeight: blockHeight,
            postStateCID: postStateCID, prevStateCID: prevStateCID, parentStateCID: parentStateCID,
            specCID: specCID, target: target, nextTarget: nextTarget, timestamp: timestamp,
            childCommitments: childCommitments
        )
    }

    private static func write(_ fact: ChainBlockFact, _ writer: inout DagCBORWriter) throws {
        let optionals = [fact.parentStateCID != nil, fact.parentBlockHash != nil, fact.childCommitments != nil]
        try writer.writeMapHeader(count: 8 + optionals.filter { $0 }.count)
        writer.writeText("target")
        writer.writeText(fact.target)
        writer.writeText("specCID")
        writer.writeText(fact.specCID)
        writer.writeText("blockHash")
        writer.writeText(fact.blockHash)
        writer.writeText("timestamp")
        writer.writeInt64(fact.timestamp)
        writer.writeText("nextTarget")
        writer.writeText(fact.nextTarget)
        writer.writeText("blockHeight")
        writer.writeUInt64(fact.blockHeight)
        writer.writeText("postStateCID")
        writer.writeText(fact.postStateCID)
        writer.writeText("prevStateCID")
        writer.writeText(fact.prevStateCID)
        if let parentStateCID = fact.parentStateCID {
            writer.writeText("parentStateCID")
            writer.writeText(parentStateCID)
        }
        if let parentBlockHash = fact.parentBlockHash {
            writer.writeText("parentBlockHash")
            writer.writeText(parentBlockHash)
        }
        if let commitments = fact.childCommitments {
            writer.writeText("childCommitments")
            try writer.writeMapHeader(count: commitments.count)
            for directory in commitments.keys.sorted(by: DagCBORCanonical.keyPrecedes) {
                writer.writeText(directory)
                writer.writeText(commitments[directory] ?? "")
            }
        }
    }
}

/// A contribution's two fields, read already, as the `Decoder` its init
/// takes: it asks for `id` as a `String` and `work` as a `UInt256`.
private struct ContributionFields: Decoder {
    let id: String
    let work: UInt256
    var codingPath: [any CodingKey] { [] }
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(Fields(id: id, work: work))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer { throw DagCBORError.invalidCBOR }
    func singleValueContainer() throws -> any SingleValueDecodingContainer { throw DagCBORError.invalidCBOR }

    private struct Fields<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let id: String
        let work: UInt256
        var codingPath: [any CodingKey] { [] }
        var allKeys: [Key] { ["id", "work"].compactMap { Key(stringValue: $0) } }

        func contains(_ key: Key) -> Bool { key.stringValue == "id" || key.stringValue == "work" }
        func decode(_: String.Type, forKey key: Key) throws -> String {
            guard key.stringValue == "id" else { throw DagCBORError.invalidCBOR }
            return id
        }
        func decode<T: Decodable>(_: T.Type, forKey key: Key) throws -> T {
            guard key.stringValue == "work", let work = work as? T else { throw DagCBORError.invalidCBOR }
            return work
        }
        // Asked for nothing else.
        func decodeNil(forKey _: Key) throws -> Bool { false }
        func decode(_: Bool.Type, forKey _: Key) throws -> Bool { throw DagCBORError.invalidCBOR }
        func decode(_: Double.Type, forKey _: Key) throws -> Double { throw DagCBORError.invalidCBOR }
        func decode(_: Float.Type, forKey _: Key) throws -> Float { throw DagCBORError.invalidCBOR }
        func decode(_: Int.Type, forKey _: Key) throws -> Int { throw DagCBORError.invalidCBOR }
        func decode(_: Int8.Type, forKey _: Key) throws -> Int8 { throw DagCBORError.invalidCBOR }
        func decode(_: Int16.Type, forKey _: Key) throws -> Int16 { throw DagCBORError.invalidCBOR }
        func decode(_: Int32.Type, forKey _: Key) throws -> Int32 { throw DagCBORError.invalidCBOR }
        func decode(_: Int64.Type, forKey _: Key) throws -> Int64 { throw DagCBORError.invalidCBOR }
        func decode(_: UInt.Type, forKey _: Key) throws -> UInt { throw DagCBORError.invalidCBOR }
        func decode(_: UInt8.Type, forKey _: Key) throws -> UInt8 { throw DagCBORError.invalidCBOR }
        func decode(_: UInt16.Type, forKey _: Key) throws -> UInt16 { throw DagCBORError.invalidCBOR }
        func decode(_: UInt32.Type, forKey _: Key) throws -> UInt32 { throw DagCBORError.invalidCBOR }
        func decode(_: UInt64.Type, forKey _: Key) throws -> UInt64 { throw DagCBORError.invalidCBOR }
        func nestedContainer<NestedKey: CodingKey>(
            keyedBy _: NestedKey.Type, forKey _: Key
        ) throws -> KeyedDecodingContainer<NestedKey> { throw DagCBORError.invalidCBOR }
        func nestedUnkeyedContainer(forKey _: Key) throws -> any UnkeyedDecodingContainer { throw DagCBORError.invalidCBOR }
        func superDecoder() throws -> any Decoder { throw DagCBORError.invalidCBOR }
        func superDecoder(forKey _: Key) throws -> any Decoder { throw DagCBORError.invalidCBOR }
    }
}
