import Foundation

// Parser for Android's binary XML format (AXML), as used by AndroidManifest.xml.
// Reference: AOSP frameworks/base include/androidfw/ResourceTypes.h.

public enum KDBXMLValue: Sendable, Equatable {
    case string(String)
    case boolean(Bool)
    case integer(Int32)
    case float(Float)
    case reference(UInt32)
    case unknown(UInt32)
}

public struct KDBXMLAttribute: Sendable {
    public let namespace: String?
    public let name: String
    public let rawValue: String?
    public let kind: KDBXMLValue
}

public struct KDBXMLNode: Sendable {
    public let name: String
    public let attributes: [KDBXMLAttribute]
    public let children: [KDBXMLNode]

    public func attribute(named: String, androidNamespace: Bool) -> KDBXMLAttribute? {
        attributes.first { attr in
            guard attr.name == named else { return false }
            if androidNamespace {
                return attr.namespace?.hasSuffix("schemas.android.com/apk/res/android") == true
            }
            return attr.namespace == nil
        }
    }

    public func children(named: String) -> [KDBXMLNode] {
        children.filter { $0.name == named }
    }

    public func firstDescendant(named: String) -> KDBXMLNode? {
        for child in children {
            if child.name == named { return child }
            if let deeper = child.firstDescendant(named: named) { return deeper }
        }
        return nil
    }
}

public enum KDBinaryXMLError: Error, LocalizedError {
    case notBinaryXML
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .notBinaryXML: return "The data is not a binary Android XML document."
        case .malformed(let what): return "Malformed binary XML: \(what)."
        }
    }
}

public final class KDBinaryXMLParser {

    private let bytes: [UInt8]
    private var strings: [String] = []

    public init(data: Data) throws {
        guard data.count >= 8 else { throw KDBinaryXMLError.notBinaryXML }
        bytes = [UInt8](data)
    }

    public func parse() throws -> KDBXMLNode {
        guard le16(0) == 0x0003 else { throw KDBinaryXMLError.notBinaryXML }
        let fileHeaderSize = Int(le16(2))
        let fileSize = Int(le32(4))
        guard fileHeaderSize >= 8, fileSize <= bytes.count else {
            throw KDBinaryXMLError.malformed("bad file header")
        }

        var cursor = fileHeaderSize
        var root: KDBXMLNode? = nil
        var stack: [KDBXMLNode] = []

        while cursor + 8 <= fileSize {
            let type = le16(cursor)
            let headerSize = Int(le16(cursor + 2))
            let size = Int(le32(cursor + 4))
            guard headerSize >= 8, size >= headerSize, cursor + size <= fileSize else {
                throw KDBinaryXMLError.malformed("bad chunk at offset \(cursor)")
            }

            switch type {
            case 0x0001:
                strings = try parseStringPool(cursor: cursor, headerSize: headerSize, size: size)
            case 0x0102:
                let node = try parseStartElement(cursor: cursor, headerSize: headerSize, size: size)
                stack.append(node)
            case 0x0103:
                guard let finished = stack.popLast() else {
                    throw KDBinaryXMLError.malformed("unbalanced end element")
                }
                if let open = stack.popLast() {
                    stack.append(KDBXMLNode(name: open.name, attributes: open.attributes, children: open.children + [finished]))
                } else {
                    root = finished
                }
            default:
                break
            }
            cursor += size
        }

        guard let rootNode = root else {
            throw KDBinaryXMLError.malformed("no root element")
        }
        return rootNode
    }

    // MARK: - Chunks

    private func parseStringPool(cursor: Int, headerSize: Int, size: Int) throws -> [String] {
        guard headerSize == 28, size >= 28 else {
            throw KDBinaryXMLError.malformed("bad string pool header")
        }
        let stringCount = Int(le32(cursor + 8))
        let flags = le32(cursor + 16)
        let stringsStart = Int(le32(cursor + 20))
        let isUTF8 = flags & 0x100 != 0

        guard stringCount < 1_000_000 else { throw KDBinaryXMLError.malformed("unreasonable string count") }
        let offsetsEnd = cursor + headerSize + stringCount * 4
        guard offsetsEnd <= cursor + size, cursor + stringsStart <= bytes.count else {
            throw KDBinaryXMLError.malformed("string pool offsets out of range")
        }

        var result: [String] = []
        result.reserveCapacity(stringCount)
        for i in 0..<stringCount {
            let rel = Int(le32(cursor + headerSize + i * 4))
            let abs = cursor + stringsStart + rel
            guard abs < cursor + size, abs < bytes.count else {
                throw KDBinaryXMLError.malformed("string \(i) out of range")
            }
            if isUTF8 {
                result.append(try decodeUTF8String(at: abs))
            } else {
                result.append(try decodeUTF16String(at: abs))
            }
        }
        return result
    }

    private func decodeUTF8String(at offset: Int) throws -> String {
        let (charLength, p1) = try decodeUTF8Length(at: offset)
        let (byteLength, p2) = try decodeUTF8Length(at: p1)
        guard byteLength <= bytes.count - p2 else {
            throw KDBinaryXMLError.malformed("utf8 string out of range")
        }
        _ = charLength
        let slice = Array(bytes[p2..<(p2 + byteLength)])
        return String(decoding: slice, as: UTF8.self)
    }

    private func decodeUTF8Length(at offset: Int) throws -> (Int, Int) {
        guard offset < bytes.count else { throw KDBinaryXMLError.malformed("utf8 length out of range") }
        let first = bytes[offset]
        if first & 0x80 == 0 {
            return (Int(first), offset + 1)
        }
        guard offset + 1 < bytes.count else { throw KDBinaryXMLError.malformed("utf8 length truncated") }
        let second = bytes[offset + 1]
        return ((Int(first & 0x7F) << 8) | Int(second), offset + 2)
    }

    private func decodeUTF16String(at offset: Int) throws -> String {
        let (unitCount, p) = try decodeUTF16Length(at: offset)
        guard p + unitCount * 2 <= bytes.count else {
            throw KDBinaryXMLError.malformed("utf16 string out of range")
        }
        var units: [UInt16] = []
        units.reserveCapacity(unitCount)
        for i in 0..<unitCount {
            units.append(le16(p + i * 2))
        }
        return String(decoding: units, as: UTF16.self)
    }

    private func decodeUTF16Length(at offset: Int) throws -> (Int, Int) {
        guard offset + 2 <= bytes.count else { throw KDBinaryXMLError.malformed("utf16 length out of range") }
        let first = le16(offset)
        if first & 0x8000 == 0 {
            return (Int(first), offset + 2)
        }
        guard offset + 4 <= bytes.count else { throw KDBinaryXMLError.malformed("utf16 length truncated") }
        let second = le16(offset + 2)
        return ((Int(first & 0x7FFF) << 16) | Int(second), offset + 4)
    }

    private func parseStartElement(cursor: Int, headerSize: Int, size: Int) throws -> KDBXMLNode {
        guard headerSize == 16 else {
            throw KDBinaryXMLError.malformed("bad element header size")
        }
        let attrExt = cursor + headerSize
        guard attrExt + 20 <= cursor + size else {
            throw KDBinaryXMLError.malformed("element attribute extension out of range")
        }
        let nameIndex = Int32(bitPattern: le32(attrExt + 4))
        let attributeStart = Int(le16(attrExt + 8))
        let attributeSize = Int(le16(attrExt + 10))
        let attributeCount = Int(le16(attrExt + 12))

        guard nameIndex >= 0, Int(nameIndex) < strings.count else {
            throw KDBinaryXMLError.malformed("element name index invalid")
        }
        guard attributeSize >= 20, attributeStart >= 0, attributeStart + attributeCount * attributeSize <= size - headerSize else {
            throw KDBinaryXMLError.malformed("element attributes out of range")
        }

        var attributes: [KDBXMLAttribute] = []
        attributes.reserveCapacity(attributeCount)
        for i in 0..<attributeCount {
            let base = attrExt + attributeStart + i * attributeSize
            attributes.append(try parseAttribute(base: base))
        }

        return KDBXMLNode(
            name: strings[Int(nameIndex)],
            attributes: attributes,
            children: []
        )
    }

    private func parseAttribute(base: Int) throws -> KDBXMLAttribute {
        let nsIndex = Int32(bitPattern: le32(base))
        let nameIndex = Int32(bitPattern: le32(base + 4))
        let rawIndex = Int32(bitPattern: le32(base + 8))
        let dataType = bytes[base + 15]
        let data = le32(base + 16)

        var namespace: String? = nil
        if nsIndex >= 0, Int(nsIndex) < strings.count {
            namespace = strings[Int(nsIndex)]
        }
        guard nameIndex >= 0, Int(nameIndex) < strings.count else {
            throw KDBinaryXMLError.malformed("attribute name index invalid")
        }
        var rawValue: String? = nil
        if rawIndex >= 0, Int(rawIndex) < strings.count {
            rawValue = strings[Int(rawIndex)]
        }

        let kind: KDBXMLValue
        switch dataType {
        case 0x01:
            kind = .reference(data)
        case 0x03:
            guard Int(data) < strings.count else {
                throw KDBinaryXMLError.malformed("attribute string index invalid")
            }
            kind = .string(strings[Int(data)])
        case 0x04:
            kind = .float(Float(bitPattern: data))
        case 0x10:
            kind = .integer(Int32(bitPattern: data))
        case 0x12:
            kind = .boolean(data != 0)
        default:
            kind = .unknown(data)
        }

        return KDBXMLAttribute(namespace: namespace, name: strings[Int(nameIndex)], rawValue: rawValue, kind: kind)
    }

    // MARK: - Byte helpers

    private func le16(_ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private func le32(_ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }
}
