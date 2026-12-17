import Foundation

/// A minimal-diff editor for a strict JSON document, such as `~/.claude/settings.json`.
///
/// Every change is one splice: a value's bytes are replaced where they stand, one member or item is
/// inserted, or one member or item is removed with its comma. Every other byte, including key order,
/// number spelling, escapes, indentation and line endings, is unchanged. The document is string in, string
/// out: this file reads and writes nothing.
///
/// What the editor refuses (it never guesses):
/// - anything that is not RFC 8259 JSON: comments, trailing commas, single quotes, leading zeros, `NaN`,
///   a raw control character or invalid UTF-8 in a string, text after the root value, and nesting deeper
///   than `maxDepth` (`notJSON`);
/// - a valid document whose root is not an object (`rootNotObject`);
/// - a duplicate key among the members the path passes through, or among the members of the object it
///   ends in (`duplicateKey`). A duplicate somewhere else is left alone, because nothing there is touched;
/// - a path that goes through a value that is not an object, or an array change on a value that is not an
///   array (`wrongType`);
/// - an empty path, or a member the caller requires to exist that the document does not hold
///   (`missing`);
/// - a document over `maxDocumentBytes`, or a result that would be (`tooLarge`).
///
/// A document of no bytes, or of nothing but a byte-order mark and JSON whitespace, is treated as `{}`, as
/// the reader treats it. A leading byte-order mark is kept.
///
/// Removing a member or item that is not there, and appending a string the array already holds, change
/// nothing: `apply` returns the document as it was, and the caller sees `B == A`.
public enum JSONTextEdit {
    public enum Change: Equatable {
        /// The value as JSON text, inserted exactly as written (surrounding whitespace trimmed). Replaces the
        /// value at the path, or adds the member, with any missing parent objects, when there is none.
        case set(json: String)
        case remove
        /// To the array at the path, created when missing (with any missing parent objects).
        case appendString(String)
        /// The first array item that is a string equal to it, compared on unescaped scalars.
        case removeString(String)
    }

    public enum Failure: Error, Equatable { case notJSON, rootNotObject, duplicateKey, wrongType, missing, tooLarge }

    public static let maxDocumentBytes = 1_048_576
    /// Containers nested deeper than this are refused, which bounds the tokenizer's recursion.
    public static let maxDepth = 64

    /// The document with one change at `path`, every other byte as it was.
    ///
    /// `existing` is how many leading segments of `path` must already be members of the document, compared
    /// on the raw keys: a path that needs one the document lacks is refused (`missing`) and never creates it.
    /// A caller that may change a member but must not make one passes the member's depth here.
    public static func apply(_ change: Change, at path: [String], to document: Data, existing: Int = 0) throws -> Data {
        guard document.count <= maxDocumentBytes else { throw Failure.tooLarge }
        let blank = JSONParser.isBlank(Array(document))
        let working = blank ? Array(document) + Array("{}".utf8) : Array(document)
        let (root, bom) = try JSONParser.document(working)
        guard !path.isEmpty else { throw Failure.missing }
        let editor = try JSONEditor(bytes: working, bom: bom, root: root, change: change, keys: path, existing: existing)
        guard let splice = try editor.splice() else { return document }
        var out = Array(working[..<splice.range.lowerBound])
        out += splice.bytes
        out += working[splice.range.upperBound...]
        // A file that did not exist or was empty becomes a normal text file: one trailing newline.
        if blank { out += editor.eol }
        guard out.count <= maxDocumentBytes else { throw Failure.tooLarge }
        return Data(out)
    }

    /// True when `after` parses and equals `before` with exactly that change applied, compared on
    /// this file's own parse tree.
    ///
    /// The comparison uses the same tokenizer as `apply`, never `JSONSerialization`: numbers keep their
    /// source text (so `1e400` is a value like any other and `1.0` is not `1`), strings compare by their
    /// unescaped UTF-16 units, `true`, `false` and `null` are their own types (`true` is never `1`), and
    /// members keep their order. The trees live inside this function.
    public static func verify(before: Data, after: Data, change: Change, at path: [String]) -> Bool {
        guard !path.isEmpty, before.count <= maxDocumentBytes, after.count <= maxDocumentBytes else { return false }
        let beforeBytes = Array(before), afterBytes = Array(after)
        guard JSONParser.hasBOM(beforeBytes) == JSONParser.hasBOM(afterBytes),
              let old = JSONTree.parse(beforeBytes), let new = JSONTree.parse(afterBytes),
              let expected = JSONTree.applying(change, at: path.map { Array($0.utf16) }[...], to: old)
        else { return false }
        return expected == new
    }
}

// MARK: - Repeated keys

extension JSONTextEdit {
    /// One `each` row: the keys of the table that holds the members, and the keys under a member to the
    /// leaf the row edits.
    typealias MemberRow = (table: [String], suffix: [String])

    /// The members of a row's table that `apply` would refuse for a repeated key.
    struct RepeatedMembers: Equatable {
        /// The table's own path repeats a key, so no member can be addressed.
        var everyMember = false
        /// Members whose key repeats in the table, or that repeat a key on the way to the row's leaf.
        var members: Set<String> = []
    }

    /// For each row, which members `apply` would refuse with `duplicateKey`, from one parse of the document and
    /// a walk that is linear in its size. Keys are equal as `apply` compares them: on unescaped UTF-16 units.
    /// Nil when the document is not an object of valid JSON.
    static func repeatedMembers(in document: Data, rows: [MemberRow]) -> [RepeatedMembers]? {
        guard document.count <= maxDocumentBytes,
              let root = try? JSONParser.document(Array(document)).root else { return nil }
        return rows.map { repeatedMembers(of: $0, in: root) }
    }

    private static func values(of key: String, in container: JSONToken) -> [JSONToken] {
        guard case .object(let members) = container.value else { return [] }
        let units = Array(key.utf16)
        return members.filter { $0.key == units }.map(\.value)
    }

    private static func repeatedMembers(of row: MemberRow, in root: JSONToken) -> RepeatedMembers {
        var result = RepeatedMembers()
        var table = root
        for key in row.table {
            let hits = values(of: key, in: table)
            if hits.count > 1 {
                result.everyMember = true
                return result
            }
            guard let hit = hits.first, case .object = hit.value else { return result }
            table = hit
        }
        guard case .object(let members) = table.value else { return result }
        var byKey: [[UInt16]: [JSONToken]] = [:]
        for member in members { byKey[member.key, default: []].append(member.value) }
        for (key, tokens) in byKey where tokens.count > 1 || repeatsKey(under: tokens[0], row.suffix) {
            result.members.insert(String(decoding: key, as: UTF16.self))
        }
        return result
    }

    /// Whether a key on the way down `suffix`, the leaf included, appears twice in its object.
    private static func repeatsKey(under member: JSONToken, _ suffix: [String]) -> Bool {
        var container = member
        for key in suffix {
            let hits = values(of: key, in: container)
            if hits.count > 1 { return true }
            guard let hit = hits.first else { return false }
            container = hit
        }
        return false
    }
}

// MARK: - Tokenizer

fileprivate struct JSONMember {
    let key: [UInt16]
    let keyStart: Int
    let keyEnd: Int
    let value: JSONToken
}

fileprivate struct JSONToken {
    enum Value {
        case object([JSONMember]), array([JSONToken]), string([UInt16]), number([UInt8]), bool(Bool), null
    }

    let start: Int
    let end: Int
    let value: Value
}

/// A strict RFC 8259 tokenizer that records byte offsets.
fileprivate struct JSONParser {
    private let bytes: [UInt8]
    private var pos: Int

    private init(_ bytes: [UInt8], from pos: Int) {
        self.bytes = bytes
        self.pos = pos
    }

    private static let bom: [UInt8] = [0xEF, 0xBB, 0xBF]

    static func hasBOM(_ bytes: [UInt8]) -> Bool { bytes.starts(with: bom) }

    /// No bytes, or only a byte-order mark and JSON whitespace: a file with no settings in it.
    static func isBlank(_ bytes: [UInt8]) -> Bool {
        bytes.dropFirst(hasBOM(bytes) ? bom.count : 0).allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
    }

    /// The document's root object and the length of its byte-order mark.
    static func document(_ bytes: [UInt8]) throws -> (root: JSONToken, bom: Int) {
        let skip = hasBOM(bytes) ? bom.count : 0
        var parser = JSONParser(bytes, from: skip)
        let root = try parser.whole()
        guard case .object = root.value else { throw JSONTextEdit.Failure.rootNotObject }
        return (root, skip)
    }

    /// One value, with only whitespace around it.
    static func value(_ bytes: [UInt8]) throws -> JSONToken {
        var parser = JSONParser(bytes, from: 0)
        return try parser.whole()
    }

    private mutating func whole() throws -> JSONToken {
        skipSpace()
        let token = try parseValue(depth: 0)
        skipSpace()
        guard pos == bytes.count else { throw JSONTextEdit.Failure.notJSON }
        return token
    }

    private func fail() -> JSONTextEdit.Failure { .notJSON }

    private mutating func skipSpace() {
        while pos < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[pos]) { pos += 1 }
    }

    private mutating func expect(_ byte: UInt8) throws {
        guard pos < bytes.count, bytes[pos] == byte else { throw fail() }
        pos += 1
    }

    private mutating func parseValue(depth: Int) throws -> JSONToken {
        guard depth <= JSONTextEdit.maxDepth, pos < bytes.count else { throw fail() }
        let start = pos
        switch bytes[pos] {
        case 0x7B: return try parseObject(depth: depth)
        case 0x5B: return try parseArray(depth: depth)
        case 0x22:
            let units = try parseString()
            return JSONToken(start: start, end: pos, value: .string(units))
        case 0x74:
            try literal("true")
            return JSONToken(start: start, end: pos, value: .bool(true))
        case 0x66:
            try literal("false")
            return JSONToken(start: start, end: pos, value: .bool(false))
        case 0x6E:
            try literal("null")
            return JSONToken(start: start, end: pos, value: .null)
        case 0x2D, 0x30...0x39:
            try number()
            return JSONToken(start: start, end: pos, value: .number(Array(bytes[start..<pos])))
        default: throw fail()
        }
    }

    private mutating func literal(_ word: String) throws {
        for byte in word.utf8 { try expect(byte) }
    }

    private mutating func parseObject(depth: Int) throws -> JSONToken {
        let start = pos
        pos += 1
        skipSpace()
        var members: [JSONMember] = []
        if pos < bytes.count, bytes[pos] == 0x7D {
            pos += 1
            return JSONToken(start: start, end: pos, value: .object(members))
        }
        while true {
            guard pos < bytes.count, bytes[pos] == 0x22 else { throw fail() }
            let keyStart = pos
            let key = try parseString()
            let keyEnd = pos
            skipSpace()
            try expect(0x3A)
            skipSpace()
            let value = try parseValue(depth: depth + 1)
            members.append(JSONMember(key: key, keyStart: keyStart, keyEnd: keyEnd, value: value))
            skipSpace()
            guard pos < bytes.count else { throw fail() }
            if bytes[pos] == 0x7D {
                pos += 1
                return JSONToken(start: start, end: pos, value: .object(members))
            }
            try expect(0x2C)
            skipSpace()
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONToken {
        let start = pos
        pos += 1
        skipSpace()
        var items: [JSONToken] = []
        if pos < bytes.count, bytes[pos] == 0x5D {
            pos += 1
            return JSONToken(start: start, end: pos, value: .array(items))
        }
        while true {
            items.append(try parseValue(depth: depth + 1))
            skipSpace()
            guard pos < bytes.count else { throw fail() }
            if bytes[pos] == 0x5D {
                pos += 1
                return JSONToken(start: start, end: pos, value: .array(items))
            }
            try expect(0x2C)
            skipSpace()
        }
    }

    private mutating func number() throws {
        if pos < bytes.count, bytes[pos] == 0x2D { pos += 1 }
        guard pos < bytes.count else { throw fail() }
        if bytes[pos] == 0x30 {
            pos += 1
        } else if (0x31...0x39).contains(bytes[pos]) {
            digits()
        } else {
            throw fail()
        }
        if pos < bytes.count, bytes[pos] == 0x2E {
            pos += 1
            try requireDigits()
        }
        if pos < bytes.count, bytes[pos] == 0x65 || bytes[pos] == 0x45 {
            pos += 1
            if pos < bytes.count, bytes[pos] == 0x2B || bytes[pos] == 0x2D { pos += 1 }
            try requireDigits()
        }
    }

    private mutating func digits() {
        while pos < bytes.count, (0x30...0x39).contains(bytes[pos]) { pos += 1 }
    }

    private mutating func requireDigits() throws {
        let before = pos
        digits()
        guard pos > before else { throw fail() }
    }

    /// A string's unescaped content as UTF-16 units: a lone surrogate escape is legal JSON and is kept as is.
    private mutating func parseString() throws -> [UInt16] {
        pos += 1
        var units: [UInt16] = []
        while pos < bytes.count {
            let byte = bytes[pos]
            switch byte {
            case 0x22:
                pos += 1
                return units
            case 0x5C:
                pos += 1
                units.append(try escape())
            case 0x00..<0x20: throw fail()
            case 0x20...0x7F:
                units.append(UInt16(byte))
                pos += 1
            default: try multiByte(into: &units)
            }
        }
        throw fail()
    }

    private mutating func escape() throws -> UInt16 {
        guard pos < bytes.count else { throw fail() }
        let byte = bytes[pos]
        pos += 1
        switch byte {
        case 0x22, 0x5C, 0x2F: return UInt16(byte)
        case 0x62: return 0x08
        case 0x66: return 0x0C
        case 0x6E: return 0x0A
        case 0x72: return 0x0D
        case 0x74: return 0x09
        case 0x75:
            guard pos + 4 <= bytes.count else { throw fail() }
            var unit: UInt16 = 0
            for _ in 0..<4 {
                guard let digit = Self.hex(bytes[pos]) else { throw fail() }
                unit = unit << 4 | digit
                pos += 1
            }
            return unit
        default: throw fail()
        }
    }

    private static func hex(_ byte: UInt8) -> UInt16? {
        switch byte {
        case 0x30...0x39: return UInt16(byte - 0x30)
        case 0x41...0x46: return UInt16(byte - 0x41 + 10)
        case 0x61...0x66: return UInt16(byte - 0x61 + 10)
        default: return nil
        }
    }

    /// One UTF-8 scalar of two to four bytes, validated: no overlong form, no surrogate, nothing above U+10FFFF.
    private mutating func multiByte(into units: inout [UInt16]) throws {
        let lead = bytes[pos]
        let length: Int
        var scalar: UInt32
        switch lead {
        case 0xC2...0xDF: (length, scalar) = (2, UInt32(lead & 0x1F))
        case 0xE0...0xEF: (length, scalar) = (3, UInt32(lead & 0x0F))
        case 0xF0...0xF4: (length, scalar) = (4, UInt32(lead & 0x07))
        default: throw fail()
        }
        guard pos + length <= bytes.count else { throw fail() }
        for offset in 1..<length {
            let next = bytes[pos + offset]
            guard next & 0xC0 == 0x80 else { throw fail() }
            scalar = scalar << 6 | UInt32(next & 0x3F)
        }
        let smallest: [UInt32] = [0, 0, 0x80, 0x800, 0x10000]
        guard scalar >= smallest[length], scalar <= 0x10FFFF, !(0xD800...0xDFFF).contains(scalar) else { throw fail() }
        pos += length
        if scalar > 0xFFFF {
            let reduced = scalar - 0x10000
            units.append(UInt16(0xD800 + (reduced >> 10)))
            units.append(UInt16(0xDC00 + (reduced & 0x3FF)))
        } else {
            units.append(UInt16(scalar))
        }
    }
}

// MARK: - The parse tree `verify` compares

fileprivate indirect enum JSONTree: Equatable {
    case object([Member])
    case array([JSONTree])
    case string([UInt16])
    case number([UInt8])
    case bool(Bool)
    case null

    struct Member: Equatable {
        let key: [UInt16]
        let value: JSONTree
    }

    init(_ token: JSONToken) {
        switch token.value {
        case .object(let members): self = .object(members.map { Member(key: $0.key, value: JSONTree($0.value)) })
        case .array(let items): self = .array(items.map(JSONTree.init))
        case .string(let units): self = .string(units)
        case .number(let text): self = .number(text)
        case .bool(let flag): self = .bool(flag)
        case .null: self = .null
        }
    }

    /// An empty document is `{}`, as in `apply`; the root must be an object.
    static func parse(_ bytes: [UInt8]) -> JSONTree? {
        if JSONParser.isBlank(bytes) { return .object([]) }
        guard let (root, _) = try? JSONParser.document(bytes) else { return nil }
        return JSONTree(root)
    }

    /// The same change `apply` makes, on the tree: nil where `apply` would fail.
    static func applying(_ change: JSONTextEdit.Change, at keys: ArraySlice<[UInt16]>, to node: JSONTree) -> JSONTree? {
        guard case .object(var members) = node, let key = keys.first else { return nil }
        let matches = members.indices.filter { members[$0].key == key }
        guard matches.count <= 1 else { return nil }
        let existing = matches.first
        guard keys.count == 1 else {
            if let existing {
                guard let inner = applying(change, at: keys.dropFirst(), to: members[existing].value) else { return nil }
                members[existing] = Member(key: key, value: inner)
                return .object(members)
            }
            switch change {
            case .set, .appendString:
                guard let leaf = created(change) else { return nil }
                members.append(Member(key: key, value: nest(keys.dropFirst(), leaf)))
                return .object(members)
            case .remove, .removeString: return node
            }
        }
        switch change {
        case .set(let json):
            guard let leaf = created(.set(json: json)) else { return nil }
            if let existing { members[existing] = Member(key: key, value: leaf) } else { members.append(Member(key: key, value: leaf)) }
        case .remove:
            guard let existing else { return node }
            members.remove(at: existing)
        case .appendString(let item):
            let units = Array(item.utf16)
            guard let existing else {
                members.append(Member(key: key, value: .array([.string(units)])))
                return .object(members)
            }
            guard case .array(var items) = members[existing].value else { return nil }
            if items.contains(.string(units)) { return node }
            items.append(.string(units))
            members[existing] = Member(key: key, value: .array(items))
        case .removeString(let item):
            guard let existing else { return node }
            guard case .array(var items) = members[existing].value else { return nil }
            guard let hit = items.firstIndex(of: .string(Array(item.utf16))) else { return node }
            items.remove(at: hit)
            members[existing] = Member(key: key, value: .array(items))
        }
        return .object(members)
    }

    private static func created(_ change: JSONTextEdit.Change) -> JSONTree? {
        switch change {
        case .set(let json): return (try? JSONParser.value(Array(json.utf8))).map(JSONTree.init)
        case .appendString(let item): return .array([.string(Array(item.utf16))])
        case .remove, .removeString: return nil
        }
    }

    private static func nest(_ keys: ArraySlice<[UInt16]>, _ leaf: JSONTree) -> JSONTree {
        guard let key = keys.first else { return leaf }
        return .object([Member(key: key, value: nest(keys.dropFirst(), leaf))])
    }
}

// MARK: - The text edit

fileprivate struct JSONSplice {
    let range: Range<Int>
    let bytes: [UInt8]
}

/// What a new member holds: a value written by the caller, or an array of one string.
fileprivate enum JSONLeaf {
    case raw([UInt8])
    case array(String)
}

/// A member or item's byte span.
fileprivate typealias JSONSpan = (start: Int, end: Int)

/// Reads lines out of the document.
fileprivate struct JSONMeasurer {
    let bytes: [UInt8]
    let bom: Int

    func lineStart(_ offset: Int) -> Int {
        var index = offset
        while index > bom, bytes[index - 1] != 0x0A, bytes[index - 1] != 0x0D { index -= 1 }
        return index
    }

    /// The blanks that begin the line `offset` is on.
    func indent(_ offset: Int) -> [UInt8] {
        let start = lineStart(offset)
        var end = start
        while end < bytes.count, bytes[end] == 0x20 || bytes[end] == 0x09 { end += 1 }
        return Array(bytes[start..<end])
    }

    /// True when only blanks sit between the start of the line and `offset`.
    func startsLine(_ offset: Int) -> Bool {
        bytes[lineStart(offset)..<offset].allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    func hasLineBreak(_ range: Range<Int>) -> Bool {
        bytes[range].contains { $0 == 0x0A || $0 == 0x0D }
    }
}

fileprivate struct JSONEditor {
    let bytes: [UInt8]
    let bom: Int
    let root: JSONToken
    let change: JSONTextEdit.Change
    let keys: [String]
    /// The leading keys that must already be members.
    let existing: Int
    private let units: [[UInt16]]
    private let raw: [UInt8]
    /// The document's own style, read once: its line ending, one indentation step and the bytes between a
    /// key and its value.
    let eol: [UInt8]
    private let step: [UInt8]
    private let gap: [UInt8]

    init(bytes: [UInt8], bom: Int, root: JSONToken, change: JSONTextEdit.Change, keys: [String], existing: Int) throws {
        self.existing = existing
        self.bytes = bytes
        self.bom = bom
        self.root = root
        self.change = change
        self.keys = keys
        units = keys.map { Array($0.utf16) }
        if case .set(let json) = change {
            let jsonBytes = Array(json.utf8)
            let value = try JSONParser.value(jsonBytes)
            raw = Array(jsonBytes[value.start..<value.end])
        } else {
            raw = []
        }
        eol = Self.lineEnding(bytes, from: bom)
        (step, gap) = Self.style(bytes, bom: bom, root: root)
    }

    // MARK: Style

    private static func lineEnding(_ bytes: [UInt8], from start: Int) -> [UInt8] {
        guard let index = bytes[start...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { return [0x0A] }
        if bytes[index] == 0x0D { return index + 1 < bytes.count && bytes[index + 1] == 0x0A ? [0x0D, 0x0A] : [0x0D] }
        return [0x0A]
    }

    private static func style(_ bytes: [UInt8], bom: Int, root: JSONToken) -> (step: [UInt8], gap: [UInt8]) {
        let measure = JSONMeasurer(bytes: bytes, bom: bom)
        var step: [UInt8] = [0x20, 0x20]
        var gap: [UInt8] = [0x3A, 0x20]
        guard case .object(let members) = root.value, let first = members.first else { return (step, gap) }
        let between = Array(bytes[first.keyEnd..<first.value.start])
        if !between.contains(where: { $0 == 0x0A || $0 == 0x0D }) { gap = between }
        if measure.startsLine(first.keyStart) {
            let own = measure.indent(root.start), inner = measure.indent(first.keyStart)
            if inner.count > own.count, inner.starts(with: own) {
                step = Array(inner.dropFirst(own.count))
            } else if !inner.isEmpty {
                step = inner
            }
        }
        return (step, gap)
    }

    private var measure: JSONMeasurer { JSONMeasurer(bytes: bytes, bom: bom) }

    private var compact: Bool { !gap.contains { $0 == 0x20 || $0 == 0x09 } }

    // MARK: Walking the path

    private static func members(_ token: JSONToken) -> [JSONMember] {
        if case .object(let members) = token.value { return members }
        return []
    }

    private static func items(_ token: JSONToken) -> [JSONToken] {
        if case .array(let items) = token.value { return items }
        return []
    }

    private static func find(_ key: [UInt16], in members: [JSONMember]) throws -> Int? {
        var found: Int?
        for (index, member) in members.enumerated() where member.key == key {
            if found != nil { throw JSONTextEdit.Failure.duplicateKey }
            found = index
        }
        return found
    }

    /// The single splice the change makes, or nil when it changes nothing.
    func splice() throws -> JSONSplice? {
        var chain = [root]
        var depth = 0
        var found: Int?
        while true {
            let members = Self.members(chain[chain.count - 1])
            found = try Self.find(units[depth], in: members)
            if found == nil, depth < existing { throw JSONTextEdit.Failure.missing }
            guard depth < units.count - 1, let hit = found else { break }
            guard case .object = members[hit].value.value else { throw JSONTextEdit.Failure.wrongType }
            chain.append(members[hit].value)
            depth += 1
        }
        let object = chain[chain.count - 1]
        let members = Self.members(object)
        switch change {
        case .set:
            if let found { return JSONSplice(range: members[found].value.start..<members[found].value.end, bytes: raw) }
            return insertMember(into: object, parent: chain.count > 1 ? chain[chain.count - 2] : nil, from: depth, leaf: .raw(raw))
        case .remove:
            guard let found else { return nil }
            return removal(open: object, spans: memberSpans(members), index: found)
        case .appendString(let item):
            guard let found else {
                return insertMember(into: object, parent: chain.count > 1 ? chain[chain.count - 2] : nil, from: depth, leaf: .array(item))
            }
            let array = members[found].value
            guard case .array(let elements) = array.value else { throw JSONTextEdit.Failure.wrongType }
            guard !elements.contains(where: { Self.isString($0, Array(item.utf16)) }) else { return nil }
            return append(item, to: array, elements: elements)
        case .removeString(let item):
            guard let found else { return nil }
            let array = members[found].value
            guard case .array(let elements) = array.value else { throw JSONTextEdit.Failure.wrongType }
            guard let hit = elements.firstIndex(where: { Self.isString($0, Array(item.utf16)) }) else { return nil }
            return removal(open: array, spans: elements.map { ($0.start, $0.end) }, index: hit)
        }
    }

    private static func isString(_ token: JSONToken, _ units: [UInt16]) -> Bool {
        if case .string(let value) = token.value { return value == units }
        return false
    }

    private func memberSpans(_ members: [JSONMember]) -> [JSONSpan] {
        members.map { ($0.keyStart, $0.value.end) }
    }

    // MARK: Removal

    /// Deletes the item with its comma. The last one takes the comma before it; any other takes the one
    /// after it, with the blanks up to the next item, so a line to itself goes with it. An only item leaves
    /// `{}` or `[]`.
    private func removal(open: JSONToken, spans: [JSONSpan], index: Int) -> JSONSplice {
        let range: Range<Int>
        if spans.count == 1 {
            range = (open.start + 1)..<(open.end - 1)
        } else if index == spans.count - 1 {
            range = spans[index - 1].end..<spans[index].end
        } else {
            range = spans[index].start..<spans[index + 1].start
        }
        return JSONSplice(range: range, bytes: [])
    }

    // MARK: Insertion

    private func insertMember(into object: JSONToken, parent: JSONToken?, from depth: Int, leaf: JSONLeaf) -> JSONSplice {
        let members = Self.members(object)
        let spans = memberSpans(members)
        let multiline: Bool
        let indent: [UInt8]
        var position: Int
        var prefix: [UInt8] = []
        var suffix: [UInt8] = []
        var memberGap = gap
        if let last = members.last {
            multiline = measure.startsLine(last.keyStart)
            indent = measure.indent(last.keyStart)
            position = last.value.end
            let between = Array(bytes[last.keyEnd..<last.value.start])
            if !between.contains(where: { $0 == 0x0A || $0 == 0x0D }) { memberGap = between }
            prefix = [0x2C] + (multiline ? eol + indent : inlineSeparator(object, spans))
        } else {
            let own = measure.indent(object.start)
            indent = own + step
            position = object.start + 1
            let inner = (object.start + 1)..<(object.end - 1)
            let parentIsOneLine = parent.map { !measure.hasLineBreak($0.start..<$0.end) } ?? false
            multiline = measure.hasLineBreak(inner) || !parentIsOneLine
            if multiline { prefix = eol + indent }
            // `{}` or `{ }` is opened up; `{\n}` already has its closing line.
            if multiline, !measure.hasLineBreak(inner) { suffix = eol + own }
        }
        var text = prefix
        text += render(keys[depth...], leaf: leaf, multiline: multiline, indent: indent, gap: memberGap)
        text += suffix
        return JSONSplice(range: position..<position, bytes: text)
    }

    /// `"a": {"b": <leaf>}` for the keys that do not exist yet, in the style of the object they go into.
    private func render(_ path: ArraySlice<String>, leaf: JSONLeaf, multiline: Bool, indent: [UInt8], gap: [UInt8]) -> [UInt8] {
        var out = Self.encode(path[path.startIndex]) + gap
        guard path.count > 1 else {
            switch leaf {
            case .raw(let value): out += value
            case .array(let item):
                let element = Self.encode(item)
                out += [0x5B]
                if multiline { out += eol + indent + step }
                out += element
                if multiline { out += eol + indent }
                out += [0x5D]
            }
            return out
        }
        out += [0x7B]
        let inner = indent + step
        if multiline { out += eol + inner }
        out += render(path.dropFirst(), leaf: leaf, multiline: multiline, indent: inner, gap: gap)
        if multiline { out += eol + indent }
        out += [0x7D]
        return out
    }

    private func append(_ item: String, to array: JSONToken, elements: [JSONToken]) -> JSONSplice {
        let text = Self.encode(item)
        guard let last = elements.last else {
            let inner = (array.start + 1)..<(array.end - 1)
            let prefix = measure.hasLineBreak(inner) ? eol + measure.indent(array.start) + step : []
            return JSONSplice(range: (array.start + 1)..<(array.start + 1), bytes: prefix + text)
        }
        let spans = elements.map { ($0.start, $0.end) }
        let separator = measure.startsLine(last.start) ? eol + measure.indent(last.start) : inlineSeparator(array, spans)
        return JSONSplice(range: last.end..<last.end, bytes: [0x2C] + separator + text)
    }

    /// The blanks a one-line container puts after a comma: the last pair's, else the lead after the opener,
    /// else one space (none when the whole document is compact).
    private func inlineSeparator(_ open: JSONToken, _ spans: [JSONSpan]) -> [UInt8] {
        if spans.count >= 2 {
            let between = Array(bytes[spans[spans.count - 2].end..<spans[spans.count - 1].start])
            if let comma = between.firstIndex(of: 0x2C) { return Array(between[(comma + 1)...]) }
        }
        let lead = Array(bytes[(open.start + 1)..<spans[0].start])
        if lead.isEmpty { return compact ? [] : [0x20] }
        return lead
    }

    // MARK: Encoding

    /// A JSON string literal. Everything above U+001F other than the quote and backslash is written as is.
    static func encode(_ text: String) -> [UInt8] {
        var out: [UInt8] = [0x22]
        for byte in text.utf8 {
            switch byte {
            case 0x22: out += [0x5C, 0x22]
            case 0x5C: out += [0x5C, 0x5C]
            case 0x08: out += [0x5C, 0x62]
            case 0x0C: out += [0x5C, 0x66]
            case 0x0A: out += [0x5C, 0x6E]
            case 0x0D: out += [0x5C, 0x72]
            case 0x09: out += [0x5C, 0x74]
            case 0x00..<0x20: out += Array(String(format: "\\u%04x", byte).utf8)
            default: out.append(byte)
            }
        }
        out.append(0x22)
        return out
    }
}
