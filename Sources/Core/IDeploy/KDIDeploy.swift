import Foundation

// IDeploy: APK intake for iOS.
//
// Scope, stated honestly:
// - What it DOES convert automatically: manifest metadata (package, label,
//   version, permissions, main activity), launcher icon, res/ and assets/
//   resources, and a ready-to-open iOS Info.plist. The result is a "porting
//   package" an Xcode project can use, or a bundle to hand to Husk.
// - What it does NOT do: Dalvik/ART bytecode is x86-Dex, not ARM-native code,
//   so the Java/Kotlin app logic cannot be transpiled into a runnable Mach-O
//   binary. Any tool that claims otherwise produces a shell that crashes on
//   launch. App logic must be reimplemented in Xcode or executed through a
//   translation layer such as Husk (https://github.com/Leviidev/Husk), which
//   runs supported Android APKs on iOS directly.

struct IDeployReport: Identifiable, Equatable {
    let id: UUID
    let apkFileName: String
    let info: KDApkInfo
    let warnings: [String]
    let portFolderURL: URL
    let exportedZipURL: URL
    let filesExtracted: Int
}

enum KDIDeployError: Error, LocalizedError {
    case analysisFailed(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .analysisFailed(let what):
            return "Could not analyze the APK: \(what)"
        case .exportFailed(let what):
            return "Could not export the porting package: \(what)"
        }
    }
}

enum KDIDeploy {

    static func run(
        apkAt url: URL,
        destinationRoot: URL,
        progress: ((String) -> Void)? = nil
    ) throws -> IDeployReport {
        let apkFileName = url.lastPathComponent

        progress?("Analyzing manifest")
        let analyzer: KDApkAnalyzer
        do {
            analyzer = try KDApkAnalyzer(fileURL: url)
        } catch let error as KDZipError {
            throw KDIDeployError.analysisFailed(error.localizedDescription)
        } catch {
            throw KDIDeployError.analysisFailed("not a readable ZIP archive")
        }

        let info: KDApkInfo
        do {
            info = try analyzer.analyze()
        } catch let error as KDApkError {
            throw KDIDeployError.analysisFailed(error.localizedDescription)
        } catch {
            throw KDIDeployError.analysisFailed("unknown parse failure")
        }

        var warnings: [String] = []
        warnings.append("App logic (Dalvik bytecode) is not convertible to an iOS binary automatically; it must be reimplemented in Xcode or run through Husk.")

        let folderName = sanitizedFileName(info.label) + "-iOS-port"
        let folder = destinationRoot.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw KDIDeployError.exportFailed(error.localizedDescription)
        }

        progress?("Extracting resources")
        var filesExtracted = 0
        do {
            filesExtracted += try analyzer.extractTree(prefix: "res/", to: folder.appendingPathComponent("Resources/res", isDirectory: true))
            filesExtracted += try analyzer.extractTree(prefix: "assets/", to: folder.appendingPathComponent("Resources/assets", isDirectory: true))
        } catch {
            warnings.append("Some resources could not be extracted: \(error.localizedDescription)")
        }

        progress?("Resolving icon")
        do {
            if let iconData = try analyzer.extractIconData() {
                try iconData.write(to: folder.appendingPathComponent("AppIcon.png"), atomically: true)
            } else {
                warnings.append("No launcher icon found in the APK.")
            }
        } catch {
            warnings.append("Icon extraction failed: \(error.localizedDescription)")
        }

        progress("Writing Info.plist")
        let plist = Self.generateInfoPlist(info: info)
        do {
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: folder.appendingPathComponent("Info.plist"), atomically: true)
        } catch {
            throw KDIDeployError.exportFailed(error.localizedDescription)
        }

        let notes = Self.notesText(info: info)
        try notes.write(to: folder.appendingPathComponent("NOTES.txt"), atomically: true, encoding: .utf8)

        progress("Packaging")
        let zipURL = destinationRoot.appendingPathComponent(folderName + ".zip")
        try? FileManager.default.removeItem(at: zipURL)
        do {
            try Self.zipFolder(folder, to: zipURL)
        } catch {
            throw KDIDeployError.exportFailed(error.localizedDescription)
        }

        return IDeployReport(
            id: UUID(),
            apkFileName: apkFileName,
            info: info,
            warnings: warnings,
            portFolderURL: folder,
            exportedZipURL: zipURL,
            filesExtracted: filesExtracted
        )
    }

    // MARK: - Info.plist generation

    private static func generateInfoPlist(info: KDApkInfo) -> [String: Any] {
        var reversedPackage = info.packageName.split(separator: ".").reversed().joined(separator: ".")
        if !reversedPackage.contains(".") {
            reversedPackage = "kd.port." + sanitizedFileName(info.packageName)
        }
        var plist: [String: Any] = [
            "CFBundleDisplayName": info.label,
            "CFBundleName": info.label,
            "CFBundleIdentifier": reversedPackage + ".ios",
            "CFBundleShortVersionString": info.versionName ?? "1.0",
            "CFBundleVersion": String(info.versionCode ?? 1),
            "CFBundlePackageType": "APPL",
            "CFBundleInfoDictionaryVersion": "6.0",
            "LSRequiresIPhoneOS": true,
            "MinimumOSVersion": "15.0",
            "UIDeviceFamily": [1],
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
        ]
        return plist
    }

    private static func notesText(info: KDApkInfo) -> String {
        """
        KileDefract IDeploy porting package
        ===================================

        Source APK:    \(info.packageName) (\(info.versionName ?? "?"))
        Main activity: \(info.mainActivity ?? "n/a")

        This package contains the converted metadata, resources and icon from the
        Android APK. It is NOT a runnable iOS app: the Android bytecode cannot be
        translated into an ARM Mach-O binary automatically.

        Two ways forward:

        1. Reimplement the app in Xcode using this package as a starting point:
           - Resources/ contains res/ and assets/ from the APK.
           - AppIcon.png is the Android launcher icon.
           - Info.plist is a ready iOS metadata skeleton.

        2. Run the original APK on iOS with Husk (https://github.com/Leviidev/Husk):
           import the APK into Husk, which executes supported Android apps on
           iPhone through its translation layer (iOS 15.5+).
        """
    }

    // MARK: - Packaging

    private static func zipFolder(_ folder: URL, to zipURL: URL) throws {
        let writer = try KDZipWriter(fileURL: zipURL)
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        var relativeDirs: [String] = []
        while let fileURL = enumerator?.nextObject() as? URL {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory)
            let relative = fileURL.path.replacingOccurrences(of: folder.path + "/", with: "")
            if isDirectory.boolValue {
                relativeDirs.append(relative)
                try writer.addDirectory(path: relative + "/")
            } else {
                let data = try Data(contentsOf: fileURL)
                try writer.addFile(path: relative, data: data)
            }
        }
        for dir in relativeDirs {
            // Nested directories need explicit entries only if empty; create
            // them defensively so the structure survives unzip tools.
            var parts = dir.split(separator: "/").map(String.init)
            while parts.count > 1 {
                parts.removeLast()
                try writer.addDirectory(path: parts.joined(separator: "/") + "/")
            }
        }
        try writer.finishWriting()
    }

    private static func sanitizedFileName(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        let filtered = raw.unicodeScalars.filter { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(filtered))
        return result.isEmpty ? "app" : result
    }
}
