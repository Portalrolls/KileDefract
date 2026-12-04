import Foundation
import KDZlib

// MARK: - Public types

public struct KDZipEntry: Sendable {
    public let path: String
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64
    public let isDirectory: Bool
}

public enum KDZipError: Error, LocalizedError {
    case notAZip
    case truncated
    case encrypted
    case unsupportedCompressionMethod(UInt16)
    case corruptEntry(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .notAZip: return "The file is not a ZIP archive."
        case .truncated: return "The ZIP archive is truncated."
        case .encrypted: return "The ZIP archive is encrypted, which is not supported."
        case .unsupportedCompressionMethod(let method): return "Unsupported ZIP compression method: \(method)."
        case .corruptEntry(let what): return "Corrupt ZIP entry: \(what)."
        case .ioFailure(let what): return "ZIP I/O failure: \(what)."
        }
    }
}

// MARK: - Reader

public final class KDZipReader {

    private struct EntryInfo {
        let entry: KDZipEntry
        let method: UInt16
        let crc32: UInt32
        let localHeaderOffset: UInt64
    }

    private let source: ByteSource
    public private(set) var entries: [KDZipEntry] = []
    private var infos: [EntryInfo] = []

    public init(fileURL: URL) throws {
        self.source = try ByteSource(fileURL: fileURL)
        try parseCentralDirectory()
    }

    public init(data: Data) throws {
        self.source = ByteSource(data: data)
        try parseCentralDirectory()
    }

    // MARK: Queries

    public func entry(named exactPath: String) -> KDZipEntry? {
        if let hit = infos.first(where: { $0.entry.path == exactPath }) {
            return hit.entry
        }
        return nil
    }

    public func entriesUnder(prefix: String) -> [KDZipEntry] {
        infos.map { $0.entry }.filter { !$0.isDirectory && $0.path.hasPrefix(prefix) }
    }

    // MARK: Reading

    public func readData(at exactPath: String) throws -> Data {
        guard let info = infos.first(where: { $0.entry.path == exactPath }) else {
            throw KDZipError.corruptEntry("missing entry \(exactPath)")
        }
        return try readData(info)
    }

    public func extractEntry(_ entry: KDZipEntry, to destinationURL: URL) throws {
        guard let info = infos.first(where: { $0.entry.path == entry.path }) else {
            throw KDZipError.corruptEntry("missing entry \(entry.path)")
        }
        let data = try readData(info)
        let dir = destinationURL.deletingLastPathComponent()
        if !dir.path.isEmpty {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try data.write(to: destinationURL, options: .atomic)
    }

    public func extractAll(to directory: URL, progress: (@Sendable (Double) -> Void)? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let totalUncompressed = infos.reduce(UInt64(0)) { $0 + ($1.entry.isDirectory ? 0 : $1.entry.uncompressedSize) }
        var done: UInt64 = 0
        for info in infos {
            if info.entry.isDirectory {
                let comps = try Self.sanitizedComponents(of: info.entry.path)
                if !comps.isEmpty {
                    let dirURL = directory
                    var target = dirURL
                    for c in comps { target = target.appendingPathComponent(c) }
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                }
                continue
            }
            let comps = try Self.sanitizedComponents(of: info.entry.path)
            var target = directory
            for c in comps { target = target.appendingPathComponent(c) }
            try extractEntry(info.entry, to: target)
            done += info.entry.uncompressedSize
            if let progress = progress {
                progress(totalUncompressed > 0 ? Double(done) / Double(totalUncompressed) : 1.0)
            }
        }
    }

    // MARK: Internals

    private func readData(_ info: EntryInfo) throws -> Data {
        if info.entry.isDirectory { return Data() }
        guard info.method == 0 || info.method == 8 else {
            throw KDZipError.unsupportedCompressionMethod(info.method)
        }

        let header = try source.read(offset: info.localHeaderOffset, count: 30)
        guard Self.le32(header, 0) == 0x04034B50 else {
            throw KDZipError.corruptEntry("bad local header at \(info.localHeaderOffset)")
        }
        let nameLength = Int(Self.le16(header, 26))
        let extraLength = Int(Self.le16(header, 28))
        let dataOffset = info.localHeaderOffset + UInt64(30 + nameLength + extraLength)
        let compressed = try source.read(offset: dataOffset, count: info.entry.compressedSize)

        var output: [UInt8]
        if info.method == 0 {
            output = compressed
        } else {
            output = try Self.inflateRaw(compressed, outputCount: Int(info.entry.uncompressedSize))
        }
        if output.count != Int(info.entry.uncompressedSize) {
            throw KDZipError.corruptEntry(info.entry.path)
        }
        if Self.crc32Of(output) != info.crc32 {
            throw KDZipError.corruptEntry("CRC mismatch in \(info.entry.path)")
        }
        return Data(output)
    }

    private func parseCentralDirectory() throws {
        let total = source.totalLength
        guard total >= 22 else { throw KDZipError.notAZip }

        // Locate the End Of Central Directory record.
        let scanWindow = min(total, 65557)
        let tail = try source.read(offset: total - scanWindow, count: scanWindow)
        var eocdRelative: Int? = nil
        var index = Int(scanWindow) - 22
        while index >= 0 {
            if tail[index] == 0x50, tail[index + 1] == 0x4B, tail[index + 2] == 0x05, tail[index + 3] == 0x06 {
                let commentLength = Int(Self.le16(tail, index + 20))
                if index + 22 + commentLength == Int(scanWindow) {
                    eocdRelative = index
                    break
                }
            }
            index -= 1
        }
        guard let eocdIndex = eocdRelative else { throw KDZipError.notAZip }
        let eocdOffset = total - scanWindow + UInt64(eocdIndex)

        var entryCount = UInt64(Self.le16(tail, eocdIndex + 10))
        var centralSize = UInt64(Self.le32(tail, eocdIndex + 12))
        var centralOffset = UInt64(Self.le32(tail, eocdIndex + 16))

        // ZIP64 support.
        if entryCount == 0xFFFF || centralSize == 0xFFFF_FFFF || centralOffset == 0xFFFF_FFFF {
            guard eocdOffset >= 20 else { throw KDZipError.corruptEntry("no room for zip64 locator") }
            let locator = try source.read(offset: eocdOffset - 20, count: 20)
            guard Self.le32(locator, 0) == 0x07064B50 else { throw KDZipError.corruptEntry("missing zip64 locator") }
            let z64EOCDOffset = Self.le64(locator, 8)
            let record = try source.read(offset: z64EOCDOffset, count: 56)
            guard Self.le32(record, 0) == 0x06064B50 else { throw KDZipError.corruptEntry("missing zip64 EOCD") }
            entryCount = Self.le64(record, 32)
            centralSize = Self.le64(record, 40)
            centralOffset = Self.le64(record, 48)
        }

        guard centralOffset <= total, centralSize <= total - centralOffset else {
            throw KDZipError.truncated
        }

        var cursor = centralOffset
        var parsed: [EntryInfo] = []
        for _ in 0..<entryCount {
            let fixed = try source.read(offset: cursor, count: 46)
            guard Self.le32(fixed, 0) == 0x02014B50 else {
                throw KDZipError.corruptEntry("bad central entry at \(cursor)")
            }
            // Central directory header layout (differs from the local header!):
            // flags@8, method@10, crc@16, compressed@20, uncompressed@24,
            // nameLength@28, extraLength@30, localHeaderOffset@42.
            let flags = Self.le16(fixed, 8)
            if flags & 0x0001 != 0 { throw KDZipError.encrypted }
            let method = Self.le16(fixed, 10)
            let crc = Self.le32(fixed, 16)
            var compressedSize = UInt64(Self.le32(fixed, 20))
            var uncompressedSize = UInt64(Self.le32(fixed, 24))
            let nameLength = Int(Self.le16(fixed, 28))
            let extraLength = Int(Self.le16(fixed, 30))
            var localOffset = UInt64(Self.le32(fixed, 42))

            let entryFootprint = UInt64(46 + nameLength + extraLength)
            guard cursor + entryFootprint <= total else { throw KDZipError.truncated }
            let nameBytes = try source.read(offset: cursor + 46, count: UInt64(nameLength))
            var name = String(decoding: nameBytes, as: UTF8.self)
            while name.hasPrefix("./") { name.removeFirst(2) }

            // ZIP64 extra field (id 0x0001) carries the 64-bit values.
            if extraLength > 0 {
                let extra = try source.read(offset: cursor + 46 + UInt64(nameLength), count: UInt64(extraLength))
                var p = 0
                while p + 4 <= extra.count {
                    let fieldID = Self.le16(extra, p)
                    let fieldSize = Int(Self.le16(extra, p + 2))
                    guard p + 4 + fieldSize <= extra.count else { break }
                    if fieldID == 0x0001 {
                        var q = p + 4
                        if uncompressedSize == 0xFFFF_FFFF, q + 8 <= p + 4 + fieldSize {
                            uncompressedSize = Self.le64(extra, q); q += 8
                        }
                        if compressedSize == 0xFFFF_FFFF, q + 8 <= p + 4 + fieldSize {
                            compressedSize = Self.le64(extra, q); q += 8
                        }
                        if localOffset == 0xFFFF_FFFF, q + 8 <= p + 4 + fieldSize {
                            localOffset = Self.le64(extra, q); q += 8
                        }
                    }
                    p += 4 + fieldSize
                }
            }

            let isDirectory = name.hasSuffix("/")
            let entryPath = isDirectory ? String(name.dropLast()) : name
            let entry = KDZipEntry(
                path: entryPath,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                isDirectory: isDirectory
            )
            parsed.append(EntryInfo(entry: entry, method: method, crc32: crc, localHeaderOffset: localOffset))
            cursor += UInt64(46 + nameLength + extraLength)
        }

        entries = parsed.map { $0.entry }
        infos = parsed
    }

    static func sanitizedComponents(of path: String) throws -> [String] {
        let comps = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !comps.isEmpty else { return [] }
        for c in comps where c == "." || c == ".." {
            throw KDZipError.corruptEntry("unsafe path: \(path)")
        }
        return comps
    }

    // MARK: Byte helpers

    static func le16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    static func le64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << (8 * UInt64(i))
        }
        return value
    }

    static func crc32Of(_ bytes: [UInt8]) -> UInt32 {
        var crc: uLong = crc32(0, nil, 0)
        bytes.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress {
                crc = crc32(crc, base, uInt(min(bytes.count, Int(UInt32.max))))
            }
        }
        return UInt32(truncatingIfNeeded: crc)
    }

    static func inflateRaw(_ input: [UInt8], outputCount: Int) throws -> [UInt8] {
        guard outputCount >= 0, outputCount <= 2_000_000_000 else {
            throw KDZipError.corruptEntry("unreasonable output size \(outputCount)")
        }
        if outputCount == 0 { return [] }

        var output = [UInt8](repeating: 0, count: outputCount)
        var stream = z_stream()
        stream.zalloc = nil
        stream.zfree = nil
        stream.opaque = nil

        let initStatus = inflateInit2_(&stream, Int32(-15), zlibVersion(), Int32(MemoryLayout<z_stream>.stride))
        guard initStatus == Z_OK else {
            throw KDZipError.ioFailure("inflate init failed (\(initStatus))")
        }
        defer { inflateEnd(&stream) }

        try input.withUnsafeBufferPointer { inputBuffer in
            try output.withUnsafeMutableBufferPointer { outputBuffer in
                var inBase = inputBuffer.baseAddress
                var inRemaining = input.count
                var outBase = outputBuffer.baseAddress
                var outRemaining = outputCount
                while true {
                    stream.next_in = UnsafeMutablePointer(mutating: inBase)
                    stream.avail_in = UInt32(min(inRemaining, Int(UInt32.max)))
                    stream.next_out = outBase
                    stream.avail_out = UInt32(min(outRemaining, Int(UInt32.max)))

                    let status = inflate(&stream, Z_NO_FLUSH)
                    let consumedNow = inRemaining - Int(stream.avail_in)
                    let producedNow = outRemaining - Int(stream.avail_out)
                    inBase = inBase?.advanced(by: consumedNow)
                    inRemaining -= consumedNow
                    outBase = outBase?.advanced(by: producedNow)
                    outRemaining -= producedNow

                    if status == Z_STREAM_END {
                        if outRemaining != 0 {
                            throw KDZipError.corruptEntry("deflate stream ended early")
                        }
                        return
                    }
                    if status == Z_OK {
                        if consumedNow == 0 && producedNow == 0 {
                            throw KDZipError.corruptEntry("inflate stalled")
                        }
                        continue
                    }
                    if status == Z_BUF_ERROR {
                        if inRemaining == 0 && outRemaining == 0 {
                            return
                        }
                        throw KDZipError.corruptEntry("truncated deflate stream")
                    }
                    throw KDZipError.corruptEntry("inflate error \(status)")
                }
            }
        }
        return output
    }
}

// MARK: - Byte source

private final class ByteSource {
    private let bytes: [UInt8]?
    private let handle: FileHandle?
    let totalLength: UInt64

    init(data: Data) {
        totalLength = UInt64(data.count)
        bytes = [UInt8](data)
        handle = nil
    }

    init(fileURL: URL) throws {
        let fh = try FileHandle(forReadingFrom: fileURL)
        totalLength = try fh.seekToEnd()
        handle = fh
        bytes = nil
    }

    func read(offset: UInt64, count: UInt64) throws -> [UInt8] {
        guard offset <= totalLength, count <= totalLength - offset else {
            throw KDZipError.truncated
        }
        if let b = bytes {
            let start = Int(offset)
            return Array(b[start..<(start + Int(count))])
        }
        guard let fh = handle else {
            throw KDZipError.ioFailure("no data source")
        }
        try fh.seek(toOffset: offset)
        let data = fh.readData(ofLength: Int(count))
        guard data.count == Int(count) else { throw KDZipError.truncated }
        return [UInt8](data)
    }
}
