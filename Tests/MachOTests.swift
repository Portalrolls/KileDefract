import Foundation

// Core logic tests for KDMachO. Synthetic Mach-O fixtures are built in code.

func kdRunMachOTests() -> Int {
    var failures = 0

    func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            print("PASS \(name)")
        } else {
            print("FAIL \(name): \(detail)")
            failures += 1
        }
    }

    // Little-endian helpers for fixture construction.
    func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
    func be32(_ v: UInt32) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    func align8(_ v: Int) -> Int { (v + 7) & ~7 }

    // Builds a load command carrying a path string (dylib or rpath).
    func stringCommand(_ cmd: UInt32, _ string: String) -> [UInt8] {
        let stringBytes = Array(string.utf8)
        let cmdSize = align8(24 + stringBytes.count + 1)
        var bytes: [UInt8] = []
        bytes += le32(cmd)
        bytes += le32(UInt32(cmdSize))
        bytes += le32(24)              // name.offset
        bytes += le32(2)               // timestamp
        bytes += le32(0)               // current version
        bytes += le32(0)               // compatibility version
        bytes += stringBytes
        bytes += [0]
        while bytes.count < cmdSize { bytes.append(0) }
        return bytes
    }

    func thinHeader(ncmds: Int, sizeofcmds: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes += le32(0xfeedfacf)      // MH_MAGIC_64
        bytes += le32(0x0100000C)      // cputype arm64
        bytes += le32(0)               // cpusubtype
        bytes += le32(2)               // MH_EXECUTE
        bytes += le32(UInt32(ncmds))
        bytes += le32(UInt32(sizeofcmds))
        bytes += le32(0)               // flags
        bytes += le32(0)               // reserved
        return bytes
    }

    func makeThin(cpuType: UInt32, subType: UInt32, commands: [[UInt8]]) -> Data {
        var bytes: [UInt8] = []
        if cpuType == 0x0100000C {
            bytes += thinHeader(ncmds: commands.count, sizeofcmds: commands.reduce(0) { $0 + $1.count })
        } else {
            var header = thinHeader(ncmds: commands.count, sizeofcmds: commands.reduce(0) { $0 + $1.count })
            header.replaceSubrange(4..<8, with: le32(cpuType))
            header.replaceSubrange(8..<12, with: le32(subType))
            bytes += header
        }
        for c in commands { bytes += c }
        return Data(bytes)
    }

    do {
        // 1-2: thin arm64 fixture.
        let thin = makeThin(cpuType: 0x0100000C, subType: 0, commands: [
            stringCommand(0x0C, "@rpath/Foo.framework/Foo"),
            stringCommand(0x0C, "/System/Library/Frameworks/UIKit.framework/UIKit"),
            stringCommand(0x1C, "@executable_path/Frameworks"),
            stringCommand(0x0D, "@rpath/Foo.framework/Foo"),
        ])
        check("thin isMachO", KDMachO.isMachO(data: thin))
        let slices = try KDMachO.slices(in: thin)
        check("thin slices", slices.count == 1 && slices[0].archName == "arm64" && slices[0].size == UInt64(thin.count))
        let dylibs = try KDMachO.dylibPaths(in: thin)
        check("thin dylibs", dylibs == ["@rpath/Foo.framework/Foo", "/System/Library/Frameworks/UIKit.framework/UIKit"], "got \(dylibs)")
        let rpaths = try KDMachO.rpaths(in: thin)
        check("thin rpaths", rpaths == ["@executable_path/Frameworks"], "got \(rpaths)")
        check("thin arm64", KDMachO.principalArchitectureIsArm64(in: thin))

        // 3: in-place replacement (new shorter than old).
        let patched = try KDMachO.replaceDylibPath(data: thin, old: "@rpath/Foo.framework/Foo", new: "@rpath/Foo.framework/Q")
        check("patch keeps length", patched.count == thin.count)
        let patchedDylibs = try KDMachO.dylibPaths(in: patched)
        check("patch applied", patchedDylibs.contains("@rpath/Foo.framework/Q") && !patchedDylibs.contains("@rpath/Foo.framework/Foo"), "got \(patchedDylibs)")

        // 4: replacement that does not fit.
        do {
            _ = try KDMachO.replaceDylibPath(data: thin, old: "@rpath/Foo.framework/Foo", new: "@executable_path/Foo.framework/Foo")
            check("too-long replacement rejected", false, "no error thrown")
        } catch KDMachOError.replacementTooLong {
            check("too-long replacement rejected", true)
        }

        // 5: unknown path is a no-op.
        let untouched = try KDMachO.replaceDylibPath(data: thin, old: "@rpath/Nope.framework/Nope", new: "@rpath/X")
        check("unknown path no-op", untouched == thin)

        // 6: malformed ncmds does not crash.
        var malformed = [UInt8](thinHeader(ncmds: 1000, sizeofcmds: 8))
        malformed += [0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00] // cmdSize = 0 -> invalid
        do {
            _ = try KDMachO.dylibPaths(in: Data(malformed))
            check("malformed detected", false, "no error thrown")
        } catch {
            check("malformed detected", true)
        }

        // 7: fat fixture with two slices, patched in both.
        let sliceA = makeThin(cpuType: 0x0100000C, subType: 0, commands: [stringCommand(0x0C, "@rpath/Bar.framework/Bar")])
        let sliceB = makeThin(cpuType: 0x01000007, subType: 3, commands: [stringCommand(0x0C, "@rpath/Bar.framework/Bar")])
        let align = 4096
        let offsetA = 8 + 2 * 20
        let offsetB = offsetA + ((sliceA.count + align - 1) / align) * align
        var fat: [UInt8] = []
        fat += [0xCA, 0xFE, 0xBA, 0xBE]      // FAT_MAGIC, big-endian
        fat += be32(2)
        fat += be32(0x0100000C) + be32(0) + be32(UInt32(offsetA)) + be32(UInt32(sliceA.count)) + be32(12)
        fat += be32(0x01000007) + be32(3) + be32(UInt32(offsetB)) + be32(UInt32(sliceB.count)) + be32(12)
        while fat.count < offsetA { fat.append(0) }
        fat += [UInt8](sliceA)
        while fat.count < offsetB { fat.append(0) }
        fat += [UInt8](sliceB)
        let fatData = Data(fat)

        let fatSlices = try KDMachO.slices(in: fatData)
        check("fat slices", fatSlices.count == 2 && fatSlices[0].archName == "arm64" && fatSlices[1].archName == "x86_64")
        let fatDylibsFirst = try KDMachO.dylibPaths(in: fatData, slice: fatSlices[0])
        let fatDylibsSecond = try KDMachO.dylibPaths(in: fatData, slice: fatSlices[1])
        check("fat per-slice dylibs", fatDylibsFirst == ["@rpath/Bar.framework/Bar"] && fatDylibsSecond == ["@rpath/Bar.framework/Bar"])
        let fatPatched = try KDMachO.replaceDylibPath(data: fatData, old: "@rpath/Bar.framework/Bar", new: "@rpath/Bar.framework/X")
        check("fat patch keeps length", fatPatched.count == fatData.count)
        let patchedSlices = try KDMachO.slices(in: fatPatched)
        let patchedFirst = try KDMachO.dylibPaths(in: fatPatched, slice: patchedSlices[0])
        let patchedSecond = try KDMachO.dylibPaths(in: fatPatched, slice: patchedSlices[1])
        let bothPatched = patchedFirst == ["@rpath/Bar.framework/X"] && patchedSecond == ["@rpath/Bar.framework/X"]
        check("fat patched in both slices", bothPatched)
        check("fat first slice arm64", KDMachO.principalArchitectureIsArm64(in: fatData))

        // 8: garbage input.
        check("garbage not macho", !KDMachO.isMachO(data: Data([1, 2, 3, 4])))
        do {
            _ = try KDMachO.slices(in: Data([9, 9, 9, 9, 9, 9, 9, 9]))
            check("garbage slices rejected", false, "no error thrown")
        } catch {
            check("garbage slices rejected", true)
        }

        // 9: probe helper.
        let probe = KDMachO.probe(headerData: thin)
        check("probe", probe.isMachO && probe.firstArchitectureIsArm64)
    } catch {
        failures += 1
        print("FAIL macho suite threw: \(error)")
    }

    return failures
}
