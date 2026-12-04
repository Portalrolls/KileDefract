import Foundation
import KDZlib

// Stored-only ZIP writer used to export packages (porting bundles, reports).
// It produces a valid, uncompressed ZIP archive that any standard tool can read.

public final class KDZipWriter {

    private struct CentralRecord {
        let name: [UInt8]
        let crc32: UInt32
        let size: UInt64
        let localHeaderOffset: UInt64
        let isDirectory: Bool
        let utf8Flag: UInt16
        let dosTime: UInt16
        let dosDate: UInt16
    }

    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var records: [CentralRecord] = []
    private var finished = false

    public init(fileURL: URL) throws {
        let path = fileURL.path
        if !FileManager.default.createFile(atPath: path, contents: nil) {
            throw KDZipError.ioFailure("cannot create \(path)")
        }
        handle = try FileHandle(forWritingTo: fileURL)
    }

    deinit {
        try? handle.close()
    }

    public func addFile(path: String, data: Data) throws {
        guard !finished else { throw KDZipError.ioFailure("writer already finished") }
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty, !normalized.hasSuffix("/") else {
            throw KDZipError.ioFailure("invalid file path \(path)")
        }
        let nameBytes = [UInt8](normalized.utf8)
        guard data.count <= Int(UInt32.max) else {
            throw KDZipError.ioFailure("entry too large for stored ZIP: \(path)")
        }
        let bytes = [UInt8](data)
        let crc = Self.crc32Of(bytes)
        let (dosTime, dosDate) = Self.currentDOSDateTime()
        let utf8Flag: UInt16 = normalized.allSatisfy { $0.isASCII } ? 0 : 0x0800

        try writeLocalHeader(nameBytes: nameBytes, crc: crc, size: UInt64(bytes.count), utf8Flag: utf8Flag, dosTime: dosTime, dosDate: dosDate)
        write(Data(bytes))
        records.append(CentralRecord(
            name: nameBytes,
            crc32: crc,
            size: UInt64(bytes.count),
            localHeaderOffset: offset - UInt64(bytes.count) - UInt64(30 + nameBytes.count),
            isDirectory: false,
            utf8Flag: utf8Flag,
            dosTime: dosTime,
            dosDate: dosDate
        ))
    }

    public func addDirectory(path: String) throws {
        guard !finished else { throw KDZipError.ioFailure("writer already finished") }
        var normalized = path.replacingOccurrences(of: "\\", with: "/")
        if !normalized.hasSuffix("/") { normalized += "/" }
        guard !normalized.isEmpty else {
            throw KDZipError.ioFailure("invalid directory path \(path)")
        }
        let nameBytes = [UInt8](normalized.utf8)
        let (dosTime, dosDate) = Self.currentDOSDateTime()
        let utf8Flag: UInt16 = normalized.allSatisfy { $0.isASCII } ? 0 : 0x0800

        try writeLocalHeader(nameBytes: nameBytes, crc: 0, size: 0, utf8Flag: utf8Flag, dosTime: dosTime, dosDate: dosDate)
        records.append(CentralRecord(
            name: nameBytes,
            crc32: 0,
            size: 0,
            localHeaderOffset: offset - UInt64(30 + nameBytes.count),
            isDirectory: true,
            utf8Flag: utf8Flag,
            dosTime: dosTime,
            dosDate: dosDate
        ))
    }

    public func finishWriting() throws {
        guard !finished else { return }
        finished = true

        let centralStart = offset
        var central: [UInt8] = []
        for record in records {
            central.append(contentsOf: Self.le32Bytes(0x02014B50))
            central.append(contentsOf: Self.le16Bytes(20))                    // version made by
            central.append(contentsOf: Self.le16Bytes(20))                    // version needed
            central.append(contentsOf: Self.le16Bytes(record.utf8Flag))
            central.append(contentsOf: Self.le16Bytes(0))                     // method: store
            central.append(contentsOf: Self.le16Bytes(record.dosTime))
            central.append(contentsOf: Self.le16Bytes(record.dosDate))
            central.append(contentsOf: Self.le32Bytes(record.crc32))
            central.append(contentsOf: Self.le32Bytes(UInt32(record.size)))
            central.append(contentsOf: Self.le32Bytes(UInt32(record.size)))
            central.append(contentsOf: Self.le16Bytes(UInt16(record.name.count)))
            central.append(contentsOf: Self.le16Bytes(0))                     // extra
            central.append(contentsOf: Self.le16Bytes(0))                     // comment
            central.append(contentsOf: Self.le16Bytes(0))                     // disk start
            central.append(contentsOf: Self.le16Bytes(0))                     // internal attrs
            let external: UInt32 = record.isDirectory ? UInt32(16) | (0o755 << 16) : 0
            central.append(contentsOf: Self.le32Bytes(external))
            central.append(contentsOf: Self.le32Bytes(UInt32(record.localHeaderOffset)))
            central.append(contentsOf: record.name)
        }
        write(Data(central))

        var eocd: [UInt8] = []
        eocd.append(contentsOf: Self.le32Bytes(0x06054B50))
        eocd.append(contentsOf: Self.le16Bytes(0))                            // disk
        eocd.append(contentsOf: Self.le16Bytes(0))                            // disk with central dir
        eocd.append(contentsOf: Self.le16Bytes(UInt16(records.count)))
        eocd.append(contentsOf: Self.le16Bytes(UInt16(records.count)))
        eocd.append(contentsOf: Self.le32Bytes(UInt32(offset - centralStart)))
        eocd.append(contentsOf: Self.le32Bytes(UInt32(centralStart)))
        eocd.append(contentsOf: Self.le16Bytes(0))                            // comment length
        write(Data(eocd))
        try handle.close()
    }

    // MARK: Internals

    private func writeLocalHeader(nameBytes: [UInt8], crc: UInt32, size: UInt64, utf8Flag: UInt16, dosTime: UInt16, dosDate: UInt16) throws {
        guard offset <= UInt32.max else { throw KDZipError.ioFailure("archive exceeds 4 GB") }
        var header: [UInt8] = []
        header.append(contentsOf: Self.le32Bytes(0x04034B50))
        header.append(contentsOf: Self.le16Bytes(20))                         // version needed
        header.append(contentsOf: Self.le16Bytes(utf8Flag))
        header.append(contentsOf: Self.le16Bytes(0))                          // method: store
        header.append(contentsOf: Self.le16Bytes(dosTime))
        header.append(contentsOf: Self.le16Bytes(dosDate))
        header.append(contentsOf: Self.le32Bytes(crc))
        header.append(contentsOf: Self.le32Bytes(UInt32(size)))
        header.append(contentsOf: Self.le32Bytes(UInt32(size)))
        header.append(contentsOf: Self.le16Bytes(UInt16(nameBytes.count)))
        header.append(contentsOf: Self.le16Bytes(0))                          // extra
        write(Data(header))
        write(Data(nameBytes))
    }

    private func write(_ data: Data) {
        offset += UInt64(data.count)
        handle.write(data)
    }

    static func currentDOSDateTime() -> (UInt16, UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max(1980, min(2107, c.year ?? 1980))
        let month = max(1, min(12, c.month ?? 1))
        let day = max(1, min(31, c.day ?? 1))
        let hour = min(23, c.hour ?? 0)
        let minute = min(59, c.minute ?? 0)
        let second = min(59, c.second ?? 0)
        let time = UInt16(hour << 11 | minute << 5 | second / 2)
        let date = UInt16((year - 1980) << 9 | month << 5 | day)
        return (time, date)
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

    static func le16Bytes(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    static func le32Bytes(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }
}
