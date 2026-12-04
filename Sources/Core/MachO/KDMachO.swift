import Foundation

// Utilities to inspect and patch Mach-O binaries of guest apps.
// Patching rewrites load-command strings in place (NUL padding), so the file
// length and every code signature offset stay intact.

public enum KDMachOError: Error, LocalizedError {
    case notMachO
    case malformed(String)
    case replacementTooLong(String)

    public var errorDescription: String? {
        switch self {
        case .notMachO: return "The file is not a Mach-O binary."
        case .malformed(let what): return "Malformed Mach-O: \(what)."
        case .replacementTooLong(let what): return "Replacement string does not fit: \(what)."
        }
    }
}

public struct KDMachOSlice: Sendable, Equatable {
    public let archName: String
    public let offset: UInt64
    public let size: UInt64
}

public struct KDMachOProbe: Sendable {
    public let isMachO: Bool
    public let firstArchitectureIsArm64: Bool
}

public enum KDMachO {

    // CPU type constants (as stored in headers).
    private static let cpuArm64: UInt32 = 0x0100_000C
    private static let cpuX8664: UInt32 = 0x0100_0007
    private static let cpuArm: UInt32 = 12

    // Load command ids.
    private static let lcLoadDylib: UInt32 = 0x0C
    private static let lcID_DYLIB: UInt32 = 0x0D
    private static let lcLoadWeakDylib: UInt32 = 0x18
    private static let lcRpath: UInt32 = 0x1C
    private static let lcReexportDylib: UInt32 = 0x1F
    private static let lcLoadUpwardDylib: UInt32 = 0x23

    // MARK: - Public API

    public static func isMachO(data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b = [UInt8](data.prefix(4))
        return thinMagicKindLE(b) != nil || fatMagicKindBE(b)
    }

    public static func slices(in data: Data) throws -> [KDMachOSlice] {
        let bytes = [UInt8](data)
        if thinMagicKindLE(Array(bytes.prefix(4))) != nil {
            guard bytes.count >= 32 else {
                throw KDMachOError.malformed("truncated thin header")
            }
            return [KDMachOSlice(
                archName: archName(cpuType: le32(bytes, 4), subType: le32(bytes, 8)),
                offset: 0,
                size: UInt64(bytes.count)
            )]
        }
        if fatMagicKindBE(Array(bytes.prefix(4))) {
            return try fatSlices(bytes)
        }
        throw KDMachOError.notMachO
    }

    public static func dylibPaths(in data: Data, slice: KDMachOSlice? = nil) throws -> [String] {
        try collectStrings(data: data, slice: slice, kinds: .dylibs)
    }

    public static func rpaths(in data: Data, slice: KDMachOSlice? = nil) throws -> [String] {
        try collectStrings(data: data, slice: slice, kinds: .rpaths)
    }

    public static func principalArchitectureIsArm64(in data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(4096))
        if thinMagicKindLE(Array(bytes.prefix(4))) != nil {
            return le32(bytes, 4) == cpuArm64
        }
        if fatMagicKindBE(Array(bytes.prefix(4))), bytes.count >= 12 {
            return be32(bytes, 8) == cpuArm64
        }
        return false
    }

    /// Lightweight check that only needs the first few KB of a binary.
    public static func probe(headerData: Data) -> KDMachOProbe {
        KDMachOProbe(
            isMachO: isMachO(data: headerData),
            firstArchitectureIsArm64: principalArchitectureIsArm64(in: headerData)
        )
    }

    public static func replaceDylibPath(data: Data, old: String, new: String) throws -> Data {
        if old == new { return data }
        let oldBytes = Array(old.utf8)
        let newBytes = Array(new.utf8)
        guard newBytes.count <= oldBytes.count else {
            throw KDMachOError.replacementTooLong(old)
        }

        var bytes = [UInt8](data)
        let allSlices = try slices(in: data)
        for slice in allSlices {
            let rangeEnd = min(UInt64(bytes.count), slice.offset + slice.size)
            let ranges = try stringCommandRanges(
                bytes: bytes,
                sliceOffset: slice.offset,
                limit: rangeEnd,
                wanted: isStringPatchableCommand
            )
            for (cmdStart, cmdSize) in ranges {
                let nameOffset = le32(bytes, cmdStart + 8)
                guard nameOffset >= 8, Int(nameOffset) < cmdSize else {
                    throw KDMachOError.malformed("bad string offset in load command")
                }
                let stringStart = cmdStart + Int(nameOffset)
                let regionEnd = cmdStart + cmdSize
                guard stringStart + oldBytes.count + 1 <= regionEnd else {
                    throw KDMachOError.malformed("string extends past command")
                }
                let current = readNullTerminated(bytes: bytes, start: stringStart, limit: regionEnd)
                guard current == oldBytes else { continue }

                var position = stringStart
                for b in newBytes {
                    bytes[position] = b
                    position += 1
                }
                while position < stringStart + oldBytes.count + 1 {
                    bytes[position] = 0
                    position += 1
                }
            }
        }
        return Data(bytes)
    }

    // MARK: - Internals

    private enum StringKinds {
        case dylibs
        case rpaths
    }

    private struct ThinHeader {
        let is64Bit: Bool
        var headerSize: Int { is64Bit ? 32 : 28 }
    }

    private static func thinMagicKindLE(_ b: [UInt8]) -> ThinHeader? {
        guard b.count == 4 else { return nil }
        // MH_MAGIC_64 = 0xfeedfacf stored LE: cf fa ed fe; MH_MAGIC = 0xfeedface: ce fa ed fe.
        if b == [0xCF, 0xFA, 0xED, 0xFE] { return ThinHeader(is64Bit: true) }
        if b == [0xCE, 0xFA, 0xED, 0xFE] { return ThinHeader(is64Bit: false) }
        return nil
    }

    private static func fatMagicKindBE(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        // FAT_MAGIC 0xcafebabe and FAT_MAGIC_64 0xcafebabf, stored big-endian.
        return b == [0xCA, 0xFE, 0xBA, 0xBE] || b == [0xCA, 0xFE, 0xBA, 0xBF]
    }

    private static func fatSlices(_ bytes: [UInt8]) throws -> [KDMachOSlice] {
        guard bytes.count >= 8 else { throw KDMachOError.malformed("truncated fat header") }
        let isFat64 = bytes[3] == 0xBF
        let count = Int(be32(bytes, 4))
        guard count < 64 else { throw KDMachOError.malformed("unreasonable fat arch count") }
        let entrySize = isFat64 ? 32 : 20
        guard bytes.count >= 8 + count * entrySize else { throw KDMachOError.malformed("truncated fat arch table") }

        var result: [KDMachOSlice] = []
        for i in 0..<count {
            let base = 8 + i * entrySize
            let cpuType = be32(bytes, base)
            let subType = be32(bytes, base + 4)
            let offset: UInt64
            let size: UInt64
            if isFat64 {
                offset = be64(bytes, base + 8)
                size = be64(bytes, base + 16)
            } else {
                offset = UInt64(be32(bytes, base + 8))
                size = UInt64(be32(bytes, base + 12))
            }
            guard offset + size <= UInt64(bytes.count) else {
                throw KDMachOError.malformed("fat slice out of bounds")
            }
            result.append(KDMachOSlice(archName: archName(cpuType: cpuType, subType: subType), offset: offset, size: size))
        }
        return result
    }

    private static func archName(cpuType: UInt32, subType: UInt32) -> String {
        switch cpuType {
        case cpuArm64:
            return subType == 2 ? "arm64e" : "arm64"
        case cpuArm:
            switch subType {
            case 9: return "armv7"
            case 11: return "armv7s"
            default: return "arm"
            }
        case cpuX8664:
            return "x86_64"
        default:
            return "cpu-\(cpuType)-\(subType)"
        }
    }

    private static func isDylibCommand(_ cmd: UInt32) -> Bool {
        cmd == lcLoadDylib || cmd == lcLoadWeakDylib || cmd == lcReexportDylib || cmd == lcLoadUpwardDylib
    }

    private static func isStringPatchableCommand(_ cmd: UInt32) -> Bool {
        isDylibCommand(cmd) || cmd == lcID_DYLIB || cmd == lcRpath
    }

    /// Returns (start, size) pairs of load commands whose cmd matches `wanted`.
    /// Pure function: no closures, no mutation of the input.
    private static func stringCommandRanges(
        bytes: [UInt8],
        sliceOffset: UInt64,
        limit: UInt64,
        wanted: (UInt32) -> Bool
    ) throws -> [(start: Int, size: Int)] {
        guard Int(sliceOffset) + 32 <= bytes.count else {
            throw KDMachOError.malformed("slice too small for a header")
        }
        let localMagic = Array(bytes[Int(sliceOffset)..<Int(sliceOffset) + 4])
        guard let kind = thinMagicKindLE(localMagic) else {
            throw KDMachOError.malformed("no thin header at slice offset")
        }
        let headerSize = kind.headerSize

        // ncmds (offset 16) and sizeofcmds (offset 20) sit at the same absolute
        // positions in both 32- and 64-bit headers.
        let commandsStart = Int(sliceOffset) + headerSize
        guard commandsStart <= Int(limit) else { return [] }
        let ncmds = Int(le32(bytes, Int(sliceOffset) + 16))
        let sizeofcmds = Int(le32(bytes, Int(sliceOffset) + 20))
        let commandsEnd = min(commandsStart + sizeofcmds, Int(limit))

        var ranges: [(start: Int, size: Int)] = []
        var cursor = commandsStart
        var seen = 0
        while cursor + 8 <= commandsEnd && seen < ncmds {
            let cmd = le32(bytes, cursor)
            let cmdSize = Int(le32(bytes, cursor + 4))
            guard cmdSize >= 8, cursor + cmdSize <= commandsEnd else {
                throw KDMachOError.malformed("load command size out of range")
            }
            if wanted(cmd) {
                ranges.append((cursor, cmdSize))
            }
            seen += 1
            cursor += cmdSize
        }
        return ranges
    }

    private static func collectStrings(data: Data, slice: KDMachOSlice?, kinds: StringKinds) throws -> [String] {
        let bytes = [UInt8](data)
        let allSlices = try slices(in: data)
        let targetSlice = slice ?? allSlices.first
        guard let target = targetSlice else { throw KDMachOError.notMachO }
        guard allSlices.contains(where: { $0 == target }) else {
            throw KDMachOError.malformed("slice not present in binary")
        }

        let rangeEnd = min(UInt64(bytes.count), target.offset + target.size)
        let ranges = try stringCommandRanges(bytes: bytes, sliceOffset: target.offset, limit: rangeEnd) { cmd in
            switch kinds {
            case .dylibs: return isDylibCommand(cmd)
            case .rpaths: return cmd == lcRpath
            }
        }

        var result: [String] = []
        for (cmdStart, cmdSize) in ranges {
            let nameOffset = le32(bytes, cmdStart + 8)
            guard nameOffset >= 8, Int(nameOffset) < cmdSize else {
                throw KDMachOError.malformed("bad string offset in load command")
            }
            let stringStart = cmdStart + Int(nameOffset)
            let stringBytes = readNullTerminated(bytes: bytes, start: stringStart, limit: cmdStart + cmdSize)
            result.append(String(decoding: stringBytes, as: UTF8.self))
        }
        return result
    }

    private static func readNullTerminated(bytes: [UInt8], start: Int, limit: Int) -> [UInt8] {
        var i = start
        while i < limit && bytes[i] != 0 { i += 1 }
        return Array(bytes[start..<min(i, limit)])
    }

    private static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private static func be64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << (8 * UInt64(7 - i))
        }
        return value
    }
}
