import Foundation
import KDZlib

// Core logic tests for KDZipReader / KDZipWriter. Runs on Linux CI via scripts/run_tests.sh.

func kdRunZipTests() -> Int {
    var failures = 0

    // Deterministic pseudo-random bytes.
    func pseudoBytes(_ count: Int, seed: UInt8) -> [UInt8] {
        var state: UInt64 = UInt64(seed) * 2654435761 + 12345
        var out = [UInt8]()
        out.reserveCapacity(count)
        for _ in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            out.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        return out
    }

    func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            print("PASS \(name)")
        } else {
            print("FAIL \(name): \(detail)")
            failures += 1
        }
    }

    let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("kdziptests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    do {
        // 1-5: writer/reader round trip.
        let plistData = Data("<?xml version=\"1.0\"?><plist><dict/></plist>".utf8)
        let iconBytes = pseudoBytes(4096, seed: 7)
        let bigBytes = pseudoBytes(100_000, seed: 42)
        let zipURL = tmpRoot.appendingPathComponent("sample.zip")

        let writer = try KDZipWriter(fileURL: zipURL)
        try writer.addFile(path: "Payload/App.app/Info.plist", data: plistData)
        try writer.addFile(path: "Payload/App.app/icon.png", data: Data(iconBytes))
        try writer.addDirectory(path: "Payload/App.app/Frameworks/")
        try writer.addFile(path: "Payload/App.app/Bin/big.bin", data: Data(bigBytes))
        try writer.finishWriting()

        let reader = try KDZipReader(fileURL: zipURL)
        check("entry count", reader.entries.count == 4, "got \(reader.entries.count)")
        check("entry sizes", reader.entry(named: "Payload/App.app/Bin/big.bin")?.uncompressedSize == 100_000)
        check("missing entry", reader.entry(named: "nope") == nil)

        let readPlist = try reader.readData(at: "Payload/App.app/Info.plist")
        let readIcon = try reader.readData(at: "Payload/App.app/icon.png")
        let readBig = try reader.readData(at: "Payload/App.app/Bin/big.bin")
        check("plist round trip", readPlist == plistData)
        check("icon round trip", [UInt8](readIcon) == iconBytes)
        check("big round trip", [UInt8](readBig) == bigBytes)

        let extractDir = tmpRoot.appendingPathComponent("extracted")
        try reader.extractAll(to: extractDir)
        let extractedBig = try Data(contentsOf: extractDir.appendingPathComponent("Payload/App.app/Bin/big.bin"))
        check("extracted bytes", extractedBig == Data(bigBytes))
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("Payload/App.app/Frameworks").path, isDirectory: &isDir)
        check("extracted directory", isDir.boolValue)

        let underApp = reader.entriesUnder(prefix: "Payload/App.app/")
        check("entriesUnder finds big.bin", underApp.contains { $0.path == "Payload/App.app/Bin/big.bin" })
        let underFrameworks = reader.entriesUnder(prefix: "Payload/App.app/Frameworks/")
        check("entriesUnder excludes directories", underFrameworks.isEmpty)

        // 6: deflate entry built by hand. ZIP method 8 stores RAW deflate
        // (no zlib header/adler), so compress with deflateInit2_(-15).
        let original = Data(String(repeating: "hello hello hello hello ", count: 50).utf8)
        let originalBytes = [UInt8](original)
        var compressed = [UInt8](repeating: 0, count: originalBytes.count + 256)
        var compressedLen = uLong(compressed.count)
        let compressStatus = compressed.withUnsafeMutableBufferPointer { dest in
            originalBytes.withUnsafeBufferPointer { src in
                var stream = z_stream()
                stream.zalloc = nil
                stream.zfree = nil
                stream.opaque = nil
                guard deflateInit2_(&stream, 9, Z_DEFLATED, Int32(-15), 8, Z_DEFAULT_STRATEGY, zlibVersion(), Int32(MemoryLayout<z_stream>.stride)) == Z_OK else {
                    return Int32(Z_MEM_ERROR)
                }
                stream.next_in = UnsafeMutablePointer(mutating: src.baseAddress)
                stream.avail_in = UInt32(originalBytes.count)
                stream.next_out = dest.baseAddress
                stream.avail_out = UInt32(dest.count)
                let status = deflate(&stream, Z_FINISH)
                deflateEnd(&stream)
                compressedLen = uLong(dest.count - Int(stream.avail_out))
                return status
            }
        }
        check("raw deflate status", compressStatus == Z_STREAM_END && compressedLen > 0)
        compressed = Array(compressed.prefix(Int(compressedLen)))

        var zipBytes: [UInt8] = []
        let entryName = "Payload/App.app/text.txt"
        let nameBytes = [UInt8](entryName.utf8)
        func appendLE32(_ v: UInt32, to buffer: inout [UInt8]) { buffer += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
        func appendLE16(_ v: UInt16, to buffer: inout [UInt8]) { buffer += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }

        let localOffset = zipBytes.count
        zipBytes += [0x50, 0x4B, 0x03, 0x04]
        appendLE16(20, to: &zipBytes); appendLE16(0, to: &zipBytes); appendLE16(8, to: &zipBytes)
        appendLE16(0, to: &zipBytes); appendLE16(0, to: &zipBytes)
        appendLE32(0, to: &zipBytes) // crc unused by the reader for method 8 (central is authoritative)
        appendLE32(UInt32(compressed.count), to: &zipBytes)
        appendLE32(UInt32(originalBytes.count), to: &zipBytes)
        appendLE16(UInt16(nameBytes.count), to: &zipBytes); appendLE16(0, to: &zipBytes)
        zipBytes += nameBytes + compressed

        let centralOffset = zipBytes.count
        zipBytes += [0x50, 0x4B, 0x01, 0x02]
        appendLE16(20, to: &zipBytes); appendLE16(20, to: &zipBytes); appendLE16(0, to: &zipBytes); appendLE16(8, to: &zipBytes)
        appendLE16(0, to: &zipBytes); appendLE16(0, to: &zipBytes)
        appendLE32(UInt32(kdZipTestCRC(originalBytes)), to: &zipBytes)
        appendLE32(UInt32(compressed.count), to: &zipBytes); appendLE32(UInt32(originalBytes.count), to: &zipBytes)
        appendLE16(UInt16(nameBytes.count), to: &zipBytes); appendLE16(0, to: &zipBytes); appendLE16(0, to: &zipBytes)
        appendLE16(0, to: &zipBytes); appendLE16(0, to: &zipBytes); appendLE32(0, to: &zipBytes)
        appendLE32(UInt32(localOffset), to: &zipBytes)
        zipBytes += nameBytes

        let centralSize = zipBytes.count - centralOffset
        zipBytes += [0x50, 0x4B, 0x05, 0x06]
        appendLE16(0, to: &zipBytes); appendLE16(0, to: &zipBytes)
        appendLE16(1, to: &zipBytes); appendLE16(1, to: &zipBytes)
        appendLE32(UInt32(centralSize), to: &zipBytes); appendLE32(UInt32(centralOffset), to: &zipBytes)
        appendLE16(0, to: &zipBytes)

        let deflateReader = try KDZipReader(data: Data(zipBytes))
        let inflated = try deflateReader.readData(at: entryName)
        check("deflate round trip", [UInt8](inflated) == originalBytes)

        // 7: CRC corruption detection.
        let corruptURL = tmpRoot.appendingPathComponent("corrupt.zip")
        let corruptData = try Data(contentsOf: zipURL)
        var corruptBytes = [UInt8](corruptData)
        let dataStart = 30 + "Payload/App.app/Info.plist".utf8.count
        corruptBytes[dataStart] ^= 0xFF
        try Data(corruptBytes).write(to: corruptURL)
        let corruptReader = try KDZipReader(fileURL: corruptURL)
        do {
            _ = try corruptReader.readData(at: "Payload/App.app/Info.plist")
            check("crc mismatch detected", false, "no error thrown")
        } catch {
            check("crc mismatch detected", true)
        }

        // 8: not a zip.
        do {
            _ = try KDZipReader(data: Data([1, 2, 3, 4, 5]))
            check("notAZip detected", false, "no error thrown")
        } catch {
            check("notAZip detected", true)
        }

        // 9: path traversal rejection.
        var traversalBytes: [UInt8] = []
        let evilName = "../evil.txt"
        let evilNameBytes = [UInt8](evilName.utf8)
        let evilData: [UInt8] = [0x01, 0x02]
        let evilLocal = traversalBytes.count
        traversalBytes += [0x50, 0x4B, 0x03, 0x04]
        appendLE16(20, to: &traversalBytes); appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        appendLE32(UInt32(kdZipTestCRC(evilData)), to: &traversalBytes)
        appendLE32(2, to: &traversalBytes); appendLE32(2, to: &traversalBytes)
        appendLE16(UInt16(evilNameBytes.count), to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        traversalBytes += evilNameBytes + evilData
        let evilCentral = traversalBytes.count
        traversalBytes += [0x50, 0x4B, 0x01, 0x02]
        appendLE16(20, to: &traversalBytes); appendLE16(20, to: &traversalBytes); appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        appendLE32(UInt32(kdZipTestCRC(evilData)), to: &traversalBytes)
        appendLE32(2, to: &traversalBytes); appendLE32(2, to: &traversalBytes)
        appendLE16(UInt16(evilNameBytes.count), to: &traversalBytes); appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes); appendLE32(0, to: &traversalBytes)
        appendLE32(UInt32(evilLocal), to: &traversalBytes)
        traversalBytes += evilNameBytes
        let evilCentralSize = traversalBytes.count - evilCentral
        traversalBytes += [0x50, 0x4B, 0x05, 0x06]
        appendLE16(0, to: &traversalBytes); appendLE16(0, to: &traversalBytes)
        appendLE16(1, to: &traversalBytes); appendLE16(1, to: &traversalBytes)
        appendLE32(UInt32(evilCentralSize), to: &traversalBytes); appendLE32(UInt32(evilCentral), to: &traversalBytes)
        appendLE16(0, to: &traversalBytes)

        let traversalReader = try KDZipReader(data: Data(traversalBytes))
        let traversalDir = tmpRoot.appendingPathComponent("traversal")
        do {
            try traversalReader.extractAll(to: traversalDir)
            check("traversal rejected", false, "extraction succeeded")
        } catch {
            let leaked = FileManager.default.fileExists(atPath: tmpRoot.appendingPathComponent("evil.txt").path)
            check("traversal rejected", !leaked, "file escaped the sandbox dir")
        }
    } catch {
        failures += 1
        print("FAIL zip suite threw: \(error)")
    }

    return failures
}

// Shared with the manual zip builder above.
private func kdZipTestCRC(_ bytes: [UInt8]) -> UInt32 {
    var crc: uLong = crc32(0, nil, 0)
    bytes.withUnsafeBufferPointer { buffer in
        if let base = buffer.baseAddress {
            crc = crc32(crc, base, uInt(min(bytes.count, Int(UInt32.max))))
        }
    }
    return UInt32(truncatingIfNeeded: crc)
}
