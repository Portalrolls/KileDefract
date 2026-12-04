import Foundation

// Parser for Android's compiled resource table (resources.arsc).
// Reference: AOSP frameworks/base include/androidfw/ResourceTypes.h.
// All parsing is static so initialization order stays trivial.

public enum KDResourceTableError: Error, LocalizedError {
    case notResourceTable
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .notResourceTable: return "The data is not an Android resource table."
        case .malformed(let what): return "Malformed resource table: \(what)."
        }
    }
}

public final class KDResourceTable {

    private struct TypeChunk {
        let typeID: UInt8
        let density: UInt16
        let entries: [(index: Int, key: UInt32, dataType: UInt8, data: UInt32)]
    }

    private struct Package {
        let id: UInt32
        let typeStrings: [String]
        let keyStrings: [String]
        let types: [TypeChunk]
    }

    private struct Candidate {
        let value: String
        let density: UInt16
    }

    private let valueStrings: [String]
    private let packages: [Package]

    public init(data: Data) throws {
        guard data.count >= 12 else { throw KDResourceTableError.notResourceTable }
        let bytes = [UInt8](data)
        guard Self.le16(bytes, 0) == 0x0002 else { throw KDResourceTableError.notResourceTable }
        let tableHeaderSize = Int(Self.le16(bytes, 2))
        let tableSize = Int(Self.le32(bytes, 4))
        guard tableHeaderSize >= 12, tableSize <= bytes.count else {
            throw KDResourceTableError.malformed("bad table header")
        }

        // Global value string pool follows the table header.
        guard tableHeaderSize + 8 <= tableSize, Self.le16(bytes, tableHeaderSize) == 0x0001 else {
            throw KDResourceTableError.malformed("missing global string pool")
        }
        let valueStrings = try Self.parseStringPool(bytes, cursor: tableHeaderSize)

        var parsedPackages: [Package] = []
        var cursor = tableHeaderSize + Int(Self.le32(bytes, tableHeaderSize + 4))
        while cursor + 8 <= tableSize {
            let type = Self.le16(bytes, cursor)
            let headerSize = Int(Self.le16(bytes, cursor + 2))
            let size = Int(Self.le32(bytes, cursor + 4))
            guard headerSize >= 8, size >= headerSize, cursor + size <= tableSize else {
                throw KDResourceTableError.malformed("bad chunk at \(cursor)")
            }
            if type == 0x0200 {
                parsedPackages.append(try Self.parsePackage(bytes, cursor: cursor, headerSize: headerSize, size: size))
            }
            cursor += size
        }

        self.valueStrings = valueStrings
        self.packages = parsedPackages
    }

    // MARK: - Public queries

    public func stringEntry(for resourceID: UInt32) -> String? {
        best(candidates: candidates(for: resourceID), filter: { _ in true })
    }

    public func filePath(for resourceID: UInt32) -> String? {
        best(candidates: candidates(for: resourceID), filter: { $0.contains("/") })
    }

    public func string(forKey key: String, type: String) -> String? {
        for pkg in packages {
            guard let typeIndex = pkg.typeStrings.firstIndex(of: type) else { continue }
            guard let keyIndex = pkg.keyStrings.firstIndex(of: key) else { continue }
            let wantedTypeID = UInt8(typeIndex + 1)
            let chunks = pkg.types.filter { $0.typeID == wantedTypeID }
            let defaults = chunks.filter { $0.density == 0 }
            let ordered = defaults.isEmpty ? chunks : defaults
            for chunk in ordered {
                if let entry = chunk.entries.first(where: { $0.key == UInt32(keyIndex) }), entry.dataType == 0x03 {
                    return lookupString(entry.data)
                }
            }
        }
        return nil
    }

    // MARK: - Query internals

    private func candidates(for resourceID: UInt32) -> [Candidate] {
        let packageID = resourceID >> 24
        let typeID = UInt8((resourceID >> 16) & 0xFF)
        let entryIndex = Int(resourceID & 0xFFFF)

        var result: [Candidate] = []
        for pkg in packages where pkg.id == packageID {
            for chunk in pkg.types where chunk.typeID == typeID {
                for entry in chunk.entries where entry.index == entryIndex && entry.dataType == 0x03 {
                    if let value = lookupString(entry.data) {
                        result.append(Candidate(value: value, density: chunk.density))
                    }
                }
            }
        }
        return result
    }

    private func best(candidates: [Candidate], filter: (String) -> Bool) -> String? {
        let filtered = candidates.filter { filter($0.value) }
        guard !filtered.isEmpty else { return nil }
        if let defaultEntry = filtered.first(where: { $0.density == 0 }) {
            return defaultEntry.value
        }
        return filtered.max(by: { $0.density < $1.density })?.value
    }

    private func lookupString(_ index: UInt32) -> String? {
        guard Int(index) < valueStrings.count else { return nil }
        return valueStrings[Int(index)]
    }

    // MARK: - Chunk parsing (static)

    private static func parsePackage(_ bytes: [UInt8], cursor: Int, headerSize: Int, size: Int) throws -> Package {
        guard size >= 284 else { throw KDResourceTableError.malformed("package chunk too small") }
        let id = le32(bytes, cursor + 8)
        let typeStringsOffset = Int(le32(bytes, cursor + 268))
        let keyStringsOffset = Int(le32(bytes, cursor + 276))

        let typeStrings: [String]
        let keyStrings: [String]
        if typeStringsOffset > 0, typeStringsOffset + 8 <= size, le16(bytes, cursor + typeStringsOffset) == 0x0001 {
            typeStrings = try parseStringPool(bytes, cursor: cursor + typeStringsOffset)
        } else {
            typeStrings = []
        }
        if keyStringsOffset > 0, keyStringsOffset + 8 <= size, le16(bytes, cursor + keyStringsOffset) == 0x0001 {
            keyStrings = try parseStringPool(bytes, cursor: cursor + keyStringsOffset)
        } else {
            keyStrings = []
        }

        var types: [TypeChunk] = []
        var inner = cursor + headerSize
        let packageEnd = cursor + size
        while inner + 8 <= packageEnd {
            let chunkType = le16(bytes, inner)
            let chunkHeaderSize = Int(le16(bytes, inner + 2))
            let chunkSize = Int(le32(bytes, inner + 4))
            guard chunkHeaderSize >= 8, chunkSize >= chunkHeaderSize, inner + chunkSize <= packageEnd else {
                throw KDResourceTableError.malformed("bad package inner chunk at \(inner - cursor)")
            }
            if chunkType == 0x0201 {
                types.append(try parseTypeChunk(cursor: inner, headerSize: chunkHeaderSize, size: chunkSize, bytes: bytes))
            }
            inner += chunkSize
        }

        return Package(id: id, typeStrings: typeStrings, keyStrings: keyStrings, types: types)
    }

    private static func parseTypeChunk(cursor: Int, headerSize: Int, size: Int, bytes: [UInt8]) throws -> TypeChunk {
        guard headerSize > 20, cursor + size <= bytes.count else {
            throw KDResourceTableError.malformed("bad type chunk header")
        }
        let typeID = bytes[cursor + 8]
        let flags = bytes[cursor + 9]
        let entryCount = Int(le32(bytes, cursor + 12))
        let entriesStart = Int(le32(bytes, cursor + 16))
        let configSize = Int(le32(bytes, cursor + 20))
        guard configSize >= 16, headerSize >= 20 + configSize else {
            throw KDResourceTableError.malformed("bad type config block")
        }
        let density = le16(bytes, cursor + 20 + 14)
        guard entryCount < 1_000_000, entriesStart <= size else {
            throw KDResourceTableError.malformed("bad type entry table")
        }

        // Entry offsets: dense u32 table, or sparse u16 (index, offset/4) pairs.
        var offsets: [(index: Int, byteOffset: Int)] = []
        if flags & 0x01 != 0 {
            var p = cursor + headerSize
            var parsed = 0
            while parsed < entryCount && p + 4 <= cursor + size {
                let index = Int(le16(bytes, p))
                let off = Int(le16(bytes, p + 2)) * 4
                offsets.append((index, off))
                parsed += 1
                p += 4
            }
        } else {
            for i in 0..<entryCount {
                let raw = le32(bytes, cursor + headerSize + i * 4)
                if raw != 0xFFFF_FFFF {
                    offsets.append((i, Int(raw)))
                }
            }
        }

        var entries: [(index: Int, key: UInt32, dataType: UInt8, data: UInt32)] = []
        for (index, byteOffset) in offsets {
            let entryCursor = cursor + entriesStart + byteOffset
            guard entryCursor + 8 <= cursor + size else {
                throw KDResourceTableError.malformed("entry out of range")
            }
            let entryFlags = le16(bytes, entryCursor + 2)
            let key = le32(bytes, entryCursor + 4)
            if entryFlags & 0x0001 != 0 {
                continue // complex/map entries carry no simple value
            }
            let valueCursor = entryCursor + 8
            guard valueCursor + 8 <= cursor + size else {
                throw KDResourceTableError.malformed("value out of range")
            }
            let dataType = bytes[valueCursor + 3]
            let data = le32(bytes, valueCursor + 4)
            entries.append((index, key, dataType, data))
        }

        return TypeChunk(typeID: typeID, density: density, entries: entries)
    }

    private static func parseStringPool(_ bytes: [UInt8], cursor: Int) throws -> [String] {
        let headerSize = Int(le16(bytes, cursor + 2))
        let size = Int(le32(bytes, cursor + 4))
        guard headerSize == 28, size >= 28, cursor + size <= bytes.count else {
            throw KDResourceTableError.malformed("bad string pool header")
        }
        let stringCount = Int(le32(bytes, cursor + 8))
        let flags = le32(bytes, cursor + 16)
        let stringsStart = Int(le32(bytes, cursor + 20))
        let isUTF8 = flags & 0x100 != 0

        guard stringCount < 1_000_000 else { throw KDResourceTableError.malformed("unreasonable string count") }
        guard cursor + stringsStart <= bytes.count else {
            throw KDResourceTableError.malformed("string data out of range")
        }

        var result: [String] = []
        result.reserveCapacity(stringCount)
        for i in 0..<stringCount {
            let rel = Int(le32(bytes, cursor + headerSize + i * 4))
            let abs = cursor + stringsStart + rel
            guard abs < cursor + size, abs < bytes.count else {
                throw KDResourceTableError.malformed("string \(i) out of range")
            }
            result.append(isUTF8 ? try decodeUTF8(bytes, at: abs) : try decodeUTF16(bytes, at: abs))
        }
        return result
    }

    private static func decodeUTF8(_ bytes: [UInt8], at offset: Int) throws -> String {
        let (_, p1) = try decodeUTF8Length(bytes, at: offset)
        let (byteLength, p2) = try decodeUTF8Length(bytes, at: p1)
        guard byteLength <= bytes.count - p2 else {
            throw KDResourceTableError.malformed("utf8 string out of range")
        }
        return String(decoding: bytes[p2..<(p2 + byteLength)], as: UTF8.self)
    }

    private static func decodeUTF8Length(_ bytes: [UInt8], at offset: Int) throws -> (Int, Int) {
        guard offset < bytes.count else { throw KDResourceTableError.malformed("utf8 length out of range") }
        let first = bytes[offset]
        if first & 0x80 == 0 {
            return (Int(first), offset + 1)
        }
        guard offset + 1 < bytes.count else { throw KDResourceTableError.malformed("utf8 length truncated") }
        return ((Int(first & 0x7F) << 8) | Int(bytes[offset + 1]), offset + 2)
    }

    private static func decodeUTF16(_ bytes: [UInt8], at offset: Int) throws -> String {
        guard offset + 2 <= bytes.count else { throw KDResourceTableError.malformed("utf16 length out of range") }
        let first = le16(bytes, offset)
        var unitCount: Int
        var p: Int
        if first & 0x8000 == 0 {
            unitCount = Int(first)
            p = offset + 2
        } else {
            guard offset + 4 <= bytes.count else { throw KDResourceTableError.malformed("utf16 length truncated") }
            unitCount = (Int(first & 0x7FFF) << 16) | Int(le16(bytes, offset + 2))
            p = offset + 4
        }
        guard p + unitCount * 2 <= bytes.count else {
            throw KDResourceTableError.malformed("utf16 string out of range")
        }
        var units: [UInt16] = []
        units.reserveCapacity(unitCount)
        for i in 0..<unitCount {
            units.append(le16(bytes, p + i * 2))
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func le16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }
}
