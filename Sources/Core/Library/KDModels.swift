import Foundation

// A guest app stored inside the KileDefract container.
// All paths are relative to the app's Documents directory so the
// library file stays portable across containers.

struct InstalledApp: Identifiable, Codable, Equatable {
    let id: UUID
    let bundleIdentifier: String
    let name: String
    let version: String
    let containerName: String
    let executableName: String?
    let hasExecutable: Bool
    let architectureIsArm64: Bool
    let installedAt: Date
    let sizeBytes: Int64

    var containerRelativePath: String {
        "Apps/\(containerName)"
    }
}
