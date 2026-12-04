import Foundation

// Analyzes Android .apk packages: manifest metadata, label, icon, permissions.
// Used by the IDeploy converter and by the library when importing APKs.

public struct KDApkInfo: Sendable, Equatable {
    public let packageName: String
    public let label: String
    public let versionName: String?
    public let versionCode: Int?
    public let minSdkVersion: Int?
    public let targetSdkVersion: Int?
    public let permissions: [String]
    public let mainActivity: String?
    public let iconPath: String?
}

public enum KDApkError: Error, LocalizedError {
    case missingManifest
    case missingResourceTable
    case malformedManifest(String)

    public var errorDescription: String? {
        switch self {
        case .missingManifest: return "The APK does not contain AndroidManifest.xml."
        case .missingResourceTable: return "The APK does not contain resources.arsc, so a referenced resource cannot be resolved."
        case .malformedManifest(let what): return "Malformed AndroidManifest.xml: \(what)."
        }
    }
}

public final class KDApkAnalyzer {

    private let zip: KDZipReader
    private var resourceTable: KDResourceTable?
    private var tableLoaded = false

    public init(zip: KDZipReader) {
        self.zip = zip
    }

    public init(fileURL: URL) throws {
        self.zip = try KDZipReader(fileURL: fileURL)
    }

    // MARK: - Analysis

    public func analyze() throws -> KDApkInfo {
        guard zip.entry(named: "AndroidManifest.xml") != nil else {
            throw KDApkError.missingManifest
        }
        let manifestData: Data
        do {
            manifestData = try zip.readData(at: "AndroidManifest.xml")
        } catch {
            throw KDApkError.malformedManifest("cannot read manifest (\(error.localizedDescription))")
        }

        let root: KDBXMLNode
        do {
            root = try KDBinaryXMLParser(data: manifestData).parse()
        } catch let error as KDBinaryXMLError {
            throw KDApkError.malformedManifest(error.localizedDescription)
        } catch {
            throw KDApkError.malformedManifest("parse failure")
        }
        guard root.name == "manifest" else {
            throw KDApkError.malformedManifest("root element is \(root.name)")
        }

        guard let packageAttr = root.attribute(named: "package", androidNamespace: false),
              case .string(let packageName) = packageAttr.kind else {
            throw KDApkError.malformedManifest("package attribute missing")
        }

        let versionCode = intAttr(root.attribute(named: "versionCode", androidNamespace: true))
        let versionName = stringAttr(root.attribute(named: "versionName", androidNamespace: true))
        let sdkNode = root.firstDescendant(named: "uses-sdk")
        let minSdk = sdkNode.flatMap { intAttr($0.attribute(named: "minSdkVersion", androidNamespace: true)) }
        let targetSdk = sdkNode.flatMap { intAttr($0.attribute(named: "targetSdkVersion", androidNamespace: true)) }

        var permissions: [String] = []
        for node in root.children(named: "uses-permission") {
            if let name = stringAttr(node.attribute(named: "name", androidNamespace: true)), !permissions.contains(name) {
                permissions.append(name)
            }
        }

        let application = root.children(named: "application").first

        // Label: direct string, or a resource reference resolved via resources.arsc.
        var label = packageName
        if let application = application, let labelAttr = application.attribute(named: "label", androidNamespace: true) {
            switch labelAttr.kind {
            case .string(let value):
                label = value
            case .reference(let id):
                label = try resolveString(id) ?? packageName
            default:
                break
            }
        }

        // Icon: manifest reference resolved via resources.arsc, or a heuristic scan.
        let iconPath = try resolveIconPath(application: application, packageName: packageName)

        return KDApkInfo(
            packageName: packageName,
            label: label,
            versionName: versionName,
            versionCode: versionCode,
            minSdkVersion: minSdk,
            targetSdkVersion: targetSdk,
            permissions: permissions,
            mainActivity: findMainActivity(root: root, application: application, packageName: packageName),
            iconPath: iconPath
        )
    }

    public func extractIconData() throws -> Data? {
        let root = try manifestRoot()
        let application = root.children(named: "application").first
        guard let path = try resolveIconPath(application: application, packageName: nil) else { return nil }
        return try zip.readData(at: path)
    }

    public func extractTree(prefix: String, to directory: URL) throws -> Int {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entries = zip.entriesUnder(prefix: prefix)
        var files = 0
        for entry in entries {
            let relative = String(entry.path.dropFirst(prefix.count))
            let target = directory.appendingPathComponent(relative)
            try zip.extractEntry(entry, to: target)
            files += 1
        }
        return files
    }

    // MARK: - Resolution helpers

    private func manifestRoot() throws -> KDBXMLNode {
        guard zip.entry(named: "AndroidManifest.xml") != nil else {
            throw KDApkError.missingManifest
        }
        let manifestData = try zip.readData(at: "AndroidManifest.xml")
        do {
            return try KDBinaryXMLParser(data: manifestData).parse()
        } catch let error as KDBinaryXMLError {
            throw KDApkError.malformedManifest(error.localizedDescription)
        } catch {
            throw KDApkError.malformedManifest("parse failure")
        }
    }

    private func loadResourceTable() throws -> KDResourceTable? {
        if tableLoaded { return resourceTable }
        tableLoaded = true
        guard zip.entry(named: "resources.arsc") != nil else { return nil }
        let data = try zip.readData(at: "resources.arsc")
        resourceTable = try KDResourceTable(data: data)
        return resourceTable
    }

    private func resolveString(_ id: UInt32) throws -> String? {
        guard let table = try loadResourceTable() else {
            throw KDApkError.missingResourceTable
        }
        return table.stringEntry(for: id)
    }

    private func resolveIconPath(application: KDBXMLNode?, packageName: String?) throws -> String? {
        if let application = application, let iconAttr = application.attribute(named: "icon", androidNamespace: true) {
            if case .reference(let id) = iconAttr.kind {
                if let table = try loadResourceTable(), let path = table.filePath(for: id) {
                    return path
                }
            }
            if case .string(let path) = iconAttr.kind {
                return path
            }
        }
        // Heuristic fallback: the largest launcher icon under res/.
        let candidates = zip.entriesUnder(prefix: "res/").filter { entry in
            let name = (entry.path as NSString).lastPathComponent.lowercased()
            let ext = (name as NSString).pathExtension
            return name.contains("ic_launcher") && ["png", "webp", "jpg", "jpeg"].contains(ext)
        }
        let best = candidates.max(by: { $0.uncompressedSize < $1.uncompressedSize })
        _ = packageName
        return best?.path
    }

    private func findMainActivity(root: KDBXMLNode, application: KDBXMLNode?, packageName: String) -> String? {
        let candidates = (application?.children(named: "activity") ?? []) + (application?.children(named: "activity-alias") ?? [])
        for activity in candidates {
            let filters = activity.children(named: "intent-filter")
            let isMain = filters.contains { filter in
                let hasMainAction = filter.children(named: "action").contains { node in
                    stringAttr(node.attribute(named: "name", androidNamespace: true)) == "android.intent.action.MAIN"
                }
                let hasLauncherCategory = filter.children(named: "category").contains { node in
                    stringAttr(node.attribute(named: "name", androidNamespace: true)) == "android.intent.category.LAUNCHER"
                }
                return hasMainAction && hasLauncherCategory
            }
            guard isMain else { continue }
            guard let name = stringAttr(activity.attribute(named: "name", androidNamespace: true)) else { continue }
            if name.hasPrefix(".") {
                return packageName + name
            }
            if !name.contains(".") {
                return packageName + "." + name
            }
            return name
        }
        _ = root
        return nil
    }

    private func stringAttr(_ attr: KDBXMLAttribute?) -> String? {
        guard let attr = attr, case .string(let value) = attr.kind else { return nil }
        return value
    }

    private func intAttr(_ attr: KDBXMLAttribute?) -> Int? {
        guard let attr = attr else { return nil }
        switch attr.kind {
        case .integer(let value): return Int(value)
        case .reference(let value): return Int(value)
        default: return nil
        }
    }
}
