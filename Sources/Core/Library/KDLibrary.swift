import Foundation
import UIKit

// Manages the guest app library: import, unpack, metadata, launch, delete.
// All state lives on the main actor; heavy file work runs in detached tasks.

enum KDLibraryError: Error, LocalizedError {
    case badURL
    case notAnIPA

    public var errorDescription: String? {
        switch self {
        case .badURL:
            return "The link is not a valid http(s) URL."
        case .notAnIPA:
            return "The file does not look like an .ipa package."
        }
    }
}

@MainActor
final class KDLibrary: ObservableObject {
    static let shared = KDLibrary()

    @Published private(set) var apps: [InstalledApp] = []
    @Published var installPhase: String?
    @Published var lastError: String?

    private let documentsURL: URL
    private let appsURL: URL
    private let manifestURL: URL
    private let iconCache = NSCache<NSString, UIImage>()

    private init() {
        documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        appsURL = documentsURL.appendingPathComponent("Apps", isDirectory: true)
        manifestURL = documentsURL.appendingPathComponent("library.json")
    }

    // MARK: - Persistence

    func loadIfNeeded() {
        try? FileManager.default.createDirectory(at: appsURL, withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return }
        guard let data = try? Data(contentsOf: manifestURL) else { return }
        let stored = (try? JSONDecoder().decode([InstalledApp].self, from: data)) ?? []
        apps = stored.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(apps) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    func containerURL(for app: InstalledApp) -> URL {
        appsURL.appendingPathComponent(app.containerName, isDirectory: true)
    }

    // MARK: - Install

    func installIPA(at url: URL) async throws -> InstalledApp {
        installPhase = "Extracting package"
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let appsDirectory = appsURL
        let result = try await Task.detached(priority: .userInitiated) {
            try KDInstall.performInstall(zipURL: url, appsDirectory: appsDirectory)
        }.value
        apps.append(result)
        apps.sort { $0.name.lowercased() < $1.name.lowercased() }
        save()
        installPhase = nil
        return result
    }

    func installFromURL(_ urlString: String) async throws -> InstalledApp {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https" || url.scheme == "http" else {
            throw KDLibraryError.badURL
        }
        installPhase = "Downloading"
        let (tempFile, _) = try await URLSession.shared.download(from: url)
        installPhase = nil
        return try await installIPA(at: tempFile)
    }

    // MARK: - Launch / delete

    func launch(_ app: InstalledApp) throws {
        try KDGuestLauncher.launch(app: app, containerURL: containerURL(for: app))
    }

    func delete(_ app: InstalledApp) {
        try? FileManager.default.removeItem(at: containerURL(for: app))
        iconCache.removeObject(forKey: app.containerName as NSString)
        apps.removeAll { $0.id == app.id }
        save()
    }

    func librarySize() -> Int64 {
        apps.reduce(0) { $0 + $1.sizeBytes }
    }

    // MARK: - Icons

    func icon(for app: InstalledApp) -> UIImage? {
        if let cached = iconCache.object(forKey: app.containerName as NSString) {
            return cached
        }
        guard let image = Self.loadIcon(containerURL: containerURL(for: app)) else { return nil }
        iconCache.setObject(image, forKey: app.containerName as NSString)
        return image
    }

    private static func loadIcon(containerURL: URL) -> UIImage? {
        let plistURL = containerURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }

        var candidates: [String] = []
        if let icons = plist["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            candidates = files
        } else if let file = plist["CFBundleIconFile"] as? String {
            candidates = [file]
        }

        for name in candidates {
            for suffix in ["@2x", "@3x", ""] {
                let candidate = containerURL.appendingPathComponent("\(name)\(suffix).png")
                if let image = UIImage(contentsOfFile: candidate.path) {
                    return image
                }
            }
            let direct = containerURL.appendingPathComponent(name)
            if let image = UIImage(contentsOfFile: direct.path) {
                return image
            }
        }
        // Icons packed into Assets.car cannot be decoded without private APIs;
        // the caller falls back to an SF Symbol tile.
        return nil
    }
}

// MARK: - Install pipeline (pure, background-safe)

enum KDInstallError: Error, LocalizedError {
    case notAnIPA
    case missingInfoPlist

    public var errorDescription: String? {
        switch self {
        case .notAnIPA:
            return "No Payload/*.app bundle found in the archive."
        case .missingInfoPlist:
            return "The app bundle has no readable Info.plist."
        }
    }
}

enum KDInstall {

    static func performInstall(zipURL: URL, appsDirectory: URL) throws -> InstalledApp {
        let reader = try KDZipReader(fileURL: zipURL)

        // Locate the Payload/<Name>.app directory.
        let appDirs = reader.entries.filter { entry in
            guard entry.isDirectory else { return false }
            let parts = entry.path.split(separator: "/").map(String.init)
            return parts.count == 2 && parts[0] == "Payload" && parts[1].hasSuffix(".app")
        }
        guard let appDir = appDirs.first else {
            throw KDInstallError.notAnIPA
        }
        let appDirName = appDir.path.split(separator: "/").map(String.init)[1]
        let prefix = appDir.path + "/"

        // Unpack into a staging directory.
        let staging = appsDirectory.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        for entry in reader.entriesUnder(prefix: prefix) {
            let relative = String(entry.path.dropFirst(prefix.count))
            let target = staging.appendingPathComponent(relative)
            try reader.extractEntry(entry, to: target)
        }

        let bundleURL = staging.appendingPathComponent(appDirName)

        // Metadata.
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            throw KDInstallError.missingInfoPlist
        }

        var bundleID = plist["CFBundleIdentifier"] as? String ?? ""
        if bundleID.isEmpty || bundleID.contains("$(") {
            bundleID = "kd." + appDirName.replacingOccurrences(of: ".app", with: "")
        }
        let displayName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? appDirName.replacingOccurrences(of: ".app", with: "")
        let version = (plist["CFBundleShortVersionString"] as? String) ?? "1.0"
        let executableName = plist["CFBundleExecutable"] as? String

        // Executable checks and permissions.
        var hasExecutable = false
        var arm64 = false
        if let exec = executableName {
            let execURL = bundleURL.appendingPathComponent(exec)
            if FileManager.default.fileExists(atPath: execURL.path) {
                hasExecutable = true
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
                arm64 = Self.probeArm64(execURL: execURL)
            }
        }
        Self.makeFrameworksExecutable(bundleURL: bundleURL)

        // Move into place.
        let containerName = Self.sanitizedFileName(bundleID) + "-" + UUID().uuidString.prefix(8)
        let finalURL = appsDirectory.appendingPathComponent(containerName, isDirectory: true)
        try FileManager.default.moveItem(at: bundleURL, to: finalURL)

        return InstalledApp(
            id: UUID(),
            bundleIdentifier: bundleID,
            name: displayName,
            version: version,
            containerName: containerName,
            executableName: executableName,
            hasExecutable: hasExecutable,
            architectureIsArm64: arm64,
            installedAt: Date(),
            sizeBytes: Self.directorySize(finalURL)
        )
    }

    private static func probeArm64(execURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: execURL) else { return false }
        defer { try? handle.close() }
        let header = handle.readData(ofLength: 4096)
        return KDMachO.probe(headerData: header).firstArchitectureIsArm64
    }

    private static func makeFrameworksExecutable(bundleURL: URL) {
        let frameworks = bundleURL.appendingPathComponent("Frameworks")
        guard let enumerator = FileManager.default.enumerator(at: frameworks, includingPropertiesForKeys: nil) else { return }
        for case let fileURL as URL in enumerator {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fileURL.path)
            }
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private static func sanitizedFileName(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        let filtered = raw.unicodeScalars.filter { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(filtered))
        return result.isEmpty ? "app" : result
    }
}
