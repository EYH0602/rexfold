import Foundation

// JSON that keeps every number, boolean and string exactly as written. ConfigStore uses it to carry
// fields the app does not know from the old workspace.json into the new one.

indirect enum JSONText: Equatable, Sendable {
    struct Member: Equatable, Sendable {
        /// Key as written, with quotes and escapes.
        let key: String
        /// Decoded key.
        let name: String
        let value: JSONText
    }

    case object([Member])
    case array([JSONText])
    /// Source text of a string, number, `true`, `false` or `null`.
    case scalar(String)

    struct ReadError: LocalizedError {
        var errorDescription: String? { "The file is not UTF-8 text." }
    }

    /// Reads JSON that JSONDecoder has already accepted, so only its structure is looked at.
    init(_ data: Data) throws {
        var reader = JSONTextReader(bytes: [UInt8](data))
        self = try reader.readDocument()
    }

    // MARK: - Writing

    /// Same layout as JSONEncoder with `.prettyPrinted` and `.sortedKeys`.
    func prettyPrinted() -> Data {
        Data(text(indent: "").utf8)
    }

    private func text(indent: String) -> String {
        let inner = indent + "  "
        switch self {
        case .scalar(let text):
            return text
        case .array(let items):
            return "[\n" + items.map { inner + $0.text(indent: inner) }.joined(separator: ",\n") + "\n\(indent)]"
        case .object(let members):
            let sorted = members.enumerated().sorted { a, b in
                if a.element.name == b.element.name { return a.offset < b.offset }
                return a.element.name.utf8.lexicographicallyPrecedes(b.element.name.utf8)
            }
            return "{\n" + sorted.map { "\(inner)\($0.element.key) : \($0.element.value.text(indent: inner))" }
                .joined(separator: ",\n") + "\n\(indent)}"
        }
    }

    // MARK: - Merging

    /// Returns `new` with the fields of `self` that the app does not know added back.
    ///
    /// Args:
    ///   known: `self` as the app understands it (decoded and encoded again). A field of `self` that is
    ///     missing here is unknown and is kept. One that is here but not in `new` was removed on purpose.
    ///   new: What the app wants to write.
    func carryingUnknownFields(known: JSONText, into new: JSONText) -> JSONText {
        switch (self, known, new) {
        case (.object(let old), .object(let known), .object(let new)):
            let merged = new.map { member in
                // JSONDecoder reads the first of repeated keys.
                guard let before = old.first(where: { $0.name == member.name }),
                      let knownBefore = known.first(where: { $0.name == member.name }) else { return member }
                return Member(key: member.key, name: member.name, value: before.value.carryingUnknownFields(
                    known: knownBefore.value, into: member.value))
            }
            let handled = Set((known + new).map(\.name))
            return .object(merged + old.filter { !handled.contains($0.name) })
        case (.array(let old), .array(let known), .array(let new)) where old.count == known.count:
            let matches = Self.matchEntries(of: new, in: known)
            return .array(zip(new, matches).map { entry, index in
                index.map { old[$0].carryingUnknownFields(known: known[$0], into: entry) } ?? entry
            })
        default:
            return new
        }
    }

    /// For each new list entry, the index of the old entry it continues, or nil if it was added.
    /// Entries belong together if their `id` is the same (without an `id`: if they are equal). IDs may
    /// repeat, so an unchanged entry is paired first, preferably in place, then the rest in order.
    private static func matchEntries(of new: [JSONText], in old: [JSONText]) -> [Int?] {
        var result = [Int?](repeating: nil, count: new.count)
        var free = Set(old.indices)
        let rules: [(Int, Int) -> Bool] = [
            { $0 == $1 && new[$0] == old[$1] },
            { new[$0] == old[$1] },
            { new[$0].identity == old[$1].identity },
        ]
        for matches in rules {
            for i in new.indices where result[i] == nil {
                guard let j = old.indices.first(where: { free.contains($0) && matches(i, $0) }) else { continue }
                result[i] = j
                free.remove(j)
            }
        }
        return result
    }

    private var identity: JSONText {
        guard case .object(let members) = self else { return self }
        return members.first { $0.name == "id" }?.value ?? self
    }
}

// MARK: - Reading

private struct JSONTextReader {
    let bytes: [UInt8]
    var index = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 } // byte order mark
    }

    mutating func readDocument() throws -> JSONText {
        let value = try readValue()
        guard nextByte() == nil else { throw JSONText.ReadError() }
        return value
    }

    private mutating func readValue() throws -> JSONText {
        switch nextByte() {
        case UInt8(ascii: "{"):
            var members: [JSONText.Member] = []
            try readList(until: UInt8(ascii: "}")) { reader in
                let key = try reader.readString()
                guard reader.nextByte() == UInt8(ascii: ":") else { throw JSONText.ReadError() }
                reader.index += 1
                let name = try JSONDecoder().decode([String].self, from: Data("[\(key)]".utf8))[0]
                members.append(.init(key: key, name: name, value: try reader.readValue()))
            }
            return .object(members)
        case UInt8(ascii: "["):
            var items: [JSONText] = []
            try readList(until: UInt8(ascii: "]")) { items.append(try $0.readValue()) }
            return .array(items)
        case UInt8(ascii: "\""):
            return .scalar(try readString())
        default:
            let start = index
            while index < bytes.count, Self.isLiteral(bytes[index]) { index += 1 }
            guard index > start else { throw JSONText.ReadError() }
            return .scalar(try text(from: start))
        }
    }

    /// Reads comma-separated items; like JSONDecoder, allows a comma after the last one.
    private mutating func readList(until end: UInt8, item: (inout JSONTextReader) throws -> Void) throws {
        index += 1
        while let byte = nextByte() {
            if byte == end { index += 1; return }
            try item(&self)
            if nextByte() == UInt8(ascii: ",") { index += 1 } else if nextByte() != end { break }
        }
        throw JSONText.ReadError()
    }

    private mutating func readString() throws -> String {
        guard nextByte() == UInt8(ascii: "\"") else { throw JSONText.ReadError() }
        let start = index
        index += 1
        while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
            index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
        }
        guard index < bytes.count else { throw JSONText.ReadError() }
        index += 1
        return try text(from: start)
    }

    /// The next byte that is not whitespace; stays in front of it.
    private mutating func nextByte() -> UInt8? {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        return index < bytes.count ? bytes[index] : nil
    }

    private func text(from start: Int) throws -> String {
        guard let text = String(bytes: bytes[start..<index], encoding: .utf8) else { throw JSONText.ReadError() }
        return text
    }

    /// Characters of numbers, `true`, `false` and `null`.
    private static func isLiteral(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "E"),
             UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."): return true
        default: return false
        }
    }
}
